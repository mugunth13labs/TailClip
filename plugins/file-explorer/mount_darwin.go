//go:build darwin

package main

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"time"
)

const closeFinderWindowsScript = `on run argv
	if (count of argv) < 1 then return
	set mountPath to item 1 of argv
	if mountPath ends with "/" then
		set mountPrefix to mountPath
	else
		set mountPrefix to mountPath & "/"
	end if
	if application "Finder" is running then
		tell application "Finder"
			set wins to every Finder window
			repeat with w in wins
				try
					set p to POSIX path of (target of w as alias)
					if p is mountPath or p is mountPrefix or p starts with mountPrefix then
						close w
					end if
				end try
			end repeat
		end tell
	end if
end run`

type darwinMountOps struct{}

func defaultMountOps() MountOps {
	return &darwinMountOps{}
}

func (d *darwinMountOps) MountNFS(ctx context.Context, port int, mountPoint string) error {
	opts := fmt.Sprintf("nolocks,soft,intr,timeo=20,retrans=2,rsize=524288,wsize=524288,acregmin=15,acdirmin=15,vers=3,tcp,port=%d,mountport=%d", port, port)
	cmd := exec.CommandContext(ctx, "/sbin/mount_nfs", "-o", opts, "127.0.0.1:/", mountPoint)
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("mount_nfs failed: %w (%s)", err, string(out))
	}
	return nil
}

func closeFinderWindows(mountPoint string) {
	scriptCtx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	cmd := exec.CommandContext(scriptCtx, "/usr/bin/osascript", "-e", closeFinderWindowsScript, "--", mountPoint)
	_ = cmd.Run()
}

func (d *darwinMountOps) UnmountNFS(ctx context.Context, mountPoint string) error {
	// Best-effort: close any open Finder windows targeting this mount so diskutil
	// can unmount cleanly without leaving stale Finder tabs behind.
	closeFinderWindows(mountPoint)

	if err := exec.CommandContext(ctx, "/usr/sbin/diskutil", "unmount", mountPoint).Run(); err == nil {
		_ = os.Remove(mountPoint)
		return nil
	}
	if err := exec.CommandContext(ctx, "/sbin/umount", mountPoint).Run(); err == nil {
		_ = os.Remove(mountPoint)
		return nil
	}
	// Fallback to diskutil unmount force if a process still holds an open handle.
	forceCmd := exec.CommandContext(ctx, "/usr/sbin/diskutil", "unmount", "force", mountPoint)
	if out, err := forceCmd.CombinedOutput(); err != nil {
		return fmt.Errorf("diskutil unmount force failed: %w (%s)", err, string(out))
	}
	_ = os.Remove(mountPoint)
	return nil
}

func (d *darwinMountOps) OpenInFinder(ctx context.Context, mountPoint string) error {
	cmd := exec.CommandContext(ctx, "/usr/bin/open", mountPoint)
	return cmd.Run()
}
