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
import java.io.File
import java.net.InetAddress

class FileExplorerProtocolTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    private val validToken = "a1b2c3d4".repeat(8)
    private val httpClient = OkHttpClient()

    private lateinit var dcimDir: File
    private lateinit var downloadsDir: File
    private lateinit var store: SafShareStore
    private lateinit var server: FileExplorerServer
    private lateinit var baseUrl: String

    @Before
    fun setUp() {
        dcimDir = tempFolder.newFolder("dcim")
        downloadsDir = tempFolder.newFolder("downloads")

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
        val downloadsShare = ShareEntry(
            id = "downloads",
            name = "Downloads",
            treeUri = "content://test/downloads",
            mode = ShareMode.RW,
            isPreset = true,
            enabled = true
        )

        val backend = FileShareBackend(
            listOf(
                dcimShare to dcimDir,
                downloadsShare to downloadsDir
            )
        )
        store = SafShareStore(backend = backend, cacheTtlMs = 2_500L)
        server = FileExplorerServer(
            store = store,
            tokenProvider = { validToken },
            bindAddressOverride = "127.0.0.1"
        )
        val endpoint = server.start()
        assertNotNull("Server should bind to loopback in tests", endpoint)
        baseUrl = "http://${endpoint!!.host}:${endpoint.port}"
    }

    @After
    fun tearDown() {
        server.stop()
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
            assertEquals("downloads", shares.getJSONObject(1).getString("id"))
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
        val mkdirReq = authedRequest("/fs/mkdir?share=downloads&path=projects")
            .post(ByteArray(0).toRequestBody(null))
            .build()
        httpClient.newCall(mkdirReq).execute().use { resp ->
            assertEquals(200, resp.code)
            assertTrue(JSONObject(resp.body!!.string()).getBoolean("ok"))
        }

        // 2. write full file
        val writeReq = authedRequest("/fs/write?share=downloads&path=projects/note.txt")
            .put("hello world".toRequestBody("text/plain".toMediaType()))
            .build()
        httpClient.newCall(writeReq).execute().use { resp ->
            assertEquals(200, resp.code)
            val body = JSONObject(resp.body!!.string())
            assertTrue(body.getBoolean("ok"))
            assertEquals(11L, body.getLong("size"))
        }

        // 3. write at X-Write-Offset with X-Truncate
        val patchReq = authedRequest("/fs/write?share=downloads&path=projects/note.txt")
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
        val readReq = authedRequest("/fs/read?share=downloads&path=projects/note.txt").get().build()
        httpClient.newCall(readReq).execute().use { resp ->
            assertEquals(200, resp.code)
            assertEquals("hello mac", resp.body!!.string())
        }

        // 4. rename file
        val renameReq = authedRequest("/fs/rename?share=downloads&from=projects/note.txt&to=projects/final.txt")
            .post(ByteArray(0).toRequestBody(null))
            .build()
        httpClient.newCall(renameReq).execute().use { resp ->
            assertEquals(200, resp.code)
            assertTrue(JSONObject(resp.body!!.string()).getBoolean("ok"))
        }

        // Verify old name is gone and new name exists
        httpClient.newCall(authedRequest("/fs/stat?share=downloads&path=projects/note.txt").get().build()).execute().use {
            assertEquals(404, it.code)
        }
        httpClient.newCall(authedRequest("/fs/stat?share=downloads&path=projects/final.txt").get().build()).execute().use {
            assertEquals(200, it.code)
        }

        // 5. delete non-empty dir fails with 409
        httpClient.newCall(authedRequest("/fs/delete?share=downloads&path=projects").delete().build()).execute().use {
            assertEquals(409, it.code)
        }

        // 6. delete file then empty dir
        httpClient.newCall(authedRequest("/fs/delete?share=downloads&path=projects/final.txt").delete().build()).execute().use {
            assertEquals(200, it.code)
        }
        httpClient.newCall(authedRequest("/fs/delete?share=downloads&path=projects").delete().build()).execute().use {
            assertEquals(200, it.code)
        }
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
                ShareEntry("downloads", "Downloads", "content://dl", ShareMode.RW, isPreset = true, enabled = true),
                ShareEntry("documents", "Documents", "content://docs", ShareMode.RW, isPreset = true, enabled = false)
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
        assertEquals("downloads", shares.getJSONObject(1).getString("id"))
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

    private fun authedRequest(pathAndQuery: String): Request.Builder {
        return Request.Builder()
            .url("$baseUrl$pathAndQuery")
            .header("Authorization", "Bearer $validToken")
    }
}
