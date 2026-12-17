package com.mugunth13labs.tailclip.fs

import com.mugunth13labs.tailclip.DebugEventLog
import com.mugunth13labs.tailclip.TailClipConfig
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.ByteArrayOutputStream
import java.io.EOFException
import java.io.IOException
import java.io.InputStream
import java.net.Inet4Address
import java.net.InetAddress
import java.net.NetworkInterface
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketException
import java.util.concurrent.atomic.AtomicBoolean

data class BoundEndpoint(
    val host: String,
    val port: Int
)

/**
 * Zero-dependency coroutine HTTP/1.1 server implementing PROTOCOL.md Section 11.2.
 *
 * Binds strictly to Android's active Tailscale IPv4 (`100.64.0.0/10`) on ephemeral port `0`
 * (or [bindAddressOverride] in unit tests). Stopped with 0 threads/CPU when no shares are enabled.
 */
class FileExplorerServer(
    private val store: SafShareStore,
    private val tokenProvider: () -> String,
    private val bindAddressOverride: String? = null
) {
    private val running = AtomicBoolean(false)
    private val lock = Any()

    @Volatile
    private var serverSocket: ServerSocket? = null

    @Volatile
    private var scope: CoroutineScope? = null

    @Volatile
    private var acceptJob: Job? = null

    @Volatile
    var boundEndpoint: BoundEndpoint? = null
        private set

    val isRunning: Boolean
        get() = running.get()

    fun start(): BoundEndpoint? {
        synchronized(lock) {
            if (running.get()) {
                return boundEndpoint
            }
            val bindHost = bindAddressOverride?.trim()?.takeIf { it.isNotEmpty() }
                ?: findTailscaleIpv4()
                ?: return null

            val inetAddr = InetAddress.getByName(bindHost)
            val ss = ServerSocket(0, 50, inetAddr)
            val endpoint = BoundEndpoint(host = bindHost, port = ss.localPort)
            val serverScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

            serverSocket = ss
            scope = serverScope
            boundEndpoint = endpoint
            running.set(true)

            acceptJob = serverScope.launch {
                acceptLoop(ss, serverScope)
            }
            DebugEventLog.log("FS", "FileExplorerServer listening on ${endpoint.host}:${endpoint.port}")
            return endpoint
        }
    }

    fun stop() {
        val ss: ServerSocket?
        val serverScope: CoroutineScope?
        synchronized(lock) {
            if (!running.getAndSet(false)) {
                return
            }
            ss = serverSocket
            serverSocket = null
            serverScope = scope
            scope = null
            acceptJob?.cancel()
            acceptJob = null
            boundEndpoint = null
        }
        runCatching { ss?.close() }
        runCatching { serverScope?.cancel() }
        store.clearCache()
        DebugEventLog.log("FS", "FileExplorerServer stopped")
    }

    private fun acceptLoop(ss: ServerSocket, serverScope: CoroutineScope) {
        while (running.get() && !ss.isClosed && serverScope.isActive) {
            val socket = try {
                ss.accept()
            } catch (_: SocketException) {
                break
            } catch (_: IOException) {
                if (!running.get()) break
                continue
            }
            serverScope.launch {
                handleClient(socket)
            }
        }
    }

    private fun handleClient(socket: Socket) {
        socket.use { sock ->
            sock.soTimeout = SOCKET_TIMEOUT_MS
            sock.tcpNoDelay = true
            val input = BufferedInputStream(sock.getInputStream(), SOCKET_BUFFER_BYTES)
            val output = BufferedOutputStream(sock.getOutputStream(), SOCKET_BUFFER_BYTES)

            var requestCount = 0
            while (running.get() && !sock.isClosed && requestCount < MAX_KEEP_ALIVE_REQUESTS) {
                try {
                    val request = readHttpRequestHead(input) ?: break
                    requestCount++

                    val expectedToken = tokenProvider().trim()
                    val presentedToken = extractToken(request.headers, request.queryParams)
                    if (expectedToken.isEmpty() || !constantTimeEquals(presentedToken, expectedToken)) {
                        writeJsonResponse(
                            output,
                            401,
                            "Unauthorized",
                            """{"error":"unauthorized"}""",
                            keepAlive = false
                        )
                        break
                    }

                    val canKeepAlive = shouldKeepAlive(request, requestCount)
                    val keepConnectionOpen = routeRequest(request, input, output, canKeepAlive)
                    if (!keepConnectionOpen) {
                        break
                    }
                } catch (fsErr: FsException) {
                    val body = JSONObject().put("error", fsErr.errorCode).toString()
                    runCatching {
                        writeJsonResponse(
                            output,
                            fsErr.statusCode,
                            statusReason(fsErr.statusCode),
                            body,
                            keepAlive = false
                        )
                    }
                    break
                } catch (_: EOFException) {
                    // Client disconnected cleanly
                    break
                } catch (_: IOException) {
                    // Socket timeout or error
                    break
                } catch (t: Throwable) {
                    val body = JSONObject().put("error", "internal_error").toString()
                    runCatching {
                        writeJsonResponse(
                            output,
                            500,
                            "Internal Server Error",
                            body,
                            keepAlive = false
                        )
                    }
                    break
                }
            }
        }
    }

    private fun shouldKeepAlive(request: HttpRequestHead, requestCount: Int): Boolean {
        if (requestCount >= MAX_KEEP_ALIVE_REQUESTS) return false
        val connectionTokens = request.headers["connection"]
            ?.lowercase()
            ?.split(',')
            ?.map { it.trim() }
            .orEmpty()
        if ("close" in connectionTokens) return false
        val isHttp11 = request.httpVersion == "HTTP/1.1"
        val wantsKeepAlive = if (isHttp11) true else ("keep-alive" in connectionTokens)
        if (!wantsKeepAlive) return false
        // Close connection if a non-PUT request carries an unexpected body to prevent stream desync
        if (request.method != "PUT") {
            val contentLength = request.headers["content-length"]?.trim()?.toLongOrNull() ?: 0L
            if (contentLength > 0L) return false
        }
        return true
    }

    private fun connectionHeaderValue(keepAlive: Boolean): String =
        if (keepAlive) "keep-alive" else "close"

    private fun routeRequest(
        request: HttpRequestHead,
        input: BufferedInputStream,
        output: BufferedOutputStream,
        keepAlive: Boolean
    ): Boolean {
        val method = request.method
        val path = request.path
        val q = request.queryParams

        return when {
            method == "GET" && path == "/fs/shares" -> {
                val shares = store.listShares()
                val arr = JSONArray()
                for (share in shares) {
                    arr.put(
                        JSONObject()
                            .put("id", share.id)
                            .put("name", share.name)
                            .put("mode", ShareConfigStore.coerceMode(share.id, share.mode).wireValue)
                    )
                }
                val body = JSONObject().put("shares", arr).toString()
                writeJsonResponse(output, 200, "OK", body, keepAlive)
                keepAlive
            }

            method == "GET" && path == "/fs/list" -> {
                val shareId = requireQueryParam(q, "share")
                val relPath = q["path"] ?: ""
                val entries = store.list(shareId, relPath)
                val arr = JSONArray()
                for (entry in entries) {
                    arr.put(entryToJson(entry))
                }
                val body = JSONObject().put("entries", arr).toString()
                writeJsonResponse(output, 200, "OK", body, keepAlive)
                keepAlive
            }

            method == "GET" && path == "/fs/stat" -> {
                val shareId = requireQueryParam(q, "share")
                val relPath = q["path"] ?: ""
                val entry = store.stat(shareId, relPath)
                writeJsonResponse(output, 200, "OK", entryToJson(entry).toString(), keepAlive)
                keepAlive
            }

            method == "GET" && path == "/fs/read" -> {
                val shareId = requireQueryParam(q, "share")
                val relPath = requireQueryParam(q, "path")
                handleRead(shareId, relPath, request.headers["range"], output, keepAlive)
            }

            method == "PUT" && path == "/fs/write" -> {
                val shareId = requireQueryParam(q, "share")
                val relPath = requireQueryParam(q, "path")
                // Write routes are mapped only for WritableBackend (tailclip RW); reject others before reading body.
                store.requireWritableShare(shareId)
                val contentLengthHeader = request.headers["content-length"]
                val contentLength = contentLengthHeader?.trim()?.toLongOrNull()
                if (contentLength == null || contentLength < 0L) {
                    writeJsonResponse(
                        output,
                        411,
                        "Length Required",
                        """{"error":"length_required"}""",
                        keepAlive = false
                    )
                    return false
                }
                val offsetHeader = request.headers["x-write-offset"]?.trim()
                val writeOffset = if (offsetHeader.isNullOrEmpty()) {
                    null
                } else {
                    val parsed = offsetHeader.toLongOrNull()
                    if (parsed == null || parsed < 0L) {
                        throw FsException(400, "invalid_offset", "Invalid X-Write-Offset header")
                    }
                    parsed
                }
                val truncateHeader = request.headers["x-truncate"]?.trim()?.lowercase()
                val truncate = truncateHeader == "true" || truncateHeader == "1"

                val finalSize = store.write(
                    shareId = shareId,
                    rawPath = relPath,
                    input = input,
                    contentLength = contentLength,
                    offset = writeOffset,
                    truncate = truncate
                )
                val body = JSONObject()
                    .put("ok", true)
                    .put("size", finalSize)
                    .toString()
                writeJsonResponse(output, 200, "OK", body, keepAlive)
                keepAlive
            }

            method == "POST" && path == "/fs/mkdir" -> {
                val shareId = requireQueryParam(q, "share")
                val relPath = requireQueryParam(q, "path")
                store.requireWritableShare(shareId)
                store.mkdir(shareId, relPath)
                writeJsonResponse(output, 200, "OK", """{"ok":true}""", keepAlive)
                keepAlive
            }

            method == "DELETE" && path == "/fs/delete" -> {
                val shareId = requireQueryParam(q, "share")
                val relPath = requireQueryParam(q, "path")
                store.requireWritableShare(shareId)
                val trashedTo = store.softDelete(shareId, relPath)
                val body = JSONObject()
                    .put("ok", true)
                    .put("trashed_to", trashedTo)
                    .toString()
                writeJsonResponse(output, 200, "OK", body, keepAlive)
                keepAlive
            }

            method == "POST" && path == "/fs/rename" -> {
                val shareId = requireQueryParam(q, "share")
                val from = requireQueryParam(q, "from")
                val to = requireQueryParam(q, "to")
                store.requireWritableShare(shareId)
                store.rename(shareId, from, to)
                writeJsonResponse(output, 200, "OK", """{"ok":true}""", keepAlive)
                keepAlive
            }

            else -> {
                writeJsonResponse(output, 404, "Not Found", """{"error":"not_found"}""", keepAlive = false)
                false
            }
        }
    }

    private fun handleRead(
        shareId: String,
        relPath: String,
        rangeHeader: String?,
        output: BufferedOutputStream,
        keepAlive: Boolean
    ): Boolean {
        if (rangeHeader.isNullOrBlank()) {
            store.openRead(shareId, relPath, offset = 0L, length = null).use { handle ->
                val headers = buildString {
                    append("HTTP/1.1 200 OK\r\n")
                    append("Content-Type: ").append(handle.mimeType).append("\r\n")
                    append("Accept-Ranges: bytes\r\n")
                    append("Content-Length: ").append(handle.length).append("\r\n")
                    append("Connection: ").append(connectionHeaderValue(keepAlive)).append("\r\n\r\n")
                }
                output.write(headers.toByteArray(Charsets.US_ASCII))
                val complete = streamExact(handle.stream, output, handle.length)
                output.flush()
                return keepAlive && complete
            }
        }

        val entry = store.stat(shareId, relPath)
        if (entry.isDir) {
            throw FsException(400, "is_directory", "Cannot read a directory")
        }
        val totalSize = entry.size
        val byteRange = parseByteRange(rangeHeader, totalSize)
        if (byteRange == null) {
            val bodyBytes = """{"error":"range_not_satisfiable"}""".toByteArray(Charsets.UTF_8)
            val headers = buildString {
                append("HTTP/1.1 416 Range Not Satisfiable\r\n")
                append("Content-Type: application/json; charset=utf-8\r\n")
                append("Content-Range: bytes */").append(totalSize).append("\r\n")
                append("Content-Length: ").append(bodyBytes.size).append("\r\n")
                append("Connection: close\r\n\r\n")
            }
            output.write(headers.toByteArray(Charsets.US_ASCII))
            output.write(bodyBytes)
            output.flush()
            return false
        }

        val (start, end) = byteRange
        val length = end - start + 1L
        store.openRead(shareId, relPath, offset = start, length = length).use { handle ->
            val headers = buildString {
                append("HTTP/1.1 206 Partial Content\r\n")
                append("Content-Type: ").append(handle.mimeType).append("\r\n")
                append("Accept-Ranges: bytes\r\n")
                append("Content-Range: bytes ").append(start).append('-').append(end)
                    .append('/').append(handle.totalSize).append("\r\n")
                append("Content-Length: ").append(handle.length).append("\r\n")
                append("Connection: ").append(connectionHeaderValue(keepAlive)).append("\r\n\r\n")
            }
            output.write(headers.toByteArray(Charsets.US_ASCII))
            val complete = streamExact(handle.stream, output, handle.length)
            output.flush()
            return keepAlive && complete
        }
    }

    private fun streamExact(input: InputStream, output: BufferedOutputStream, length: Long): Boolean {
        val buffer = ByteArray(SOCKET_BUFFER_BYTES)
        var remaining = length
        while (remaining > 0L) {
            val toRead = remaining.coerceAtMost(buffer.size.toLong()).toInt()
            val read = input.read(buffer, 0, toRead)
            if (read <= 0) break
            output.write(buffer, 0, read)
            remaining -= read
        }
        return remaining == 0L
    }

    private fun entryToJson(entry: FsEntry): JSONObject {
        return JSONObject()
            .put("name", entry.name)
            .put("is_dir", entry.isDir)
            .put("size", entry.size)
            .put("mtime_ms", entry.mtimeMs)
    }

    private fun requireQueryParam(params: Map<String, String>, name: String): String {
        val value = params[name]
        if (value == null) {
            throw FsException(400, "missing_param", "Missing required query parameter: $name")
        }
        return value
    }

    private fun writeJsonResponse(
        output: BufferedOutputStream,
        statusCode: Int,
        reason: String,
        jsonBody: String,
        keepAlive: Boolean
    ) {
        val bodyBytes = jsonBody.toByteArray(Charsets.UTF_8)
        val header = buildString {
            append("HTTP/1.1 ").append(statusCode).append(' ').append(reason).append("\r\n")
            append("Content-Type: application/json; charset=utf-8\r\n")
            append("Content-Length: ").append(bodyBytes.size).append("\r\n")
            append("Connection: ").append(connectionHeaderValue(keepAlive)).append("\r\n\r\n")
        }
        output.write(header.toByteArray(Charsets.US_ASCII))
        output.write(bodyBytes)
        output.flush()
    }

    private data class HttpRequestHead(
        val method: String,
        val path: String,
        val httpVersion: String,
        val queryParams: Map<String, String>,
        val headers: Map<String, String>
    )

    private fun readHttpRequestHead(input: BufferedInputStream): HttpRequestHead? {
        val requestLine = readLine(input) ?: return null
        if (requestLine.isEmpty()) return null
        val parts = requestLine.split(' ')
        if (parts.size < 2) {
            throw FsException(400, "bad_request", "Malformed HTTP request line")
        }
        val method = parts[0].uppercase()
        val rawTarget = parts[1]
        val httpVersion = if (parts.size >= 3) parts[2].uppercase() else "HTTP/1.1"

        val queryIdx = rawTarget.indexOf('?')
        val path = if (queryIdx >= 0) rawTarget.substring(0, queryIdx) else rawTarget
        val queryStr = if (queryIdx >= 0) rawTarget.substring(queryIdx + 1) else ""
        val queryParams = parseQueryParams(queryStr)

        val headers = LinkedHashMap<String, String>()
        var totalHeaderBytes = 0
        while (true) {
            val line = readLine(input) ?: break
            if (line.isEmpty()) break
            totalHeaderBytes += line.length + 2
            if (totalHeaderBytes > MAX_HEADER_BYTES) {
                throw FsException(431, "headers_too_large", "HTTP headers too large")
            }
            val colon = line.indexOf(':')
            if (colon > 0) {
                val key = line.substring(0, colon).trim().lowercase()
                val value = line.substring(colon + 1).trim()
                headers[key] = value
            }
        }

        return HttpRequestHead(
            method = method,
            path = path,
            httpVersion = httpVersion,
            queryParams = queryParams,
            headers = headers
        )
    }

    private fun readLine(input: BufferedInputStream): String? {
        val out = ByteArrayOutputStream(128)
        var prevWasCr = false
        while (true) {
            val b = input.read()
            if (b < 0) {
                return if (out.size() == 0) null else String(out.toByteArray(), Charsets.ISO_8859_1)
            }
            if (b == '\n'.code) {
                val bytes = out.toByteArray()
                val len = if (prevWasCr && bytes.isNotEmpty()) bytes.size - 1 else bytes.size
                return String(bytes, 0, len, Charsets.ISO_8859_1)
            }
            if (out.size() >= MAX_LINE_BYTES) {
                throw FsException(414, "line_too_long", "HTTP header line too long")
            }
            prevWasCr = (b == '\r'.code)
            out.write(b)
        }
    }

    private fun parseQueryParams(query: String): Map<String, String> {
        if (query.isEmpty()) return emptyMap()
        val params = LinkedHashMap<String, String>()
        for (pair in query.split('&')) {
            if (pair.isEmpty()) continue
            val eq = pair.indexOf('=')
            val rawKey = if (eq >= 0) pair.substring(0, eq) else pair
            val rawVal = if (eq >= 0) pair.substring(eq + 1) else ""
            val key = decodeQueryComponent(rawKey)
                ?: throw FsException(400, "invalid_query", "Invalid percent encoding in query key")
            val value = decodeQueryComponent(rawVal)
                ?: throw FsException(400, "invalid_query", "Invalid percent encoding in query value")
            params[key] = value
        }
        return params
    }

    private fun decodeQueryComponent(raw: String): String? {
        val plusAsSpace = raw.replace('+', ' ')
        return TailClipConfig.decodePercentUtf8(plusAsSpace)
    }

    private fun extractToken(headers: Map<String, String>, queryParams: Map<String, String>): String {
        val auth = headers["authorization"]?.trim()
        if (!auth.isNullOrEmpty() && auth.length > 7 && auth.startsWith("bearer ", ignoreCase = true)) {
            return auth.substring(7).trim()
        }
        return queryParams["token"]?.trim().orEmpty()
    }

    private fun statusReason(code: Int): String = when (code) {
        200 -> "OK"
        206 -> "Partial Content"
        400 -> "Bad Request"
        401 -> "Unauthorized"
        403 -> "Forbidden"
        404 -> "Not Found"
        409 -> "Conflict"
        411 -> "Length Required"
        414 -> "URI Too Long"
        416 -> "Range Not Satisfiable"
        431 -> "Request Header Fields Too Large"
        else -> "Internal Server Error"
    }

    companion object {
        private const val SOCKET_TIMEOUT_MS = 30_000
        private const val SOCKET_BUFFER_BYTES = 65_536
        private const val MAX_KEEP_ALIVE_REQUESTS = 200
        private const val MAX_LINE_BYTES = 8_192
        private const val MAX_HEADER_BYTES = 65_536

        /**
         * Constant-time string comparison (UTF-8 bytes) to prevent Bearer token timing leaks.
         */
        fun constantTimeEquals(a: String, b: String): Boolean {
            val aBytes = a.toByteArray(Charsets.UTF_8)
            val bBytes = b.toByteArray(Charsets.UTF_8)
            val maxLen = maxOf(aBytes.size, bBytes.size)
            var diff = aBytes.size xor bBytes.size
            for (i in 0 until maxLen) {
                val av = if (i < aBytes.size) aBytes[i].toInt() and 0xFF else 0
                val bv = if (i < bBytes.size) bBytes[i].toInt() and 0xFF else 0
                diff = diff or (av xor bv)
            }
            return diff == 0
        }

        /**
         * Checks whether a 4-byte IPv4 address lies within Tailscale's CGNAT range `100.64.0.0/10`:
         * `(ipv4HostOrder & 0xFFC00000) == 0x64400000`.
         */
        fun isTailscaleIpv4(addressBytes: ByteArray): Boolean {
            if (addressBytes.size != 4) return false
            val ip = ((addressBytes[0].toInt() and 0xFF) shl 24) or
                ((addressBytes[1].toInt() and 0xFF) shl 16) or
                ((addressBytes[2].toInt() and 0xFF) shl 8) or
                (addressBytes[3].toInt() and 0xFF)
            return (ip and 0xFFC00000.toInt()) == 0x64400000
        }

        fun findTailscaleIpv4(): String? {
            return try {
                val interfaces = NetworkInterface.getNetworkInterfaces() ?: return null
                while (interfaces.hasMoreElements()) {
                    val iface = interfaces.nextElement()
                    if (!iface.isUp || iface.isLoopback) continue
                    val addrs = iface.inetAddresses
                    while (addrs.hasMoreElements()) {
                        val addr = addrs.nextElement()
                        if (addr is Inet4Address && isTailscaleIpv4(addr.address)) {
                            return addr.hostAddress
                        }
                    }
                }
                null
            } catch (_: Exception) {
                null
            }
        }

        /**
         * Parses a single HTTP `Range: bytes=...` header into inclusive `(start, end)` bounds.
         * Returns `null` if invalid or unsatisfiable against [totalSize].
         */
        fun parseByteRange(rangeHeader: String, totalSize: Long): Pair<Long, Long>? {
            if (totalSize <= 0L) return null
            val trimmed = rangeHeader.trim()
            if (!trimmed.startsWith("bytes=", ignoreCase = true)) return null
            val spec = trimmed.substring(6).trim()
            if (spec.isEmpty() || spec.contains(',')) return null
            val dash = spec.indexOf('-')
            if (dash < 0) return null

            val startPart = spec.substring(0, dash).trim()
            val endPart = spec.substring(dash + 1).trim()

            return if (startPart.isEmpty()) {
                // Suffix range: bytes=-<N>
                val suffixLen = endPart.toLongOrNull() ?: return null
                if (suffixLen <= 0L) return null
                val start = (totalSize - suffixLen).coerceAtLeast(0L)
                start to (totalSize - 1L)
            } else {
                val start = startPart.toLongOrNull() ?: return null
                if (start < 0L || start >= totalSize) return null
                val end = if (endPart.isEmpty()) {
                    totalSize - 1L
                } else {
                    val parsedEnd = endPart.toLongOrNull() ?: return null
                    if (parsedEnd < start) return null
                    parsedEnd.coerceAtMost(totalSize - 1L)
                }
                start to end
            }
        }
    }
}
