package main

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
	"unicode"

	nfs "github.com/willscott/go-nfs"
	nfshelper "github.com/willscott/go-nfs/helpers"
)

// MountOps abstracts OS-specific NFS mount/unmount/Finder-open commands so
// unit tests can inject fakes on any OS and non-macOS builds compile cleanly.
type MountOps interface {
	MountNFS(ctx context.Context, port int, mountPoint string) error
	UnmountNFS(ctx context.Context, mountPoint string) error
	OpenInFinder(ctx context.Context, mountPoint string) error
}

// ActiveMount holds the runtime state for a single mounted Android device.
type ActiveMount struct {
	DeviceID   string
	DeviceName string
	MountPath  string
	Port       int
	Host       string
	ServerPort int

	client   *Client
	vfs      *VirtualFS
	listener net.Listener
	server   *nfs.Server
	done     chan struct{}
}

// MountManager manages per-device loopback NFSv3 servers and macOS mounts.
type MountManager struct {
	mu            sync.Mutex
	baseDir       string
	tokenProvider TokenProvider
	ops           MountOps
	mounts        map[string]*ActiveMount
}

// NewMountManager creates a MountManager. If baseDir is empty, it defaults to
// ~/TailClip. If ops is nil, it uses the platform default MountOps.
func NewMountManager(baseDir string, tokenProvider TokenProvider, ops MountOps) *MountManager {
	if baseDir == "" {
		if home, err := os.UserHomeDir(); err == nil && home != "" {
			baseDir = filepath.Join(home, "TailClip")
		} else {
			baseDir = filepath.Join(os.TempDir(), "TailClip")
		}
	}
	if ops == nil {
		ops = defaultMountOps()
	}
	return &MountManager{
		baseDir:       baseDir,
		tokenProvider: tokenProvider,
		ops:           ops,
		mounts:        make(map[string]*ActiveMount),
	}
}

// SanitizeDeviceName turns an arbitrary Android device display name into a
// safe single directory component for ~/TailClip/<SanitizedDeviceName>.
func SanitizeDeviceName(name string) string {
	name = strings.TrimSpace(name)
	var b strings.Builder
	for _, r := range name {
		if r == '/' || r == '\\' || r == ':' || r == 0 || unicode.IsControl(r) {
			b.WriteRune('_')
			continue
		}
		b.WriteRune(r)
	}
	cleaned := strings.TrimSpace(b.String())
	cleaned = strings.TrimLeft(cleaned, ".")
	cleaned = strings.TrimSpace(cleaned)
	if cleaned == "" {
		return "Android"
	}
	if len(cleaned) > 64 {
		cleaned = strings.TrimSpace(cleaned[:64])
	}
	return cleaned
}

func (m *MountManager) uniqueMountPathLocked(deviceID, deviceName string) string {
	base := SanitizeDeviceName(deviceName)
	candidate := filepath.Join(m.baseDir, base)
	conflict := false
	for id, am := range m.mounts {
		if id != deviceID && am.MountPath == candidate {
			conflict = true
			break
		}
	}
	if !conflict {
		return candidate
	}
	shortID := deviceID
	if len(shortID) > 8 {
		shortID = shortID[:8]
	}
	return filepath.Join(m.baseDir, fmt.Sprintf("%s-%s", base, shortID))
}

// Mount ensures the device is mounted via loopback NFSv3 and opens it in Finder.
func (m *MountManager) Mount(ctx context.Context, dev DeviceInfo) (*ActiveMount, error) {
	if dev.FSServer == nil || dev.FSServer.Host == "" || dev.FSServer.Port <= 0 {
		return nil, errors.New("device does not advertise an active fs_server")
	}
	if len(dev.FSServer.Shares) == 0 {
		return nil, errors.New("device has no enabled shares")
	}

	m.mu.Lock()
	existing, ok := m.mounts[dev.ID]
	if ok {
		// If host/port unchanged, just refresh shares and open Finder.
		if existing.Host == dev.FSServer.Host && existing.ServerPort == dev.FSServer.Port {
			existing.vfs.UpdateShares(dev.FSServer.Shares)
			mountPath := existing.MountPath
			m.mu.Unlock()
			_ = m.ops.OpenInFinder(ctx, mountPath)
			return existing, nil
		}
		// Endpoint changed: unmount old instance first.
		delete(m.mounts, dev.ID)
		m.mu.Unlock()
		_ = m.teardownMount(ctx, existing)
		m.mu.Lock()
	}

	mountPath := m.uniqueMountPathLocked(dev.ID, dev.Name)
	m.mu.Unlock()

	if err := os.MkdirAll(mountPath, 0o700); err != nil {
		return nil, fmt.Errorf("create mountpoint %s: %w", mountPath, err)
	}

	baseURL := fmt.Sprintf("http://%s:%d", dev.FSServer.Host, dev.FSServer.Port)
	client := NewClient(ClientConfig{
		BaseURL:       baseURL,
		TokenProvider: m.tokenProvider,
	})
	vfs := NewVirtualFS(client, dev.FSServer.Shares)

	// Wrap VirtualFS with go-nfs NullAuth + CachingHandler (NFSv3 only).
	handler := nfshelper.NewCachingHandler(nfshelper.NewNullAuthHandler(vfs), 1024)
	srv := &nfs.Server{
		Handler:            handler,
		EnabledNFSVersions: []uint32{3},
		ConcurrentHandlers: 8,
	}

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		client.CloseIdleConnections()
		return nil, fmt.Errorf("listen loopback nfs: %w", err)
	}
	port := ln.Addr().(*net.TCPAddr).Port

	done := make(chan struct{})
	go func() {
		defer close(done)
		_ = srv.Serve(ln)
	}()

	if err := m.ops.MountNFS(ctx, port, mountPath); err != nil {
		_ = srv.Close()
		_ = ln.Close()
		<-done
		client.CloseIdleConnections()
		_ = os.Remove(mountPath)
		return nil, fmt.Errorf("mount_nfs %s: %w", mountPath, err)
	}

	am := &ActiveMount{
		DeviceID:   dev.ID,
		DeviceName: dev.Name,
		MountPath:  mountPath,
		Port:       port,
		Host:       dev.FSServer.Host,
		ServerPort: dev.FSServer.Port,
		client:     client,
		vfs:        vfs,
		listener:   ln,
		server:     srv,
		done:       done,
	}

	m.mu.Lock()
	m.mounts[dev.ID] = am
	m.mu.Unlock()

	_ = m.ops.OpenInFinder(ctx, mountPath)
	return am, nil
}

// UpdateDevice synchronizes an active mount with updated device_info metadata.
// Returns (unmounted=true, mountPath) if the device disabled fs-explorer and was unmounted.
func (m *MountManager) UpdateDevice(ctx context.Context, dev DeviceInfo) (unmounted bool, mountPath string, err error) {
	m.mu.Lock()
	am, ok := m.mounts[dev.ID]
	if !ok {
		m.mu.Unlock()
		return false, "", nil
	}
	if dev.FSServer == nil || !dev.HasCapability("fs-explorer") || len(dev.FSServer.Shares) == 0 {
		delete(m.mounts, dev.ID)
		m.mu.Unlock()
		err = m.teardownMount(ctx, am)
		return true, am.MountPath, err
	}
	if am.Host == dev.FSServer.Host && am.ServerPort == dev.FSServer.Port {
		am.vfs.UpdateShares(dev.FSServer.Shares)
		m.mu.Unlock()
		return false, am.MountPath, nil
	}
	// Host or port changed: tear down old mount so next browse mounts cleanly.
	delete(m.mounts, dev.ID)
	m.mu.Unlock()
	err = m.teardownMount(ctx, am)
	return true, am.MountPath, err
}

// Unmount unmounts a single device if currently mounted.
func (m *MountManager) Unmount(ctx context.Context, deviceID string) (mountPath string, wasMounted bool, err error) {
	m.mu.Lock()
	am, ok := m.mounts[deviceID]
	if !ok {
		m.mu.Unlock()
		return "", false, nil
	}
	delete(m.mounts, deviceID)
	m.mu.Unlock()

	err = m.teardownMount(ctx, am)
	return am.MountPath, true, err
}

// UnmountAll unmounts every active device mount and returns info for each.
func (m *MountManager) UnmountAll(ctx context.Context) []*ActiveMount {
	m.mu.Lock()
	list := make([]*ActiveMount, 0, len(m.mounts))
	for id, am := range m.mounts {
		list = append(list, am)
		delete(m.mounts, id)
	}
	m.mu.Unlock()

	for _, am := range list {
		_ = m.teardownMount(ctx, am)
	}
	return list
}

// Active returns a snapshot of currently mounted device IDs.
func (m *MountManager) Active() []*ActiveMount {
	m.mu.Lock()
	defer m.mu.Unlock()
	out := make([]*ActiveMount, 0, len(m.mounts))
	for _, am := range m.mounts {
		out = append(out, am)
	}
	return out
}

func (m *MountManager) teardownMount(ctx context.Context, am *ActiveMount) error {
	unmountCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()

	unmountErr := m.ops.UnmountNFS(unmountCtx, am.MountPath)

	shutdownCtx, sCancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer sCancel()
	if err := am.server.Shutdown(shutdownCtx); err != nil {
		_ = am.server.Close()
	}
	_ = am.listener.Close()
	select {
	case <-am.done:
	case <-time.After(2 * time.Second):
	}
	am.client.CloseIdleConnections()

	// Remove empty mountpoint directory so ~/TailClip stays tidy.
	_ = os.Remove(am.MountPath)
	return unmountErr
}
