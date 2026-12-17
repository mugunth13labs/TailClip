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
import java.nio.file.Files

class FileExplorerProtocolTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    private val validToken = "a1b2c3d4".repeat(8)
    private val httpClient = OkHttpClient()

    private lateinit var tailclipDir: File
    private lateinit var dcimDir: File
    private lateinit var documentsDir: File
    private lateinit var customDir: File
    private lateinit var outsideDir: File
    private lateinit var store: SafShareStore
    private lateinit var server: FileExplorerServer
    private lateinit var baseUrl: String
    private var serverPort: Int = 0

    @Before
    fun setUp() {
        tailclipDir = tempFolder.newFolder("tailclip")
        dcimDir = tempFolder.newFolder("dcim")
        documentsDir = tempFolder.newFolder("documents")
        customDir = tempFolder.newFolder("custom")
        outsideDir = tempFolder.newFolder("outside")

        File(dcimDir, "alphabet.txt").writeText("abcdefghijklmnopqrstuvwxyz")
        File(dcimDir, "sub").mkdirs()
        File(dcimDir, "sub/photo.jpg").writeBytes(byteArrayOf(1, 2, 3, 4, 5, 6, 7, 8))
        File(documentsDir, "report.txt").writeText("do not modify")
        File(customDir, "notes.txt").writeText("custom readonly")
        File(outsideDir, "secret.txt").writeText("top secret outside share")

        val tailclipShare = ShareEntry(
            id = ShareConfigStore.TAILCLIP_ID,
            name = "TailClip",
            treeUri = "content://test/tailclip",
            mode = ShareMode.RW,
            isPreset = true,
            enabled = true
        )
        val dcimShare = ShareEntry(
            id = "dcim",
            name = "DCIM",
            treeUri = "content://test/dcim",
            mode = ShareMode.RO,
            isPreset = true,
            enabled = true
        )
        // Deliberately force ShareMode.RW on documents and custom in-memory to prove
        // that both server and store still reject all writes with 403 read_only.
        val documentsShareForcedRw = ShareEntry(
            id = "documents",
            name = "Documents",
            treeUri = "content://test/documents",
            mode = ShareMode.RW,
            isPreset = true,
            enabled = true
        )
        val customShareForcedRw = ShareEntry(
            id = "custom_notes",
            name = "Notes",
            treeUri = "content://test/custom",
            mode = ShareMode.RW,
            isPreset = false,
            enabled = true
        )

        val backend = FileShareBackend(
            listOf(
                tailclipShare to tailclipDir,
                dcimShare to dcimDir,
                documentsShareForcedRw to documentsDir,
                customShareForcedRw to customDir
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
    fun presets_includeTailclipRwAndDcimDocumentsRoOnly() {
        assertEquals(3, ShareConfigStore.PRESETS.size)

        assertEquals("tailclip", ShareConfigStore.PRESETS[0].id)
        assertEquals("TailClip", ShareConfigStore.PRESETS[0].name)
        assertEquals(ShareMode.RW, ShareConfigStore.PRESETS[0].defaultMode)
        assertEquals("Download/TailClip", ShareConfigStore.PRESETS[0].initialSubpath)

        assertEquals("dcim", ShareConfigStore.PRESETS[1].id)
        assertEquals("DCIM", ShareConfigStore.PRESETS[1].name)
        assertEquals(ShareMode.RO, ShareConfigStore.PRESETS[1].defaultMode)
        assertEquals("DCIM", ShareConfigStore.PRESETS[1].initialSubpath)

        assertEquals("documents", ShareConfigStore.PRESETS[2].id)
        assertEquals("Documents", ShareConfigStore.PRESETS[2].name)
        assertEquals(ShareMode.RO, ShareConfigStore.PRESETS[2].defaultMode)
        assertEquals("Documents", ShareConfigStore.PRESETS[2].initialSubpath)

        // Default config has tailclip ON+RW (ungranted until user taps picker); others are OFF.
        val defaults = ShareConfigStore.deserializeSharesWithDefaults("")
        assertEquals(1, defaults.size)
        assertEquals(ShareConfigStore.TAILCLIP_ID, defaults[0].id)
        assertEquals(ShareMode.RW, defaults[0].mode)
        assertTrue(defaults[0].enabled)
        assertFalse(defaults[0].isActive) // inactive until SAF treeUri is granted
    }

    @Test
    fun bearerAuth_rejectsMissingAndInvalidTokenWith401_andCoercesShareModes() {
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
            assertEquals(4, shares.length())
            assertEquals("tailclip", shares.getJSONObject(0).getString("id"))
            assertEquals("rw", shares.getJSONObject(0).getString("mode"))
            assertEquals("dcim", shares.getJSONObject(1).getString("id"))
            assertEquals("ro", shares.getJSONObject(1).getString("mode"))
            // Even though documents & custom_notes were forced RW in memory, server advertises ro.
            assertEquals("documents", shares.getJSONObject(2).getString("id"))
            assertEquals("ro", shares.getJSONObject(2).getString("mode"))
            assertEquals("custom_notes", shares.getJSONObject(3).getString("id"))
            assertEquals("ro", shares.getJSONObject(3).getString("mode"))
        }
    }

    @Test
    fun pathContainment_rejectsTraversalAbsolutePathsAndSymlinkEscapesWith400() {
        val badPaths = listOf(
            "..%2Fsecret.txt",
            "%2F..%2Fsecret.txt",
            "%2Fetc%2Fpasswd",
            "%2Falphabet.txt",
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

        // Symlink pointing outside share root must be rejected.
        val escapeLink = File(tailclipDir, "escape.txt").toPath()
        Files.createSymbolicLink(escapeLink, File(outsideDir, "secret.txt").toPath())
        val danglingEscapeLink = File(tailclipDir, "dangling_escape.txt").toPath()
        Files.createSymbolicLink(danglingEscapeLink, File(outsideDir, "does_not_exist.txt").toPath())

        httpClient.newCall(authedRequest("/fs/stat?share=tailclip&path=escape.txt").get().build()).execute().use { resp ->
            assertEquals(400, resp.code)
            assertEquals("invalid_path", JSONObject(resp.body!!.string()).getString("error"))
        }
        httpClient.newCall(authedRequest("/fs/read?share=tailclip&path=escape.txt").get().build()).execute().use { resp ->
            assertEquals(400, resp.code)
            assertEquals("invalid_path", JSONObject(resp.body!!.string()).getString("error"))
        }
        httpClient.newCall(authedRequest("/fs/delete?share=tailclip&path=escape.txt").delete().build()).execute().use { resp ->
            assertEquals(400, resp.code)
            assertEquals("invalid_path", JSONObject(resp.body!!.string()).getString("error"))
        }
        httpClient.newCall(
            authedRequest("/fs/write?share=tailclip&path=dangling_escape.txt")
                .put("pwned".toRequestBody("text/plain".toMediaType()))
                .build()
        ).execute().use { resp ->
            assertEquals(400, resp.code)
            assertEquals("invalid_path", JSONObject(resp.body!!.string()).getString("error"))
        }
        assertTrue("Outside file must remain untouched", File(outsideDir, "secret.txt").exists())
        assertFalse("Dangling symlink target outside root must not be created", File(outsideDir, "does_not_exist.txt").exists())
    }

    @Test
    fun nonTailclipShares_rejectAllWritesWith403EvenWhenRwForcedInConfig() {
        val protectedShares = listOf(
            "dcim" to "alphabet.txt",
            "documents" to "report.txt",
            "custom_notes" to "notes.txt"
        )
        for ((shareId, existingFile) in protectedShares) {
            val writeReq = authedRequest("/fs/write?share=$shareId&path=blocked.txt")
                .put("hello".toRequestBody("text/plain".toMediaType()))
                .build()
            httpClient.newCall(writeReq).execute().use { resp ->
                assertEquals("Expected 403 write on $shareId", 403, resp.code)
                assertEquals("read_only", JSONObject(resp.body!!.string()).getString("error"))
            }

            val mkdirReq = authedRequest("/fs/mkdir?share=$shareId&path=newdir")
                .post(ByteArray(0).toRequestBody(null))
                .build()
            httpClient.newCall(mkdirReq).execute().use { resp ->
                assertEquals("Expected 403 mkdir on $shareId", 403, resp.code)
                assertEquals("read_only", JSONObject(resp.body!!.string()).getString("error"))
            }

            val deleteReq = authedRequest("/fs/delete?share=$shareId&path=$existingFile")
                .delete()
                .build()
            httpClient.newCall(deleteReq).execute().use { resp ->
                assertEquals("Expected 403 delete on $shareId", 403, resp.code)
                assertEquals("read_only", JSONObject(resp.body!!.string()).getString("error"))
            }

            val renameReq = authedRequest("/fs/rename?share=$shareId&from=$existingFile&to=renamed.txt")
                .post(ByteArray(0).toRequestBody(null))
                .build()
            httpClient.newCall(renameReq).execute().use { resp ->
                assertEquals("Expected 403 rename on $shareId", 403, resp.code)
                assertEquals("read_only", JSONObject(resp.body!!.string()).getString("error"))
            }
        }

        // Verify original files were completely untouched.
        assertEquals("do not modify", File(documentsDir, "report.txt").readText())
        assertEquals("custom readonly", File(customDir, "notes.txt").readText())
    }

    @Test
    fun tailclip_softDeleteMovesToTrashAndDataIsRecoverable_andTrashHiddenFromListings() {
        // Create a folder with a nested file in tailclip.
        httpClient.newCall(
            authedRequest("/fs/mkdir?share=tailclip&path=projects").post(ByteArray(0).toRequestBody(null)).build()
        ).execute().use { assertEquals(200, it.code) }

        httpClient.newCall(
            authedRequest("/fs/write?share=tailclip&path=projects/note.txt")
                .put("precious data".toRequestBody("text/plain".toMediaType()))
                .build()
        ).execute().use { assertEquals(200, it.code) }

        // Soft-delete the file.
        val trashedFilePath: String
        httpClient.newCall(
            authedRequest("/fs/delete?share=tailclip&path=projects/note.txt").delete().build()
        ).execute().use { resp ->
            assertEquals(200, resp.code)
            val body = JSONObject(resp.body!!.string())
            assertTrue(body.getBoolean("ok"))
            trashedFilePath = body.getString("trashed_to")
            assertTrue(trashedFilePath.startsWith("$TRASH_DIR_NAME/"))
            assertTrue(trashedFilePath.endsWith("/projects/note.txt"))
        }

        // Gone from live path, but intact and recoverable in .tailclip-trash/<timestamp>/...
        assertFalse(File(tailclipDir, "projects/note.txt").exists())
        val recoveredFile = File(tailclipDir, trashedFilePath)
        assertTrue("Deleted file must exist in trash", recoveredFile.exists())
        assertEquals("precious data", recoveredFile.readText())

        // Create another file in projects/ and soft-delete the NON-EMPTY folder as a whole (no recursive delete).
        httpClient.newCall(
            authedRequest("/fs/write?share=tailclip&path=projects/keep.txt")
                .put("folder child".toRequestBody("text/plain".toMediaType()))
                .build()
        ).execute().use { assertEquals(200, it.code) }

        val trashedDirPath: String
        httpClient.newCall(
            authedRequest("/fs/delete?share=tailclip&path=projects").delete().build()
        ).execute().use { resp ->
            assertEquals(200, resp.code)
            val body = JSONObject(resp.body!!.string())
            assertTrue(body.getBoolean("ok"))
            trashedDirPath = body.getString("trashed_to")
        }
        assertFalse(File(tailclipDir, "projects").exists())
        assertEquals("folder child", File(tailclipDir, "$trashedDirPath/keep.txt").readText())

        // Trash directory must be hidden from /fs/list and return 404 on direct access.
        httpClient.newCall(authedRequest("/fs/list?share=tailclip&path=").get().build()).execute().use { resp ->
            assertEquals(200, resp.code)
            val entries = JSONObject(resp.body!!.string()).getJSONArray("entries")
            for (i in 0 until entries.length()) {
                assertFalse(
                    "Trash dir must never appear in listings",
                    entries.getJSONObject(i).getString("name") == TRASH_DIR_NAME
                )
            }
        }
        httpClient.newCall(authedRequest("/fs/stat?share=tailclip&path=$TRASH_DIR_NAME").get().build()).execute().use {
            assertEquals(404, it.code)
        }
        httpClient.newCall(authedRequest("/fs/list?share=tailclip&path=$TRASH_DIR_NAME").get().build()).execute().use {
            assertEquals(404, it.code)
        }

        // Only app-UI emptyTrash() permanently removes trash contents.
        val emptied = store.emptyTrash()
        assertTrue("Expected at least 2 trash entries emptied", emptied >= 2)
        assertFalse(File(tailclipDir, TRASH_DIR_NAME).exists())
    }

    @Test
    fun tailclip_overwriteBacksUpOldVersionToTrash() {
        // Create initial file.
        httpClient.newCall(
            authedRequest("/fs/write?share=tailclip&path=doc.txt")
                .put("version 1".toRequestBody("text/plain".toMediaType()))
                .build()
        ).execute().use { assertEquals(200, it.code) }

        // Full overwrite must back up version 1 to trash before writing version 2.
        httpClient.newCall(
            authedRequest("/fs/write?share=tailclip&path=doc.txt")
                .put("version 2".toRequestBody("text/plain".toMediaType()))
                .build()
        ).execute().use { resp ->
            assertEquals(200, resp.code)
            assertEquals(9L, JSONObject(resp.body!!.string()).getLong("size"))
        }

        // Live file has version 2.
        httpClient.newCall(authedRequest("/fs/read?share=tailclip&path=doc.txt").get().build()).execute().use { resp ->
            assertEquals(200, resp.code)
            assertEquals("version 2", resp.body!!.string())
        }

        // Trash contains version 1.
        val trashRoot = File(tailclipDir, TRASH_DIR_NAME)
        val backups = trashRoot.walkTopDown().filter { it.isFile && it.name == "doc.txt" }.toList()
        assertEquals(1, backups.size)
        assertEquals("version 1", backups[0].readText())
    }

    @Test
    fun tailclip_renameNeverOverwritesExistingDestinationReturns409() {
        File(tailclipDir, "source.txt").writeText("from source")
        File(tailclipDir, "existing.txt").writeText("do not clobber")

        val renameReq = authedRequest("/fs/rename?share=tailclip&from=source.txt&to=existing.txt")
            .post(ByteArray(0).toRequestBody(null))
            .build()
        httpClient.newCall(renameReq).execute().use { resp ->
            assertEquals(409, resp.code)
            assertEquals("already_exists", JSONObject(resp.body!!.string()).getString("error"))
        }

        // Both files must remain intact.
        assertEquals("from source", File(tailclipDir, "source.txt").readText())
        assertEquals("do not clobber", File(tailclipDir, "existing.txt").readText())

        // Rename to a non-existing target succeeds.
        val okRenameReq = authedRequest("/fs/rename?share=tailclip&from=source.txt&to=moved.txt")
            .post(ByteArray(0).toRequestBody(null))
            .build()
        httpClient.newCall(okRenameReq).execute().use { resp ->
            assertEquals(200, resp.code)
            assertTrue(JSONObject(resp.body!!.string()).getBoolean("ok"))
        }
        assertFalse(File(tailclipDir, "source.txt").exists())
        assertEquals("from source", File(tailclipDir, "moved.txt").readText())
    }

    @Test
    fun persistedRwOnNonTailclipShares_migratesToRoOnLoad() {
        val legacyJson = """
            [
              {"id":"tailclip","name":"TailClip","tree_uri":"content://tree/tailclip","mode":"rw","is_preset":true,"enabled":true},
              {"id":"dcim","name":"DCIM","tree_uri":"content://tree/dcim","mode":"rw","is_preset":true,"enabled":true},
              {"id":"documents","name":"Documents","tree_uri":"content://tree/documents","mode":"rw","is_preset":true,"enabled":true},
              {"id":"custom_1a2b3c4d","name":"Notes","tree_uri":"content://tree/notes","mode":"rw","is_preset":false,"enabled":true}
            ]
        """.trimIndent()

        val migrated = ShareConfigStore.deserializeShares(legacyJson)
        assertEquals(4, migrated.size)
        assertEquals(ShareMode.RW, migrated.first { it.id == "tailclip" }.mode)
        assertEquals(ShareMode.RO, migrated.first { it.id == "dcim" }.mode)
        assertEquals(ShareMode.RO, migrated.first { it.id == "documents" }.mode)
        assertEquals(ShareMode.RO, migrated.first { it.id == "custom_1a2b3c4d" }.mode)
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
    fun tailclipShare_supportsWriteOffsetTruncateMkdirRename() {
        // 1. mkdir
        val mkdirReq = authedRequest("/fs/mkdir?share=tailclip&path=projects")
            .post(ByteArray(0).toRequestBody(null))
            .build()
        httpClient.newCall(mkdirReq).execute().use { resp ->
            assertEquals(200, resp.code)
            assertTrue(JSONObject(resp.body!!.string()).getBoolean("ok"))
        }

        // 2. write full file
        val writeReq = authedRequest("/fs/write?share=tailclip&path=projects/note.txt")
            .put("hello world".toRequestBody("text/plain".toMediaType()))
            .build()
        httpClient.newCall(writeReq).execute().use { resp ->
            assertEquals(200, resp.code)
            val body = JSONObject(resp.body!!.string())
            assertTrue(body.getBoolean("ok"))
            assertEquals(11L, body.getLong("size"))
        }

        // 3. write at X-Write-Offset with X-Truncate
        val patchReq = authedRequest("/fs/write?share=tailclip&path=projects/note.txt")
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
        val readReq = authedRequest("/fs/read?share=tailclip&path=projects/note.txt").get().build()
        httpClient.newCall(readReq).execute().use { resp ->
            assertEquals(200, resp.code)
            assertEquals("hello mac", resp.body!!.string())
        }

        // 4. rename file
        val renameReq = authedRequest("/fs/rename?share=tailclip&from=projects/note.txt&to=projects/final.txt")
            .post(ByteArray(0).toRequestBody(null))
            .build()
        httpClient.newCall(renameReq).execute().use { resp ->
            assertEquals(200, resp.code)
            assertTrue(JSONObject(resp.body!!.string()).getBoolean("ok"))
        }

        httpClient.newCall(authedRequest("/fs/stat?share=tailclip&path=projects/note.txt").get().build()).execute().use {
            assertEquals(404, it.code)
        }
        httpClient.newCall(authedRequest("/fs/stat?share=tailclip&path=projects/final.txt").get().build()).execute().use {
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
            assertEquals(4, JSONObject(resp1.body).getJSONArray("shares").length())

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
        val countingBackend = object : ReadOnlyBackend by delegate {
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

        // With active fs_server: only tailclip advertises rw; documents/custom are coerced to ro.
        val fsInfo = FsServerInfo(
            host = "100.64.0.42",
            port = 49152,
            shares = listOf(
                ShareEntry("tailclip", "TailClip", "content://tailclip", ShareMode.RW, isPreset = true, enabled = true),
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
        assertEquals(3, shares.length())
        assertEquals("tailclip", shares.getJSONObject(0).getString("id"))
        assertEquals("rw", shares.getJSONObject(0).getString("mode"))
        assertEquals("dcim", shares.getJSONObject(1).getString("id"))
        assertEquals("ro", shares.getJSONObject(1).getString("mode"))
        assertEquals("documents", shares.getJSONObject(2).getString("id"))
        assertEquals("ro", shares.getJSONObject(2).getString("mode"))
    }

    @Test
    fun shareConfigSerializationAndTailscaleIpv4Helpers() {
        val original = listOf(
            ShareEntry("tailclip", "TailClip", "content://tree/tailclip", ShareMode.RW, isPreset = true, enabled = true),
            ShareEntry("dcim", "DCIM", "content://tree/dcim", ShareMode.RO, isPreset = true, enabled = true),
            ShareEntry("custom_1a2b3c4d", "Notes", "content://tree/notes", ShareMode.RW, isPreset = false, enabled = false)
        )
        val raw = ShareConfigStore.serializeShares(original)
        val restored = ShareConfigStore.deserializeShares(raw)
        assertEquals(ShareMode.RW, restored[0].mode)
        assertEquals(ShareMode.RO, restored[1].mode)
        // Custom share is coerced to RO on serialization and deserialization.
        assertEquals(ShareMode.RO, restored[2].mode)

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
