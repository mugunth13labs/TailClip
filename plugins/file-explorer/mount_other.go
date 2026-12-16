//go:build !darwin

package main

import (
	"context"
	"errors"
)

type stubMountOps struct{}

func defaultMountOps() MountOps {
	return &stubMountOps{}
}

func (s *stubMountOps) MountNFS(ctx context.Context, port int, mountPoint string) error {
	return errors.New("mount_nfs is only supported on macOS")
}

func (s *stubMountOps) UnmountNFS(ctx context.Context, mountPoint string) error {
	return nil
}

func (s *stubMountOps) OpenInFinder(ctx context.Context, mountPoint string) error {
	return nil
}
