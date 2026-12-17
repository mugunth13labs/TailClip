package main

import (
	"bytes"
	"container/list"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

const (
	DefaultMetaTimeout         = 5 * time.Second
	DefaultIOTimeout           = 15 * time.Second
	DefaultMetaCacheTTL        = 15 * time.Second
	DefaultMetaCacheMaxEntries = 50_000
	DefaultBlockSize           = 512 * 1024 // 512 KB
	DefaultBlockCacheMaxBlocks = 128        // 64 MB max RAM per device

	// DefaultSmallBlockSize is the size fetched for a first or random read.
	// Sequential reads ramp up to the full DefaultBlockSize.
	DefaultSmallBlockSize = 64 * 1024
	// DefaultMaxConcurrentReads caps simultaneous /fs/read HTTP requests so
	// list/stat on the fast lane are never starved by bulk reads.
	DefaultMaxConcurrentReads = 4
)

// Share represents an advertised Android FileExplorerServer share root.
type Share struct {
	ID   string `json:"id"`
	Name string `json:"name"`
	Mode string `json:"mode"` // "ro" or "rw"
}

// IsReadWrite reports whether the share permits mutating operations.
//
// Only the share whose id is TailClipShareID ("tailclip") is ever writable;
// every other share is read-only regardless of the advertised mode.
func (s Share) IsReadWrite() bool {
	return s.ID == TailClipShareID && strings.EqualFold(s.Mode, "rw")
}

// TailClipShareID is the only share id that accepts writes/deletes.
const TailClipShareID = "tailclip"

// Entry represents a file or directory entry returned by /fs/list or /fs/stat.
type Entry struct {
	Name    string `json:"name"`
	IsDir   bool   `json:"is_dir"`
	Size    int64  `json:"size"`
	MtimeMs int64  `json:"mtime_ms"`
}

// ModTime returns Entry.MtimeMs as a time.Time.
func (e Entry) ModTime() time.Time {
	if e.MtimeMs <= 0 {
		return time.Time{}
	}
	return time.UnixMilli(e.MtimeMs)
}

// TokenProvider returns the current Bearer token.
type TokenProvider func() (string, error)

// NewFileTokenProvider returns a TokenProvider that reads and caches the Bearer
// token from tokenPath, automatically refreshing if the file's mtime changes.
func NewFileTokenProvider(tokenPath string) TokenProvider {
	var (
		mu      sync.Mutex
		cached  string
		modTime time.Time
	)
	return func() (string, error) {
		mu.Lock()
		defer mu.Unlock()

		info, err := os.Stat(tokenPath)
		if err != nil {
			return "", fmt.Errorf("stat token file %s: %w", tokenPath, err)
		}
		if cached != "" && info.ModTime().Equal(modTime) {
			return cached, nil
		}
		raw, err := os.ReadFile(tokenPath)
		if err != nil {
			return "", fmt.Errorf("read token file %s: %w", tokenPath, err)
		}
		tok := strings.TrimSpace(string(raw))
		if tok == "" {
			return "", errors.New("token file is empty")
		}
		cached = tok
		modTime = info.ModTime()
		return cached, nil
	}
}

// StaticTokenProvider returns a TokenProvider that always returns tok.
func StaticTokenProvider(tok string) TokenProvider {
	return func() (string, error) {
		return tok, nil
	}
}

// ClientConfig configures an Android FileExplorerServer HTTP client.
type ClientConfig struct {
	BaseURL             string
	TokenProvider       TokenProvider
	MetaTimeout         time.Duration
	IOTimeout           time.Duration
	MetaCacheTTL        time.Duration
	MetaCacheMaxEntries int
	BlockSize           int
	BlockCacheMaxBlocks int
	HTTPClient          *http.Client
}

// Client talks to Android's FileExplorerServer over Tailscale HTTP/1.1 with
// Bearer authentication, LRU metadata caching, and 512 KB block read caching.
type Client struct {
	baseURL       string
	tokenProvider TokenProvider
	metaTimeout   time.Duration
	ioTimeout     time.Duration
	blockSize     int
	httpClient    *http.Client // bulk lane: /fs/read, /fs/write
	metaClient    *http.Client // fast lane: list/stat/mkdir/delete/rename/shares

	smallBlockSize int
	readSem        chan struct{}
	inFlightReads  atomic.Int64
	// MaxInFlightReads records the peak number of concurrent /fs/read requests.
	MaxInFlightReads atomic.Int64

	seqMu  sync.Mutex
	seqEnd map[string]int64 // last read end offset per file, for ramp detection

	listCache  *ttlLRU[string, []Entry]
	statCache  *ttlLRU[string, Entry]
	blockCache *blockLRU

	listSF  sfGroup[string, []Entry]
	statSF  sfGroup[string, Entry]
	blockSF sfGroup[blockKey, []byte]

	// Observability counters (used in tests and diagnostics).
	BlockCacheHits   atomic.Int64
	BlockCacheMisses atomic.Int64
}

// NewClient creates a configured FileExplorerServer client.
func NewClient(cfg ClientConfig) *Client {
	metaTimeout := cfg.MetaTimeout
	if metaTimeout <= 0 {
		metaTimeout = DefaultMetaTimeout
	}
	ioTimeout := cfg.IOTimeout
	if ioTimeout <= 0 {
		ioTimeout = DefaultIOTimeout
	}
	metaTTL := cfg.MetaCacheTTL
	if metaTTL <= 0 {
		metaTTL = DefaultMetaCacheTTL
	}
	metaMax := cfg.MetaCacheMaxEntries
	if metaMax <= 0 {
		metaMax = DefaultMetaCacheMaxEntries
	}
	blockSize := cfg.BlockSize
	if blockSize <= 0 {
		blockSize = DefaultBlockSize
	}
	blockMax := cfg.BlockCacheMaxBlocks
	if blockMax <= 0 {
		blockMax = DefaultBlockCacheMaxBlocks
	}

	httpClient := cfg.HTTPClient
	metaClient := cfg.HTTPClient
	newTransport := func() *http.Transport {
		return &http.Transport{
			Proxy: nil, // Direct over Tailscale/loopback
			DialContext: (&net.Dialer{
				Timeout:   3 * time.Second,
				KeepAlive: 30 * time.Second,
			}).DialContext,
			MaxIdleConns:          64,
			MaxIdleConnsPerHost:   32,
			MaxConnsPerHost:       32,
			IdleConnTimeout:       60 * time.Second,
			ResponseHeaderTimeout: ioTimeout,
			ExpectContinueTimeout: 1 * time.Second,
		}
	}
	if httpClient == nil {
		// Separate transports so metadata requests never queue behind reads.
		httpClient = &http.Client{Transport: newTransport()}
		metaClient = &http.Client{Transport: newTransport()}
	}
	smallBlock := DefaultSmallBlockSize
	if smallBlock > blockSize {
		smallBlock = blockSize
	}

	return &Client{
		baseURL:        strings.TrimRight(cfg.BaseURL, "/"),
		tokenProvider:  cfg.TokenProvider,
		metaTimeout:    metaTimeout,
		ioTimeout:      ioTimeout,
		blockSize:      blockSize,
		httpClient:     httpClient,
		metaClient:     metaClient,
		smallBlockSize: smallBlock,
		readSem:        make(chan struct{}, DefaultMaxConcurrentReads),
		seqEnd:         make(map[string]int64),
		listCache:      newTTLLRU[string, []Entry](metaMax, metaTTL),
		statCache:      newTTLLRU[string, Entry](metaMax, metaTTL),
		blockCache:     newBlockLRU(blockMax),
	}
}

// CloseIdleConnections releases idle HTTP connections.
func (c *Client) CloseIdleConnections() {
	if c.httpClient != nil {
		c.httpClient.CloseIdleConnections()
	}
	if c.metaClient != nil {
		c.metaClient.CloseIdleConnections()
	}
}

// ClearCaches drops all cached metadata and blocks.
func (c *Client) ClearCaches() {
	c.listCache.clear()
	c.statCache.clear()
	c.blockCache.clear()
	c.seqMu.Lock()
	c.seqEnd = make(map[string]int64)
	c.seqMu.Unlock()
}

func normalizeRelPath(p string) string {
	p = strings.TrimSpace(p)
	p = strings.TrimPrefix(p, "/")
	if p == "" || p == "." {
		return ""
	}
	cleaned := path.Clean("/" + p)
	return strings.TrimPrefix(cleaned, "/")
}

func parentRelPath(p string) string {
	p = normalizeRelPath(p)
	if p == "" {
		return ""
	}
	dir := path.Dir(p)
	if dir == "." || dir == "/" {
		return ""
	}
	return dir
}

func metaKey(shareID, relPath string) string {
	return shareID + "\x00" + normalizeRelPath(relPath)
}

func (c *Client) authHeader() (string, error) {
	if c.tokenProvider == nil {
		return "", nil
	}
	tok, err := c.tokenProvider()
	if err != nil {
		return "", err
	}
	if tok == "" {
		return "", nil
	}
	return "Bearer " + tok, nil
}

func (c *Client) doRequest(ctx context.Context, timeout time.Duration, method, endpoint string, query url.Values, body io.Reader, contentLength int64, extraHeaders map[string]string) (*http.Response, error) {
	ctx, cancel := context.WithTimeout(ctx, timeout)
	// Note: caller closes resp.Body; we wrap resp.Body to cancel ctx on Close.
	u := c.baseURL + endpoint
	if len(query) > 0 {
		u += "?" + query.Encode()
	}
	req, err := http.NewRequestWithContext(ctx, method, u, body)
	if err != nil {
		cancel()
		return nil, err
	}
	if contentLength >= 0 {
		req.ContentLength = contentLength
	}
	if auth, err := c.authHeader(); err != nil {
		cancel()
		return nil, err
	} else if auth != "" {
		req.Header.Set("Authorization", auth)
	}
	for k, v := range extraHeaders {
		req.Header.Set(k, v)
	}

	hc := c.metaClient
	if endpoint == "/fs/read" || endpoint == "/fs/write" {
		hc = c.httpClient
	}
	resp, err := hc.Do(req)
	if err != nil {
		cancel()
		return nil, err
	}
	resp.Body = &cancelOnCloseBody{ReadCloser: resp.Body, cancel: cancel}
	return resp, nil
}

type cancelOnCloseBody struct {
	io.ReadCloser
	cancel context.CancelFunc
}

func (b *cancelOnCloseBody) Close() error {
	err := b.ReadCloser.Close()
	b.cancel()
	return err
}

func mapHTTPError(status int, body []byte) error {
	switch status {
	case http.StatusNotFound:
		return os.ErrNotExist
	case http.StatusForbidden:
		return syscall.EROFS
	case http.StatusUnauthorized:
		return syscall.EACCES
	case http.StatusBadRequest:
		return syscall.EINVAL
	case http.StatusConflict:
		return os.ErrExist
	case http.StatusRequestedRangeNotSatisfiable:
		return io.EOF
	default:
		msg := strings.TrimSpace(string(body))
		if msg == "" {
			msg = http.StatusText(status)
		}
		return fmt.Errorf("android fs server HTTP %d: %s", status, msg)
	}
}

// Shares fetches GET /fs/shares.
func (c *Client) Shares(ctx context.Context) ([]Share, error) {
	resp, err := c.doRequest(ctx, c.metaTimeout, http.MethodGet, "/fs/shares", nil, nil, -1, nil)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		b, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		return nil, mapHTTPError(resp.StatusCode, b)
	}
	var payload struct {
		Shares []Share `json:"shares"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&payload); err != nil {
		return nil, fmt.Errorf("decode /fs/shares: %w", err)
	}
	return payload.Shares, nil
}

// List fetches GET /fs/list?share=<id>&path=<rel> with LRU TTL caching and
// singleflight deduplication for concurrent requests.
func (c *Client) List(ctx context.Context, shareID, relPath string) ([]Entry, error) {
	relPath = normalizeRelPath(relPath)
	key := metaKey(shareID, relPath)
	if cached, ok := c.listCache.get(key); ok {
		out := make([]Entry, len(cached))
		copy(out, cached)
		return out, nil
	}

	entries, err := c.listSF.Do(key, func() ([]Entry, error) {
		if cached, ok := c.listCache.get(key); ok {
			return cached, nil
		}

		q := url.Values{}
		q.Set("share", shareID)
		q.Set("path", relPath)
		resp, err := c.doRequest(context.WithoutCancel(ctx), c.metaTimeout, http.MethodGet, "/fs/list", q, nil, -1, nil)
		if err != nil {
			return nil, err
		}
		defer resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			b, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
			return nil, mapHTTPError(resp.StatusCode, b)
		}

		var payload struct {
			Entries []Entry `json:"entries"`
		}
		if err := json.NewDecoder(resp.Body).Decode(&payload); err != nil {
			return nil, fmt.Errorf("decode /fs/list: %w", err)
		}

		stored := make([]Entry, len(payload.Entries))
		copy(stored, payload.Entries)
		c.listCache.put(key, stored)

		// Populate child stat cache entries so Finder's subsequent getattr calls hit cache.
		for _, e := range payload.Entries {
			childRel := e.Name
			if relPath != "" {
				childRel = relPath + "/" + e.Name
			}
			c.statCache.put(metaKey(shareID, childRel), e)
		}

		return stored, nil
	})
	if err != nil {
		return nil, err
	}

	out := make([]Entry, len(entries))
	copy(out, entries)
	return out, nil
}

// Stat fetches GET /fs/stat?share=<id>&path=<rel> with LRU TTL caching and
// singleflight deduplication for concurrent requests.
func (c *Client) Stat(ctx context.Context, shareID, relPath string) (Entry, error) {
	relPath = normalizeRelPath(relPath)
	key := metaKey(shareID, relPath)
	if cached, ok := c.statCache.get(key); ok {
		return cached, nil
	}

	return c.statSF.Do(key, func() (Entry, error) {
		if cached, ok := c.statCache.get(key); ok {
			return cached, nil
		}

		q := url.Values{}
		q.Set("share", shareID)
		q.Set("path", relPath)
		resp, err := c.doRequest(context.WithoutCancel(ctx), c.metaTimeout, http.MethodGet, "/fs/stat", q, nil, -1, nil)
		if err != nil {
			return Entry{}, err
		}
		defer resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			b, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
			return Entry{}, mapHTTPError(resp.StatusCode, b)
		}

		var entry Entry
		if err := json.NewDecoder(resp.Body).Decode(&entry); err != nil {
			return Entry{}, fmt.Errorf("decode /fs/stat: %w", err)
		}
		c.statCache.put(key, entry)
		return entry, nil
	})
}

// ReadAt streams bytes from GET /fs/read using HTTP Range requests backed by a
// 512 KB block LRU cache. If fileSize >= 0, reads past fileSize return io.EOF.
func (c *Client) ReadAt(ctx context.Context, shareID, relPath string, p []byte, off int64, fileSize int64) (int, error) {
	if off < 0 {
		return 0, syscall.EINVAL
	}
	if len(p) == 0 {
		return 0, nil
	}
	if fileSize >= 0 && off >= fileSize {
		return 0, io.EOF
	}

	relPath = normalizeRelPath(relPath)
	want := len(p)
	hitEOF := false
	if fileSize >= 0 && off+int64(want) > fileSize {
		want = int(fileSize - off)
		hitEOF = true
	}

	totalRead := 0
	bs := int64(c.blockSize)
	sbs := int64(c.smallBlockSize)
	seq := c.noteSequential(shareID, relPath, off)
	defer func() { c.recordReadEnd(shareID, relPath, off+int64(totalRead)) }()

	for totalRead < want {
		curOff := off + int64(totalRead)

		var (
			blockData []byte
			base      int64
			nominal   int
			err       error
		)
		fullKey := blockKey{share: shareID, path: relPath, idx: curOff / bs}
		smallKey := blockKey{share: shareID, path: relPath, idx: curOff / sbs, small: true}
		if d, ok := c.blockCache.get(fullKey); ok {
			c.BlockCacheHits.Add(1)
			blockData, base, nominal = d, fullKey.idx*bs, c.blockSize
		} else if d, ok := c.blockCache.get(smallKey); ok {
			c.BlockCacheHits.Add(1)
			blockData, base, nominal = d, smallKey.idx*sbs, c.smallBlockSize
		} else if seq || totalRead > 0 {
			blockData, err = c.getBlock(ctx, fullKey, fileSize)
			base, nominal = fullKey.idx*bs, c.blockSize
		} else {
			blockData, err = c.getBlock(ctx, smallKey, fileSize)
			base, nominal = smallKey.idx*sbs, c.smallBlockSize
		}
		if err != nil {
			if errors.Is(err, io.EOF) {
				return totalRead, io.EOF
			}
			return totalRead, err
		}

		inBlockOff := int(curOff - base)
		if inBlockOff >= len(blockData) {
			return totalRead, io.EOF
		}

		n := copy(p[totalRead:want], blockData[inBlockOff:])
		totalRead += n

		// If the server returned a short block, we've reached the end of the file.
		if len(blockData) < nominal && inBlockOff+n >= len(blockData) {
			if totalRead < len(p) {
				return totalRead, io.EOF
			}
			break
		}
	}

	if hitEOF && totalRead < len(p) {
		return totalRead, io.EOF
	}
	return totalRead, nil
}

// noteSequential reports whether a read at off continues directly from the
// previous read of the same file (and is not the first read).
func (c *Client) noteSequential(shareID, relPath string, off int64) bool {
	c.seqMu.Lock()
	defer c.seqMu.Unlock()
	end, ok := c.seqEnd[metaKey(shareID, relPath)]
	return ok && end > 0 && end == off
}

func (c *Client) recordReadEnd(shareID, relPath string, end int64) {
	c.seqMu.Lock()
	defer c.seqMu.Unlock()
	if len(c.seqEnd) > 4096 {
		c.seqEnd = make(map[string]int64)
	}
	c.seqEnd[metaKey(shareID, relPath)] = end
}

// acquireRead takes a slot in the read semaphore (max DefaultMaxConcurrentReads).
func (c *Client) acquireRead() func() {
	c.readSem <- struct{}{}
	n := c.inFlightReads.Add(1)
	for {
		peak := c.MaxInFlightReads.Load()
		if n <= peak || c.MaxInFlightReads.CompareAndSwap(peak, n) {
			break
		}
	}
	return func() {
		c.inFlightReads.Add(-1)
		<-c.readSem
	}
}

func (c *Client) getBlock(ctx context.Context, bk blockKey, fileSize int64) ([]byte, error) {
	shareID, relPath, blockIdx := bk.share, bk.path, bk.idx
	if data, ok := c.blockCache.get(bk); ok {
		c.BlockCacheHits.Add(1)
		return data, nil
	}

	return c.blockSF.Do(bk, func() ([]byte, error) {
		if data, ok := c.blockCache.get(bk); ok {
			c.BlockCacheHits.Add(1)
			return data, nil
		}
		c.BlockCacheMisses.Add(1)

		bs := int64(c.blockSize)
		if bk.small {
			bs = int64(c.smallBlockSize)
		}
		start := blockIdx * bs
		end := start + bs - 1
		if fileSize > 0 && end >= fileSize {
			end = fileSize - 1
		}
		if fileSize > 0 && start >= fileSize {
			return nil, io.EOF
		}

		q := url.Values{}
		q.Set("share", shareID)
		q.Set("path", relPath)
		headers := map[string]string{
			"Range": fmt.Sprintf("bytes=%d-%d", start, end),
		}

		release := c.acquireRead()
		defer release()

		resp, err := c.doRequest(context.WithoutCancel(ctx), c.ioTimeout, http.MethodGet, "/fs/read", q, nil, -1, headers)
		if err != nil {
			return nil, err
		}
		defer resp.Body.Close()

		if resp.StatusCode == http.StatusRequestedRangeNotSatisfiable {
			return nil, io.EOF
		}
		if resp.StatusCode != http.StatusPartialContent && resp.StatusCode != http.StatusOK {
			b, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
			return nil, mapHTTPError(resp.StatusCode, b)
		}

		raw, err := io.ReadAll(resp.Body)
		if err != nil {
			return nil, err
		}

		// If server ignored Range and returned 200 OK with full file, slice the block.
		if resp.StatusCode == http.StatusOK {
			if start >= int64(len(raw)) {
				return nil, io.EOF
			}
			sliceEnd := end + 1
			if sliceEnd > int64(len(raw)) {
				sliceEnd = int64(len(raw))
			}
			raw = append([]byte(nil), raw[start:sliceEnd]...)
		}

		c.blockCache.put(bk, raw)
		return raw, nil
	})
}

// Write issues PUT /fs/write?share=<id>&path=<rel> and invalidates caches.
func (c *Client) Write(ctx context.Context, shareID, relPath string, data []byte, offset int64, truncate bool) (int64, error) {
	relPath = normalizeRelPath(relPath)
	q := url.Values{}
	q.Set("share", shareID)
	q.Set("path", relPath)

	headers := map[string]string{
		"Content-Type": "application/octet-stream",
	}
	if offset >= 0 {
		headers["X-Write-Offset"] = strconv.FormatInt(offset, 10)
	}
	if truncate {
		headers["X-Truncate"] = "true"
	}

	resp, err := c.doRequest(ctx, c.ioTimeout, http.MethodPut, "/fs/write", q, bytes.NewReader(data), int64(len(data)), headers)
	if err != nil {
		return 0, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		b, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		return 0, mapHTTPError(resp.StatusCode, b)
	}

	var payload struct {
		OK   bool  `json:"ok"`
		Size int64 `json:"size"`
	}
	_ = json.NewDecoder(resp.Body).Decode(&payload)

	c.invalidatePath(shareID, relPath)
	return payload.Size, nil
}

// Mkdir issues POST /fs/mkdir?share=<id>&path=<rel> and invalidates caches.
func (c *Client) Mkdir(ctx context.Context, shareID, relPath string) error {
	relPath = normalizeRelPath(relPath)
	q := url.Values{}
	q.Set("share", shareID)
	q.Set("path", relPath)

	resp, err := c.doRequest(ctx, c.metaTimeout, http.MethodPost, "/fs/mkdir", q, nil, 0, nil)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		b, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		return mapHTTPError(resp.StatusCode, b)
	}
	c.invalidatePath(shareID, relPath)
	return nil
}

// Delete issues DELETE /fs/delete?share=<id>&path=<rel> and invalidates caches.
func (c *Client) Delete(ctx context.Context, shareID, relPath string) error {
	relPath = normalizeRelPath(relPath)
	q := url.Values{}
	q.Set("share", shareID)
	q.Set("path", relPath)

	resp, err := c.doRequest(ctx, c.metaTimeout, http.MethodDelete, "/fs/delete", q, nil, -1, nil)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		b, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		return mapHTTPError(resp.StatusCode, b)
	}
	c.invalidatePath(shareID, relPath)
	return nil
}

// Rename issues POST /fs/rename?share=<id>&from=<from>&to=<to> and invalidates caches.
func (c *Client) Rename(ctx context.Context, shareID, fromRel, toRel string) error {
	fromRel = normalizeRelPath(fromRel)
	toRel = normalizeRelPath(toRel)
	q := url.Values{}
	q.Set("share", shareID)
	q.Set("from", fromRel)
	q.Set("to", toRel)

	resp, err := c.doRequest(ctx, c.metaTimeout, http.MethodPost, "/fs/rename", q, nil, 0, nil)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		b, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		return mapHTTPError(resp.StatusCode, b)
	}
	c.invalidatePath(shareID, fromRel)
	c.invalidatePath(shareID, toRel)
	return nil
}

func (c *Client) invalidatePath(shareID, relPath string) {
	relPath = normalizeRelPath(relPath)
	key := metaKey(shareID, relPath)
	c.statCache.delete(key)
	c.listCache.delete(key)
	c.listCache.delete(metaKey(shareID, parentRelPath(relPath)))
	c.blockCache.deletePrefix(shareID, relPath)
	c.seqMu.Lock()
	delete(c.seqEnd, key)
	c.seqMu.Unlock()
}

// --- Lightweight TTL LRU Cache ---

type ttlLRUEntry[K comparable, V any] struct {
	key       K
	val       V
	expiresAt time.Time
}

type ttlLRU[K comparable, V any] struct {
	mu      sync.Mutex
	max     int
	ttl     time.Duration
	ll      *list.List
	entries map[K]*list.Element
}

func newTTLLRU[K comparable, V any](max int, ttl time.Duration) *ttlLRU[K, V] {
	return &ttlLRU[K, V]{
		max:     max,
		ttl:     ttl,
		ll:      list.New(),
		entries: make(map[K]*list.Element),
	}
}

func (c *ttlLRU[K, V]) get(key K) (V, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()

	var zero V
	el, ok := c.entries[key]
	if !ok {
		return zero, false
	}
	item := el.Value.(*ttlLRUEntry[K, V])
	if time.Now().After(item.expiresAt) {
		c.ll.Remove(el)
		delete(c.entries, key)
		return zero, false
	}
	c.ll.MoveToFront(el)
	return item.val, true
}

func (c *ttlLRU[K, V]) put(key K, val V) {
	c.mu.Lock()
	defer c.mu.Unlock()

	exp := time.Now().Add(c.ttl)
	if el, ok := c.entries[key]; ok {
		item := el.Value.(*ttlLRUEntry[K, V])
		item.val = val
		item.expiresAt = exp
		c.ll.MoveToFront(el)
		return
	}
	el := c.ll.PushFront(&ttlLRUEntry[K, V]{key: key, val: val, expiresAt: exp})
	c.entries[key] = el
	for c.ll.Len() > c.max {
		oldest := c.ll.Back()
		if oldest == nil {
			break
		}
		item := oldest.Value.(*ttlLRUEntry[K, V])
		c.ll.Remove(oldest)
		delete(c.entries, item.key)
	}
}

func (c *ttlLRU[K, V]) delete(key K) {
	c.mu.Lock()
	defer c.mu.Unlock()

	if el, ok := c.entries[key]; ok {
		c.ll.Remove(el)
		delete(c.entries, key)
	}
}

func (c *ttlLRU[K, V]) clear() {
	c.mu.Lock()
	defer c.mu.Unlock()

	c.ll.Init()
	c.entries = make(map[K]*list.Element)
}

// --- 512 KB Block Read LRU Cache ---

type blockKey struct {
	share string
	path  string
	idx   int64
	small bool // true: idx is in units of the small (64 KB) block size
}

type blockLRUEntry struct {
	key  blockKey
	data []byte
}

type blockLRU struct {
	mu      sync.Mutex
	max     int
	ll      *list.List
	entries map[blockKey]*list.Element
}

func newBlockLRU(max int) *blockLRU {
	return &blockLRU{
		max:     max,
		ll:      list.New(),
		entries: make(map[blockKey]*list.Element),
	}
}

func (b *blockLRU) get(key blockKey) ([]byte, bool) {
	b.mu.Lock()
	defer b.mu.Unlock()

	el, ok := b.entries[key]
	if !ok {
		return nil, false
	}
	b.ll.MoveToFront(el)
	return el.Value.(*blockLRUEntry).data, true
}

func (b *blockLRU) put(key blockKey, data []byte) {
	b.mu.Lock()
	defer b.mu.Unlock()

	if el, ok := b.entries[key]; ok {
		el.Value.(*blockLRUEntry).data = data
		b.ll.MoveToFront(el)
		return
	}
	el := b.ll.PushFront(&blockLRUEntry{key: key, data: data})
	b.entries[key] = el
	for b.ll.Len() > b.max {
		oldest := b.ll.Back()
		if oldest == nil {
			break
		}
		item := oldest.Value.(*blockLRUEntry)
		b.ll.Remove(oldest)
		delete(b.entries, item.key)
	}
}

func (b *blockLRU) deletePrefix(share, relPath string) {
	b.mu.Lock()
	defer b.mu.Unlock()

	prefix := relPath + "/"
	for k, el := range b.entries {
		if k.share == share && (k.path == relPath || strings.HasPrefix(k.path, prefix)) {
			b.ll.Remove(el)
			delete(b.entries, k)
		}
	}
}

func (b *blockLRU) clear() {
	b.mu.Lock()
	defer b.mu.Unlock()

	b.ll.Init()
	b.entries = make(map[blockKey]*list.Element)
}
