package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"strings"
	"sync"
)

const (
	PluginID      = "file-explorer"
	PluginVersion = "0.1.0"
)

// FSServerInfo mirrors PROTOCOL.md Section 11.1 fs_server.
type FSServerInfo struct {
	Host   string  `json:"host"`
	Port   int     `json:"port"`
	Shares []Share `json:"shares"`
}

// DeviceInfo mirrors PROTOCOL.md Section 12.2 device payload.
type DeviceInfo struct {
	ID           string        `json:"id"`
	Name         string        `json:"name"`
	FreeBytes    int64         `json:"free_bytes"`
	Capabilities []string      `json:"capabilities,omitempty"`
	FSServer     *FSServerInfo `json:"fs_server,omitempty"`
}

// HasCapability checks whether the device advertises cap.
func (d DeviceInfo) HasCapability(cap string) bool {
	for _, c := range d.Capabilities {
		if c == cap {
			return true
		}
	}
	return false
}

// --- Plugin -> Core frames ---

type RegisterMsg struct {
	Type     string `json:"type"`
	PluginID string `json:"plugin_id"`
	Version  string `json:"version"`
}

type StatusUpdateMsg struct {
	Type       string `json:"type"`
	PluginID   string `json:"plugin_id"`
	DeviceID   string `json:"device_id"`
	DeviceName string `json:"device_name"`
	Mounted    bool   `json:"mounted"`
	MountPath  string `json:"mount_path"`
}

type ActionResultMsg struct {
	Type      string  `json:"type"`
	RequestID string  `json:"request_id"`
	OK        bool    `json:"ok"`
	Error     *string `json:"error"`
}

// --- Core -> Plugin frames ---

type InboundFrame struct {
	Type      string      `json:"type"`
	Device    *DeviceInfo `json:"device,omitempty"`
	DeviceID  string      `json:"device_id,omitempty"`
	RequestID string      `json:"request_id,omitempty"`
	ActionID  string      `json:"action_id,omitempty"`
}

// PluginAgent handles bidirectional newline-delimited JSON IPC over plugins.sock.
type PluginAgent struct {
	conn     net.Conn
	mounts   *MountManager
	writeMu  sync.Mutex
	deviceMu sync.RWMutex
	devices  map[string]DeviceInfo
}

// NewPluginAgent creates a PluginAgent attached to an open Unix socket conn.
func NewPluginAgent(conn net.Conn, mounts *MountManager) *PluginAgent {
	return &PluginAgent{
		conn:    conn,
		mounts:  mounts,
		devices: make(map[string]DeviceInfo),
	}
}

// DialPluginSocket connects to the Core Unix domain socket at sockPath.
func DialPluginSocket(ctx context.Context, sockPath string) (net.Conn, error) {
	var d net.Dialer
	return d.DialContext(ctx, "unix", sockPath)
}

func (a *PluginAgent) send(v any) error {
	data, err := json.Marshal(v)
	if err != nil {
		return err
	}
	data = append(data, '\n')

	a.writeMu.Lock()
	defer a.writeMu.Unlock()
	_, err = a.conn.Write(data)
	return err
}

func (a *PluginAgent) sendRegister() error {
	return a.send(RegisterMsg{
		Type:     "register",
		PluginID: PluginID,
		Version:  PluginVersion,
	})
}

func (a *PluginAgent) sendStatus(deviceID, deviceName string, mounted bool, mountPath string) error {
	return a.send(StatusUpdateMsg{
		Type:       "status_update",
		PluginID:   PluginID,
		DeviceID:   deviceID,
		DeviceName: deviceName,
		Mounted:    mounted,
		MountPath:  mountPath,
	})
}

func (a *PluginAgent) sendActionResult(requestID string, ok bool, errMsg string) error {
	var errPtr *string
	if errMsg != "" {
		msg := errMsg
		errPtr = &msg
	}
	return a.send(ActionResultMsg{
		Type:      "action_result",
		RequestID: requestID,
		OK:        ok,
		Error:     errPtr,
	})
}

// Run registers with Core and processes inbound frames until shutdown, EOF, or
// context cancellation. Always unmounts all active mounts before returning.
func (a *PluginAgent) Run(ctx context.Context) error {
	defer a.cleanupAll(context.Background())

	if err := a.sendRegister(); err != nil {
		return fmt.Errorf("send register: %w", err)
	}

	// Close the socket if ctx is cancelled so Scanner unblocks promptly.
	stopClose := make(chan struct{})
	go func() {
		select {
		case <-ctx.Done():
			_ = a.conn.Close()
		case <-stopClose:
		}
	}()
	defer close(stopClose)

	scanner := bufio.NewScanner(a.conn)
	scanner.Buffer(make([]byte, 0, 64*1024), 1024*1024)

	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" {
			continue
		}
		var frame InboundFrame
		if err := json.Unmarshal([]byte(line), &frame); err != nil {
			continue
		}
		if stop := a.handleFrame(ctx, frame); stop {
			return nil
		}
	}

	if err := scanner.Err(); err != nil {
		if ctx.Err() != nil || errors.Is(err, net.ErrClosed) || errors.Is(err, io.EOF) {
			return nil
		}
		return err
	}
	return nil
}

func (a *PluginAgent) handleFrame(ctx context.Context, frame InboundFrame) (stop bool) {
	switch frame.Type {
	case "device_connected":
		if frame.Device != nil && frame.Device.ID != "" {
			a.deviceMu.Lock()
			a.devices[frame.Device.ID] = *frame.Device
			a.deviceMu.Unlock()
		}
		return false

	case "device_updated":
		if frame.Device != nil && frame.Device.ID != "" {
			a.handleDeviceUpdated(ctx, *frame.Device)
		}
		return false

	case "device_disconnected":
		if frame.DeviceID != "" {
			a.deviceMu.Lock()
			dev, existed := a.devices[frame.DeviceID]
			delete(a.devices, frame.DeviceID)
			a.deviceMu.Unlock()

			_, wasMounted, _ := a.mounts.Unmount(ctx, frame.DeviceID)
			if wasMounted {
				name := dev.Name
				if !existed {
					name = frame.DeviceID
				}
				_ = a.sendStatus(frame.DeviceID, name, false, "")
			}
		}
		return false

	case "invoke_action":
		a.handleInvokeAction(ctx, frame)
		return false

	case "shutdown":
		return true

	default:
		return false
	}
}

func (a *PluginAgent) handleDeviceUpdated(ctx context.Context, dev DeviceInfo) {
	a.deviceMu.Lock()
	prev, hadPrev := a.devices[dev.ID]
	a.devices[dev.ID] = dev
	a.deviceMu.Unlock()

	unmounted, _, _ := a.mounts.UpdateDevice(ctx, dev)
	if unmounted {
		name := dev.Name
		if name == "" && hadPrev {
			name = prev.Name
		}
		_ = a.sendStatus(dev.ID, name, false, "")
	}
}

func (a *PluginAgent) handleInvokeAction(ctx context.Context, frame InboundFrame) {
	switch frame.ActionID {
	case "browse_device":
		a.deviceMu.RLock()
		dev, ok := a.devices[frame.DeviceID]
		a.deviceMu.RUnlock()
		if !ok {
			_ = a.sendActionResult(frame.RequestID, false, fmt.Sprintf("device %q is not connected", frame.DeviceID))
			return
		}
		am, err := a.mounts.Mount(ctx, dev)
		if err != nil {
			_ = a.sendActionResult(frame.RequestID, false, err.Error())
			return
		}
		_ = a.sendStatus(dev.ID, dev.Name, true, am.MountPath)
		_ = a.sendActionResult(frame.RequestID, true, "")

	case "unmount_device":
		a.deviceMu.RLock()
		dev := a.devices[frame.DeviceID]
		a.deviceMu.RUnlock()

		_, wasMounted, err := a.mounts.Unmount(ctx, frame.DeviceID)
		if wasMounted {
			_ = a.sendStatus(frame.DeviceID, dev.Name, false, "")
		}
		if err != nil {
			_ = a.sendActionResult(frame.RequestID, false, err.Error())
			return
		}
		_ = a.sendActionResult(frame.RequestID, true, "")

	case "unmount_all":
		unmounted := a.mounts.UnmountAll(ctx)
		for _, am := range unmounted {
			_ = a.sendStatus(am.DeviceID, am.DeviceName, false, "")
		}
		_ = a.sendActionResult(frame.RequestID, true, "")

	default:
		_ = a.sendActionResult(frame.RequestID, false, fmt.Sprintf("unknown action %q", frame.ActionID))
	}
}

func (a *PluginAgent) cleanupAll(ctx context.Context) {
	unmounted := a.mounts.UnmountAll(ctx)
	for _, am := range unmounted {
		_ = a.sendStatus(am.DeviceID, am.DeviceName, false, "")
	}
}
