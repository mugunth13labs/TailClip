package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"io"
	"os"
	"path"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/go-git/go-billy/v5"
)

// Compile-time interface assertions.
var (
	_ billy.Filesystem = (*VirtualFS)(nil)
	_ billy.Change     = (*VirtualFS)(nil)
	_ billy.File       = (*virtualFile)(nil)
	_ billy.File       = (*emptyReadOnlyFile)(nil)
)

// tailclipTrashDir is the server-side soft-delete folder inside the tailclip
// share. It is never exposed to Finder.
const tailclipTrashDir = ".tailclip-trash"

type junkKind int

const (
	junkNone junkKind = iota
	junkSuppressed
	junkMetadataNeverIndex
)

// classifyFinderJunk inspects every path segment to suppress macOS Finder /
// Spotlight / FSEvents metadata traffic locally without hitting Android.
func classifyFinderJunk(cleanPath string) junkKind {
	trimmed := strings.TrimPrefix(cleanPath, "/")
	if trimmed == "" {
		return junkNone
	}
	parts := strings.Split(trimmed, "/")
	for i, seg := range parts {
		if seg == ".metadata_never_index" && i == len(parts)-1 {
			return junkMetadataNeverIndex
		}
		if seg == tailclipTrashDir ||
			seg == ".DS_Store" ||
			seg == ".Spotlight-V100" ||
			seg == ".Trashes" ||
			seg == ".fseventsd" ||
			strings.HasPrefix(seg, "._") {
			return junkSuppressed
		}
	}
	return junkNone
}

// VirtualFS implements billy.Filesystem over an Android FileExplorerServer
// Client, exposing a read-only virtual root "/" containing only the device's
// advertised shares.
type VirtualFS struct {
	client  *Client
	root    string // chroot prefix, always "/" for top-level
	mu      sync.RWMutex
	shares  []Share
	byName  map[string]Share
	bootMod time.Time
}

// NewVirtualFS creates a VirtualFS backed by client and initial shares.
func NewVirtualFS(client *Client, shares []Share) *VirtualFS {
	vfs := &VirtualFS{
		client:  client,
		root:    "/",
		bootMod: time.Now(),
	}
	vfs.UpdateShares(shares)
	return vfs
}

// UpdateShares atomically replaces the advertised shares list and clears
// client metadata caches so Finder sees updated roots/permissions promptly.
func (v *VirtualFS) UpdateShares(shares []Share) {
	v.mu.Lock()
	copied := make([]Share, len(shares))
	copy(copied, shares)
	byName := make(map[string]Share, len(copied))
	for _, s := range copied {
		byName[s.Name] = s
	}
	v.shares = copied
	v.byName = byName
	v.mu.Unlock()

	if v.client != nil {
		v.client.ClearCaches()
	}
}

func (v *VirtualFS) resolveFullPath(p string) string {
	p = strings.ReplaceAll(p, "\\", "/")
	if v.root != "/" && v.root != "" {
		return path.Clean(path.Join(v.root, "/"+p))
	}
	return path.Clean("/" + p)
}

// splitSharePath maps a cleaned absolute virtual path into:
// - isRoot == true when path == "/"
// - share: the matched Share
// - relPath: relative POSIX path inside the share ("" for share root)
func (v *VirtualFS) splitSharePath(cleanPath string) (isRoot bool, share Share, relPath string, err error) {
	if cleanPath == "/" || cleanPath == "" || cleanPath == "." {
		return true, Share{}, "", nil
	}
	trimmed := strings.TrimPrefix(cleanPath, "/")
	parts := strings.SplitN(trimmed, "/", 2)
	shareName := parts[0]

	v.mu.RLock()
	s, ok := v.byName[shareName]
	v.mu.RUnlock()
	if !ok {
		return false, Share{}, "", os.ErrNotExist
	}
	if len(parts) == 2 {
		relPath = parts[1]
	}
	return false, s, relPath, nil
}

func isDirectChildOfRoot(cleanPath string) bool {
	trimmed := strings.TrimPrefix(cleanPath, "/")
	return trimmed != "" && !strings.Contains(trimmed, "/")
}

func fileModeFor(isDir bool, rw bool) os.FileMode {
	if isDir {
		if rw {
			return os.ModeDir | 0o755
		}
		return os.ModeDir | 0o555
	}
	if rw {
		return 0o644
	}
	return 0o444
}

// --- billy.Basic ---

func (v *VirtualFS) Create(filename string) (billy.File, error) {
	return v.OpenFile(filename, os.O_RDWR|os.O_CREATE|os.O_TRUNC, 0o644)
}

func (v *VirtualFS) Open(filename string) (billy.File, error) {
	return v.OpenFile(filename, os.O_RDONLY, 0)
}

func (v *VirtualFS) OpenFile(filename string, flag int, perm os.FileMode) (billy.File, error) {
	full := v.resolveFullPath(filename)
	isWrite := (flag&(os.O_WRONLY|os.O_RDWR|os.O_CREATE|os.O_TRUNC|os.O_APPEND) != 0)

	switch classifyFinderJunk(full) {
	case junkMetadataNeverIndex:
		if isWrite {
			return nil, syscall.EROFS
		}
		return &emptyReadOnlyFile{name: full}, nil
	case junkSuppressed:
		if isWrite {
			return nil, syscall.EROFS
		}
		return nil, os.ErrNotExist
	}

	isRoot, share, relPath, err := v.splitSharePath(full)
	if err != nil {
		if isWrite && isDirectChildOfRoot(full) {
			return nil, syscall.EROFS
		}
		return nil, err
	}
	if isRoot || relPath == "" {
		if isWrite {
			return nil, syscall.EROFS
		}
		return nil, syscall.EISDIR
	}
	if isWrite && !share.IsReadWrite() {
		return nil, syscall.EROFS
	}

	ctx := context.Background()
	var size int64

	if !isWrite {
		mr, merr := v.resolveMonthPath(ctx, share, relPath)
		if merr != nil {
			return nil, merr
		}
		switch mr.kind {
		case 1:
			return nil, syscall.EISDIR
		case 2:
			relPath = mr.realRel
		}
	}

	if flag&(os.O_CREATE|os.O_TRUNC) != 0 {
		// If O_EXCL is also set, check that it doesn't already exist.
		if flag&os.O_EXCL != 0 {
			if _, statErr := v.client.Stat(ctx, share.ID, relPath); statErr == nil {
				return nil, os.ErrExist
			}
		}
		if flag&os.O_TRUNC != 0 {
			if _, werr := v.client.Write(ctx, share.ID, relPath, nil, 0, true); werr != nil {
				return nil, werr
			}
			size = 0
		} else {
			// O_CREATE without O_TRUNC: check if file exists first.
			if entry, statErr := v.client.Stat(ctx, share.ID, relPath); statErr == nil {
				if entry.IsDir {
					return nil, syscall.EISDIR
				}
				size = entry.Size
			} else if errors.Is(statErr, os.ErrNotExist) {
				if _, werr := v.client.Write(ctx, share.ID, relPath, nil, 0, true); werr != nil {
					return nil, werr
				}
				size = 0
			} else {
				return nil, statErr
			}
		}
	} else {
		entry, statErr := v.client.Stat(ctx, share.ID, relPath)
		if statErr != nil {
			return nil, statErr
		}
		if entry.IsDir {
			return nil, syscall.EISDIR
		}
		size = entry.Size
	}

	startOffset := int64(0)
	if flag&os.O_APPEND != 0 {
		startOffset = size
	}

	return &virtualFile{
		vfs:      v,
		share:    share,
		relPath:  relPath,
		fullName: full,
		writable: isWrite && share.IsReadWrite(),
		size:     size,
		offset:   startOffset,
	}, nil
}

func (v *VirtualFS) Stat(filename string) (os.FileInfo, error) {
	full := v.resolveFullPath(filename)

	switch classifyFinderJunk(full) {
	case junkMetadataNeverIndex:
		return &virtualFileInfo{
			name:    ".metadata_never_index",
			size:    0,
			mode:    0o444,
			modTime: v.bootMod,
			isDir:   false,
		}, nil
	case junkSuppressed:
		return nil, os.ErrNotExist
	}

	isRoot, share, relPath, err := v.splitSharePath(full)
	if err != nil {
		return nil, err
	}
	if isRoot {
		return &virtualFileInfo{
			name:    "/",
			size:    0,
			mode:    os.ModeDir | 0o555,
			modTime: v.bootMod,
			isDir:   true,
		}, nil
	}
	if relPath == "" {
		return &virtualFileInfo{
			name:    share.Name,
			size:    0,
			mode:    fileModeFor(true, share.IsReadWrite()),
			modTime: v.bootMod,
			isDir:   true,
		}, nil
	}

	if mr, merr := v.resolveMonthPath(context.Background(), share, relPath); merr != nil {
		return nil, merr
	} else if mr.kind == 1 {
		mt := mr.group.modTime
		if mt.IsZero() {
			mt = v.bootMod
		}
		return &virtualFileInfo{name: mr.group.name, mode: fileModeFor(true, false), modTime: mt, isDir: true}, nil
	} else if mr.kind == 2 {
		relPath = mr.realRel
	}

	entry, err := v.client.Stat(context.Background(), share.ID, relPath)
	if err != nil {
		return nil, err
	}
	name := entry.Name
	if name == "" {
		name = path.Base(relPath)
	}
	modTime := entry.ModTime()
	if modTime.IsZero() {
		modTime = v.bootMod
	}
	return &virtualFileInfo{
		name:    name,
		size:    entry.Size,
		mode:    fileModeFor(entry.IsDir, share.IsReadWrite()),
		modTime: modTime,
		isDir:   entry.IsDir,
	}, nil
}

func (v *VirtualFS) Rename(oldpath, newpath string) error {
	oldFull := v.resolveFullPath(oldpath)
	newFull := v.resolveFullPath(newpath)

	if classifyFinderJunk(oldFull) != junkNone || classifyFinderJunk(newFull) != junkNone {
		return syscall.EROFS
	}

	oldRoot, oldShare, oldRel, err := v.splitSharePath(oldFull)
	if err != nil {
		return err
	}
	newRoot, newShare, newRel, err := v.splitSharePath(newFull)
	if err != nil {
		return err
	}
	if oldRoot || newRoot || oldRel == "" || newRel == "" {
		return syscall.EROFS
	}
	if oldShare.ID != newShare.ID {
		return syscall.EXDEV
	}
	if !oldShare.IsReadWrite() {
		return syscall.EROFS
	}
	return v.client.Rename(context.Background(), oldShare.ID, oldRel, newRel)
}

func (v *VirtualFS) Remove(filename string) error {
	full := v.resolveFullPath(filename)

	switch classifyFinderJunk(full) {
	case junkMetadataNeverIndex:
		return syscall.EROFS
	case junkSuppressed:
		return os.ErrNotExist
	}

	isRoot, share, relPath, err := v.splitSharePath(full)
	if err != nil {
		return err
	}
	if isRoot || relPath == "" {
		return syscall.EROFS
	}
	if !share.IsReadWrite() {
		return syscall.EROFS
	}
	return v.client.Delete(context.Background(), share.ID, relPath)
}

func (v *VirtualFS) Join(elem ...string) string {
	return path.Join(elem...)
}

// --- billy.Dir ---

func (v *VirtualFS) ReadDir(dirname string) ([]os.FileInfo, error) {
	full := v.resolveFullPath(dirname)

	if classifyFinderJunk(full) != junkNone {
		return nil, os.ErrNotExist
	}

	isRoot, share, relPath, err := v.splitSharePath(full)
	if err != nil {
		return nil, err
	}
	if isRoot {
		v.mu.RLock()
		shares := make([]Share, len(v.shares))
		copy(shares, v.shares)
		v.mu.RUnlock()

		infos := make([]os.FileInfo, 0, len(shares))
		for _, s := range shares {
			infos = append(infos, &virtualFileInfo{
				name:    s.Name,
				size:    0,
				mode:    fileModeFor(true, s.IsReadWrite()),
				modTime: v.bootMod,
				isDir:   true,
			})
		}
		sort.Slice(infos, func(i, j int) bool { return infos[i].Name() < infos[j].Name() })
		return infos, nil
	}

	ctx := context.Background()
	if mr, merr := v.resolveMonthPath(ctx, share, relPath); merr != nil {
		return nil, merr
	} else if mr.kind == 2 {
		return nil, syscall.ENOTDIR
	} else if mr.kind == 1 {
		infos := make([]os.FileInfo, 0, len(mr.group.files))
		for _, e := range mr.group.files {
			infos = append(infos, v.entryInfo(share, e))
		}
		sort.Slice(infos, func(i, j int) bool { return infos[i].Name() < infos[j].Name() })
		return infos, nil
	}

	entries, err := v.client.List(ctx, share.ID, relPath)
	if err != nil {
		return nil, err
	}
	visible := make([]Entry, 0, len(entries))
	for _, e := range entries {
		if e.Name == tailclipTrashDir {
			continue
		}
		visible = append(visible, e)
	}
	if infos, ok := v.listMonthView(share, visible); ok {
		return infos, nil
	}
	infos := make([]os.FileInfo, 0, len(visible))
	for _, e := range visible {
		infos = append(infos, v.entryInfo(share, e))
	}
	sort.Slice(infos, func(i, j int) bool { return infos[i].Name() < infos[j].Name() })
	return infos, nil
}

func (v *VirtualFS) MkdirAll(filename string, perm os.FileMode) error {
	full := v.resolveFullPath(filename)

	if classifyFinderJunk(full) != junkNone {
		return syscall.EROFS
	}

	isRoot, share, relPath, err := v.splitSharePath(full)
	if err != nil {
		if isDirectChildOfRoot(full) {
			return syscall.EROFS
		}
		return err
	}
	if isRoot || relPath == "" {
		return syscall.EROFS
	}
	if !share.IsReadWrite() {
		return syscall.EROFS
	}

	// Create missing ancestor directories in order if needed.
	parts := strings.Split(relPath, "/")
	cur := ""
	ctx := context.Background()
	for _, seg := range parts {
		if cur == "" {
			cur = seg
		} else {
			cur = cur + "/" + seg
		}
		if err := v.client.Mkdir(ctx, share.ID, cur); err != nil {
			if errors.Is(err, os.ErrExist) {
				continue
			}
			return err
		}
	}
	return nil
}

// --- billy.Symlink ---

func (v *VirtualFS) Lstat(filename string) (os.FileInfo, error) {
	return v.Stat(filename)
}

func (v *VirtualFS) Symlink(target, link string) error {
	return syscall.EROFS
}

func (v *VirtualFS) Readlink(link string) (string, error) {
	return "", syscall.EINVAL
}

// --- billy.TempFile ---

func (v *VirtualFS) TempFile(dir, prefix string) (billy.File, error) {
	var rnd [6]byte
	_, _ = rand.Read(rnd[:])
	name := prefix + hex.EncodeToString(rnd[:])
	return v.OpenFile(v.Join(dir, name), os.O_RDWR|os.O_CREATE|os.O_EXCL, 0o644)
}

// --- billy.Chroot ---

func (v *VirtualFS) Chroot(p string) (billy.Filesystem, error) {
	full := v.resolveFullPath(p)
	v.mu.RLock()
	shares := make([]Share, len(v.shares))
	copy(shares, v.shares)
	v.mu.RUnlock()

	sub := &VirtualFS{
		client:  v.client,
		root:    full,
		bootMod: v.bootMod,
	}
	sub.UpdateShares(shares)
	return sub, nil
}

func (v *VirtualFS) Root() string {
	return v.root
}

// --- billy.Change (prevents macOS Finder SETATTR failures on rw shares) ---

func (v *VirtualFS) checkWritablePath(name string) error {
	full := v.resolveFullPath(name)
	if classifyFinderJunk(full) != junkNone {
		return syscall.EROFS
	}
	isRoot, share, relPath, err := v.splitSharePath(full)
	if err != nil {
		return err
	}
	if isRoot || relPath == "" || !share.IsReadWrite() {
		return syscall.EROFS
	}
	return nil
}

func (v *VirtualFS) Chmod(name string, mode os.FileMode) error {
	return v.checkWritablePath(name)
}

func (v *VirtualFS) Lchown(name string, uid, gid int) error {
	return v.checkWritablePath(name)
}

func (v *VirtualFS) Chown(name string, uid, gid int) error {
	return v.checkWritablePath(name)
}

func (v *VirtualFS) Chtimes(name string, atime time.Time, mtime time.Time) error {
	return v.checkWritablePath(name)
}

// --- os.FileInfo implementation ---

type virtualFileInfo struct {
	name    string
	size    int64
	mode    os.FileMode
	modTime time.Time
	isDir   bool
}

func (fi *virtualFileInfo) Name() string       { return fi.name }
func (fi *virtualFileInfo) Size() int64        { return fi.size }
func (fi *virtualFileInfo) Mode() os.FileMode  { return fi.mode }
func (fi *virtualFileInfo) ModTime() time.Time { return fi.modTime }
func (fi *virtualFileInfo) IsDir() bool        { return fi.isDir }
func (fi *virtualFileInfo) Sys() any           { return nil }

// --- billy.File implementation ---

type virtualFile struct {
	mu       sync.Mutex
	vfs      *VirtualFS
	share    Share
	relPath  string
	fullName string
	writable bool
	size     int64
	offset   int64
	closed   bool
}

func (f *virtualFile) Name() string {
	return f.fullName
}

func (f *virtualFile) Read(p []byte) (int, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.closed {
		return 0, os.ErrClosed
	}
	n, err := f.vfs.client.ReadAt(context.Background(), f.share.ID, f.relPath, p, f.offset, f.size)
	f.offset += int64(n)
	return n, err
}

func (f *virtualFile) ReadAt(p []byte, off int64) (int, error) {
	f.mu.Lock()
	closed := f.closed
	size := f.size
	f.mu.Unlock()
	if closed {
		return 0, os.ErrClosed
	}
	return f.vfs.client.ReadAt(context.Background(), f.share.ID, f.relPath, p, off, size)
}

func (f *virtualFile) Write(p []byte) (int, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.closed {
		return 0, os.ErrClosed
	}
	if !f.writable {
		return 0, syscall.EROFS
	}
	newSize, err := f.vfs.client.Write(context.Background(), f.share.ID, f.relPath, p, f.offset, false)
	if err != nil {
		return 0, err
	}
	f.offset += int64(len(p))
	if newSize > f.size {
		f.size = newSize
	} else if f.offset > f.size {
		f.size = f.offset
	}
	return len(p), nil
}

func (f *virtualFile) WriteAt(p []byte, off int64) (int, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.closed {
		return 0, os.ErrClosed
	}
	if !f.writable {
		return 0, syscall.EROFS
	}
	if off < 0 {
		return 0, syscall.EINVAL
	}
	newSize, err := f.vfs.client.Write(context.Background(), f.share.ID, f.relPath, p, off, false)
	if err != nil {
		return 0, err
	}
	end := off + int64(len(p))
	if newSize > f.size {
		f.size = newSize
	} else if end > f.size {
		f.size = end
	}
	return len(p), nil
}

func (f *virtualFile) Seek(offset int64, whence int) (int64, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.closed {
		return 0, os.ErrClosed
	}
	var next int64
	switch whence {
	case io.SeekStart:
		next = offset
	case io.SeekCurrent:
		next = f.offset + offset
	case io.SeekEnd:
		next = f.size + offset
	default:
		return 0, syscall.EINVAL
	}
	if next < 0 {
		return 0, syscall.EINVAL
	}
	f.offset = next
	return f.offset, nil
}

func (f *virtualFile) Truncate(size int64) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.closed {
		return os.ErrClosed
	}
	if !f.writable {
		return syscall.EROFS
	}
	if size < 0 {
		return syscall.EINVAL
	}
	if _, err := f.vfs.client.Write(context.Background(), f.share.ID, f.relPath, nil, size, true); err != nil {
		return err
	}
	f.size = size
	return nil
}

func (f *virtualFile) Lock() error   { return nil }
func (f *virtualFile) Unlock() error { return nil }

func (f *virtualFile) Close() error {
	f.mu.Lock()
	f.closed = true
	f.mu.Unlock()
	return nil
}

// emptyReadOnlyFile backs virtual files like .metadata_never_index so Spotlight
// reads an empty file locally without hitting Android.
type emptyReadOnlyFile struct {
	name string
}

func (e *emptyReadOnlyFile) Name() string                                 { return e.name }
func (e *emptyReadOnlyFile) Read(p []byte) (int, error)                   { return 0, io.EOF }
func (e *emptyReadOnlyFile) ReadAt(p []byte, off int64) (int, error)      { return 0, io.EOF }
func (e *emptyReadOnlyFile) Write(p []byte) (int, error)                  { return 0, syscall.EROFS }
func (e *emptyReadOnlyFile) Seek(offset int64, whence int) (int64, error) { return 0, nil }
func (e *emptyReadOnlyFile) Close() error                                 { return nil }
func (e *emptyReadOnlyFile) Lock() error                                  { return nil }
func (e *emptyReadOnlyFile) Unlock() error                                { return nil }
func (e *emptyReadOnlyFile) Truncate(size int64) error                    { return syscall.EROFS }
