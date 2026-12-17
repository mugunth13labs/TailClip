package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
)

const testBearerToken = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

// mockNode represents a file or directory in our mock Android FileExplorerServer.
type mockNode struct {
	isDir   bool
	data    []byte
	mtimeMs int64
}

// mockAndroidFS is an in-memory HTTP mock of Android's FileExplorerServer (Section 11.2).
type mockAndroidFS struct {
	mu           sync.Mutex
	token        string
	shares       []Share
	shareByID    map[string]Share
	files        map[string]map[string]*mockNode // shareID -> relPath -> node
	totalCalls   atomic.Int64
	rangeHeaders []string
}

func newMockAndroidFS() *mockAndroidFS {
	shares := []Share{
		{ID: "dcim", Name: "DCIM", Mode: "ro"},
		{ID: "tailclip", Name: "TailClip", Mode: "rw"},
	}
	byID := make(map[string]Share, len(shares))
	files := make(map[string]map[string]*mockNode, len(shares))
	now := time.Now().UnixMilli()
	for _, s := range shares {
		byID[s.ID] = s
		files[s.ID] = map[string]*mockNode{
			"": {isDir: true, mtimeMs: now},
		}
	}
	// Seed initial files.
	files["dcim"]["Camera"] = &mockNode{isDir: true, mtimeMs: now}
	files["dcim"]["Camera/IMG_001.jpg"] = &mockNode{
		isDir:   false,
		data:    []byte("fake-jpeg-bytes-12345"),
		mtimeMs: now,
	}
	files["tailclip"]["readme.txt"] = &mockNode{
		isDir:   false,
		data:    []byte("hello from android downloads"),
		mtimeMs: now,
	}

	return &mockAndroidFS{
		token:     testBearerToken,
		shares:    shares,
		shareByID: byID,
		files:     files,
	}
}

func (m *mockAndroidFS) setFile(shareID, relPath string, data []byte) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.files[shareID][normalizeRelPath(relPath)] = &mockNode{
		isDir:   false,
		data:    append([]byte(nil), data...),
		mtimeMs: time.Now().UnixMilli(),
	}
}

func (m *mockAndroidFS) resetCalls() {
	m.totalCalls.Store(0)
	m.mu.Lock()
	m.rangeHeaders = nil
	m.mu.Unlock()
}

func (m *mockAndroidFS) getRangeHeaders() []string {
	m.mu.Lock()
	defer m.mu.Unlock()
	out := make([]string, len(m.rangeHeaders))
	copy(out, m.rangeHeaders)
	return out
}

func (m *mockAndroidFS) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	m.totalCalls.Add(1)

	if r.Header.Get("Authorization") != "Bearer "+m.token {
		w.WriteHeader(http.StatusUnauthorized)
		_, _ = w.Write([]byte(`{"error":"unauthorized"}`))
		return
	}

	switch r.URL.Path {
	case "/fs/shares":
		m.mu.Lock()
		shares := append([]Share(nil), m.shares...)
		m.mu.Unlock()
		_ = json.NewEncoder(w).Encode(map[string]any{"shares": shares})

	case "/fs/list":
		m.handleList(w, r)

	case "/fs/stat":
		m.handleStat(w, r)

	case "/fs/read":
		m.handleRead(w, r)

	case "/fs/write":
		m.handleWrite(w, r)

	case "/fs/mkdir":
		m.handleMkdir(w, r)

	case "/fs/delete":
		m.handleDelete(w, r)

	case "/fs/rename":
		m.handleRename(w, r)

	default:
		w.WriteHeader(http.StatusNotFound)
		_, _ = w.Write([]byte(`{"error":"not_found"}`))
	}
}

func (m *mockAndroidFS) handleList(w http.ResponseWriter, r *http.Request) {
	shareID := r.URL.Query().Get("share")
	rel := normalizeRelPath(r.URL.Query().Get("path"))

	m.mu.Lock()
	defer m.mu.Unlock()
	tree, ok := m.files[shareID]
	if !ok {
		w.WriteHeader(http.StatusNotFound)
		return
	}
	dirNode, exists := tree[rel]
	if !exists || !dirNode.isDir {
		w.WriteHeader(http.StatusNotFound)
		return
	}

	var entries []Entry
	for p, node := range tree {
		if p == "" || p == rel {
			continue
		}
		if parentRelPath(p) == rel {
			entries = append(entries, Entry{
				Name:    path.Base(p),
				IsDir:   node.isDir,
				Size:    int64(len(node.data)),
				MtimeMs: node.mtimeMs,
			})
		}
	}
	sort.Slice(entries, func(i, j int) bool { return entries[i].Name < entries[j].Name })
	_ = json.NewEncoder(w).Encode(map[string]any{"entries": entries})
}

func (m *mockAndroidFS) handleStat(w http.ResponseWriter, r *http.Request) {
	shareID := r.URL.Query().Get("share")
	rel := normalizeRelPath(r.URL.Query().Get("path"))

	m.mu.Lock()
	defer m.mu.Unlock()
	tree, ok := m.files[shareID]
	if !ok {
		w.WriteHeader(http.StatusNotFound)
		return
	}
	node, exists := tree[rel]
	if !exists {
		w.WriteHeader(http.StatusNotFound)
		return
	}
	name := path.Base(rel)
	if rel == "" {
		name = m.shareByID[shareID].Name
	}
	_ = json.NewEncoder(w).Encode(Entry{
		Name:    name,
		IsDir:   node.isDir,
		Size:    int64(len(node.data)),
		MtimeMs: node.mtimeMs,
	})
}

func (m *mockAndroidFS) handleRead(w http.ResponseWriter, r *http.Request) {
	shareID := r.URL.Query().Get("share")
	rel := normalizeRelPath(r.URL.Query().Get("path"))

	m.mu.Lock()
	tree, ok := m.files[shareID]
	if !ok {
		m.mu.Unlock()
		w.WriteHeader(http.StatusNotFound)
		return
	}
	node, exists := tree[rel]
	if !exists || node.isDir {
		m.mu.Unlock()
		w.WriteHeader(http.StatusNotFound)
		return
	}
	data := append([]byte(nil), node.data...)
	rangeHdr := r.Header.Get("Range")
	if rangeHdr != "" {
		m.rangeHeaders = append(m.rangeHeaders, rangeHdr)
	}
	m.mu.Unlock()

	total := int64(len(data))
	w.Header().Set("Accept-Ranges", "bytes")

	if rangeHdr == "" {
		w.Header().Set("Content-Length", strconv.FormatInt(total, 10))
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(data)
		return
	}

	// Parse "bytes=start-end".
	spec := strings.TrimPrefix(rangeHdr, "bytes=")
	parts := strings.SplitN(spec, "-", 2)
	if len(parts) != 2 {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	start, err1 := strconv.ParseInt(parts[0], 10, 64)
	end, err2 := strconv.ParseInt(parts[1], 10, 64)
	if err1 != nil || err2 != nil || start < 0 || start >= total {
		w.WriteHeader(http.StatusRequestedRangeNotSatisfiable)
		return
	}
	if end >= total {
		end = total - 1
	}
	slice := data[start : end+1]
	w.Header().Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", start, end, total))
	w.Header().Set("Content-Length", strconv.Itoa(len(slice)))
	w.WriteHeader(http.StatusPartialContent)
	_, _ = w.Write(slice)
}

func (m *mockAndroidFS) handleWrite(w http.ResponseWriter, r *http.Request) {
	shareID := r.URL.Query().Get("share")
	rel := normalizeRelPath(r.URL.Query().Get("path"))

	m.mu.Lock()
	defer m.mu.Unlock()
	share, ok := m.shareByID[shareID]
	if !ok {
		w.WriteHeader(http.StatusNotFound)
		return
	}
	if !share.IsReadWrite() {
		w.WriteHeader(http.StatusForbidden)
		_, _ = w.Write([]byte(`{"error":"read_only"}`))
		return
	}
	body, err := io.ReadAll(r.Body)
	if err != nil {
		w.WriteHeader(http.StatusBadRequest)
		return
	}

	offset := int64(0)
	hasOffset := false
	if offStr := r.Header.Get("X-Write-Offset"); offStr != "" {
		v, err := strconv.ParseInt(offStr, 10, 64)
		if err != nil || v < 0 {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		offset = v
		hasOffset = true
	}
	truncate := strings.EqualFold(r.Header.Get("X-Truncate"), "true")

	tree := m.files[shareID]
	node, exists := tree[rel]
	if !exists || (truncate && !hasOffset) {
		node = &mockNode{isDir: false, data: nil, mtimeMs: time.Now().UnixMilli()}
		tree[rel] = node
	}

	if truncate && len(body) == 0 {
		if offset < int64(len(node.data)) {
			node.data = node.data[:offset]
		} else if offset > int64(len(node.data)) {
			padded := make([]byte, offset)
			copy(padded, node.data)
			node.data = padded
		}
	} else {
		end := offset + int64(len(body))
		if end > int64(len(node.data)) {
			grown := make([]byte, end)
			copy(grown, node.data)
			node.data = grown
		}
		copy(node.data[offset:end], body)
	}
	node.mtimeMs = time.Now().UnixMilli()

	_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "size": len(node.data)})
}

func (m *mockAndroidFS) handleMkdir(w http.ResponseWriter, r *http.Request) {
	shareID := r.URL.Query().Get("share")
	rel := normalizeRelPath(r.URL.Query().Get("path"))

	m.mu.Lock()
	defer m.mu.Unlock()
	share, ok := m.shareByID[shareID]
	if !ok {
		w.WriteHeader(http.StatusNotFound)
		return
	}
	if !share.IsReadWrite() {
		w.WriteHeader(http.StatusForbidden)
		_, _ = w.Write([]byte(`{"error":"read_only"}`))
		return
	}
	m.files[shareID][rel] = &mockNode{isDir: true, mtimeMs: time.Now().UnixMilli()}
	_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
}

func (m *mockAndroidFS) handleDelete(w http.ResponseWriter, r *http.Request) {
	shareID := r.URL.Query().Get("share")
	rel := normalizeRelPath(r.URL.Query().Get("path"))

	m.mu.Lock()
	defer m.mu.Unlock()
	share, ok := m.shareByID[shareID]
	if !ok {
		w.WriteHeader(http.StatusNotFound)
		return
	}
	if !share.IsReadWrite() {
		w.WriteHeader(http.StatusForbidden)
		_, _ = w.Write([]byte(`{"error":"read_only"}`))
		return
	}
	if _, exists := m.files[shareID][rel]; !exists {
		w.WriteHeader(http.StatusNotFound)
		return
	}
	delete(m.files[shareID], rel)
	_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
}

func (m *mockAndroidFS) handleRename(w http.ResponseWriter, r *http.Request) {
	shareID := r.URL.Query().Get("share")
	fromRel := normalizeRelPath(r.URL.Query().Get("from"))
	toRel := normalizeRelPath(r.URL.Query().Get("to"))

	m.mu.Lock()
	defer m.mu.Unlock()
	share, ok := m.shareByID[shareID]
	if !ok {
		w.WriteHeader(http.StatusNotFound)
		return
	}
	if !share.IsReadWrite() {
		w.WriteHeader(http.StatusForbidden)
		_, _ = w.Write([]byte(`{"error":"read_only"}`))
		return
	}
	node, exists := m.files[shareID][fromRel]
	if !exists {
		w.WriteHeader(http.StatusNotFound)
		return
	}
	m.files[shareID][toRel] = node
	delete(m.files[shareID], fromRel)
	_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
}

func newTestEnv(t *testing.T) (*mockAndroidFS, *httptest.Server, *Client, *VirtualFS) {
	t.Helper()
	mock := newMockAndroidFS()
	srv := httptest.NewServer(mock)
	t.Cleanup(srv.Close)

	client := NewClient(ClientConfig{
		BaseURL:       srv.URL,
		TokenProvider: StaticTokenProvider(testBearerToken),
	})
	t.Cleanup(client.CloseIdleConnections)

	vfs := NewVirtualFS(client, mock.shares)
	return mock, srv, client, vfs
}

// --- Tests ---

func TestVirtualRootListingAndPermissions(t *testing.T) {
	_, _, _, vfs := newTestEnv(t)

	rootInfo, err := vfs.Stat("/")
	if err != nil {
		t.Fatalf("Stat(/): %v", err)
	}
	if !rootInfo.IsDir() || rootInfo.Mode().Perm() != 0o555 {
		t.Fatalf("expected root dir 0555, got mode=%v isDir=%v", rootInfo.Mode(), rootInfo.IsDir())
	}

	entries, err := vfs.ReadDir("/")
	if err != nil {
		t.Fatalf("ReadDir(/): %v", err)
	}
	if len(entries) != 2 || entries[0].Name() != "DCIM" || entries[1].Name() != "TailClip" {
		t.Fatalf("unexpected root entries: %+v", entries)
	}
	if entries[0].Mode().Perm() != 0o555 {
		t.Fatalf("expected ro share DCIM mode 0555, got %o", entries[0].Mode().Perm())
	}
	if entries[1].Mode().Perm() != 0o755 {
		t.Fatalf("expected rw share TailClip mode 0755, got %o", entries[1].Mode().Perm())
	}

	// Verify file modes inside ro vs rw shares.
	roFile, err := vfs.Stat("/DCIM/Camera/IMG_001.jpg")
	if err != nil {
		t.Fatalf("Stat ro file: %v", err)
	}
	if roFile.Mode().Perm() != 0o444 {
		t.Fatalf("expected ro file mode 0444, got %o", roFile.Mode().Perm())
	}

	rwFile, err := vfs.Stat("/TailClip/readme.txt")
	if err != nil {
		t.Fatalf("Stat rw file: %v", err)
	}
	if rwFile.Mode().Perm() != 0o644 {
		t.Fatalf("expected rw file mode 0644, got %o", rwFile.Mode().Perm())
	}

	// Virtual root must reject mutations with EROFS.
	if err := vfs.MkdirAll("/NewShare", 0o755); !errors.Is(err, syscall.EROFS) {
		t.Fatalf("expected EROFS on root MkdirAll, got %v", err)
	}
	if _, err := vfs.Create("/foo.txt"); !errors.Is(err, syscall.EROFS) {
		t.Fatalf("expected EROFS on root Create, got %v", err)
	}
	if err := vfs.Remove("/DCIM"); !errors.Is(err, syscall.EROFS) {
		t.Fatalf("expected EROFS on share Remove, got %v", err)
	}
}

func TestReadOnlyShareEnforcement(t *testing.T) {
	mock, _, _, vfs := newTestEnv(t)
	mock.resetCalls()

	if _, err := vfs.Create("/DCIM/new.jpg"); !errors.Is(err, syscall.EROFS) {
		t.Fatalf("Create on ro share: expected EROFS, got %v", err)
	}
	if _, err := vfs.OpenFile("/DCIM/Camera/IMG_001.jpg", os.O_WRONLY, 0o644); !errors.Is(err, syscall.EROFS) {
		t.Fatalf("OpenFile O_WRONLY on ro share: expected EROFS, got %v", err)
	}
	if err := vfs.MkdirAll("/DCIM/Sub", 0o755); !errors.Is(err, syscall.EROFS) {
		t.Fatalf("MkdirAll on ro share: expected EROFS, got %v", err)
	}
	if err := vfs.Remove("/DCIM/Camera/IMG_001.jpg"); !errors.Is(err, syscall.EROFS) {
		t.Fatalf("Remove on ro share: expected EROFS, got %v", err)
	}
	if err := vfs.Rename("/DCIM/Camera/IMG_001.jpg", "/DCIM/Camera/IMG_002.jpg"); !errors.Is(err, syscall.EROFS) {
		t.Fatalf("Rename on ro share: expected EROFS, got %v", err)
	}

	if calls := mock.totalCalls.Load(); calls != 0 {
		t.Fatalf("expected 0 HTTP calls for locally rejected ro mutations, got %d", calls)
	}
}

func TestReadWriteShareMutations(t *testing.T) {
	_, _, _, vfs := newTestEnv(t)

	// MkdirAll
	if err := vfs.MkdirAll("/TailClip/notes/2026", 0o755); err != nil {
		t.Fatalf("MkdirAll: %v", err)
	}
	info, err := vfs.Stat("/TailClip/notes/2026")
	if err != nil || !info.IsDir() {
		t.Fatalf("Stat created dir: info=%v err=%v", info, err)
	}

	// Create + Write
	f, err := vfs.Create("/TailClip/notes/2026/hello.txt")
	if err != nil {
		t.Fatalf("Create: %v", err)
	}
	if _, err := f.Write([]byte("hello world")); err != nil {
		t.Fatalf("Write: %v", err)
	}
	if err := f.Close(); err != nil {
		t.Fatalf("Close: %v", err)
	}

	// Read back
	rf, err := vfs.Open("/TailClip/notes/2026/hello.txt")
	if err != nil {
		t.Fatalf("Open: %v", err)
	}
	got, err := io.ReadAll(rf)
	_ = rf.Close()
	if err != nil || string(got) != "hello world" {
		t.Fatalf("ReadAll: got=%q err=%v", string(got), err)
	}

	// Truncate
	wf, err := vfs.OpenFile("/TailClip/notes/2026/hello.txt", os.O_RDWR, 0o644)
	if err != nil {
		t.Fatalf("OpenFile RDWR: %v", err)
	}
	if err := wf.Truncate(5); err != nil {
		t.Fatalf("Truncate: %v", err)
	}
	_ = wf.Close()

	rf2, err := vfs.Open("/TailClip/notes/2026/hello.txt")
	if err != nil {
		t.Fatalf("Open after truncate: %v", err)
	}
	got2, err := io.ReadAll(rf2)
	_ = rf2.Close()
	if err != nil || string(got2) != "hello" {
		t.Fatalf("ReadAll after truncate: got=%q err=%v", string(got2), err)
	}

	// Rename within share
	if err := vfs.Rename("/TailClip/notes/2026/hello.txt", "/TailClip/notes/2026/renamed.txt"); err != nil {
		t.Fatalf("Rename: %v", err)
	}
	if _, err := vfs.Stat("/TailClip/notes/2026/hello.txt"); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("expected ErrNotExist for old path after rename, got %v", err)
	}
	if _, err := vfs.Stat("/TailClip/notes/2026/renamed.txt"); err != nil {
		t.Fatalf("Stat renamed file: %v", err)
	}

	// Cross-share rename must fail with EXDEV.
	if err := vfs.Rename("/TailClip/notes/2026/renamed.txt", "/DCIM/renamed.txt"); !errors.Is(err, syscall.EXDEV) {
		t.Fatalf("expected EXDEV on cross-share rename, got %v", err)
	}

	// Delete
	if err := vfs.Remove("/TailClip/notes/2026/renamed.txt"); err != nil {
		t.Fatalf("Remove: %v", err)
	}
	if _, err := vfs.Stat("/TailClip/notes/2026/renamed.txt"); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("expected ErrNotExist after Remove, got %v", err)
	}
}

func TestReadAtRangeStreamingAndBlockCache(t *testing.T) {
	if DefaultBlockSize != 512*1024 {
		t.Fatalf("expected DefaultBlockSize=524288, got %d", DefaultBlockSize)
	}
	if DefaultBlockCacheMaxBlocks != 128 {
		t.Fatalf("expected DefaultBlockCacheMaxBlocks=128, got %d", DefaultBlockCacheMaxBlocks)
	}
	if DefaultMetaCacheMaxEntries != 50_000 {
		t.Fatalf("expected DefaultMetaCacheMaxEntries=50000, got %d", DefaultMetaCacheMaxEntries)
	}
	if DefaultMetaCacheTTL != 15*time.Second {
		t.Fatalf("expected DefaultMetaCacheTTL=15s, got %v", DefaultMetaCacheTTL)
	}

	mock, _, client, vfs := newTestEnv(t)

	// Create a 1.5 MB deterministic binary payload (3 full blocks of 512 KB).
	payload := make([]byte, 3*512*1024)
	for i := range payload {
		payload[i] = byte((i*31 + 17) & 0xff)
	}
	mock.setFile("tailclip", "bigvideo.bin", payload)

	f, err := vfs.Open("/TailClip/bigvideo.bin")
	if err != nil {
		t.Fatalf("Open bigvideo.bin: %v", err)
	}
	defer f.Close()

	mock.resetCalls()

	// 1. Random first read: 1024 bytes at offset 600000 -> fetches 64 KB small block [589824..655359].
	buf := make([]byte, 1024)
	n, err := f.ReadAt(buf, 600000)
	if err != nil || n != 1024 {
		t.Fatalf("ReadAt #1: n=%d err=%v", n, err)
	}
	if !bytes.Equal(buf, payload[600000:601024]) {
		t.Fatalf("ReadAt #1 payload mismatch")
	}
	if gotCalls := mock.totalCalls.Load(); gotCalls != 1 {
		t.Fatalf("expected exactly 1 HTTP Range call, got %d", gotCalls)
	}
	ranges := mock.getRangeHeaders()
	if len(ranges) != 1 || ranges[0] != "bytes=589824-655359" {
		t.Fatalf("expected 64KB first-read Range bytes=589824-655359, got %v", ranges)
	}
	if client.BlockCacheMisses.Load() != 1 || client.BlockCacheHits.Load() != 0 {
		t.Fatalf("unexpected cache counters after read #1: hits=%d misses=%d",
			client.BlockCacheHits.Load(), client.BlockCacheMisses.Load())
	}

	// 2. Read another slice in the same 64 KB block (offset 590000, len 4096) -> cache HIT (0 HTTP calls).
	buf2 := make([]byte, 4096)
	n, err = f.ReadAt(buf2, 590000)
	if err != nil || n != 4096 {
		t.Fatalf("ReadAt #2: n=%d err=%v", n, err)
	}
	if !bytes.Equal(buf2, payload[590000:594096]) {
		t.Fatalf("ReadAt #2 payload mismatch")
	}
	if gotCalls := mock.totalCalls.Load(); gotCalls != 1 {
		t.Fatalf("expected 0 new HTTP calls on cache hit, total=%d", gotCalls)
	}
	if client.BlockCacheHits.Load() != 1 {
		t.Fatalf("expected 1 block cache hit, got %d", client.BlockCacheHits.Load())
	}

	// 3. Sequential read ramp-up: start at offset 0 (64 KB small block), then continue
	// sequentially at offset 65536 -> ramps up to 512 KB full block [0..524287].
	mock.resetCalls()
	seq1 := make([]byte, 64*1024)
	n, err = f.ReadAt(seq1, 0)
	if err != nil || n != len(seq1) || !bytes.Equal(seq1, payload[:len(seq1)]) {
		t.Fatalf("sequential read #1: n=%d err=%v", n, err)
	}
	seq2 := make([]byte, 4096)
	n, err = f.ReadAt(seq2, 64*1024)
	if err != nil || n != len(seq2) || !bytes.Equal(seq2, payload[64*1024:64*1024+4096]) {
		t.Fatalf("sequential read #2: n=%d err=%v", n, err)
	}
	ranges = mock.getRangeHeaders()
	if len(ranges) != 2 || ranges[0] != "bytes=0-65535" || ranges[1] != "bytes=0-524287" {
		t.Fatalf("expected adaptive ramp [bytes=0-65535, bytes=0-524287], got %v", ranges)
	}

	// 4. Cross-block read spanning block 0 (hit) and block 1 (miss: [524288..1048575]).
	buf3 := make([]byte, 4096)
	n, err = f.ReadAt(buf3, 524288-2048)
	if err != nil || n != 4096 {
		t.Fatalf("ReadAt #4: n=%d err=%v", n, err)
	}
	if !bytes.Equal(buf3, payload[524288-2048:524288+2048]) {
		t.Fatalf("ReadAt #4 cross-block payload mismatch")
	}
	ranges = mock.getRangeHeaders()
	if len(ranges) != 3 || ranges[2] != "bytes=524288-1048575" {
		t.Fatalf("expected 512KB cross-block fetch bytes=524288-1048575, got %v", ranges)
	}
}

func TestFinderJunkSuppression(t *testing.T) {
	mock, _, _, vfs := newTestEnv(t)
	mock.resetCalls()

	junkPaths := []string{
		"/.DS_Store",
		"/DCIM/.DS_Store",
		"/TailClip/.DS_Store",
		"/DCIM/Camera/._IMG_001.jpg",
		"/TailClip/._readme.txt",
		"/.Spotlight-V100",
		"/.Spotlight-V100/Store-V2",
		"/DCIM/.Trashes",
		"/.fseventsd",
		"/.fseventsd/fseventsd-uuid",
	}

	for _, jp := range junkPaths {
		if _, err := vfs.Stat(jp); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("Stat(%s): expected ErrNotExist, got %v", jp, err)
		}
		if _, err := vfs.Lstat(jp); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("Lstat(%s): expected ErrNotExist, got %v", jp, err)
		}
		if _, err := vfs.Open(jp); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("Open(%s): expected ErrNotExist, got %v", jp, err)
		}
		if _, err := vfs.Create(jp); !errors.Is(err, syscall.EROFS) {
			t.Fatalf("Create(%s): expected EROFS, got %v", jp, err)
		}
		if err := vfs.MkdirAll(jp, 0o755); !errors.Is(err, syscall.EROFS) {
			t.Fatalf("MkdirAll(%s): expected EROFS, got %v", jp, err)
		}
		if err := vfs.Remove(jp); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("Remove(%s): expected ErrNotExist, got %v", jp, err)
		}
	}

	// .metadata_never_index must appear as an empty readable 0444 file so Spotlight skips indexing.
	for _, mp := range []string{"/.metadata_never_index", "/DCIM/.metadata_never_index"} {
		info, err := vfs.Stat(mp)
		if err != nil {
			t.Fatalf("Stat(%s): %v", mp, err)
		}
		if info.IsDir() || info.Size() != 0 || info.Mode().Perm() != 0o444 {
			t.Fatalf("unexpected .metadata_never_index info: dir=%v size=%d mode=%o",
				info.IsDir(), info.Size(), info.Mode().Perm())
		}
		f, err := vfs.Open(mp)
		if err != nil {
			t.Fatalf("Open(%s): %v", mp, err)
		}
		b, err := io.ReadAll(f)
		_ = f.Close()
		if err != nil || len(b) != 0 {
			t.Fatalf("ReadAll(%s): len=%d err=%v", mp, len(b), err)
		}
	}

	if calls := mock.totalCalls.Load(); calls != 0 {
		t.Fatalf("expected ZERO HTTP calls for Finder junk paths, got %d", calls)
	}
}

func TestFileTokenProviderAndMetadataCache(t *testing.T) {
	mock := newMockAndroidFS()
	srv := httptest.NewServer(mock)
	defer srv.Close()

	tokFile := filepath.Join(t.TempDir(), "token")
	if err := os.WriteFile(tokFile, []byte(testBearerToken+"\n"), 0o600); err != nil {
		t.Fatalf("write token file: %v", err)
	}

	client := NewClient(ClientConfig{
		BaseURL:       srv.URL,
		TokenProvider: NewFileTokenProvider(tokFile),
		MetaCacheTTL:  2 * time.Second,
	})
	defer client.CloseIdleConnections()

	// List /TailClip -> 1 HTTP call, populates both listCache and statCache for children.
	entries, err := client.List(context.Background(), "tailclip", "")
	if err != nil || len(entries) != 1 || entries[0].Name != "readme.txt" {
		t.Fatalf("List downloads: entries=%+v err=%v", entries, err)
	}
	if mock.totalCalls.Load() != 1 {
		t.Fatalf("expected 1 HTTP call after List, got %d", mock.totalCalls.Load())
	}

	// Second List + child Stat should both hit LRU cache (0 additional HTTP calls).
	if _, err := client.List(context.Background(), "tailclip", ""); err != nil {
		t.Fatalf("cached List: %v", err)
	}
	if _, err := client.Stat(context.Background(), "tailclip", "readme.txt"); err != nil {
		t.Fatalf("cached Stat: %v", err)
	}
	if mock.totalCalls.Load() != 1 {
		t.Fatalf("expected 0 extra HTTP calls from cached List+Stat, total=%d", mock.totalCalls.Load())
	}
}

// fakeMountOps records mount/unmount/open operations and verifies that the
// loopback NFSv3 port is actually accepting TCP connections when MountNFS runs.
type fakeMountOps struct {
	mu       sync.Mutex
	mounted  map[string]int
	opened   []string
	unmounts []string
}

func newFakeMountOps() *fakeMountOps {
	return &fakeMountOps{mounted: make(map[string]int)}
}

func (f *fakeMountOps) MountNFS(ctx context.Context, port int, mountPoint string) error {
	// Verify loopback NFSv3 TCP server is live on 127.0.0.1:<port>.
	conn, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", port), 2*time.Second)
	if err != nil {
		return fmt.Errorf("loopback nfs port %d not reachable: %w", port, err)
	}
	_ = conn.Close()

	f.mu.Lock()
	f.mounted[mountPoint] = port
	f.mu.Unlock()
	return nil
}

func (f *fakeMountOps) UnmountNFS(ctx context.Context, mountPoint string) error {
	f.mu.Lock()
	delete(f.mounted, mountPoint)
	f.unmounts = append(f.unmounts, mountPoint)
	f.mu.Unlock()
	return nil
}

func (f *fakeMountOps) OpenInFinder(ctx context.Context, mountPoint string) error {
	f.mu.Lock()
	f.opened = append(f.opened, mountPoint)
	f.mu.Unlock()
	return nil
}

func TestPluginSocketIPCRoundTrip(t *testing.T) {
	mock := newMockAndroidFS()
	httpSrv := httptest.NewServer(mock)
	defer httpSrv.Close()

	parsedURL, err := url.Parse(httpSrv.URL)
	if err != nil {
		t.Fatalf("parse httptest url: %v", err)
	}
	host, portStr, err := net.SplitHostPort(parsedURL.Host)
	if err != nil {
		t.Fatalf("split host port: %v", err)
	}
	port, _ := strconv.Atoi(portStr)

	tmpDir := t.TempDir()
	sockPath := filepath.Join(tmpDir, "plugins.sock")
	mountBase := filepath.Join(tmpDir, "TailClip")

	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		t.Fatalf("listen unix: %v", err)
	}
	defer ln.Close()

	fakeOps := newFakeMountOps()
	mounts := NewMountManager(mountBase, StaticTokenProvider(testBearerToken), fakeOps)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	// Start plugin side in background.
	agentDone := make(chan error, 1)
	go func() {
		conn, err := DialPluginSocket(ctx, sockPath)
		if err != nil {
			agentDone <- err
			return
		}
		defer conn.Close()
		agent := NewPluginAgent(conn, mounts)
		agentDone <- agent.Run(ctx)
	}()

	// Accept Core side of plugins.sock.
	coreConn, err := ln.Accept()
	if err != nil {
		t.Fatalf("accept unix: %v", err)
	}
	defer coreConn.Close()

	reader := bufio.NewReader(coreConn)
	readMsg := func() map[string]any {
		t.Helper()
		_ = coreConn.SetReadDeadline(time.Now().Add(5 * time.Second))
		line, err := reader.ReadBytes('\n')
		if err != nil {
			t.Fatalf("read IPC frame: %v", err)
		}
		var m map[string]any
		if err := json.Unmarshal(line, &m); err != nil {
			t.Fatalf("unmarshal IPC frame %q: %v", string(line), err)
		}
		return m
	}
	sendMsg := func(v any) {
		t.Helper()
		b, err := json.Marshal(v)
		if err != nil {
			t.Fatalf("marshal IPC frame: %v", err)
		}
		b = append(b, '\n')
		if _, err := coreConn.Write(b); err != nil {
			t.Fatalf("write IPC frame: %v", err)
		}
	}

	// 1. Expect register frame.
	reg := readMsg()
	if reg["type"] != "register" || reg["plugin_id"] != PluginID || reg["version"] != PluginVersion {
		t.Fatalf("unexpected register frame: %+v", reg)
	}

	// 2. Send device_connected.
	dev := DeviceInfo{
		ID:           "dev-pixel-9",
		Name:         "Pixel 9",
		FreeBytes:    123456789,
		Capabilities: []string{"clipboard", "fs-explorer"},
		FSServer: &FSServerInfo{
			Host:   host,
			Port:   port,
			Shares: mock.shares,
		},
	}
	sendMsg(map[string]any{"type": "device_connected", "device": dev})

	// 3. Invoke browse_device -> expect status_update (mounted: true) + action_result (ok: true, error: nil).
	sendMsg(map[string]any{
		"type":       "invoke_action",
		"request_id": "req-1",
		"action_id":  "browse_device",
		"device_id":  "dev-pixel-9",
	})
	st1 := readMsg()
	if st1["type"] != "status_update" || st1["mounted"] != true || st1["device_id"] != "dev-pixel-9" {
		t.Fatalf("unexpected status_update #1: %+v", st1)
	}
	expectedMountPath := filepath.Join(mountBase, "Pixel 9")
	if st1["mount_path"] != expectedMountPath {
		t.Fatalf("expected mount_path=%q, got %v", expectedMountPath, st1["mount_path"])
	}
	res1 := readMsg()
	if res1["type"] != "action_result" || res1["request_id"] != "req-1" || res1["ok"] != true || res1["error"] != nil {
		t.Fatalf("unexpected action_result #1: %+v", res1)
	}

	// 4. Invoke unmount_device -> expect status_update (mounted: false) + action_result (ok: true).
	sendMsg(map[string]any{
		"type":       "invoke_action",
		"request_id": "req-2",
		"action_id":  "unmount_device",
		"device_id":  "dev-pixel-9",
	})
	st2 := readMsg()
	if st2["type"] != "status_update" || st2["mounted"] != false || st2["device_id"] != "dev-pixel-9" {
		t.Fatalf("unexpected status_update #2: %+v", st2)
	}
	res2 := readMsg()
	if res2["type"] != "action_result" || res2["request_id"] != "req-2" || res2["ok"] != true {
		t.Fatalf("unexpected action_result #2: %+v", res2)
	}

	// 5. Mount again, then send device_disconnected -> expect auto-unmount status_update.
	sendMsg(map[string]any{
		"type":       "invoke_action",
		"request_id": "req-3",
		"action_id":  "browse_device",
		"device_id":  "dev-pixel-9",
	})
	_ = readMsg() // status_update mounted:true
	_ = readMsg() // action_result ok:true

	sendMsg(map[string]any{
		"type":      "device_disconnected",
		"device_id": "dev-pixel-9",
	})
	st3 := readMsg()
	if st3["type"] != "status_update" || st3["mounted"] != false || st3["device_id"] != "dev-pixel-9" {
		t.Fatalf("expected auto-unmount status_update on disconnect, got %+v", st3)
	}

	// 6. Reconnect, mount, and invoke unmount_all.
	sendMsg(map[string]any{"type": "device_connected", "device": dev})
	sendMsg(map[string]any{
		"type":       "invoke_action",
		"request_id": "req-4",
		"action_id":  "browse_device",
		"device_id":  "dev-pixel-9",
	})
	_ = readMsg()
	_ = readMsg()

	sendMsg(map[string]any{
		"type":       "invoke_action",
		"request_id": "req-5",
		"action_id":  "unmount_all",
	})
	st4 := readMsg()
	if st4["type"] != "status_update" || st4["mounted"] != false {
		t.Fatalf("expected status_update(mounted:false) on unmount_all, got %+v", st4)
	}
	res5 := readMsg()
	if res5["type"] != "action_result" || res5["request_id"] != "req-5" || res5["ok"] != true {
		t.Fatalf("unexpected action_result for unmount_all: %+v", res5)
	}

	// 7. Send shutdown -> plugin exits cleanly.
	sendMsg(map[string]any{"type": "shutdown"})

	select {
	case err := <-agentDone:
		if err != nil {
			t.Fatalf("PluginAgent exited with error: %v", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for PluginAgent shutdown")
	}
}

func TestSingleflightDeduplication(t *testing.T) {
	mock := newMockAndroidFS()
	payload := make([]byte, 2*512*1024)
	for i := range payload {
		payload[i] = byte((i*13 + 7) & 0xff)
	}
	mock.setFile("tailclip", "photo_grid.bin", payload)

	// Wrap mock with a small artificial delay so concurrent requests reliably overlap in flight.
	delayed := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		time.Sleep(40 * time.Millisecond)
		mock.ServeHTTP(w, r)
	})
	srv := httptest.NewServer(delayed)
	defer srv.Close()

	client := NewClient(ClientConfig{
		BaseURL:       srv.URL,
		TokenProvider: StaticTokenProvider(testBearerToken),
	})
	defer client.CloseIdleConnections()

	// 1. 16 concurrent reads of different offsets inside the SAME 512 KB block (block 0) -> 1 HTTP call.
	mock.resetCalls()
	const workers = 16
	var wg sync.WaitGroup
	errs := make(chan error, workers)
	start := make(chan struct{})
	for i := 0; i < workers; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			<-start
			off := int64(idx * 4096)
			buf := make([]byte, 2048)
			n, err := client.ReadAt(context.Background(), "tailclip", "photo_grid.bin", buf, off, int64(len(payload)))
			if err != nil {
				errs <- fmt.Errorf("worker %d ReadAt error: %w", idx, err)
				return
			}
			if n != 2048 || !bytes.Equal(buf, payload[off:off+2048]) {
				errs <- fmt.Errorf("worker %d payload mismatch (n=%d)", idx, n)
				return
			}
		}(i)
	}
	close(start)
	wg.Wait()
	close(errs)
	for err := range errs {
		t.Fatal(err)
	}
	if calls := mock.totalCalls.Load(); calls != 1 {
		t.Fatalf("expected singleflight to coalesce %d concurrent block reads into 1 HTTP request, got %d", workers, calls)
	}
	if misses := client.BlockCacheMisses.Load(); misses != 1 {
		t.Fatalf("expected 1 block cache miss, got %d", misses)
	}

	// 2. Concurrent identical List requests -> 1 HTTP call.
	client.ClearCaches()
	mock.resetCalls()
	startList := make(chan struct{})
	listErrs := make(chan error, workers)
	for i := 0; i < workers; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			<-startList
			entries, err := client.List(context.Background(), "tailclip", "")
			if err != nil {
				listErrs <- err
				return
			}
			if len(entries) < 2 {
				listErrs <- fmt.Errorf("unexpected entries count: %d", len(entries))
			}
		}()
	}
	close(startList)
	wg.Wait()
	close(listErrs)
	for err := range listErrs {
		t.Fatal(err)
	}
	if calls := mock.totalCalls.Load(); calls != 1 {
		t.Fatalf("expected singleflight to coalesce %d concurrent List calls into 1 HTTP request, got %d", workers, calls)
	}

	// 3. Concurrent identical Stat requests -> 1 HTTP call.
	client.ClearCaches()
	mock.resetCalls()
	startStat := make(chan struct{})
	statErrs := make(chan error, workers)
	for i := 0; i < workers; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			<-startStat
			entry, err := client.Stat(context.Background(), "tailclip", "readme.txt")
			if err != nil {
				statErrs <- err
				return
			}
			if entry.Name != "readme.txt" {
				statErrs <- fmt.Errorf("unexpected stat entry: %+v", entry)
			}
		}()
	}
	close(startStat)
	wg.Wait()
	close(statErrs)
	for err := range statErrs {
		t.Fatal(err)
	}
	if calls := mock.totalCalls.Load(); calls != 1 {
		t.Fatalf("expected singleflight to coalesce %d concurrent Stat calls into 1 HTTP request, got %d", workers, calls)
	}
}

func TestDeviceUpdatedAutoUnmount(t *testing.T) {
	mock := newMockAndroidFS()
	httpSrv := httptest.NewServer(mock)
	defer httpSrv.Close()

	parsedURL, err := url.Parse(httpSrv.URL)
	if err != nil {
		t.Fatalf("parse httptest url: %v", err)
	}
	host, portStr, err := net.SplitHostPort(parsedURL.Host)
	if err != nil {
		t.Fatalf("split host port: %v", err)
	}
	port, _ := strconv.Atoi(portStr)

	tmpDir := t.TempDir()
	sockPath := filepath.Join(tmpDir, "plugins.sock")
	mountBase := filepath.Join(tmpDir, "TailClip")

	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		t.Fatalf("listen unix: %v", err)
	}
	defer ln.Close()

	fakeOps := newFakeMountOps()
	mounts := NewMountManager(mountBase, StaticTokenProvider(testBearerToken), fakeOps)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	agentDone := make(chan error, 1)
	go func() {
		conn, err := DialPluginSocket(ctx, sockPath)
		if err != nil {
			agentDone <- err
			return
		}
		defer conn.Close()
		agent := NewPluginAgent(conn, mounts)
		agentDone <- agent.Run(ctx)
	}()

	coreConn, err := ln.Accept()
	if err != nil {
		t.Fatalf("accept unix: %v", err)
	}
	defer coreConn.Close()

	reader := bufio.NewReader(coreConn)
	readMsg := func() map[string]any {
		t.Helper()
		_ = coreConn.SetReadDeadline(time.Now().Add(5 * time.Second))
		line, err := reader.ReadBytes('\n')
		if err != nil {
			t.Fatalf("read IPC frame: %v", err)
		}
		var m map[string]any
		if err := json.Unmarshal(line, &m); err != nil {
			t.Fatalf("unmarshal IPC frame %q: %v", string(line), err)
		}
		return m
	}
	sendMsg := func(v any) {
		t.Helper()
		b, err := json.Marshal(v)
		if err != nil {
			t.Fatalf("marshal IPC frame: %v", err)
		}
		b = append(b, '\n')
		if _, err := coreConn.Write(b); err != nil {
			t.Fatalf("write IPC frame: %v", err)
		}
	}

	// Register frame
	_ = readMsg()

	dev := DeviceInfo{
		ID:           "dev-pause-test",
		Name:         "Pixel 9 Pro",
		FreeBytes:    987654321,
		Capabilities: []string{"clipboard", "fs-explorer"},
		FSServer: &FSServerInfo{
			Host:   host,
			Port:   port,
			Shares: mock.shares,
		},
	}
	sendMsg(map[string]any{"type": "device_connected", "device": dev})
	sendMsg(map[string]any{
		"type":       "invoke_action",
		"request_id": "req-mount-1",
		"action_id":  "browse_device",
		"device_id":  dev.ID,
	})
	stMount := readMsg()
	if stMount["type"] != "status_update" || stMount["mounted"] != true {
		t.Fatalf("expected mounted=true status_update, got %+v", stMount)
	}
	_ = readMsg() // action_result

	// Case 1: device_updated with fs_server == nil (e.g., Android paused TailClip) -> auto-unmount.
	pausedDev := DeviceInfo{
		ID:           dev.ID,
		Name:         dev.Name,
		FreeBytes:    dev.FreeBytes,
		Capabilities: []string{"clipboard", "fs-explorer"},
		FSServer:     nil,
	}
	sendMsg(map[string]any{"type": "device_updated", "device": pausedDev})
	stUnmount1 := readMsg()
	if stUnmount1["type"] != "status_update" || stUnmount1["mounted"] != false || stUnmount1["device_id"] != dev.ID {
		t.Fatalf("expected auto-unmount status_update(mounted:false) when fs_server==nil, got %+v", stUnmount1)
	}
	if active := mounts.Active(); len(active) != 0 {
		t.Fatalf("expected 0 active mounts after fs_server==nil, got %d", len(active))
	}

	// Case 2: re-enable fs_server, mount again, then send device_updated without fs-explorer capability.
	sendMsg(map[string]any{"type": "device_updated", "device": dev})
	sendMsg(map[string]any{
		"type":       "invoke_action",
		"request_id": "req-mount-2",
		"action_id":  "browse_device",
		"device_id":  dev.ID,
	})
	_ = readMsg() // status_update mounted:true
	_ = readMsg() // action_result

	noCapDev := DeviceInfo{
		ID:           dev.ID,
		Name:         dev.Name,
		FreeBytes:    dev.FreeBytes,
		Capabilities: []string{"clipboard"},
		FSServer:     dev.FSServer,
	}
	sendMsg(map[string]any{"type": "device_updated", "device": noCapDev})
	stUnmount2 := readMsg()
	if stUnmount2["type"] != "status_update" || stUnmount2["mounted"] != false || stUnmount2["device_id"] != dev.ID {
		t.Fatalf("expected auto-unmount status_update(mounted:false) when fs-explorer capability removed, got %+v", stUnmount2)
	}
	if active := mounts.Active(); len(active) != 0 {
		t.Fatalf("expected 0 active mounts after capability removal, got %d", len(active))
	}

	sendMsg(map[string]any{"type": "shutdown"})
	select {
	case err := <-agentDone:
		if err != nil {
			t.Fatalf("PluginAgent exited with error: %v", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for PluginAgent shutdown")
	}
}

func TestOnlyTailClipShareWritable(t *testing.T) {
	mock := newMockAndroidFS()
	// Even if Android advertises a non-tailclip share with mode="rw", the plugin
	// must treat it as strictly read-only (0555/0444, EROFS on writes).
	now := time.Now().UnixMilli()
	mock.shares = append(mock.shares, Share{ID: "downloads", Name: "Downloads", Mode: "rw"})
	mock.shareByID["downloads"] = Share{ID: "downloads", Name: "Downloads", Mode: "rw"}
	mock.files["downloads"] = map[string]*mockNode{
		"":         {isDir: true, mtimeMs: now},
		"note.txt": {isDir: false, data: []byte("ro-enforced"), mtimeMs: now},
	}

	srv := httptest.NewServer(mock)
	defer srv.Close()

	client := NewClient(ClientConfig{
		BaseURL:       srv.URL,
		TokenProvider: StaticTokenProvider(testBearerToken),
	})
	defer client.CloseIdleConnections()

	vfs := NewVirtualFS(client, mock.shares)

	dirInfo, err := vfs.Stat("/Downloads")
	if err != nil {
		t.Fatalf("Stat(/Downloads): %v", err)
	}
	if dirInfo.Mode().Perm() != 0o555 {
		t.Fatalf("expected non-tailclip share dir mode 0555 even when mode=rw, got %o", dirInfo.Mode().Perm())
	}
	fileInfo, err := vfs.Stat("/Downloads/note.txt")
	if err != nil {
		t.Fatalf("Stat(/Downloads/note.txt): %v", err)
	}
	if fileInfo.Mode().Perm() != 0o444 {
		t.Fatalf("expected non-tailclip file mode 0444 even when mode=rw, got %o", fileInfo.Mode().Perm())
	}

	mock.resetCalls()
	if _, err := vfs.Create("/Downloads/new.txt"); !errors.Is(err, syscall.EROFS) {
		t.Fatalf("Create on non-tailclip rw share: expected EROFS, got %v", err)
	}
	if err := vfs.MkdirAll("/Downloads/sub", 0o755); !errors.Is(err, syscall.EROFS) {
		t.Fatalf("MkdirAll on non-tailclip rw share: expected EROFS, got %v", err)
	}
	if err := vfs.Remove("/Downloads/note.txt"); !errors.Is(err, syscall.EROFS) {
		t.Fatalf("Remove on non-tailclip rw share: expected EROFS, got %v", err)
	}
	if err := vfs.Rename("/Downloads/note.txt", "/Downloads/note2.txt"); !errors.Is(err, syscall.EROFS) {
		t.Fatalf("Rename on non-tailclip rw share: expected EROFS, got %v", err)
	}
	if err := vfs.Chmod("/Downloads/note.txt", 0o644); !errors.Is(err, syscall.EROFS) {
		t.Fatalf("Chmod on non-tailclip rw share: expected EROFS, got %v", err)
	}
	if calls := mock.totalCalls.Load(); calls != 0 {
		t.Fatalf("expected 0 HTTP calls for rejected writes on non-tailclip share, got %d", calls)
	}
}

func TestTailClipTrashHidden(t *testing.T) {
	mock, _, _, vfs := newTestEnv(t)
	now := time.Now().UnixMilli()
	mock.mu.Lock()
	mock.files["tailclip"][".tailclip-trash"] = &mockNode{isDir: true, mtimeMs: now}
	mock.files["tailclip"][".tailclip-trash/20261217"] = &mockNode{isDir: true, mtimeMs: now}
	mock.files["tailclip"][".tailclip-trash/20261217/deleted.txt"] = &mockNode{
		isDir:   false,
		data:    []byte("trashed"),
		mtimeMs: now,
	}
	mock.mu.Unlock()

	entries, err := vfs.ReadDir("/TailClip")
	if err != nil {
		t.Fatalf("ReadDir(/TailClip): %v", err)
	}
	for _, e := range entries {
		if e.Name() == ".tailclip-trash" {
			t.Fatalf(".tailclip-trash must be hidden from ReadDir(/TailClip)")
		}
	}

	mock.resetCalls()
	trashPaths := []string{
		"/TailClip/.tailclip-trash",
		"/TailClip/.tailclip-trash/20261217",
		"/TailClip/.tailclip-trash/20261217/deleted.txt",
	}
	for _, tp := range trashPaths {
		if _, err := vfs.Stat(tp); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("Stat(%s): expected ErrNotExist, got %v", tp, err)
		}
		if _, err := vfs.Open(tp); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("Open(%s): expected ErrNotExist, got %v", tp, err)
		}
		if _, err := vfs.ReadDir(tp); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("ReadDir(%s): expected ErrNotExist, got %v", tp, err)
		}
		if _, err := vfs.Create(tp); !errors.Is(err, syscall.EROFS) {
			t.Fatalf("Create(%s): expected EROFS, got %v", tp, err)
		}
		if err := vfs.MkdirAll(tp, 0o755); !errors.Is(err, syscall.EROFS) {
			t.Fatalf("MkdirAll(%s): expected EROFS, got %v", tp, err)
		}
		if err := vfs.Remove(tp); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("Remove(%s): expected ErrNotExist, got %v", tp, err)
		}
	}
	if calls := mock.totalCalls.Load(); calls != 0 {
		t.Fatalf("expected 0 HTTP calls for .tailclip-trash paths, got %d", calls)
	}
}

func TestMonthViewGroupingAndMapping(t *testing.T) {
	mock := newMockAndroidFS()
	var readCalls atomic.Int64
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/fs/read" {
			readCalls.Add(1)
		}
		mock.ServeHTTP(w, r)
	})
	srv := httptest.NewServer(handler)
	defer srv.Close()

	client := NewClient(ClientConfig{
		BaseURL:       srv.URL,
		TokenProvider: StaticTokenProvider(testBearerToken),
	})
	defer client.CloseIdleConnections()
	vfs := NewVirtualFS(client, mock.shares)

	// Populate /DCIM/Small with exactly 200 files (at threshold -> stays flat).
	tsNov := time.Date(2026, 11, 15, 12, 0, 0, 0, time.UTC).UnixMilli()
	tsDec := time.Date(2026, 12, 10, 8, 30, 0, 0, time.UTC).UnixMilli()
	mock.mu.Lock()
	mock.files["dcim"]["Small"] = &mockNode{isDir: true, mtimeMs: tsDec}
	for i := 0; i < monthViewThreshold; i++ {
		name := fmt.Sprintf("Small/S_%03d.jpg", i)
		mock.files["dcim"][name] = &mockNode{isDir: false, data: []byte("small"), mtimeMs: tsNov}
	}

	// Populate /DCIM/Camera with 210 files across 2026-11, 2026-12, and mtime=0 (1970-01),
	// plus a real subdir "2026-12" (collides with virtual month) and a real subdir "RAW".
	delete(mock.files["dcim"], "Camera/IMG_001.jpg")
	mock.files["dcim"]["Camera"] = &mockNode{isDir: true, mtimeMs: tsDec}
	mock.files["dcim"]["Camera/RAW"] = &mockNode{isDir: true, mtimeMs: tsDec}
	mock.files["dcim"]["Camera/RAW/shot.dng"] = &mockNode{isDir: false, data: []byte("raw-dng"), mtimeMs: tsDec}
	mock.files["dcim"]["Camera/2026-12"] = &mockNode{isDir: true, mtimeMs: tsDec}
	mock.files["dcim"]["Camera/2026-12/real.txt"] = &mockNode{isDir: false, data: []byte("real-subdir-file"), mtimeMs: tsDec}

	for i := 0; i < 100; i++ {
		name := fmt.Sprintf("Camera/NOV_%03d.jpg", i)
		mock.files["dcim"][name] = &mockNode{
			isDir:   false,
			data:    []byte(fmt.Sprintf("nov-photo-%03d", i)),
			mtimeMs: tsNov,
		}
	}
	for i := 0; i < 105; i++ {
		name := fmt.Sprintf("Camera/DEC_%03d.jpg", i)
		mock.files["dcim"][name] = &mockNode{
			isDir:   false,
			data:    []byte(fmt.Sprintf("dec-photo-%03d", i)),
			mtimeMs: tsDec,
		}
	}
	for i := 0; i < 5; i++ {
		name := fmt.Sprintf("Camera/ZERO_%03d.jpg", i)
		mock.files["dcim"][name] = &mockNode{
			isDir:   false,
			data:    []byte(fmt.Sprintf("zero-photo-%03d", i)),
			mtimeMs: 0,
		}
	}

	// Also populate /TailClip with 250 files: month view must NEVER apply to tailclip.
	for i := 0; i < 250; i++ {
		name := fmt.Sprintf("clip_%03d.txt", i)
		mock.files["tailclip"][name] = &mockNode{isDir: false, data: []byte("clip"), mtimeMs: tsDec}
	}
	mock.mu.Unlock()

	// 1. <=200 files stays flat.
	smallEntries, err := vfs.ReadDir("/DCIM/Small")
	if err != nil {
		t.Fatalf("ReadDir(/DCIM/Small): %v", err)
	}
	if len(smallEntries) != monthViewThreshold {
		t.Fatalf("expected %d flat entries in /DCIM/Small, got %d", monthViewThreshold, len(smallEntries))
	}

	// 2. >200 files in RO /DCIM/Camera shows virtual month folders + real subdirs, reading 0 file bytes.
	camEntries, err := vfs.ReadDir("/DCIM/Camera")
	if err != nil {
		t.Fatalf("ReadDir(/DCIM/Camera): %v", err)
	}
	if readCalls.Load() != 0 {
		t.Fatalf("ReadDir must not read any file bytes, got %d /fs/read calls", readCalls.Load())
	}
	gotNames := make([]string, len(camEntries))
	for i, e := range camEntries {
		gotNames[i] = e.Name()
		if !e.IsDir() || e.Mode().Perm() != 0o555 {
			t.Fatalf("expected 0555 dir in /DCIM/Camera, got %s dir=%v mode=%o", e.Name(), e.IsDir(), e.Mode().Perm())
		}
	}
	wantNames := []string{"1970-01", "2026-11", "2026-12", "2026-12 (files)", "RAW"}
	if strings.Join(gotNames, ",") != strings.Join(wantNames, ",") {
		t.Fatalf("unexpected /DCIM/Camera entries: got %v, want %v", gotNames, wantNames)
	}

	// 3. Real colliding subdir /DCIM/Camera/2026-12 still serves its real contents.
	realSub, err := vfs.ReadDir("/DCIM/Camera/2026-12")
	if err != nil || len(realSub) != 1 || realSub[0].Name() != "real.txt" {
		t.Fatalf("ReadDir real subdir /DCIM/Camera/2026-12: entries=%+v err=%v", realSub, err)
	}
	rf, err := vfs.Open("/DCIM/Camera/2026-12/real.txt")
	if err != nil {
		t.Fatalf("Open real subdir file: %v", err)
	}
	rb, _ := io.ReadAll(rf)
	_ = rf.Close()
	if string(rb) != "real-subdir-file" {
		t.Fatalf("unexpected real subdir content: %q", string(rb))
	}

	// 4. Virtual month folder listings and Stat/Open/Read path mapping.
	novEntries, err := vfs.ReadDir("/DCIM/Camera/2026-11")
	if err != nil || len(novEntries) != 100 {
		t.Fatalf("ReadDir(/DCIM/Camera/2026-11): len=%d err=%v", len(novEntries), err)
	}
	decVirtEntries, err := vfs.ReadDir("/DCIM/Camera/2026-12 (files)")
	if err != nil || len(decVirtEntries) != 105 {
		t.Fatalf("ReadDir(/DCIM/Camera/2026-12 (files)): len=%d err=%v", len(decVirtEntries), err)
	}
	zeroEntries, err := vfs.ReadDir("/DCIM/Camera/1970-01")
	if err != nil || len(zeroEntries) != 5 {
		t.Fatalf("ReadDir(/DCIM/Camera/1970-01): len=%d err=%v", len(zeroEntries), err)
	}

	// Stat on virtual month dir and virtual file path.
	dirInfo, err := vfs.Stat("/DCIM/Camera/2026-11")
	if err != nil || !dirInfo.IsDir() || dirInfo.Mode().Perm() != 0o555 {
		t.Fatalf("Stat virtual month dir: info=%+v err=%v", dirInfo, err)
	}
	fInfo, err := vfs.Stat("/DCIM/Camera/2026-11/NOV_042.jpg")
	if err != nil || fInfo.IsDir() || fInfo.Mode().Perm() != 0o444 || fInfo.Size() != int64(len("nov-photo-042")) {
		t.Fatalf("Stat virtual month file: info=%+v err=%v", fInfo, err)
	}

	// Open + Read through virtual month path maps back to Camera/NOV_042.jpg and Camera/DEC_007.jpg.
	for _, tc := range []struct {
		vpath string
		want  string
	}{
		{"/DCIM/Camera/2026-11/NOV_042.jpg", "nov-photo-042"},
		{"/DCIM/Camera/2026-12 (files)/DEC_007.jpg", "dec-photo-007"},
		{"/DCIM/Camera/1970-01/ZERO_002.jpg", "zero-photo-002"},
	} {
		f, err := vfs.Open(tc.vpath)
		if err != nil {
			t.Fatalf("Open(%s): %v", tc.vpath, err)
		}
		got, err := io.ReadAll(f)
		_ = f.Close()
		if err != nil || string(got) != tc.want {
			t.Fatalf("Read(%s): got=%q want=%q err=%v", tc.vpath, string(got), tc.want, err)
		}
	}

	// Wrong month or nonexistent file returns ErrNotExist.
	if _, err := vfs.Stat("/DCIM/Camera/2026-11/DEC_007.jpg"); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("expected ErrNotExist for file in wrong month, got %v", err)
	}
	if _, err := vfs.Open("/DCIM/Camera/2026-11/missing.jpg"); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("expected ErrNotExist for missing file in month, got %v", err)
	}

	// 5. Write/Rename/Remove/MkdirAll inside virtual month folder all return EROFS.
	if _, err := vfs.Create("/DCIM/Camera/2026-11/new.jpg"); !errors.Is(err, syscall.EROFS) {
		t.Fatalf("Create in month folder: expected EROFS, got %v", err)
	}
	if err := vfs.Rename("/DCIM/Camera/2026-11/NOV_042.jpg", "/DCIM/Camera/2026-11/x.jpg"); !errors.Is(err, syscall.EROFS) {
		t.Fatalf("Rename in month folder: expected EROFS, got %v", err)
	}
	if err := vfs.Remove("/DCIM/Camera/2026-11/NOV_042.jpg"); !errors.Is(err, syscall.EROFS) {
		t.Fatalf("Remove in month folder: expected EROFS, got %v", err)
	}
	if err := vfs.MkdirAll("/DCIM/Camera/2026-11/sub", 0o755); !errors.Is(err, syscall.EROFS) {
		t.Fatalf("MkdirAll in month folder: expected EROFS, got %v", err)
	}

	// 6. TailClip share never uses month view (neither rw nor ro).
	tcEntries, err := vfs.ReadDir("/TailClip")
	if err != nil {
		t.Fatalf("ReadDir(/TailClip): %v", err)
	}
	if len(tcEntries) < 250 {
		t.Fatalf("expected flat listing (>=250 entries) in /TailClip, got %d", len(tcEntries))
	}
	vfs.UpdateShares([]Share{
		{ID: "dcim", Name: "DCIM", Mode: "ro"},
		{ID: "tailclip", Name: "TailClip", Mode: "ro"},
	})
	tcROEntries, err := vfs.ReadDir("/TailClip")
	if err != nil {
		t.Fatalf("ReadDir(/TailClip) in ro mode: %v", err)
	}
	if len(tcROEntries) < 250 {
		t.Fatalf("expected flat listing in /TailClip even in ro mode, got %d", len(tcROEntries))
	}
}

func TestConcurrentReadCapHolds(t *testing.T) {
	mock := newMockAndroidFS()
	const numFiles = 20
	for i := 0; i < numFiles; i++ {
		payload := bytes.Repeat([]byte{byte('a' + (i % 26))}, 4096)
		mock.setFile("dcim", fmt.Sprintf("Camera/F_%02d.bin", i), payload)
	}

	var curReads atomic.Int64
	var peakReads atomic.Int64
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/fs/read" {
			n := curReads.Add(1)
			for {
				p := peakReads.Load()
				if n <= p || peakReads.CompareAndSwap(p, n) {
					break
				}
			}
			time.Sleep(35 * time.Millisecond)
			curReads.Add(-1)
		}
		mock.ServeHTTP(w, r)
	})
	srv := httptest.NewServer(handler)
	defer srv.Close()

	client := NewClient(ClientConfig{
		BaseURL:       srv.URL,
		TokenProvider: StaticTokenProvider(testBearerToken),
	})
	defer client.CloseIdleConnections()

	var wg sync.WaitGroup
	errs := make(chan error, numFiles)
	start := make(chan struct{})
	for i := 0; i < numFiles; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			<-start
			buf := make([]byte, 4096)
			n, err := client.ReadAt(context.Background(), "dcim", fmt.Sprintf("Camera/F_%02d.bin", idx), buf, 0, 4096)
			if err != nil || n != 4096 {
				errs <- fmt.Errorf("file %d: n=%d err=%v", idx, n, err)
				return
			}
			wantByte := byte('a' + (idx % 26))
			if buf[0] != wantByte || buf[4095] != wantByte {
				errs <- fmt.Errorf("file %d: unexpected byte %q", idx, buf[0])
			}
		}(i)
	}
	close(start)
	wg.Wait()
	close(errs)
	for err := range errs {
		t.Fatal(err)
	}

	if peak := peakReads.Load(); peak > DefaultMaxConcurrentReads {
		t.Fatalf("server observed %d concurrent /fs/read requests, exceeding cap %d", peak, DefaultMaxConcurrentReads)
	}
	if peak := client.MaxInFlightReads.Load(); peak > DefaultMaxConcurrentReads {
		t.Fatalf("client MaxInFlightReads=%d exceeds cap %d", peak, DefaultMaxConcurrentReads)
	}
	if peak := peakReads.Load(); peak < 2 {
		t.Fatalf("expected concurrent reads to overlap (peak=%d)", peak)
	}
}

func TestStatNotBlockedBySaturatedReads(t *testing.T) {
	mock := newMockAndroidFS()
	const numBlocked = DefaultMaxConcurrentReads + 4
	for i := 0; i < numBlocked; i++ {
		mock.setFile("dcim", fmt.Sprintf("Camera/SLOW_%02d.bin", i), bytes.Repeat([]byte("z"), 4096))
	}

	readStarted := make(chan struct{}, numBlocked)
	releaseReads := make(chan struct{})
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/fs/read" {
			readStarted <- struct{}{}
			<-releaseReads
		}
		mock.ServeHTTP(w, r)
	})
	srv := httptest.NewServer(handler)
	defer srv.Close()

	client := NewClient(ClientConfig{
		BaseURL:       srv.URL,
		TokenProvider: StaticTokenProvider(testBearerToken),
	})
	defer client.CloseIdleConnections()

	// Saturate all 4 read slots plus 4 queued waiters.
	var wg sync.WaitGroup
	for i := 0; i < numBlocked; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			buf := make([]byte, 1024)
			_, _ = client.ReadAt(context.Background(), "dcim", fmt.Sprintf("Camera/SLOW_%02d.bin", idx), buf, 0, 4096)
		}(i)
	}

	// Wait until all DefaultMaxConcurrentReads slots are actively blocked in /fs/read.
	for i := 0; i < DefaultMaxConcurrentReads; i++ {
		select {
		case <-readStarted:
		case <-time.After(3 * time.Second):
			close(releaseReads)
			t.Fatalf("timed out waiting for read slot %d to saturate", i)
		}
	}

	// While reads are completely saturated, Stat and List on the fast lane must succeed promptly.
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()

	entry, err := client.Stat(ctx, "dcim", "Camera/IMG_001.jpg")
	if err != nil {
		close(releaseReads)
		t.Fatalf("Stat blocked or failed while reads saturated: %v", err)
	}
	if entry.Name != "IMG_001.jpg" {
		close(releaseReads)
		t.Fatalf("unexpected Stat entry: %+v", entry)
	}

	entries, err := client.List(ctx, "dcim", "Camera")
	if err != nil {
		close(releaseReads)
		t.Fatalf("List blocked or failed while reads saturated: %v", err)
	}
	if len(entries) < numBlocked {
		close(releaseReads)
		t.Fatalf("unexpected List count: %d", len(entries))
	}

	// Unblock all reads and ensure clean completion.
	close(releaseReads)
	wg.Wait()
}

