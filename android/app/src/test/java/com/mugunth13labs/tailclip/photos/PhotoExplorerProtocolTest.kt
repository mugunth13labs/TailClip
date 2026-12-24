package com.mugunth13labs.tailclip.photos

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL

class FakePhotoRepository : PhotoRepository {
    private val items = listOf(
        PhotoItem(
            id = 101L,
            kind = "image",
            name = "photo_1.jpg",
            mime = "image/jpeg",
            size = 2048L,
            width = 1920,
            height = 1080,
            orientation = 0,
            durationMs = 0L,
            takenMs = 1700000000000L,
            modifiedMs = 1700000000000L,
            bucketId = "b1",
            bucketName = "Camera",
            sortMs = 1700000000000L
        ),
        PhotoItem(
            id = 102L,
            kind = "video",
            name = "video_1.mp4",
            mime = "video/mp4",
            size = 10240L,
            width = 1280,
            height = 720,
            orientation = 0,
            durationMs = 5000L,
            takenMs = 1700000001000L,
            modifiedMs = 1700000001000L,
            bucketId = "b1",
            bucketName = "Camera",
            sortMs = 1700000001000L
        )
    )

    override fun getAlbums(): List<AlbumItem> {
        return listOf(
            AlbumItem(
                id = "b1",
                name = "Camera",
                count = 2,
                coverId = 102L,
                latestMs = 1700000001000L,
                videosCount = 1
            )
        )
    }

    override fun queryIndex(
        cursor: String?,
        limit: Int,
        bucketId: String?,
        mediaType: String?,
        sinceModifiedMs: Long?
    ): PhotoIndexPage {
        var filtered = items.asIterable()
        if (bucketId != null) {
            filtered = filtered.filter { it.bucketId == bucketId }
        }
        if (mediaType == "image") {
            filtered = filtered.filter { it.kind == "image" }
        } else if (mediaType == "video") {
            filtered = filtered.filter { it.kind == "video" }
        }
        if (sinceModifiedMs != null) {
            filtered = filtered.filter { it.modifiedMs > sinceModifiedMs }
        }
        val list = filtered.sortedByDescending { it.sortMs }.toList()
        return PhotoIndexPage(
            items = list,
            nextCursor = null,
            hasMore = false,
            serverTimeMs = 1700000005000L
        )
    }

    override fun loadThumbnail(id: Long, size: Int): ByteArray? {
        if (id == 101L || id == 102L) {
            return "FAKE_JPEG_BYTES_$id".toByteArray(Charsets.UTF_8)
        }
        return null
    }

    override fun loadThumbnailsBatch(ids: List<Long>, size: Int): Map<Long, Pair<Int, ByteArray?>> {
        val map = LinkedHashMap<Long, Pair<Int, ByteArray?>>()
        for (id in ids) {
            if (id == 101L || id == 102L) {
                map[id] = 0 to "FAKE_JPEG_BYTES_$id".toByteArray(Charsets.UTF_8)
            } else if (id == 999L) {
                map[id] = 1 to null
            } else {
                map[id] = 2 to null
            }
        }
        return map
    }

    override fun openMedia(id: Long, offset: Long, length: Long?): MediaReadHandle {
        val item = items.find { it.id == id } ?: throw IOException("Not found")
        val fullData = "MEDIA_CONTENT_FOR_${item.name}_FULL_DATA_PAYLOAD".toByteArray(Charsets.UTF_8)
        val totalSize = fullData.size.toLong()
        val start = offset.toInt().coerceAtMost(fullData.size)
        val len = if (length != null && length >= 0L) {
            length.toInt().coerceAtMost(fullData.size - start)
        } else {
            fullData.size - start
        }
        val slice = fullData.copyOfRange(start, start + len)
        return MediaReadHandle(
            stream = slice.inputStream(),
            mimeType = item.mime,
            length = slice.size.toLong(),
            totalSize = totalSize
        )
    }
}

class FakeConfigResolver : PhotoConfigResolver {
    override fun resolveMediaAccessState(): MediaAccessState = MediaAccessState.FULL
}

class PhotoExplorerProtocolTest {
    private lateinit var repo: FakePhotoRepository
    private lateinit var server: PhotoExplorerServer
    private val testToken = "secret_photo_token_123"

    @Before
    fun setUp() {
        repo = FakePhotoRepository()
        val configResolver = FakeConfigResolver()
        server = PhotoExplorerServer(
            repository = repo,
            configStore = configResolver,
            tokenProvider = { testToken },
            bindAddressOverride = "127.0.0.1"
        )
        server.start()
    }

    @After
    fun tearDown() {
        server.stop()
    }

    private fun endpointUrl(path: String, token: String = testToken): String {
        val ep = server.boundEndpoint ?: throw IllegalStateException("Server not bound")
        return "http://${ep.host}:${ep.port}$path${if (path.contains('?')) "&" else "?"}token=$token"
    }

    @Test
    fun testUnauthorized() {
        val url = URL(endpointUrl("/photos/albums", token = "wrong_token"))
        val conn = url.openConnection() as HttpURLConnection
        assertEquals(401, conn.responseCode)
    }

    @Test
    fun testMethodNotAllowed() {
        val url = URL(endpointUrl("/photos/albums"))
        val conn = url.openConnection() as HttpURLConnection
        conn.requestMethod = "DELETE"
        assertEquals(405, conn.responseCode)
    }

    @Test
    fun testAlbums() {
        val url = URL(endpointUrl("/photos/albums"))
        val conn = url.openConnection() as HttpURLConnection
        assertEquals(200, conn.responseCode)
        val body = conn.inputStream.bufferedReader().use { it.readText() }
        assertTrue(body.contains("full"))
        assertTrue(body.contains("Camera"))
    }

    @Test
    fun testIndex() {
        val url = URL(endpointUrl("/photos/index"))
        val conn = url.openConnection() as HttpURLConnection
        assertEquals(200, conn.responseCode)
        val body = conn.inputStream.bufferedReader().use { it.readText() }
        assertTrue(body.contains("photo_1.jpg"))
        assertTrue(body.contains("video_1.mp4"))
    }

    @Test
    fun testThumbsBatch() {
        val endpoint = server.boundEndpoint!!
        val url = URL("http://${endpoint.host}:${endpoint.port}/photos/thumbs?token=$testToken")
        val conn = url.openConnection() as HttpURLConnection
        conn.requestMethod = "POST"
        conn.doOutput = true
        conn.setRequestProperty("Content-Type", "application/json")
        val reqJson = "{\"ids\":[101, 999], \"size\":320}"
        conn.outputStream.write(reqJson.toByteArray(Charsets.UTF_8))
        conn.outputStream.flush()

        assertEquals(200, conn.responseCode)
        assertEquals("application/vnd.tailclip.thumbs-v1", conn.contentType)

        val bytes = conn.inputStream.readBytes()
        assertTrue(bytes.size > 0)
    }

    @Test
    fun testMediaRange() {
        val url = URL(endpointUrl("/photos/media?id=101"))
        val conn = url.openConnection() as HttpURLConnection
        conn.setRequestProperty("Range", "bytes=0-9")
        assertEquals(206, conn.responseCode)
        val body = conn.inputStream.readBytes()
        assertEquals(10, body.size)
    }
}
