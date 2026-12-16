package main

import (
	"context"
	"log"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
)

func resolveTokenPath() string {
	if p := os.Getenv("TAILCLIP_TOKEN_PATH"); p != "" {
		return p
	}
	home := os.Getenv("TAILCLIP_HOME")
	if home == "" {
		if userHome, err := os.UserHomeDir(); err == nil {
			home = filepath.Join(userHome, "Library", "Application Support", "tailclip")
		}
	}
	return filepath.Join(home, "token")
}

func resolvePluginSockPath() string {
	if p := os.Getenv("TAILCLIP_PLUGIN_SOCK"); p != "" {
		return p
	}
	home := os.Getenv("TAILCLIP_HOME")
	if home == "" {
		if userHome, err := os.UserHomeDir(); err == nil {
			home = filepath.Join(userHome, "Library", "Application Support", "tailclip")
		}
	}
	return filepath.Join(home, "plugins.sock")
}

func main() {
	log.SetFlags(log.LstdFlags | log.Lmicroseconds)
	log.SetPrefix("[tailclip-plugin-fs] ")

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	sockPath := resolvePluginSockPath()
	tokenPath := resolveTokenPath()

	conn, err := DialPluginSocket(ctx, sockPath)
	if err != nil {
		log.Fatalf("failed to connect to plugin socket %s: %v", sockPath, err)
	}
	defer conn.Close()

	mounts := NewMountManager("", NewFileTokenProvider(tokenPath), nil)
	agent := NewPluginAgent(conn, mounts)

	if err := agent.Run(ctx); err != nil {
		log.Fatalf("plugin exited with error: %v", err)
	}
}
