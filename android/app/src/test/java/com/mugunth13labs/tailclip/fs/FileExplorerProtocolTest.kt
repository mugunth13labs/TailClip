package com.mugunth13labs.tailclip.fs

import com.mugunth13labs.tailclip.SyncClient
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.BufferedInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.net.InetAddress
import java.net.Socket

class FileExplorerProtocolTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    private val validToken = "a1b2c3d4".repeat(8)
    private val httpClient = OkHttpClient()

    private lateinit var dcimDir: File
    private lateinit var documentsDir: File
    private lateinit var store: SafShareStore
    private lateinit var server: FileExplorerServer
    private lateinit var baseUrl: String
    private var serverPort: Int = 0

    @Before
    fun setUp() {
        dcimDir = tempFolder.newFolder("dcim")
        documentsDir = tempFolder.newFolder("documents")

        File(dcimDir, "alphabet.txt").writeText("abcdefghijklmnopqrstuvwxyz")
        File(dcimDir, "sub").mkdirs()
        File(dcimDir, "sub/photo.jpg").writeBytes(byteArrayOf(1, 2, 3, 4, 5, 6, 7, 8))

        val dcimShare = ShareEntry(
            id = "dcim",
            name = "DCIM",
            treeUri = "content://test/dcim",
            mode = ShareMode.RO,
            isPreset = true,
            enabled = true
        )
        val documentsShare = ShareEntry(
            id = "documents",
            name = "Documents",
            treeUri = "content://test/documents",
            mode = ShareMode.RW,
            isPreset = true,
            enabled = true
        )

        val backend = FileShareBackend(
            listOf(
                dcimShare to dcimDir,
                documentsShare to documentsDir
            )
        )
        store = SafShareStore(backend = backend, cacheTtlMs = SafShareStore.DEFAULT_CACHE_TTL_MS)
        server = FileExplorerServer(
            store = store,
            tokenProvider = { validToken },
            bindAddressOverride = "127.0.0.1"
        )
        val endpoint = server.start()
        assertNotNull("Server should bind to loopback in tests", endpoint)
        serverPort = endpoint!!.port
        baseUrl = "http://${endpoint.host}:${endpoint.port}"
    }

    @After
    fun tearDown() {
        server.stop()
    }

    @Test
    fun presets_onlyContainDcimRoAndDocumentsRw() {
        assertEquals(2, ShareConfigStore.PRESETS.size)
        assertEquals("dcim", ShareConfigStore.PRESETS[0].id)
        assertEquals("DCIM", ShareConfigStore.PRESETS[0].name)
        assertEquals(ShareMode.RO, ShareConfigStore.PRESETS[0].defaultMode)
        assertEquals("DCIM", ShareConfigStore.PRESETS[0].initialSubpath)

        assertEquals("documents", ShareConfigStore.PRESETS[1].id)
        assertEquals("Documents", ShareConfigStore.PRESETS[1].name)
        assertEquals(ShareMode.RW, ShareConfigStore.PRESETS[1].defaultMode)
        assertEquals("Documents", ShareConfigStore.PRESETS[1].initialSubpath)

        assertTrue(ShareConfigStore.PRESETS.none { it.id == "downloads" })
    }

    @Test
    fun bearerAuth_rejectsMissingAndInvalidTokenWith401() {
        val noAuthReq = Request.Builder()
            .url("$baseUrl/fs/shares")
            .get()
            .build()
        httpClient.newCall(noAuthReq).execute().use { resp ->
            assertEquals(401, resp.code)
            val body = JSONObject(resp.body!!.string())
            assertEquals("unauthorized", body.getString("error"))
        }

        val badAuthReq = Request.Builder()
            .url("$baseUrl/fs/shares")
            .header("Authorization", "Bearer ${"0".repeat(64)}")
            .get()
            .build()
        httpClient.newCall(badAuthReq).execute().use { resp ->
            assertEquals(401, resp.code)
            val body = JSONObject(resp.body!!.string())
            assertEquals("unauthorized", body.getString("error"))
        }

        val okReq = authedRequest("/fs/shares").get().build()
        httpClient.newCall(okReq).execute().use { resp ->
            assertEquals(200, resp.code)
            val body = JSONObject(resp.body!!.string())
            val shares = body.getJSONArray("shares")
            assertEquals(2, shares.length())
            assertEquals("dcim", shares.getJSONObject(0).getString("id"))
            assertEquals("ro", shares.getJSONObject(0).getString("mode"))
            assertEquals("documents", shares.getJSONObject(1).getString("id"))
            assertEquals("rw", shares.getJSONObject(1).getString("mode"))
        }
    }

    @Test
    fun pathTraversal_rejectedWith400InvalidPath() {
        val badPaths = listOf(
            "..%2Fsecret.txt",
            "%2F..%2Fsecret.txt",
            "sub%2F..%2F..%2Fsecret.txt",
            "sub%5Cfile.txt",
            "file%00.txt",
            "%2F%2Fetc%2Fpasswd"
        )
        for (encodedPath in badPaths) {
            val req = authedRequest("/fs/stat?share=dcim&path=$encodedPath").get().build()
            httpClient.newCall(req).execute().use { resp ->
                assertEquals("Expected 400 for path=$encodedPath", 400, resp.code)
                val body = JSONObject(resp.body!!.string())
                assertEquals("invalid_path", body.getString("error"))
            }
        }
    }

    @Test
    fun readOnlyShare_rejectsAllMutatingOperationsWith403() {
        val writeReq = authedRequest("/fs/write?share=dcim&path=blocked.txt")
            .put("hello".toRequestBody("text/plain".toMediaType()))
            .build()
        httpClient.newCall(writeReq).execute().use { resp ->
            assertEquals(403, resp.code)
            assertEquals("read_only", JSONObject(resp.body!!.string()).getString("error"))
        }

        val mkdirReq = authedRequest("/fs/mkdir?share=dcim&path=newdir")
            .post(ByteArray(0).toRequestBody(null))
            .build()
        httpClient.newCall(mkdirReq).execute().use { resp ->
            assertEquals(403, resp.code)
            assertEquals("read_only", JSONObject(resp.body!!.string()).getString("error"))
        }

        val deleteReq = authedRequest("/fs/delete?share=dcim&path=alphabet.txt")
            .delete()
            .build()
        httpClient.newCall(deleteReq).execute().use { resp ->
            assertEquals(403, resp.code)
            assertEquals("read_only", JSONObject(resp.body!!.string()).getString("error"))
        }

        val renameReq = authedRequest("/fs/rename?share=dcim&from=alphabet.txt&to=renamed.txt")
            .post(ByteArray(0).toRequestBody(null))
            .build()
        httpClient.newCall(renameReq).execute().use { resp ->
            assertEquals(403, resp.code)
            assertEquals("read_only", JSONObject(resp.body!!.string()).getString("error"))
        }
    }

    @Test
    fun listAndStat_returnExpectedMetadataAnd404ForMissing() {
        val listReq = authedRequest("/fs/list?share=dcim&path=").get().build()
        httpClient.newCall(listReq).execute().use { resp ->
            assertEquals(200, resp.code)
            val entries = JSONObject(resp.body!!.string()).getJSONArray("entries")
            assertEquals(2, entries.length())
            val first = entries.getJSONObject(0)
            assertEquals("alphabet.txt", first.getString("name"))
            assertFalse(first.getBoolean("is_dir"))
            assertEquals(26L, first.getLong("size"))
            assertTrue(first.getLong("mtime_ms") > 0L)

            val second = entries.getJSONObject(1)
            assertEquals("sub", second.getString("name"))
            assertTrue(second.getBoolean("is_dir"))
        }

        val statReq = authedRequest("/fs/stat?share=dcim&path=sub/photo.jpg").get().build()
        httpClient.newCall(statReq).execute().use { resp ->
            assertEquals(200, resp.code)
            val obj = JSONObject(resp.body!!.string())
            assertEquals("photo.jpg", obj.getString("name"))
            assertFalse(obj.getBoolean("is_dir"))
            assertEquals(8L, obj.getLong("size"))
        }

        val missingReq = authedRequest("/fs/stat?share=dcim&path=does_not_exist.txt").get().build()
        httpClient.newCall(missingReq).execute().use { resp ->
            assertEquals(404, resp.code)
            assertEquals("not_found", JSONObject(resp.body!!.string()).getString("error"))
        }
    }

    @Test
    fun read_supportsFullDownloadAnd206PartialContentRanges() {
        val fullReq = authedRequest("/fs/read?share=dcim&path=alphabet.txt").get().build()
        httpClient.newCall(fullReq).execute().use { resp ->
            assertEquals(200, resp.code)
            assertEquals("bytes", resp.header("Accept-Ranges"))
            assertEquals("26", resp.header("Content-Length"))
            assertEquals("abcdefghijklmnopqrstuvwxyz", resp.body!!.string())
        }

        val rangeReq = authedRequest("/fs/read?share=dcim&path=alphabet.txt")
            .header("Range", "bytes=0-4")
            .get()
            .build()
        httpClient.newCall(rangeReq).execute().use { resp ->
            assertEquals(206, resp.code)
            assertEquals("bytes", resp.header("Accept-Ranges"))
            assertEquals("bytes 0-4/26", resp.header("Content-Range"))
            assertEquals("5", resp.header("Content-Length"))
            assertEquals("abcde", resp.body!!.string())
        }

        val tailRangeReq = authedRequest("/fs/read?share=dcim&path=alphabet.txt")
            .header("Range", "bytes=20-25")
            .get()
            .build()
        httpClient.newCall(tailRangeReq).execute().use { resp ->
            assertEquals(206, resp.code)
            assertEquals("bytes 20-25/26", resp.header("Content-Range"))
            assertEquals("uvwxyz", resp.body!!.string())
        }

        val badRangeReq = authedRequest("/fs/read?share=dcim&path=alphabet.txt")
            .header("Range", "bytes=100-200")
            .get()
            .build()
        httpClient.newCall(badRangeReq).execute().use { resp ->
            assertEquals(416, resp.code)
            assertEquals("bytes */26", resp.header("Content-Range"))
        }
    }

    @Test
    fun rwShare_supportsWriteOffsetTruncateMkdirRenameDelete() {
        // 1. mkdir
        val mkdirReq = authedRequest("/fs/mkdir?share=documents&path=projects")
            .post(ByteArray(0).toRequestBody(null))
            .build()
        httpClient.newCall(mkdirReq).execute().use { resp ->
            assertEquals(200, resp.code)
            assertTrue(JSONObject(resp.body!!.string()).getBoolean("ok"))
        }

        // 2. write full file
        val writeReq = authedRequest("/fs/write?share=documents&path=projects/note.txt")
            .put("hello world".toRequestBody("text/plain".toMediaType()))
            .build()
        httpClient.newCall(writeReq).execute().use { resp ->
            assertEquals(200, resp.code)
            val body = JSONObject(resp.body!!.string())
            assertTrue(body.getBoolean("ok"))
            assertEquals(11L, body.getLong("size"))
        }

        // 3. write at X-Write-Offset with X-Truncate
        val patchReq = authedRequest("/fs/write?share=documents&path=projects/note.txt")
            .header("X-Write-Offset", "6")
            .header("X-Truncate", "true")
            .put("mac".toRequestBody("text/plain".toMediaType()))
            .build()
        httpClient.newCall(patchReq).execute().use { resp ->
            assertEquals(200, resp.code)
            val body = JSONObject(resp.body!!.string())
            assertTrue(body.getBoolean("ok"))
            assertEquals(9L, body.getLong("size"))
        }

        // Verify updated content
        val readReq = authedRequest("/fs/read?share=documents&path=projects/note.txt").get().build()
        httpClient.newCall(readReq).execute().use { resp ->
            assertEquals(200, resp.code)
            assertEquals("hello mac", resp.body!!.string())
        }

        // 4. rename file
        val renameReq = authedRequest("/fs/rename?share=documents&from=projects/note.txt&to=projects/final.txt")
            .post(ByteArray(0).toRequestBody(null))
            .build()
        httpClient.newCall(renameReq).execute().use { resp ->
            assertEquals(200, resp.code)
            assertTrue(JSONObject(resp.body!!.string()).getBoolean("ok"))
        }

        // Verify old name is gone and new name exists
        httpClient.newCall(authedRequest("/fs/stat?share=documents&path=projects/note.txt").get().build()).execute().use {
            assertEquals(404, it.code)
        }
        httpClient.newCall(authedRequest("/fs/stat?share=documents&path=projects/final.txt").get().build()).execute().use {
            assertEquals(200, it.code)
        }

        // 5. delete non-empty dir fails with 409
        httpClient.newCall(authedRequest("/fs/delete?share=documents&path=projects").delete().build()).execute().use {
            assertEquals(409, it.code)
        }

        // 6. delete file then empty dir
        httpClient.newCall(authedRequest("/fs/delete?share=documents&path=projects/final.txt").delete().build()).execute().use {
            assertEquals(200, it.code)
        }
        httpClient.newCall(authedRequest("/fs/delete?share=documents&path=projects").delete().build()).execute().use {
            assertEquals(200, it.code)
        }
    }

    @Test
    fun http11KeepAlive_servesMultipleRequestsOverSingleTcpSocket() {
        Socket("127.0.0.1", serverPort).use { sock ->
            sock.soTimeout = 5_000
            val out = sock.getOutputStream()
            val input = BufferedInputStream(sock.getInputStream())

            // Request 1: default HTTP/1.1 keep-alive
            out.write(
                (
                    "GET /fs/shares HTTP/1.1\r\n" +
                        "Host: 127.0.0.1\r\n" +
                        "Authorization: Bearer $validToken\r\n\r\n"
                    ).toByteArray(Charsets.US_ASCII)
            )
            out.flush()
            val resp1 = readRawHttpResponse(input)
            assertEquals(200, resp1.statusCode)
            assertEquals("keep-alive", resp1.headers["connection"])
            assertEquals(2, JSONObject(resp1.body).getJSONArray("shares").length())

            // Request 2 on the SAME socket
            out.write(
                (
                    "GET /fs/list?share=dcim&path= HTTP/1.1\r\n" +
                        "Host: 127.0.0.1\r\n" +
                        "Authorization: Bearer $validToken\r\n\r\n"
                    ).toByteArray(Charsets.US_ASCII)
            )
            out.flush()
            val resp2 = readRawHttpResponse(input)
            assertEquals(200, resp2.statusCode)
            assertEquals("keep-alive", resp2.headers["connection"])
            assertEquals(2, JSONObject(resp2.body).getJSONArray("entries").length())

            // Request 3 on the SAME socket with Connection: close
            out.write(
                (
                    "GET /fs/read?share=dcim&path=alphabet.txt HTTP/1.1\r\n" +
                        "Host: 127.0.0.1\r\n" +
                        "Authorization: Bearer $validToken\r\n" +
                        "Range: bytes=0-4\r\n" +
                        "Connection: close\r\n\r\n"
                    ).toByteArray(Charsets.US_ASCII)
            )
            out.flush()
            val resp3 = readRawHttpResponse(input)
            assertEquals(206, resp3.statusCode)
            assertEquals("close", resp3.headers["connection"])
            assertEquals("5", resp3.headers["content-length"])
            assertEquals("abcde", resp3.body)
            assertEquals(-1, input.read())
        }
    }

    @Test
    fun safShareStore_statServesFromListCacheWithinTtl() {
        assertEquals(15_000L, SafShareStore.DEFAULT_CACHE_TTL_MS)

        var nowMs = 1_000L
        var listCalls = 0
        var statCalls = 0
        val dcimShare = ShareEntry("dcim", "DCIM", "content://test/dcim", ShareMode.RO, isPreset = true, enabled = true)
        val delegate = FileShareBackend(listOf(dcimShare to dcimDir))
        val countingBackend = object : ShareBackend by delegate {
            override fun list(shareId: String, segments: List<String>): List<FsEntry> {
                listCalls++
                return delegate.list(shareId, segments)
            }

            override fun stat(shareId: String, segments: List<String>): FsEntry {
                statCalls++
                return delegate.stat(shareId, segments)
            }
        }

        val cachedStore = SafShareStore(backend = countingBackend, clockMs = { nowMs })

        // Warm listCache for root directory
        val listed = cachedStore.list("dcim", "")
        assertEquals(2, listed.size)
        assertEquals(1, listCalls)
        assertEquals(0, statCalls)

        // stat() for existing entry in cached parent must NOT call backend.stat()
        val entry = cachedStore.stat("dcim", "alphabet.txt")
        assertEquals("alphabet.txt", entry.name)
        assertEquals(26L, entry.size)
        assertFalse(entry.isDir)
        assertEquals(0, statCalls)

        // stat() for missing entry in cached parent must throw 404 without calling backend.stat()
        var threw404 = false
        try {
            cachedStore.stat("dcim", "missing.txt")
        } catch (err: FsException) {
            threw404 = err.statusCode == 404
        }
        assertTrue("Expected 404 FsException for missing entry in cached parent", threw404)
        assertEquals(0, statCalls)

        // After 15s TTL expires, stat() falls back to backend.stat()
        nowMs += SafShareStore.DEFAULT_CACHE_TTL_MS + 1L
        val refreshed = cachedStore.stat("dcim", "alphabet.txt")
        assertEquals("alphabet.txt", refreshed.name)
        assertEquals(1, statCalls)
    }

    @Test
    fun deviceInfoJson_serializesCapabilitiesAndFsServerPerProtocol() {
        // Without fs_server (default off)
        val disabledJson = JSONObject(SyncClient.buildDeviceInfoJson(12_345_678_900L, null))
        assertEquals("device_info", disabledJson.getString("type"))
        assertEquals(12_345_678_900L, disabledJson.getLong("free_bytes"))
        val disabledCaps = disabledJson.getJSONArray("capabilities")
        assertEquals(1, disabledCaps.length())
        assertEquals("clipboard", disabledCaps.getString(0))
        assertFalse(disabledJson.has("fs_server"))

        // With active fs_server
        val fsInfo = FsServerInfo(
            host = "100.64.0.42",
            port = 49152,
            shares = listOf(
                ShareEntry("dcim", "DCIM", "content://dcim", ShareMode.RO, isPreset = true, enabled = true),
                ShareEntry("documents", "Documents", "content://docs", ShareMode.RW, isPreset = true, enabled = true),
                ShareEntry("custom_a1b2c3d4", "Projects", "content://proj", ShareMode.RW, isPreset = false, enabled = false)
            )
        )
        val enabledJson = JSONObject(SyncClient.buildDeviceInfoJson(12_345_678_900L, fsInfo))
        val caps = enabledJson.getJSONArray("capabilities")
        assertEquals(2, caps.length())
        assertEquals("clipboard", caps.getString(0))
        assertEquals("fs-explorer", caps.getString(1))

        val fsObj = enabledJson.getJSONObject("fs_server")
        assertEquals("100.64.0.42", fsObj.getString("host"))
        assertEquals(49152, fsObj.getInt("port"))
        val shares = fsObj.getJSONArray("shares")
        assertEquals(2, shares.length())
        assertEquals("dcim", shares.getJSONObject(0).getString("id"))
        assertEquals("DCIM", shares.getJSONObject(0).getString("name"))
        assertEquals("ro", shares.getJSONObject(0).getString("mode"))
        assertEquals("documents", shares.getJSONObject(1).getString("id"))
        assertEquals("rw", shares.getJSONObject(1).getString("mode"))
    }

    @Test
    fun shareConfigSerializationAndTailscaleIpv4Helpers() {
        val original = listOf(
            ShareEntry("dcim", "DCIM", "content://tree/dcim", ShareMode.RO, isPreset = true, enabled = true),
            ShareEntry("custom_1a2b3c4d", "Notes", "content://tree/notes", ShareMode.RW, isPreset = false, enabled = false)
        )
        val raw = ShareConfigStore.serializeShares(original)
        val restored = ShareConfigStore.deserializeShares(raw)
        assertEquals(original, restored)

        assertTrue(FileExplorerServer.isTailscaleIpv4(InetAddress.getByName("100.64.0.1").address))
        assertTrue(FileExplorerServer.isTailscaleIpv4(InetAddress.getByName("100.127.255.254").address))
        assertFalse(FileExplorerServer.isTailscaleIpv4(InetAddress.getByName("100.63.255.255").address))
        assertFalse(FileExplorerServer.isTailscaleIpv4(InetAddress.getByName("100.128.0.1").address))
        assertFalse(FileExplorerServer.isTailscaleIpv4(InetAddress.getByName("127.0.0.1").address))
        assertFalse(FileExplorerServer.isTailscaleIpv4(InetAddress.getByName("192.168.1.10").address))
    }

    private data class RawHttpResponse(
        val statusCode: Int,
        val headers: Map<String, String>,
        val body: String
    )

    private fun readRawHttpResponse(input: InputStream): RawHttpResponse {
        val statusLine = readAsciiLine(input)
        val statusCode = statusLine.split(' ')[1].toInt()
        val headers = LinkedHashMap<String, String>()
        while (true) {
            val line = readAsciiLine(input)
            if (line.isEmpty()) break
            val colon = line.indexOf(':')
            if (colon > 0) {
                headers[line.substring(0, colon).trim().lowercase()] = line.substring(colon + 1).trim().lowercase()
            }
        }
        val contentLength = headers["content-length"]?.toInt() ?: 0
        val bodyBytes = ByteArray(contentLength)
        var offset = 0
        while (offset < contentLength) {
            val read = input.read(bodyBytes, offset, contentLength - offset)
            assertTrue("Unexpected EOF while reading HTTP response body", read > 0)
            offset += read
        }
        return RawHttpResponse(statusCode, headers, String(bodyBytes, Charsets.UTF_8))
    }

    private fun readAsciiLine(input: InputStream): String {
        val out = ByteArrayOutputStream()
        var prevCr = false
        while (true) {
            val b = input.read()
            assertTrue("Unexpected EOF while reading HTTP response header", b >= 0)
            if (b == '\n'.code) {
                val bytes = out.toByteArray()
                val len = if (prevCr && bytes.isNotEmpty()) bytes.size - 1 else bytes.size
                return String(bytes, 0, len, Charsets.ISO_8859_1)
            }
            prevCr = (b == '\r'.code)
            out.write(b)
        }
    }

    private fun authedRequest(pathAndQuery: String): Request.Builder {
        return Request.Builder()
            .url("$baseUrl$pathAndQuery")
            .header("Authorization", "Bearer $validToken")
    }
}
