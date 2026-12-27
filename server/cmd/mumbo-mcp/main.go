package main

import (
	"context"
	"flag"
	"log/slog"
	"os"
	"os/signal"
	"strings"
	"syscall"

	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/mcp"
)

func main() {
	target := flag.String("target", "", "Optional remote Streamable HTTP MCP endpoint URL to proxy over stdio")
	authToken := flag.String("auth-token", "", "Optional bearer token for remote MCP endpoint (defaults to MUMBO_MCP_AUTH_TOKEN)")
	flag.Parse()

	// All logs MUST go to stderr so stdout remains clean JSON-RPC 2.0.
	logger := slog.New(slog.NewTextHandler(os.Stderr, &slog.HandlerOptions{
		Level: slog.LevelInfo,
	}))

	token := strings.TrimSpace(*authToken)
	if token == "" {
		token = strings.TrimSpace(os.Getenv("MUMBO_MCP_AUTH_TOKEN"))
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	if t := strings.TrimSpace(*target); t != "" {
		logger.Info("proxying MCP stdio to remote endpoint", "target", t)
		if err := mcp.ProxyStdioToHTTP(ctx, t, token, nil, os.Stdin, os.Stdout); err != nil {
			logger.Error("MCP proxy exited with error", "error", err)
			os.Exit(1)
		}
		return
	}

	cfg, err := config.LoadFromEnv()
	if err != nil {
		logger.Error("load config failed", "error", err)
		os.Exit(1)
	}
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		logger.Error("init token minter failed", "error", err)
		os.Exit(1)
	}

	srv := mcp.NewMumboServer(cfg, channel.NewStore(), minter, events.NewLog(events.DefaultLogCapacity), events.NewPresenceStore())
	logger.Info("embedded mumbo-mcp stdio server ready", "version", cfg.ServerVersion)
	if err := srv.ServeStdio(ctx, os.Stdin, os.Stdout); err != nil {
		logger.Error("mumbo-mcp exited with error", "error", err)
		os.Exit(1)
	}
}
