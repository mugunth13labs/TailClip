package com.mugunth13labs.tailclip.fs

import android.content.Context
import android.net.Uri
import android.provider.DocumentsContract
import android.webkit.MimeTypeMap
import java.io.Closeable
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.RandomAccessFile
import java.util.concurrent.ConcurrentHashMap

data class FsEntry(
    val name: String,
    val isDir: Boolean,
    val size: Long,
    val mtimeMs: Long
)

class FsException(
    val statusCode: Int,
    val errorCode: String,
    override val message: String
) : Exception(message)

class ReadHandle(
    val totalSize: Long,
    val offset: Long,
    val length: Long,
    val mimeType: String,
    val stream: InputStream,
    private val closeable: Closeable? = null
) : Closeable {
    override fun close() {
        runCatching { stream.close() }
        runCatching { closeable?.close() }
    }
}

/**
 * Read-only view of shares. Deliberately has NO create/write/rename/delete/mkdir methods:
 * a write to a read-only share cannot be expressed against this interface.
 */
interface ReadOnlyBackend {
    fun listShares(): List<ShareEntry>
    fun getShare(shareId: String): ShareEntry?
    fun list(shareId: String, segments: List<String>): List<FsEntry>
    fun stat(shareId: String, segments: List<String>): FsEntry
    fun openRead(shareId: String, segments: List<String>, offset: Long, length: Long?): ReadHandle
    fun invalidateShareCache(shareId: String) {}
    fun clearCache() {}
}

/**
 * Mutating operations. Only ever constructed for the built-in `tailclip` share.
 * There is intentionally no permanent `delete`: removal is [softDelete] into
 * `.tailclip-trash/<timestamp>/`; only [emptyTrash] (user-initiated from the app UI) frees space.
 */
interface WritableBackend : ReadOnlyBackend {
    fun write(
        shareId: String,
        segments: List<String>,
        input: InputStream,
        contentLength: Long,
        offset: Long?,
        truncate: Boolean
    ): Long
    fun mkdir(shareId: String, segments: List<String>)
    /** Moves the item (whole subtree, one operation) to trash. Returns the trash-relative path. */
    fun softDelete(shareId: String, segments: List<String>): String
    /** Never overwrites: throws 409 `already_exists` if the destination exists. */
    fun rename(shareId: String, fromSegments: List<String>, toSegments: List<String>)
    /** Permanently removes trash contents. Only callable from the app UI, never via the server. */
    fun emptyTrash(shareId: String): Int
}

const val TRASH_DIR_NAME = ".tailclip-trash"

/** Remembers paths already backed up/created this session so ranged writes back up only once. */
internal class TouchedPaths(private val cap: Int = 2000) {
    private val set = object : LinkedHashMap<String, Boolean>(16, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Boolean>?): Boolean =
            size > cap
    }
    @Synchronized fun contains(key: String): Boolean = set.containsKey(key)
    @Synchronized fun add(key: String) { set[key] = true }
}

internal fun newTrashStamp(): String {
    val fmt = java.text.SimpleDateFormat("yyyyMMdd-HHmmss-SSS", java.util.Locale.US)
    fmt.timeZone = java.util.TimeZone.getTimeZone("UTC")
    return fmt.format(java.util.Date())
}

internal fun requireTailclipShare(shareId: String) {
    if (shareId != ShareConfigStore.TAILCLIP_ID) {
        throw FsException(403, "read_only", "Share '$shareId' is read-only")
    }
}

class SafShareStore(
    private val backend: ReadOnlyBackend,
    private val writableBackend: WritableBackend? = backend as? WritableBackend,
    private val cacheTtlMs: Long = DEFAULT_CACHE_TTL_MS,
    private val clockMs: () -> Long = { System.currentTimeMillis() }
) {
    private data class CachedListing(
        val entries: List<FsEntry>,
        val entriesByName: Map<String, FsEntry>,
        val expiresAtMs: Long
    )

    private val listCache = ConcurrentHashMap<String, CachedListing>()

    fun listShares(): List<ShareEntry> = backend.listShares().filter { it.isActive }

    fun list(shareId: String, rawPath: String?): List<FsEntry> {
        val share = requireActiveShare(shareId)
        val segments = normalizePath(rawPath)
        guardTrash(share, segments)
        val cacheKey = "${share.id}:${segments.joinToString("/")}"
        val now = clockMs()
        val cached = listCache[cacheKey]
        if (cached != null && now < cached.expiresAtMs) {
            return cached.entries
        }
        val entries = backend.list(share.id, segments).let { all ->
            if (share.id == ShareConfigStore.TAILCLIP_ID && segments.isEmpty()) {
                all.filter { it.name != TRASH_DIR_NAME }
            } else all
        }
        val entriesByName = HashMap<String, FsEntry>(entries.size)
        for (entry in entries) {
            entriesByName[entry.name] = entry
        }
        listCache[cacheKey] = CachedListing(entries, entriesByName, now + cacheTtlMs)
        return entries
    }

    fun stat(shareId: String, rawPath: String?): FsEntry {
        val share = requireActiveShare(shareId)
        val segments = normalizePath(rawPath)
        guardTrash(share, segments)
        if (segments.isNotEmpty()) {
            val parentSegments = segments.dropLast(1)
            val targetName = segments.last()
            val parentCacheKey = "${share.id}:${parentSegments.joinToString("/")}"
            val now = clockMs()
            val cachedParent = listCache[parentCacheKey]
            if (cachedParent != null && now < cachedParent.expiresAtMs) {
                return cachedParent.entriesByName[targetName]
                    ?: throw FsException(404, "not_found", "Path not found: $targetName")
            }
        }
        return backend.stat(share.id, segments)
    }

    fun openRead(shareId: String, rawPath: String?, offset: Long = 0L, length: Long? = null): ReadHandle {
        val share = requireActiveShare(shareId)
        val segments = normalizePath(rawPath)
        if (segments.isEmpty()) {
            throw FsException(400, "is_directory", "Cannot read a directory")
        }
        guardTrash(share, segments)
        if (offset < 0L || (length != null && length < 0L)) {
            throw FsException(416, "invalid_range", "Invalid read range")
        }
        return backend.openRead(share.id, segments, offset, length)
    }

    fun write(
        shareId: String,
        rawPath: String?,
        input: InputStream,
        contentLength: Long,
        offset: Long? = null,
        truncate: Boolean = false
    ): Long {
        val share = requireActiveShare(shareId)
        val writable = requireWritable(share)
        val segments = normalizePath(rawPath)
        if (segments.isEmpty()) {
            throw FsException(400, "invalid_path", "Cannot write to share root")
        }
        guardTrash(share, segments)
        if (offset != null && offset < 0L) {
            throw FsException(400, "invalid_offset", "Write offset must be non-negative")
        }
        try {
            return writable.write(share.id, segments, input, contentLength, offset, truncate)
        } finally {
            invalidateShareCache(share.id)
        }
    }

    fun mkdir(shareId: String, rawPath: String?) {
        val share = requireActiveShare(shareId)
        val writable = requireWritable(share)
        val segments = normalizePath(rawPath)
        if (segments.isEmpty()) {
            throw FsException(400, "invalid_path", "Cannot create share root")
        }
        guardTrash(share, segments)
        try {
            writable.mkdir(share.id, segments)
        } finally {
            invalidateShareCache(share.id)
        }
    }

    /** Soft delete: moves to `.tailclip-trash/<timestamp>/...`. Returns the trash-relative path. */
    fun softDelete(shareId: String, rawPath: String?): String {
        val share = requireActiveShare(shareId)
        val writable = requireWritable(share)
        val segments = normalizePath(rawPath)
        if (segments.isEmpty()) {
            throw FsException(400, "invalid_path", "Cannot delete share root")
        }
        guardTrash(share, segments)
        try {
            return writable.softDelete(share.id, segments)
        } finally {
            invalidateShareCache(share.id)
        }
    }

    fun rename(shareId: String, rawFrom: String?, rawTo: String?) {
        val share = requireActiveShare(shareId)
        val writable = requireWritable(share)
        val fromSegments = normalizePath(rawFrom)
        val toSegments = normalizePath(rawTo)
        if (fromSegments.isEmpty() || toSegments.isEmpty()) {
            throw FsException(400, "invalid_path", "Rename source and destination must not be share root")
        }
        guardTrash(share, fromSegments)
        guardTrash(share, toSegments)
        try {
            writable.rename(share.id, fromSegments, toSegments)
        } finally {
            invalidateShareCache(share.id)
        }
    }

    /** App-UI only (not exposed over HTTP). Permanently empties the tailclip trash. */
    fun emptyTrash(): Int {
        val share = requireActiveShare(ShareConfigStore.TAILCLIP_ID)
        val writable = requireWritable(share)
        try {
            return writable.emptyTrash(share.id)
        } finally {
            invalidateShareCache(share.id)
        }
    }

    fun invalidateShareCache(shareId: String) {
        val prefix = "$shareId:"
        val keys = listCache.keys
        for (key in keys) {
            if (key.startsWith(prefix)) {
                listCache.remove(key)
            }
        }
        backend.invalidateShareCache(shareId)
        if (writableBackend !== backend) {
            writableBackend?.invalidateShareCache(shareId)
        }
    }

    fun clearCache() {
        listCache.clear()
        backend.clearCache()
        if (writableBackend !== backend) {
            writableBackend?.clearCache()
        }
    }

    /**
     * Resolves the [WritableBackend] for [shareId], or throws 403 `read_only` if the share
     * is not writable (only `tailclip` in RW mode on a [WritableBackend] is ever writable).
     */
    fun requireWritableShare(shareId: String): WritableBackend {
        val share = requireActiveShare(shareId)
        return requireWritable(share)
    }

    private fun requireActiveShare(shareId: String): ShareEntry {
        val cleanId = shareId.trim()
        if (cleanId.isEmpty() || !ShareConfigStore.SHARE_ID_REGEX.matches(cleanId)) {
            throw FsException(400, "invalid_share", "Invalid share id")
        }
        val share = backend.getShare(cleanId)
        if (share == null || !share.isActive) {
            throw FsException(404, "not_found", "Share not found: $cleanId")
        }
        return share
    }

    /** Only `tailclip` in RW mode on a [WritableBackend] is ever writable, whatever the config says. */
    private fun requireWritable(share: ShareEntry): WritableBackend {
        if (share.id != ShareConfigStore.TAILCLIP_ID || share.mode != ShareMode.RW) {
            throw FsException(403, "read_only", "Share '${share.id}' is read-only")
        }
        return writableBackend
            ?: throw FsException(403, "read_only", "Share '${share.id}' is read-only")
    }

    /** The trash directory is invisible: it does not exist as far as clients are concerned. */
    private fun guardTrash(share: ShareEntry, segments: List<String>) {
        if (share.id == ShareConfigStore.TAILCLIP_ID && segments.firstOrNull() == TRASH_DIR_NAME) {
            throw FsException(404, "not_found", "Path not found")
        }
    }

    companion object {
        const val DEFAULT_CACHE_TTL_MS = 15_000L

        /**
         * Normalizes and jails a relative POSIX path inside a share.
         * `""` maps to share root (`emptyList()`).
         * Rejects absolute paths (leading `/`), `..`, `.`, backslashes `\`, NUL bytes, and `//`.
         */
        fun normalizePath(rawPath: String?): List<String> {
            if (rawPath.isNullOrEmpty()) {
                return emptyList()
            }
            if (rawPath.startsWith("/")) {
                throw FsException(400, "invalid_path", "Absolute paths are not allowed")
            }
            if (rawPath.indexOf('\u0000') >= 0 || rawPath.indexOf('\\') >= 0) {
                throw FsException(400, "invalid_path", "Path contains forbidden characters")
            }
            if (rawPath.contains("//")) {
                throw FsException(400, "invalid_path", "Path contains empty segments")
            }
            val stripped = rawPath.removeSuffix("/")
            if (stripped.isEmpty()) {
                return emptyList()
            }
            val parts = stripped.split('/')
            val out = ArrayList<String>(parts.size)
            for (segment in parts) {
                if (segment.isEmpty() || segment == "." || segment == "..") {
                    throw FsException(400, "invalid_path", "Path traversal is not allowed")
                }
                out.add(segment)
            }
            return out
        }

        fun guessMimeType(filename: String): String {
            val ext = filename.substringAfterLast('.', "").lowercase()
            if (ext.isEmpty()) return "application/octet-stream"
            return when (ext) {
                "txt", "log", "md", "csv" -> "text/plain"
                "json" -> "application/json"
                "jpg", "jpeg" -> "image/jpeg"
                "png" -> "image/png"
                "webp" -> "image/webp"
                "gif" -> "image/gif"
                "heic" -> "image/heic"
                "mp4" -> "video/mp4"
                "mov" -> "video/quicktime"
                "mp3" -> "audio/mpeg"
                "pdf" -> "application/pdf"
                "zip" -> "application/zip"
                else -> runCatching {
                    MimeTypeMap.getSingleton()?.getMimeTypeFromExtension(ext)
                }.getOrNull() ?: "application/octet-stream"
            }
        }
    }
}

/**
 * Local filesystem [ShareBackend] used by JVM unit tests to verify path jailing,
 * read-only enforcement, random-access byte ranges, and CRUD operations without Android SAF.
 */
class FileShareBackend(
    shares: List<Pair<ShareEntry, File>>
) : WritableBackend {

    private val touched = TouchedPaths()
    private val shareMap: LinkedHashMap<String, Pair<ShareEntry, File>> = LinkedHashMap()

    init {
        for ((entry, dir) in shares) {
            shareMap[entry.id] = entry to dir.canonicalFile
        }
    }

    override fun listShares(): List<ShareEntry> = shareMap.values.map { it.first }

    override fun getShare(shareId: String): ShareEntry? = shareMap[shareId]?.first

    override fun list(shareId: String, segments: List<String>): List<FsEntry> {
        val target = resolveJailedFile(shareId, segments)
        if (!target.exists()) {
            throw FsException(404, "not_found", "Directory not found")
        }
        if (!target.isDirectory) {
            throw FsException(400, "not_directory", "Path is not a directory")
        }
        val children = target.listFiles() ?: emptyArray()
        return children
            .sortedBy { it.name }
            .map { child ->
                FsEntry(
                    name = child.name,
                    isDir = child.isDirectory,
                    size = if (child.isDirectory) 0L else child.length(),
                    mtimeMs = child.lastModified()
                )
            }
    }

    override fun stat(shareId: String, segments: List<String>): FsEntry {
        val pair = shareMap[shareId] ?: throw FsException(404, "not_found", "Share not found")
        val target = resolveJailedFile(shareId, segments)
        if (!target.exists()) {
            throw FsException(404, "not_found", "Path not found")
        }
        val name = if (segments.isEmpty()) pair.first.name else target.name
        return FsEntry(
            name = name,
            isDir = target.isDirectory,
            size = if (target.isDirectory) 0L else target.length(),
            mtimeMs = target.lastModified()
        )
    }

    override fun openRead(
        shareId: String,
        segments: List<String>,
        offset: Long,
        length: Long?
    ): ReadHandle {
        val target = resolveJailedFile(shareId, segments)
        if (!target.exists()) {
            throw FsException(404, "not_found", "File not found")
        }
        if (target.isDirectory) {
            throw FsException(400, "is_directory", "Path is a directory")
        }
        val totalSize = target.length()
        if (totalSize == 0L) {
            if (offset > 0L) {
                throw FsException(416, "range_not_satisfiable", "Offset beyond EOF")
            }
            return ReadHandle(
                totalSize = 0L,
                offset = 0L,
                length = 0L,
                mimeType = SafShareStore.guessMimeType(target.name),
                stream = ByteArray(0).inputStream()
            )
        }
        if (offset >= totalSize) {
            throw FsException(416, "range_not_satisfiable", "Offset beyond EOF")
        }
        val maxAvail = totalSize - offset
        val actualLength = if (length == null) maxAvail else length.coerceAtMost(maxAvail)
        val raf = RandomAccessFile(target, "r")
        raf.seek(offset)
        val boundedStream = BoundedRafInputStream(raf, actualLength)
        return ReadHandle(
            totalSize = totalSize,
            offset = offset,
            length = actualLength,
            mimeType = SafShareStore.guessMimeType(target.name),
            stream = boundedStream,
            closeable = raf
        )
    }

    override fun write(
        shareId: String,
        segments: List<String>,
        input: InputStream,
        contentLength: Long,
        offset: Long?,
        truncate: Boolean
    ): Long {
        requireTailclipShare(shareId)
        val target = resolveJailedFile(shareId, segments)
        val parent = target.parentFile
        if (parent == null || !parent.exists() || !parent.isDirectory) {
            throw FsException(404, "not_found", "Parent directory not found")
        }
        if (target.exists() && target.isDirectory) {
            throw FsException(400, "is_directory", "Cannot write to a directory")
        }
        // Overwrite protection: keep the previous version in trash before touching it.
        val touchKey = "$shareId:${segments.joinToString("/")}"
        if (target.exists()) {
            if (offset == null) {
                moveToTrash(shareId, target, segments)
            } else if (!touched.contains(touchKey)) {
                copyToTrash(shareId, target, segments)
            }
        }
        touched.add(touchKey)

        val buffer = ByteArray(65_536)
        if (offset == null) {
            FileOutputStream(target, false).use { out ->
                copyExact(input, out, contentLength, buffer)
                out.flush()
            }
            return target.length()
        }

        RandomAccessFile(target, "rw").use { raf ->
            raf.seek(offset)
            var remaining = contentLength
            while (remaining > 0L) {
                val toRead = remaining.coerceAtMost(buffer.size.toLong()).toInt()
                val read = input.read(buffer, 0, toRead)
                if (read <= 0) {
                    throw IOException("Unexpected EOF while reading request body")
                }
                raf.write(buffer, 0, read)
                remaining -= read
            }
            if (truncate) {
                raf.setLength(offset + contentLength)
            }
            return raf.length()
        }
    }

    override fun mkdir(shareId: String, segments: List<String>) {
        requireTailclipShare(shareId)
        val target = resolveJailedFile(shareId, segments)
        val parent = target.parentFile
        if (parent == null || !parent.exists() || !parent.isDirectory) {
            throw FsException(404, "not_found", "Parent directory not found")
        }
        if (target.exists()) {
            if (target.isDirectory) return
            throw FsException(409, "already_exists", "A file already exists at path")
        }
        if (!target.mkdir()) {
            throw FsException(500, "io_error", "Failed to create directory")
        }
    }

    override fun softDelete(shareId: String, segments: List<String>): String {
        requireTailclipShare(shareId)
        val target = resolveJailedFile(shareId, segments)
        if (!target.exists()) {
            throw FsException(404, "not_found", "Path not found")
        }
        return moveToTrash(shareId, target, segments)
    }

    override fun emptyTrash(shareId: String): Int {
        requireTailclipShare(shareId)
        val trash = File(shareMap[shareId]?.second ?: return 0, TRASH_DIR_NAME)
        if (!trash.exists()) return 0
        val count = trash.list()?.size ?: 0
        trash.deleteRecursively()
        return count
    }

    override fun rename(shareId: String, fromSegments: List<String>, toSegments: List<String>) {
        requireTailclipShare(shareId)
        val fromFile = resolveJailedFile(shareId, fromSegments)
        val toFile = resolveJailedFile(shareId, toSegments)
        if (!fromFile.exists()) {
            throw FsException(404, "not_found", "Source path not found")
        }
        val toParent = toFile.parentFile
        if (toParent == null || !toParent.exists() || !toParent.isDirectory) {
            throw FsException(404, "not_found", "Destination parent directory not found")
        }
        if (fromFile.canonicalFile == toFile.canonicalFile) return
        if (toFile.exists()) {
            throw FsException(409, "already_exists", "Destination already exists")
        }
        if (fromFile.isDirectory &&
            toFile.canonicalFile.toPath().startsWith(fromFile.canonicalFile.toPath())
        ) {
            throw FsException(400, "invalid_path", "Cannot move a directory into itself")
        }
        if (!fromFile.renameTo(toFile)) {
            throw FsException(500, "io_error", "Failed to rename path")
        }
    }

    private fun trashDestination(shareId: String, segments: List<String>): File {
        val root = shareMap[shareId]!!.second
        val trashRoot = File(root, TRASH_DIR_NAME)
        val stamp = newTrashStamp()
        var dir = File(trashRoot, stamp)
        var n = 1
        while (dir.exists()) dir = File(trashRoot, "$stamp-${n++}")
        val dest = File(dir, segments.joinToString("/"))
        dest.parentFile?.mkdirs()
        return dest
    }

    private fun trashRelative(shareId: String, dest: File): String {
        val root = shareMap[shareId]!!.second
        return root.toPath().relativize(dest.toPath()).joinToString("/")
    }

    private fun moveToTrash(shareId: String, target: File, segments: List<String>): String {
        val dest = trashDestination(shareId, segments)
        try {
            java.nio.file.Files.move(target.toPath(), dest.toPath())
        } catch (e: IOException) {
            throw FsException(500, "io_error", "Failed to move to trash")
        }
        return trashRelative(shareId, dest)
    }

    private fun copyToTrash(shareId: String, target: File, segments: List<String>): String {
        val dest = trashDestination(shareId, segments)
        try {
            java.nio.file.Files.copy(target.toPath(), dest.toPath())
        } catch (e: IOException) {
            throw FsException(500, "io_error", "Failed to back up previous version")
        }
        return trashRelative(shareId, dest)
    }

    private fun resolveJailedFile(shareId: String, segments: List<String>): File {
        val rootDir = shareMap[shareId]?.second
            ?: throw FsException(404, "not_found", "Share not found")
        val canonicalRoot = rootDir.canonicalFile.toPath()
        var current = rootDir
        for (segment in segments) {
            current = File(current, segment)
            val currentPath = current.toPath()
            if (java.nio.file.Files.isSymbolicLink(currentPath)) {
                val linkTarget = java.nio.file.Files.readSymbolicLink(currentPath)
                val resolved = currentPath.parent.resolve(linkTarget).normalize()
                if (!resolved.startsWith(canonicalRoot)) {
                    throw FsException(400, "invalid_path", "Path escapes share root")
                }
            }
        }
        val canonicalTarget = current.canonicalFile.toPath()
        if (!canonicalTarget.startsWith(canonicalRoot)) {
            throw FsException(400, "invalid_path", "Path escapes share root")
        }
        return current
    }

    private fun copyExact(
        input: InputStream,
        out: FileOutputStream,
        contentLength: Long,
        buffer: ByteArray
    ) {
        var remaining = contentLength
        while (remaining > 0L) {
            val toRead = remaining.coerceAtMost(buffer.size.toLong()).toInt()
            val read = input.read(buffer, 0, toRead)
            if (read <= 0) {
                throw IOException("Unexpected EOF while reading request body")
            }
            out.write(buffer, 0, read)
            remaining -= read
        }
    }

    private class BoundedRafInputStream(
        private val raf: RandomAccessFile,
        private var remaining: Long
    ) : InputStream() {
        override fun read(): Int {
            if (remaining <= 0L) return -1
            val value = raf.read()
            if (value >= 0) remaining--
            return value
        }

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            if (remaining <= 0L) return -1
            val toRead = len.toLong().coerceAtMost(remaining).toInt()
            val count = raf.read(b, off, toRead)
            if (count > 0) remaining -= count
            return count
        }
    }
}

/**
 * Production Android SAF [ReadOnlyBackend] backed by [DocumentsContract] and [android.content.ContentResolver].
 * Deliberately has NO write, mkdir, delete, or rename methods — non-tailclip shares only ever see this class.
 * Requires zero storage permissions beyond user-granted `ACTION_OPEN_DOCUMENT_TREE` persistable URIs.
 */
open class SafReadOnlyBackend(
    protected val context: Context,
    protected val sharesProvider: () -> List<ShareEntry>
) : ReadOnlyBackend {

    protected val resolver = context.applicationContext.contentResolver
    private val dirCacheTtlMs: Long = DIR_NODE_CACHE_TTL_MS
    private val clockMs: () -> Long = { System.currentTimeMillis() }

    protected data class DocNode(
        val docId: String,
        val name: String,
        val mimeType: String,
        val isDir: Boolean,
        val size: Long,
        val mtimeMs: Long
    )

    private data class CachedDirNodes(
        val nodesByName: Map<String, DocNode>,
        val expiresAtMs: Long
    )

    private data class CachedRootNode(
        val node: DocNode,
        val expiresAtMs: Long
    )

    private val dirNodeCache = ConcurrentHashMap<String, CachedDirNodes>()
    private val rootNodeCache = ConcurrentHashMap<String, CachedRootNode>()

    override fun listShares(): List<ShareEntry> = sharesProvider()

    override fun getShare(shareId: String): ShareEntry? =
        sharesProvider().firstOrNull { it.id == shareId }

    override fun invalidateShareCache(shareId: String) {
        val prefix = "$shareId:"
        for (key in dirNodeCache.keys) {
            if (key.startsWith(prefix)) {
                dirNodeCache.remove(key)
            }
        }
        rootNodeCache.remove(shareId)
    }

    override fun clearCache() {
        dirNodeCache.clear()
        rootNodeCache.clear()
    }

    override fun list(shareId: String, segments: List<String>): List<FsEntry> {
        val (treeUri, node) = resolveNode(shareId, segments)
        if (!node.isDir) {
            throw FsException(400, "not_directory", "Path is not a directory")
        }
        return getDirChildrenMap(shareId, segments, treeUri, node.docId)
            .values
            .sortedBy { it.name }
            .map { child ->
                FsEntry(
                    name = child.name,
                    isDir = child.isDir,
                    size = if (child.isDir) 0L else child.size,
                    mtimeMs = child.mtimeMs
                )
            }
    }

    override fun stat(shareId: String, segments: List<String>): FsEntry {
        val share = getShare(shareId) ?: throw FsException(404, "not_found", "Share not found")
        val (_, node) = resolveNode(shareId, segments)
        return FsEntry(
            name = if (segments.isEmpty()) share.name else node.name,
            isDir = node.isDir,
            size = if (node.isDir) 0L else node.size,
            mtimeMs = node.mtimeMs
        )
    }

    override fun openRead(
        shareId: String,
        segments: List<String>,
        offset: Long,
        length: Long?
    ): ReadHandle {
        val (treeUri, node) = resolveNode(shareId, segments)
        if (node.isDir) {
            throw FsException(400, "is_directory", "Cannot read a directory")
        }
        val docUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, node.docId)
        val pfd = resolver.openFileDescriptor(docUri, "r")
        if (pfd != null) {
            val totalSize = pfd.statSize.takeIf { it >= 0L } ?: node.size.coerceAtLeast(0L)
            if (totalSize == 0L) {
                pfd.close()
                if (offset > 0L) {
                    throw FsException(416, "range_not_satisfiable", "Offset beyond EOF")
                }
                return ReadHandle(
                    totalSize = 0L,
                    offset = 0L,
                    length = 0L,
                    mimeType = node.mimeType.ifBlank { SafShareStore.guessMimeType(node.name) },
                    stream = ByteArray(0).inputStream()
                )
            }
            if (offset >= totalSize) {
                pfd.close()
                throw FsException(416, "range_not_satisfiable", "Offset beyond EOF")
            }
            val maxAvail = totalSize - offset
            val actualLength = if (length == null) maxAvail else length.coerceAtMost(maxAvail)
            val fis = FileInputStream(pfd.fileDescriptor)
            if (offset > 0L) {
                fis.channel.position(offset)
            }
            val bounded = BoundedInputStream(fis, actualLength)
            return ReadHandle(
                totalSize = totalSize,
                offset = offset,
                length = actualLength,
                mimeType = node.mimeType.ifBlank { SafShareStore.guessMimeType(node.name) },
                stream = bounded,
                closeable = Closeable {
                    runCatching { fis.close() }
                    runCatching { pfd.close() }
                }
            )
        }

        // Fallback if provider does not support ParcelFileDescriptor
        val totalSize = node.size.coerceAtLeast(0L)
        if (totalSize > 0L && offset >= totalSize) {
            throw FsException(416, "range_not_satisfiable", "Offset beyond EOF")
        }
        val raw = resolver.openInputStream(docUri)
            ?: throw FsException(500, "io_error", "Unable to open document stream")
        var toSkip = offset
        while (toSkip > 0L) {
            val skipped = raw.skip(toSkip)
            if (skipped <= 0L) {
                if (raw.read() < 0) break
                toSkip--
            } else {
                toSkip -= skipped
            }
        }
        val maxAvail = (totalSize - offset).coerceAtLeast(0L)
        val actualLength = if (length == null) maxAvail else length.coerceAtMost(maxAvail)
        return ReadHandle(
            totalSize = totalSize,
            offset = offset,
            length = actualLength,
            mimeType = node.mimeType.ifBlank { SafShareStore.guessMimeType(node.name) },
            stream = BoundedInputStream(raw, actualLength),
            closeable = raw
        )
    }

    protected fun resolveNode(shareId: String, segments: List<String>): Pair<Uri, DocNode> {
        val share = getShare(shareId) ?: throw FsException(404, "not_found", "Share not found")
        val treeUri = Uri.parse(share.treeUri)
        val rootDocId = DocumentsContract.getTreeDocumentId(treeUri)
        var current = resolveRootNode(share, treeUri, rootDocId)
        for (i in segments.indices) {
            if (!current.isDir) {
                throw FsException(404, "not_found", "Path segment parent is not a directory")
            }
            val segment = segments[i]
            val dirSegments = if (i == 0) emptyList() else segments.subList(0, i)
            val childrenMap = getDirChildrenMap(shareId, dirSegments, treeUri, current.docId)
            current = childrenMap[segment]
                ?: throw FsException(404, "not_found", "Path not found: $segment")
        }
        return treeUri to current
    }

    private fun resolveRootNode(share: ShareEntry, treeUri: Uri, rootDocId: String): DocNode {
        val now = clockMs()
        val cached = rootNodeCache[share.id]
        if (cached != null && now < cached.expiresAtMs && cached.node.docId == rootDocId) {
            return cached.node
        }
        val root = querySingleDocument(treeUri, rootDocId)
            ?: DocNode(
                docId = rootDocId,
                name = share.name,
                mimeType = DocumentsContract.Document.MIME_TYPE_DIR,
                isDir = true,
                size = 0L,
                mtimeMs = 0L
            )
        rootNodeCache[share.id] = CachedRootNode(root, now + dirCacheTtlMs)
        return root
    }

    protected fun getDirChildrenMap(
        shareId: String,
        dirSegments: List<String>,
        treeUri: Uri,
        parentDocId: String
    ): Map<String, DocNode> {
        val key = dirCacheKey(shareId, dirSegments)
        val now = clockMs()
        val cached = dirNodeCache[key]
        if (cached != null && now < cached.expiresAtMs) {
            return cached.nodesByName
        }
        val children = queryChildren(treeUri, parentDocId)
        val map = HashMap<String, DocNode>(children.size)
        for (child in children) {
            map[child.name] = child
        }
        dirNodeCache[key] = CachedDirNodes(map, now + dirCacheTtlMs)
        return map
    }

    private fun dirCacheKey(shareId: String, dirSegments: List<String>): String =
        "$shareId:${dirSegments.joinToString("/")}"

    protected fun querySingleDocument(treeUri: Uri, docId: String): DocNode? {
        val docUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, docId)
        return resolver.query(docUri, PROJECTION, null, null, null)?.use { cursor ->
            if (!cursor.moveToFirst()) return null
            readDocNode(cursor)
        }
    }

    protected fun queryDocumentSize(docUri: Uri): Long? {
        return resolver.query(
            docUri,
            arrayOf(DocumentsContract.Document.COLUMN_SIZE),
            null,
            null,
            null
        )?.use { cursor ->
            if (cursor.moveToFirst() && !cursor.isNull(0)) cursor.getLong(0) else null
        }
    }

    protected fun queryChildren(treeUri: Uri, parentDocId: String): List<DocNode> {
        val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, parentDocId)
        val out = ArrayList<DocNode>()
        resolver.query(childrenUri, PROJECTION, null, null, null)?.use { cursor ->
            while (cursor.moveToNext()) {
                readDocNode(cursor)?.let { out.add(it) }
            }
        }
        return out
    }

    private fun readDocNode(cursor: android.database.Cursor): DocNode? {
        val idIdx = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_DOCUMENT_ID)
        val nameIdx = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_DISPLAY_NAME)
        val mimeIdx = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_MIME_TYPE)
        val sizeIdx = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_SIZE)
        val mtimeIdx = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_LAST_MODIFIED)

        if (idIdx < 0 || cursor.isNull(idIdx)) return null
        val docId = cursor.getString(idIdx) ?: return null
        val name = if (nameIdx >= 0 && !cursor.isNull(nameIdx)) cursor.getString(nameIdx).orEmpty() else docId
        val mime = if (mimeIdx >= 0 && !cursor.isNull(mimeIdx)) cursor.getString(mimeIdx).orEmpty() else ""
        val size = if (sizeIdx >= 0 && !cursor.isNull(sizeIdx)) cursor.getLong(sizeIdx) else 0L
        val mtime = if (mtimeIdx >= 0 && !cursor.isNull(mtimeIdx)) cursor.getLong(mtimeIdx) else 0L
        val isDir = mime == DocumentsContract.Document.MIME_TYPE_DIR
        return DocNode(
            docId = docId,
            name = name,
            mimeType = mime,
            isDir = isDir,
            size = size,
            mtimeMs = mtime
        )
    }

    private class BoundedInputStream(
        private val delegate: InputStream,
        private var remaining: Long
    ) : InputStream() {
        override fun read(): Int {
            if (remaining <= 0L) return -1
            val v = delegate.read()
            if (v >= 0) remaining--
            return v
        }

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            if (remaining <= 0L) return -1
            val toRead = len.toLong().coerceAtMost(remaining).toInt()
            val count = delegate.read(b, off, toRead)
            if (count > 0) remaining -= count
            return count
        }
    }

    companion object {
        const val DIR_NODE_CACHE_TTL_MS = 15_000L

        private val PROJECTION = arrayOf(
            DocumentsContract.Document.COLUMN_DOCUMENT_ID,
            DocumentsContract.Document.COLUMN_DISPLAY_NAME,
            DocumentsContract.Document.COLUMN_MIME_TYPE,
            DocumentsContract.Document.COLUMN_SIZE,
            DocumentsContract.Document.COLUMN_LAST_MODIFIED
        )
    }
}

/**
 * Production Android SAF [WritableBackend], constructed ONLY for the built-in `tailclip` share.
 * Enforces soft delete (moves whole item into `.tailclip-trash/<timestamp>/...`), overwrite backup,
 * no-clobber rename (409), and no recursive delete.
 */
class SafTailclipWritableBackend(
    context: Context,
    sharesProvider: () -> List<ShareEntry>
) : SafReadOnlyBackend(context, sharesProvider), WritableBackend {

    private val touched = TouchedPaths()

    override fun write(
        shareId: String,
        segments: List<String>,
        input: InputStream,
        contentLength: Long,
        offset: Long?,
        truncate: Boolean
    ): Long {
        requireTailclipShare(shareId)
        val parentSegments = segments.dropLast(1)
        val targetName = segments.last()
        val (treeUri, parentNode) = resolveNode(shareId, parentSegments)
        if (!parentNode.isDir) {
            throw FsException(400, "not_directory", "Parent path is not a directory")
        }

        val existing = getDirChildrenMap(shareId, parentSegments, treeUri, parentNode.docId)[targetName]
        if (existing != null && existing.isDir) {
            throw FsException(400, "is_directory", "Cannot write to a directory")
        }

        val rootDocId = DocumentsContract.getTreeDocumentId(treeUri)
        val touchKey = "$shareId:${segments.joinToString("/")}"

        try {
            // Overwrite protection: preserve previous version in trash before modifying.
            var reuseExisting = existing
            if (existing != null) {
                if (offset == null) {
                    moveNodeToTrash(treeUri, rootDocId, parentNode.docId, existing, segments)
                    reuseExisting = null
                } else if (!touched.contains(touchKey)) {
                    copyNodeToTrash(treeUri, rootDocId, existing, segments)
                }
            }
            touched.add(touchKey)

            val docUri = if (reuseExisting != null) {
                DocumentsContract.buildDocumentUriUsingTree(treeUri, reuseExisting.docId)
            } else {
                val parentDocUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, parentNode.docId)
                val mime = SafShareStore.guessMimeType(targetName)
                DocumentsContract.createDocument(resolver, parentDocUri, mime, targetName)
                    ?: throw FsException(500, "io_error", "Failed to create document: $targetName")
            }

            val buffer = ByteArray(65_536)
            if (offset == null) {
                val out = resolver.openOutputStream(docUri, "wt")
                    ?: resolver.openOutputStream(docUri, "w")
                    ?: throw FsException(500, "io_error", "Unable to open document for writing")
                out.use { stream ->
                    var remaining = contentLength
                    while (remaining > 0L) {
                        val toRead = remaining.coerceAtMost(buffer.size.toLong()).toInt()
                        val read = input.read(buffer, 0, toRead)
                        if (read <= 0) throw IOException("Unexpected EOF while reading request body")
                        stream.write(buffer, 0, read)
                        remaining -= read
                    }
                    stream.flush()
                }
                return queryDocumentSize(docUri) ?: contentLength
            }

            val pfd = resolver.openFileDescriptor(docUri, "rw")
                ?: throw FsException(500, "io_error", "Provider does not support random-access write")
            pfd.use { fd ->
                FileOutputStream(fd.fileDescriptor).use { fos ->
                    val channel = fos.channel
                    channel.position(offset)
                    var remaining = contentLength
                    while (remaining > 0L) {
                        val toRead = remaining.coerceAtMost(buffer.size.toLong()).toInt()
                        val read = input.read(buffer, 0, toRead)
                        if (read <= 0) throw IOException("Unexpected EOF while reading request body")
                        fos.write(buffer, 0, read)
                        remaining -= read
                    }
                    if (truncate) {
                        channel.truncate(offset + contentLength)
                    }
                    fos.flush()
                    return channel.size()
                }
            }
        } finally {
            invalidateShareCache(shareId)
        }
    }

    override fun mkdir(shareId: String, segments: List<String>) {
        requireTailclipShare(shareId)
        val parentSegments = segments.dropLast(1)
        val dirName = segments.last()
        val (treeUri, parentNode) = resolveNode(shareId, parentSegments)
        if (!parentNode.isDir) {
            throw FsException(400, "not_directory", "Parent path is not a directory")
        }
        val existing = getDirChildrenMap(shareId, parentSegments, treeUri, parentNode.docId)[dirName]
        if (existing != null) {
            if (existing.isDir) return
            throw FsException(409, "already_exists", "A file already exists at path")
        }
        val parentDocUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, parentNode.docId)
        try {
            DocumentsContract.createDocument(
                resolver,
                parentDocUri,
                DocumentsContract.Document.MIME_TYPE_DIR,
                dirName
            ) ?: throw FsException(500, "io_error", "Failed to create directory: $dirName")
        } finally {
            invalidateShareCache(shareId)
        }
    }

    override fun softDelete(shareId: String, segments: List<String>): String {
        requireTailclipShare(shareId)
        val parentSegments = segments.dropLast(1)
        val (treeUri, targetNode) = resolveNode(shareId, segments)
        val (_, parentNode) = resolveNode(shareId, parentSegments)
        val rootDocId = DocumentsContract.getTreeDocumentId(treeUri)
        try {
            return moveNodeToTrash(treeUri, rootDocId, parentNode.docId, targetNode, segments)
        } finally {
            invalidateShareCache(shareId)
        }
    }

    override fun rename(shareId: String, fromSegments: List<String>, toSegments: List<String>) {
        requireTailclipShare(shareId)
        val fromParentSegs = fromSegments.dropLast(1)
        val toParentSegs = toSegments.dropLast(1)
        val fromName = fromSegments.last()
        val toName = toSegments.last()

        val (treeUri, fromNode) = resolveNode(shareId, fromSegments)
        val (_, fromParentNode) = resolveNode(shareId, fromParentSegs)
        val (_, toParentNode) = resolveNode(shareId, toParentSegs)
        if (!toParentNode.isDir) {
            throw FsException(400, "not_directory", "Destination parent is not a directory")
        }
        if (fromParentNode.docId == toParentNode.docId && fromName == toName) return

        // Never overwrite an existing destination.
        val existingDest = getDirChildrenMap(shareId, toParentSegs, treeUri, toParentNode.docId)[toName]
        if (existingDest != null) {
            throw FsException(409, "already_exists", "Destination already exists")
        }
        if (fromNode.isDir &&
            toSegments.size > fromSegments.size &&
            toSegments.subList(0, fromSegments.size) == fromSegments
        ) {
            throw FsException(400, "invalid_path", "Cannot move a directory into itself")
        }

        val fromDocUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, fromNode.docId)
        try {
            if (fromParentNode.docId == toParentNode.docId) {
                DocumentsContract.renameDocument(resolver, fromDocUri, toName)
                    ?: throw FsException(500, "io_error", "Failed to rename document")
            } else {
                val fromParentUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, fromParentNode.docId)
                val toParentUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, toParentNode.docId)
                val movedUri = DocumentsContract.moveDocument(resolver, fromDocUri, fromParentUri, toParentUri)
                    ?: throw FsException(500, "io_error", "Failed to move document")
                if (fromName != toName) {
                    DocumentsContract.renameDocument(resolver, movedUri, toName)
                        ?: throw FsException(500, "io_error", "Failed to rename moved document")
                }
            }
        } finally {
            invalidateShareCache(shareId)
        }
    }

    override fun emptyTrash(shareId: String): Int {
        requireTailclipShare(shareId)
        val share = getShare(shareId) ?: return 0
        if (share.treeUri.isBlank()) return 0
        val treeUri = Uri.parse(share.treeUri)
        val rootDocId = DocumentsContract.getTreeDocumentId(treeUri)
        val trashNode = queryChildren(treeUri, rootDocId).firstOrNull { it.name == TRASH_DIR_NAME }
            ?: return 0
        val count = queryChildren(treeUri, trashNode.docId).size
        val trashDocUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, trashNode.docId)
        try {
            DocumentsContract.deleteDocument(resolver, trashDocUri)
        } finally {
            invalidateShareCache(shareId)
        }
        return count
    }

    private fun ensureChildDir(treeUri: Uri, parentDocId: String, name: String): String {
        val existing = queryChildren(treeUri, parentDocId).firstOrNull { it.name == name && it.isDir }
        if (existing != null) return existing.docId
        val parentUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, parentDocId)
        val created = DocumentsContract.createDocument(
            resolver,
            parentUri,
            DocumentsContract.Document.MIME_TYPE_DIR,
            name
        ) ?: throw FsException(500, "io_error", "Failed to create trash directory: $name")
        return DocumentsContract.getDocumentId(created)
    }

    private fun prepareTrashParent(
        treeUri: Uri,
        rootDocId: String,
        segments: List<String>
    ): Pair<String, String> {
        val trashRootDocId = ensureChildDir(treeUri, rootDocId, TRASH_DIR_NAME)
        val existingStamps = queryChildren(treeUri, trashRootDocId).map { it.name }.toHashSet()
        val baseStamp = newTrashStamp()
        var stampName = baseStamp
        var n = 1
        while (stampName in existingStamps) {
            stampName = "$baseStamp-${n++}"
        }
        var currentDocId = ensureChildDir(treeUri, trashRootDocId, stampName)
        for (i in 0 until segments.size - 1) {
            currentDocId = ensureChildDir(treeUri, currentDocId, segments[i])
        }
        val relPath = "$TRASH_DIR_NAME/$stampName/${segments.joinToString("/")}"
        return currentDocId to relPath
    }

    private fun moveNodeToTrash(
        treeUri: Uri,
        rootDocId: String,
        fromParentDocId: String,
        targetNode: DocNode,
        segments: List<String>
    ): String {
        val (destParentDocId, relPath) = prepareTrashParent(treeUri, rootDocId, segments)
        val targetDocUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, targetNode.docId)
        val fromParentUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, fromParentDocId)
        val destParentUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, destParentDocId)
        DocumentsContract.moveDocument(resolver, targetDocUri, fromParentUri, destParentUri)
            ?: throw FsException(500, "io_error", "Failed to move to trash")
        return relPath
    }

    private fun copyNodeToTrash(
        treeUri: Uri,
        rootDocId: String,
        targetNode: DocNode,
        segments: List<String>
    ): String {
        val (destParentDocId, relPath) = prepareTrashParent(treeUri, rootDocId, segments)
        val destParentUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, destParentDocId)
        val mime = targetNode.mimeType.ifBlank { SafShareStore.guessMimeType(targetNode.name) }
        val backupUri = DocumentsContract.createDocument(resolver, destParentUri, mime, targetNode.name)
            ?: throw FsException(500, "io_error", "Failed to create backup in trash")
        val srcUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, targetNode.docId)
        val srcStream = resolver.openInputStream(srcUri)
            ?: throw FsException(500, "io_error", "Failed to read source for trash backup")
        val dstStream = resolver.openOutputStream(backupUri, "w")
            ?: throw FsException(500, "io_error", "Failed to open trash backup for writing")
        srcStream.use { input ->
            dstStream.use { output ->
                val buffer = ByteArray(65_536)
                while (true) {
                    val read = input.read(buffer)
                    if (read <= 0) break
                    output.write(buffer, 0, read)
                }
                output.flush()
            }
        }
        return relPath
    }
}
