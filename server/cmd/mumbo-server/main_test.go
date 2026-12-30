package main

import (
	"bytes"
	"context"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/observability"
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
		done <- serveHTTPServers(ctx, cfg, srv, adminSrv, logger, nil)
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

func TestRunHTTPListenerRecoversPanic(t *testing.T) {
	var logBuf bytes.Buffer
	logger := slog.New(slog.NewJSONHandler(&logBuf, nil))
	metrics := observability.NewMetrics(time.Now().UTC())
	errCh := make(chan error, 1)

	runHTTPListener(logger, metrics, errCh, func() error {
		panic("http-listener-secret-payload")
	})

	select {
	case err := <-errCh:
		if !errors.Is(err, errHTTPServerPanic) {
			t.Fatalf("err = %v, want errHTTPServerPanic", err)
		}
	default:
		t.Fatal("expected generic error on errCh after listener panic")
	}

	if !strings.Contains(string(metrics.Render()), `mumbo_panics_total{component="http_server"} 1`) {
		t.Fatalf("expected http_server panic metric:\n%s", metrics.Render())
	}
	if strings.Contains(logBuf.String(), "http-listener-secret-payload") {
		t.Fatalf("listener panic log leaked payload: %s", logBuf.String())
	}
}
