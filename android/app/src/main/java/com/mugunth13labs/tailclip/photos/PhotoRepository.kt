package com.mugunth13labs.tailclip.photos

import java.io.InputStream

data class PhotoItem(
    val id: Long,
    val kind: String, // "image" or "video"
    val name: String,
    val mime: String,
    val size: Long,
    val width: Int,
    val height: Int,
    val orientation: Int,
    val durationMs: Long,
    val takenMs: Long,
    val modifiedMs: Long,
    val bucketId: String,
    val bucketName: String,
    val sortMs: Long
)

data class AlbumItem(
    val id: String,
    val name: String,
    val count: Int,
    val coverId: Long,
    val latestMs: Long,
    val videosCount: Int
)

data class PhotoIndexPage(
    val items: List<PhotoItem>,
    val nextCursor: String?,
    val hasMore: Boolean,
    val serverTimeMs: Long
)

data class MediaReadHandle(
    val stream: InputStream,
    val mimeType: String,
    val length: Long,
    val totalSize: Long
)

interface PhotoRepository {
    fun getAlbums(): List<AlbumItem>
    fun queryIndex(
        cursor: String?,
        limit: Int,
        bucketId: String?,
        mediaType: String?,
        sinceModifiedMs: Long?
    ): PhotoIndexPage
    fun loadThumbnail(id: Long, size: Int): ByteArray?
    fun loadThumbnailsBatch(ids: List<Long>, size: Int): Map<Long, Pair<Int, ByteArray?>>
    fun openMedia(id: Long, offset: Long, length: Long?): MediaReadHandle
}
