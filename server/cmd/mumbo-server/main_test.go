package main

import (
	"context"
	"io"
	"log/slog"
	"net/http"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/config"
)

func TestServeHTTPServersGracefulShutdown(t *testing.T) {
	cfg := config.Config{
		ShutdownTimeout: 2 * time.Second,
		ServerVersion:   "0.1.0",
		LiveKitURL:      "ws://localhost:7880",
	}
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))

	srv := &http.Server{
		Addr:    "127.0.0.1:0",
		Handler: http.NewServeMux(),
	}
	adminSrv := &http.Server{
		Addr:    "127.0.0.1:0",
		Handler: http.NewServeMux(),
	}

	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() {
		done <- serveHTTPServers(ctx, cfg, srv, adminSrv, logger)
	}()

	time.Sleep(50 * time.Millisecond)
	cancel()

	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("serveHTTPServers returned unexpected error on graceful shutdown: %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for serveHTTPServers graceful shutdown")
	}
}
