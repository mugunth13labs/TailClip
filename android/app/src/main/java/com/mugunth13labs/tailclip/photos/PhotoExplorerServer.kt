package com.mugunth13labs.tailclip.photos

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

data class PhotoBoundEndpoint(
    val host: String,
    val port: Int
)

class PhotoExplorerServer(
    private val repository: PhotoRepository,
    private val configStore: PhotoConfigResolver,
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
    var boundEndpoint: PhotoBoundEndpoint? = null
        private set

    val isRunning: Boolean
        get() = running.get()

    fun start(): PhotoBoundEndpoint? {
        synchronized(lock) {
            if (running.get()) {
                return boundEndpoint
            }
            val bindHost = bindAddressOverride?.trim()?.takeIf { it.isNotEmpty() }
                ?: findTailscaleIpv4()
                ?: return null

            val inetAddr = InetAddress.getByName(bindHost)
            val ss = ServerSocket(0, 50, inetAddr)
            val endpoint = PhotoBoundEndpoint(host = bindHost, port = ss.localPort)
            val serverScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

            serverSocket = ss
            scope = serverScope
            boundEndpoint = endpoint
            running.set(true)

            acceptJob = serverScope.launch {
                acceptLoop(ss, serverScope)
            }
            DebugEventLog.log("PHOTO", "PhotoExplorerServer listening on ${endpoint.host}:${endpoint.port}")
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
        DebugEventLog.log("PHOTO", "PhotoExplorerServer stopped")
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
                } catch (pErr: PhotoException) {
                    val body = JSONObject().put("error", pErr.errorCode).toString()
                    runCatching {
                        writeJsonResponse(
                            output,
                            pErr.statusCode,
                            statusReason(pErr.statusCode),
                            body,
                            keepAlive = false
                        )
                    }
                    break
                } catch (_: EOFException) {
                    break
                } catch (_: IOException) {
                    break
                } catch (_: Throwable) {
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
        if (request.method != "POST" && request.method != "PUT") {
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

        if (method != "GET" && !(method == "POST" && path == "/photos/thumbs")) {
            writeJsonResponse(
                output,
                405,
                "Method Not Allowed",
                """{"error":"method_not_allowed"}""",
                keepAlive = false
            )
            return false
        }

        val accessState = configStore.resolveMediaAccessState()
        val accessModeStr = if (accessState == MediaAccessState.PARTIAL) "partial" else "full"

        when {
            method == "GET" && path == "/photos/albums" -> {
                val albums = repository.getAlbums()
                val arr = JSONArray()
                var totalCount = 0
                var videosCount = 0
                for (alb in albums) {
                    totalCount += alb.count
                    videosCount += alb.videosCount
                    arr.put(
                        JSONObject()
                            .put("id", alb.id)
                            .put("name", alb.name)
                            .put("count", alb.count)
                            .put("cover_id", alb.coverId)
                            .put("latest_ms", alb.latestMs)
                    )
                }
                val body = JSONObject()
                    .put("access_mode", accessModeStr)
                    .put("total_count", totalCount)
                    .put("videos_count", videosCount)
                    .put("albums", arr)
                    .toString()
                writeJsonResponse(output, 200, "OK", body, keepAlive)
                return keepAlive
            }

            method == "GET" && path == "/photos/index" -> {
                val cursor = q["cursor"]
                val limit = q["limit"]?.toIntOrNull()?.coerceIn(1, 200) ?: 50
                val bucketId = q["bucket_id"]
                val mediaType = q["media_type"]
                val sinceModifiedMs = q["since_modified_ms"]?.toLongOrNull()

                val page = repository.queryIndex(cursor, limit, bucketId, mediaType, sinceModifiedMs)
                val arr = JSONArray()
                for (item in page.items) {
                    arr.put(
                        JSONObject()
                            .put("id", item.id)
                            .put("kind", item.kind)
                            .put("name", item.name)
                            .put("mime", item.mime)
                            .put("size", item.size)
                            .put("width", item.width)
                            .put("height", item.height)
                            .put("orientation", item.orientation)
                            .put("duration_ms", item.durationMs)
                            .put("taken_ms", item.takenMs)
                            .put("modified_ms", item.modifiedMs)
                            .put("bucket_id", item.bucketId)
                            .put("bucket_name", item.bucketName)
                    )
                }
                val body = JSONObject()
                    .put("items", arr)
                    .put("next_cursor", page.nextCursor)
                    .put("has_more", page.hasMore)
                    .put("server_time_ms", page.serverTimeMs)
                    .toString()
                writeJsonResponse(output, 200, "OK", body, keepAlive)
                return keepAlive
            }

            method == "POST" && path == "/photos/thumbs" -> {
                val contentLength = request.headers["content-length"]?.trim()?.toLongOrNull()
                if (contentLength == null || contentLength <= 0L || contentLength > 1024L * 1024L) {
                    writeJsonResponse(output, 400, "Bad Request", """{"error":"invalid_request"}""", keepAlive = false)
                    return false
                }
                val bodyBytes = readExactBytes(input, contentLength)
                val json = try {
                    JSONObject(String(bodyBytes, Charsets.UTF_8))
                } catch (_: Exception) {
                    writeJsonResponse(output, 400, "Bad Request", """{"error":"invalid_request"}""", keepAlive = false)
                    return false
                }

                val idsArr = json.optJSONArray("ids")
                val size = json.optInt("size", 320).coerceIn(128, 512)

                if (idsArr == null || idsArr.length() == 0 || idsArr.length() > 24) {
                    writeJsonResponse(output, 400, "Bad Request", """{"error":"invalid_request"}""", keepAlive = false)
                    return false
                }

                val ids = mutableListOf<Long>()
                for (i in 0 until idsArr.length()) {
                    val idVal = idsArr.optLong(i, -1L)
                    if (idVal <= 0L) {
                        writeJsonResponse(output, 400, "Bad Request", """{"error":"invalid_request"}""", keepAlive = false)
                        return false
                    }
                    ids.add(idVal)
                }

                val resultsMap = repository.loadThumbnailsBatch(ids, size)

                val baos = ByteArrayOutputStream()
                for (id in ids) {
                    val res = resultsMap[id] ?: (1 to null)
                    val status = res.first
                    val jpegBytes = res.second

                    baos.write(longToBytes(id))
                    baos.write(status)
                    if (status == 0 && jpegBytes != null) {
                        baos.write(intToBytes(jpegBytes.size))
                        baos.write(jpegBytes)
                    } else {
                        baos.write(intToBytes(0))
                    }
                }

                val payload = baos.toByteArray()
                val headers = buildString {
                    append("HTTP/1.1 200 OK\r\n")
                    append("Content-Type: application/vnd.tailclip.thumbs-v1\r\n")
                    append("Content-Length: ").append(payload.size).append("\r\n")
                    append("Connection: ").append(connectionHeaderValue(keepAlive)).append("\r\n\r\n")
                }
                output.write(headers.toByteArray(Charsets.US_ASCII))
                output.write(payload)
                output.flush()
                return keepAlive
            }

            method == "GET" && path == "/photos/thumb" -> {
                val id = q["id"]?.toLongOrNull()
                val size = q["size"]?.toIntOrNull() ?: 320
                if (id == null || id <= 0L) {
                    writeJsonResponse(output, 400, "Bad Request", """{"error":"invalid_request"}""", keepAlive = false)
                    return false
                }
                val thumbBytes = repository.loadThumbnail(id, size)
                if (thumbBytes == null) {
                    writeJsonResponse(output, 404, "Not Found", """{"error":"not_found"}""", keepAlive = false)
                    return false
                }
                val headers = buildString {
                    append("HTTP/1.1 200 OK\r\n")
                    append("Content-Type: image/jpeg\r\n")
                    append("Content-Length: ").append(thumbBytes.size).append("\r\n")
                    append("Connection: ").append(connectionHeaderValue(keepAlive)).append("\r\n\r\n")
                }
                output.write(headers.toByteArray(Charsets.US_ASCII))
                output.write(thumbBytes)
                output.flush()
                return keepAlive
            }

            method == "GET" && path == "/photos/media" -> {
                val id = q["id"]?.toLongOrNull()
                if (id == null || id <= 0L) {
                    writeJsonResponse(output, 400, "Bad Request", """{"error":"invalid_request"}""", keepAlive = false)
                    return false
                }

                val rangeHeader = request.headers["range"]
                if (rangeHeader.isNullOrBlank()) {
                    try {
                        val handle = repository.openMedia(id, 0L, null)
                        try {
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
                            handle.stream.close()
                            return keepAlive && complete
                        } catch (_: Exception) {
                            runCatching { handle.stream.close() }
                            writeJsonResponse(output, 404, "Not Found", """{"error":"not_found"}""", keepAlive = false)
                            return false
                        }
                    } catch (_: Exception) {
                        writeJsonResponse(output, 404, "Not Found", """{"error":"not_found"}""", keepAlive = false)
                        return false
                    }
                }

                val totalSize = runCatching {
                    val h = repository.openMedia(id, 0L, 0L)
                    val size = h.totalSize
                    h.stream.close()
                    size
                }.getOrNull()

                if (totalSize == null || totalSize <= 0L) {
                    writeJsonResponse(output, 404, "Not Found", """{"error":"not_found"}""", keepAlive = false)
                    return false
                }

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
                try {
                    val handle = repository.openMedia(id, start, length)
                    try {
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
                        handle.stream.close()
                        return keepAlive && complete
                    } catch (_: Exception) {
                        runCatching { handle.stream.close() }
                        writeJsonResponse(output, 404, "Not Found", """{"error":"not_found"}""", keepAlive = false)
                        return false
                    }
                } catch (_: Exception) {
                    writeJsonResponse(output, 404, "Not Found", """{"error":"not_found"}""", keepAlive = false)
                    return false
                }
            }

            else -> {
                writeJsonResponse(output, 404, "Not Found", """{"error":"not_found"}""", keepAlive = false)
                return false
            }
        }
    }

    private fun readExactBytes(input: BufferedInputStream, length: Long): ByteArray {
        val buffer = ByteArray(length.toInt())
        var offset = 0
        while (offset < length) {
            val read = input.read(buffer, offset, (length - offset).toInt())
            if (read < 0) throw EOFException()
            offset += read
        }
        return buffer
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

    private fun longToBytes(v: Long): ByteArray {
        return ByteArray(8).apply {
            this[0] = (v shr 56).toByte()
            this[1] = (v shr 48).toByte()
            this[2] = (v shr 40).toByte()
            this[3] = (v shr 32).toByte()
            this[4] = (v shr 24).toByte()
            this[5] = (v shr 16).toByte()
            this[6] = (v shr 8).toByte()
            this[7] = v.toByte()
        }
    }

    private fun intToBytes(v: Int): ByteArray {
        return ByteArray(4).apply {
            this[0] = (v shr 24).toByte()
            this[1] = (v shr 16).toByte()
            this[2] = (v shr 8).toByte()
            this[3] = v.toByte()
        }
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
            throw PhotoException(400, "bad_request")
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
                throw PhotoException(431, "headers_too_large")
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
                throw PhotoException(414, "line_too_long")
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
            val key = decodeQueryComponent(rawKey) ?: throw PhotoException(400, "invalid_query")
            val value = decodeQueryComponent(rawVal) ?: throw PhotoException(400, "invalid_query")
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
        405 -> "Method Not Allowed"
        414 -> "URI Too Long"
        416 -> "Range Not Satisfiable"
        431 -> "Request Header Fields Too Large"
        else -> "Internal Server Error"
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

    companion object {
        private const val SOCKET_TIMEOUT_MS = 30_000
        private const val SOCKET_BUFFER_BYTES = 65_536
        private const val MAX_KEEP_ALIVE_REQUESTS = 200
        private const val MAX_LINE_BYTES = 8_192
        private const val MAX_HEADER_BYTES = 65_536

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

class PhotoException(val statusCode: Int, val errorCode: String) : IOException(errorCode)
