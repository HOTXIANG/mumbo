package main

import (
	"context"
	"errors"
	"flag"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/HOTXIANG/mumbo/server/internal/api"
	"github.com/HOTXIANG/mumbo/server/internal/channel"
	"github.com/HOTXIANG/mumbo/server/internal/config"
	"github.com/HOTXIANG/mumbo/server/internal/events"
	"github.com/HOTXIANG/mumbo/server/internal/livekit"
	"github.com/HOTXIANG/mumbo/server/internal/mcp"
	"github.com/HOTXIANG/mumbo/server/internal/presence"
)

const reconcileTimeout = 5 * time.Second

func main() {
	mcpStdio := flag.Bool("mcp-stdio", false, "Serve the Mumbo control-plane MCP server over stdin/stdout (logs go to stderr)")
	flag.Parse()

	if envRaw := strings.TrimSpace(os.Getenv("MUMBO_MCP_STDIO")); envRaw != "" {
		if parsed, err := strconv.ParseBool(envRaw); err == nil && parsed {
			*mcpStdio = true
		}
	}

	logOutput := os.Stdout
	if *mcpStdio {
		// Stdout carries framed JSON-RPC messages in stdio MCP mode.
		logOutput = os.Stderr
	}
	logger := slog.New(slog.NewTextHandler(logOutput, &slog.HandlerOptions{
		Level: slog.LevelInfo,
	}))

	if err := run(logger, *mcpStdio); err != nil {
		logger.Error("server exited with error", "error", err)
		os.Exit(1)
	}
}

func run(logger *slog.Logger, mcpStdio bool) error {
	cfg, err := config.LoadFromEnv()
	if err != nil {
		return err
	}

	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		return err
	}

	var store *channel.Store
	if cfg.DataPath != "" {
		persistence, err := channel.NewJSONFilePersistence(cfg.DataPath)
		if err != nil {
			return err
		}
		store, err = channel.NewPersistentStore(persistence)
		if err != nil {
			return err
		}
		logger.Info("channel persistence enabled", "data_path", cfg.DataPath, "channel_count", store.Count())
	} else {
		store = channel.NewStore()
		logger.Info("channel persistence disabled; using in-memory store")
	}

	eventLog := events.NewLog(events.DefaultLogCapacity)
	mcpPresence := events.NewPresenceStore()

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	if mcpStdio {
		mcpServer := mcp.NewMumboServer(cfg, store, minter, eventLog, mcpPresence)
		logger.Info("mumbo-server MCP stdio mode started", "version", cfg.ServerVersion)
		return mcpServer.ServeStdio(ctx, os.Stdin, os.Stdout)
	}

	roomManager, err := livekit.NewTwirpRoomManager(
		cfg.LiveKitURL,
		cfg.LiveKitAPIKey,
		cfg.LiveKitAPISecret,
		livekit.WithHTTPTimeout(cfg.LiveKitRPCTimeout),
		livekit.WithMaxAttempts(cfg.LiveKitRPCMaxAttempts),
		livekit.WithRetryBaseDelay(cfg.LiveKitRPCRetryBaseDelay),
		livekit.WithRetryMaxDelay(cfg.LiveKitRPCRetryMaxDelay),
	)
	if err != nil {
		return err
	}

	tracker := presence.NewTracker()

	reconcileCtx, cancelReconcile := context.WithTimeout(context.Background(), reconcileTimeout)
	reconcileInitialPresence(reconcileCtx, roomManager, store, tracker, logger)
	cancelReconcile()

	handler := api.NewHandlerWithOptions(
		cfg,
		store,
		minter,
		minter,
		logger,
		api.WithRoomManager(roomManager),
		api.WithPresenceTracker(tracker),
		api.WithEventLog(eventLog),
		api.WithPresenceStore(mcpPresence),
	)

	srv := &http.Server{
		Addr:              cfg.ListenAddr,
		Handler:           handler,
		ReadHeaderTimeout: cfg.ReadHeaderTimeout,
		ReadTimeout:       cfg.ReadTimeout,
		WriteTimeout:      cfg.WriteTimeout,
		IdleTimeout:       cfg.IdleTimeout,
	}

	errCh := make(chan error, 1)
	go func() {
		logger.Info("mumbo-server listening",
			"addr", cfg.ListenAddr,
			"livekit_url", cfg.LiveKitURL,
			"version", cfg.ServerVersion,
			"mcp_enabled", cfg.MCPEnabled,
			"mcp_path", cfg.MCPPath,
		)
		if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			errCh <- err
		}
		close(errCh)
	}()

	select {
	case err := <-errCh:
		return err
	case <-ctx.Done():
		logger.Info("shutdown signal received, draining connections")
		shutdownCtx, cancel := context.WithTimeout(context.Background(), cfg.ShutdownTimeout)
		defer cancel()
		return srv.Shutdown(shutdownCtx)
	}
}

func reconcileInitialPresence(
	ctx context.Context,
	rooms livekit.RoomManager,
	store *channel.Store,
	tracker *presence.Tracker,
	logger *slog.Logger,
) {
	liveRooms, err := rooms.ListRooms(ctx)
	if err != nil {
		logger.Warn("initial livekit reconciliation skipped", "error", err)
		return
	}

	participantsByRoom := make(map[string][]livekit.ParticipantSnapshot, len(liveRooms))
	for _, r := range liveRooms {
		participants, err := rooms.ListParticipants(ctx, r.Name)
		if err != nil {
			logger.Warn("failed to list room participants during reconciliation",
				"room_name", r.Name,
				"error", err,
			)
			continue
		}
		participantsByRoom[r.Name] = participants
	}

	tracker.Reconcile(liveRooms, participantsByRoom, func(roomName string) string {
		if ch, ok := store.GetByRoomName(roomName); ok {
			return ch.ID
		}
		return ""
	})
	logger.Info("initial livekit reconciliation complete",
		"rooms", len(liveRooms),
		"participants", len(tracker.ListParticipants()),
	)
}
