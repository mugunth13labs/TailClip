package com.mugunth13labs.tailclip.photos

import android.content.ContentUris
import android.content.Context
import android.database.Cursor
import android.graphics.Bitmap
import android.media.MediaMetadataRetriever
import android.os.Build
import android.provider.MediaStore
import android.util.Size
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.util.concurrent.Semaphore

class MediaStorePhotoRepository(private val context: Context) : PhotoRepository {
    private val thumbSemaphore = Semaphore(4)

    private fun filesContentUri() =
        MediaStore.Files.getContentUri(MediaStore.VOLUME_EXTERNAL)

    private fun baseProjection(): Array<String> {
        return arrayOf(
            MediaStore.MediaColumns._ID,
            MediaStore.MediaColumns.DATA,
            MediaStore.MediaColumns.DISPLAY_NAME,
            MediaStore.MediaColumns.MIME_TYPE,
            MediaStore.MediaColumns.SIZE,
            MediaStore.MediaColumns.WIDTH,
            MediaStore.MediaColumns.HEIGHT,
            MediaStore.MediaColumns.ORIENTATION,
            MediaStore.MediaColumns.DURATION,
            MediaStore.MediaColumns.DATE_TAKEN,
            MediaStore.MediaColumns.DATE_MODIFIED,
            MediaStore.MediaColumns.BUCKET_ID,
            MediaStore.MediaColumns.BUCKET_DISPLAY_NAME
        )
    }

    private fun cursorToPhotoItem(cursor: Cursor): PhotoItem {
        val id = cursor.getLong(cursor.getColumnIndexOrThrow(MediaStore.MediaColumns._ID))
        val mimeCol = cursor.getString(cursor.getColumnIndexOrThrow(MediaStore.MediaColumns.MIME_TYPE)) ?: ""
        val kind = if (mimeCol.startsWith("video/")) "video" else "image"
        val name = cursor.getString(cursor.getColumnIndexOrThrow(MediaStore.MediaColumns.DISPLAY_NAME)) ?: "file_$id"
        val mime = if (mimeCol.isNotEmpty()) mimeCol else (if (kind == "video") "video/mp4" else "image/jpeg")
        val size = cursor.getLong(cursor.getColumnIndexOrThrow(MediaStore.MediaColumns.SIZE))
        val width = cursor.getInt(cursor.getColumnIndexOrThrow(MediaStore.MediaColumns.WIDTH))
        val height = cursor.getInt(cursor.getColumnIndexOrThrow(MediaStore.MediaColumns.HEIGHT))
        val orientation = cursor.getInt(cursor.getColumnIndexOrThrow(MediaStore.MediaColumns.ORIENTATION))
        val durationMs = cursor.getLong(cursor.getColumnIndexOrThrow(MediaStore.MediaColumns.DURATION))
        val takenMs = cursor.getLong(cursor.getColumnIndexOrThrow(MediaStore.MediaColumns.DATE_TAKEN))
        val modifiedSec = cursor.getLong(cursor.getColumnIndexOrThrow(MediaStore.MediaColumns.DATE_MODIFIED))
        val modifiedMs = if (modifiedSec > 0) modifiedSec * 1000L else 0L
        val bucketId = cursor.getString(cursor.getColumnIndexOrThrow(MediaStore.MediaColumns.BUCKET_ID)) ?: "0"
        val bucketName = cursor.getString(cursor.getColumnIndexOrThrow(MediaStore.MediaColumns.BUCKET_DISPLAY_NAME)) ?: "Camera"

        val sortMs = if (takenMs > 0) takenMs else modifiedMs
        return PhotoItem(
            id = id,
            kind = kind,
            name = name,
            mime = mime,
            size = size,
            width = width,
            height = height,
            orientation = orientation,
            durationMs = durationMs,
            takenMs = takenMs,
            modifiedMs = modifiedMs,
            bucketId = bucketId,
            bucketName = bucketName,
            sortMs = sortMs
        )
    }

    override fun getAlbums(): List<AlbumItem> {
        val uri = filesContentUri()
        val selection = buildString {
            append("(${MediaStore.MediaColumns.MIME_TYPE} LIKE 'image/%' OR ${MediaStore.MediaColumns.MIME_TYPE} LIKE 'video/%')")
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                append(" AND ${MediaStore.MediaColumns.IS_PENDING}=0 AND ${MediaStore.MediaColumns.IS_TRASHED}=0")
            }
        }
        val albumsMap = LinkedHashMap<String, MutableAlbumData>()
        val projection = arrayOf(
            MediaStore.MediaColumns.BUCKET_ID,
            MediaStore.MediaColumns.BUCKET_DISPLAY_NAME,
            MediaStore.MediaColumns._ID,
            MediaStore.MediaColumns.MIME_TYPE,
            MediaStore.MediaColumns.DATE_TAKEN,
            MediaStore.MediaColumns.DATE_MODIFIED
        )

        context.contentResolver.query(uri, projection, selection, null, null)?.use { cursor ->
            val bucketIdCol = cursor.getColumnIndexOrThrow(MediaStore.MediaColumns.BUCKET_ID)
            val bucketNameCol = cursor.getColumnIndexOrThrow(MediaStore.MediaColumns.BUCKET_DISPLAY_NAME)
            val idCol = cursor.getColumnIndexOrThrow(MediaStore.MediaColumns._ID)
            val mimeCol = cursor.getColumnIndexOrThrow(MediaStore.MediaColumns.MIME_TYPE)
            val takenCol = cursor.getColumnIndexOrThrow(MediaStore.MediaColumns.DATE_TAKEN)
            val modifiedCol = cursor.getColumnIndexOrThrow(MediaStore.MediaColumns.DATE_MODIFIED)

            while (cursor.moveToNext()) {
                val bId = cursor.getString(bucketIdCol) ?: "0"
                val bName = cursor.getString(bucketNameCol) ?: "Photos"
                val id = cursor.getLong(idCol)
                val mime = cursor.getString(mimeCol) ?: ""
                val taken = cursor.getLong(takenCol)
                val modSec = cursor.getLong(modifiedCol)
                val modMs = if (modSec > 0) modSec * 1000L else 0L
                val tMs = if (taken > 0) taken else modMs

                val data = albumsMap.getOrPut(bId) {
                    MutableAlbumData(id = bId, name = bName)
                }
                data.totalCount++
                if (mime.startsWith("video/")) {
                    data.videosCount++
                }
                if (tMs >= data.latestMs) {
                    data.latestMs = tMs
                    data.coverId = id
                }
            }
        }

        return albumsMap.values.map {
            AlbumItem(
                id = it.id,
                name = it.name,
                count = it.totalCount,
                coverId = it.coverId,
                latestMs = it.latestMs,
                videosCount = it.videosCount
            )
        }.sortedByDescending { it.latestMs }
    }

    override fun queryIndex(
        cursor: String?,
        limit: Int,
        bucketId: String?,
        mediaType: String?,
        sinceModifiedMs: Long?
    ): PhotoIndexPage {
        val uri = filesContentUri()
        val clauses = mutableListOf<String>()
        val args = mutableListOf<String>()

        if (mediaType == "image") {
            clauses.add("${MediaStore.MediaColumns.MIME_TYPE} LIKE 'image/%'")
        } else if (mediaType == "video") {
            clauses.add("${MediaStore.MediaColumns.MIME_TYPE} LIKE 'video/%'")
        } else {
            clauses.add("(${MediaStore.MediaColumns.MIME_TYPE} LIKE 'image/%' OR ${MediaStore.MediaColumns.MIME_TYPE} LIKE 'video/%')")
        }

        if (!bucketId.isNullOrBlank()) {
            clauses.add("${MediaStore.MediaColumns.BUCKET_ID}=?")
            args.add(bucketId)
        }

        if (sinceModifiedMs != null && sinceModifiedMs > 0L) {
            val sinceSec = sinceModifiedMs / 1000L
            clauses.add("${MediaStore.MediaColumns.DATE_MODIFIED}>=?")
            args.add(sinceSec.toString())
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            clauses.add("${MediaStore.MediaColumns.IS_PENDING}=0")
            clauses.add("${MediaStore.MediaColumns.IS_TRASHED}=0")
        }

        if (!cursor.isNullOrBlank()) {
            val parts = cursor.split(':')
            if (parts.size == 2) {
                val curSort = parts[0].toLongOrNull() ?: 0L
                val curId = parts[1].toLongOrNull() ?: 0L
                clauses.add("(CASE WHEN ${MediaStore.MediaColumns.DATE_TAKEN} > 0 THEN ${MediaStore.MediaColumns.DATE_TAKEN} ELSE ${MediaStore.MediaColumns.DATE_MODIFIED} * 1000 END < ? OR (CASE WHEN ${MediaStore.MediaColumns.DATE_TAKEN} > 0 THEN ${MediaStore.MediaColumns.DATE_TAKEN} ELSE ${MediaStore.MediaColumns.DATE_MODIFIED} * 1000 END = ? AND ${MediaStore.MediaColumns._ID} < ?))")
                args.add(curSort.toString())
                args.add(curSort.toString())
                args.add(curId.toString())
            }
        }

        val selection = clauses.joinToString(" AND ")
        val sortOrder = "(CASE WHEN ${MediaStore.MediaColumns.DATE_TAKEN} > 0 THEN ${MediaStore.MediaColumns.DATE_TAKEN} ELSE ${MediaStore.MediaColumns.DATE_MODIFIED} * 1000 END) DESC, ${MediaStore.MediaColumns._ID} DESC LIMIT ${limit + 1}"

        val items = mutableListOf<PhotoItem>()
        context.contentResolver.query(uri, baseProjection(), selection, args.toTypedArray(), sortOrder)?.use { c ->
            while (c.moveToNext()) {
                items.add(cursorToPhotoItem(c))
            }
        }

        val hasMore = items.size > limit
        if (hasMore) {
            items.removeAt(items.size - 1)
        }

        val nextCursor = if (hasMore && items.isNotEmpty()) {
            val last = items.last()
            "${last.sortMs}:${last.id}"
        } else {
            null
        }

        return PhotoIndexPage(
            items = items,
            nextCursor = nextCursor,
            hasMore = hasMore,
            serverTimeMs = System.currentTimeMillis()
        )
    }

    override fun loadThumbnail(id: Long, size: Int): ByteArray? {
        val clampedSize = size.coerceIn(128, 512)
        thumbSemaphore.acquire()
        try {
            val contentUri = ContentUris.withAppendedId(filesContentUri(), id)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                try {
                    val bmp = context.contentResolver.loadThumbnail(contentUri, Size(clampedSize, clampedSize), null)
                    val baos = ByteArrayOutputStream()
                    bmp.compress(Bitmap.CompressFormat.JPEG, 80, baos)
                    return baos.toByteArray()
                } catch (_: Exception) {
                }
            }

            val bitmap = try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    context.contentResolver.loadThumbnail(contentUri, Size(clampedSize, clampedSize), null)
                } else {
                    MediaStore.Images.Thumbnails.getThumbnail(context.contentResolver, id, MediaStore.Images.Thumbnails.MINI_KIND, null)
                }
            } catch (_: Exception) {
                null
            }

            if (bitmap != null) {
                val baos = ByteArrayOutputStream()
                bitmap.compress(Bitmap.CompressFormat.JPEG, 80, baos)
                return baos.toByteArray()
            }

            val mime = runCatching {
                context.contentResolver.query(contentUri, arrayOf(MediaStore.MediaColumns.MIME_TYPE), null, null, null)?.use { c ->
                    if (c.moveToFirst()) c.getString(0) else null
                }
            }.getOrNull()

            if (mime?.startsWith("video/") == true) {
                val retriever = MediaMetadataRetriever()
                try {
                    retriever.setDataSource(context, contentUri)
                    val frame = retriever.getFrameAtTime(0)
                    if (frame != null) {
                        val baos = ByteArrayOutputStream()
                        frame.compress(Bitmap.CompressFormat.JPEG, 80, baos)
                        return baos.toByteArray()
                    }
                } catch (_: Exception) {
                } finally {
                    runCatching { retriever.release() }
                }
            }

            return null
        } finally {
            thumbSemaphore.release()
        }
    }

    override fun loadThumbnailsBatch(ids: List<Long>, size: Int): Map<Long, Pair<Int, ByteArray?>> {
        val result = LinkedHashMap<Long, Pair<Int, ByteArray?>>()
        for (id in ids) {
            val thumb = loadThumbnail(id, size)
            if (thumb != null) {
                result[id] = 0 to thumb
            } else {
                val exists = runCatching {
                    val uri = ContentUris.withAppendedId(filesContentUri(), id)
                    context.contentResolver.query(uri, arrayOf(MediaStore.MediaColumns._ID), null, null, null)?.use {
                        it.moveToFirst()
                    } ?: false
                }.getOrDefault(false)

                if (exists) {
                    result[id] = 2 to null
                } else {
                    result[id] = 1 to null
                }
            }
        }
        return result
    }

    override fun openMedia(id: Long, offset: Long, length: Long?): MediaReadHandle {
        val uri = ContentUris.withAppendedId(filesContentUri(), id)
        val cursor = context.contentResolver.query(
            uri,
            arrayOf(MediaStore.MediaColumns.MIME_TYPE, MediaStore.MediaColumns.SIZE),
            null,
            null,
            null
        )
        var mimeType = "application/octet-stream"
        var totalSize = 0L
        cursor?.use {
            if (it.moveToFirst()) {
                mimeType = it.getString(0) ?: mimeType
                totalSize = it.getLong(1)
            }
        }

        val parcelFd = context.contentResolver.openFileDescriptor(uri, "r")
            ?: throw IOException("Could not open file descriptor for id $id")
        
        val fis = ParcelFileDescriptorInputStream(parcelFd)
        if (offset > 0L) {
            fis.skip(offset)
        }
        val readLength = if (length != null && length >= 0L) {
            length.coerceAtMost(totalSize - offset)
        } else {
            totalSize - offset
        }

        return MediaReadHandle(
            stream = fis,
            mimeType = mimeType,
            length = readLength,
            totalSize = totalSize
        )
    }

    private class ParcelFileDescriptorInputStream(
        private val pfd: android.os.ParcelFileDescriptor
    ) : InputStream() {
        private val inner = android.os.ParcelFileDescriptor.AutoCloseInputStream(pfd)
        override fun read(): Int = inner.read()
        override fun read(b: ByteArray, off: Int, len: Int): Int = inner.read(b, off, len)
        override fun skip(n: Long): Long = inner.skip(n)
        override fun available(): Int = inner.available()
        override fun close() {
            inner.close()
        }
    }

    private data class MutableAlbumData(
        val id: String,
        val name: String,
        var totalCount: Int = 0,
        var videosCount: Int = 0,
        var coverId: Long = 0L,
        var latestMs: Long = 0L
    )
}
