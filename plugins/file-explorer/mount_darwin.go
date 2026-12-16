//go:build darwin

package main

import (
	"context"
	"fmt"
	"os/exec"
)

type darwinMountOps struct{}

func defaultMountOps() MountOps {
	return &darwinMountOps{}
}

func (d *darwinMountOps) MountNFS(ctx context.Context, port int, mountPoint string) error {
	opts := fmt.Sprintf("nolocks,soft,intr,timeo=20,retrans=2,vers=3,tcp,port=%d,mountport=%d", port, port)
	cmd := exec.CommandContext(ctx, "/sbin/mount_nfs", "-o", opts, "127.0.0.1:/", mountPoint)
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("mount_nfs failed: %w (%s)", err, string(out))
	}
	return nil
}

func (d *darwinMountOps) UnmountNFS(ctx context.Context, mountPoint string) error {
	cmd := exec.CommandContext(ctx, "/sbin/umount", mountPoint)
	if err := cmd.Run(); err == nil {
		return nil
	}
	// Fallback to diskutil unmount force if Finder holds an open handle.
	forceCmd := exec.CommandContext(ctx, "/usr/sbin/diskutil", "unmount", "force", mountPoint)
	if out, err := forceCmd.CombinedOutput(); err != nil {
		return fmt.Errorf("diskutil unmount force failed: %w (%s)", err, string(out))
	}
	return nil
}

func (d *darwinMountOps) OpenInFinder(ctx context.Context, mountPoint string) error {
	cmd := exec.CommandContext(ctx, "/usr/bin/open", mountPoint)
	return cmd.Run()
}
