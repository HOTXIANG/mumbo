package main

import (
	"context"
	"errors"
	"flag"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/adminui"
	"github.com/mumbo-org/mumbo/server/internal/api"
	"github.com/mumbo-org/mumbo/server/internal/attachments"
	"github.com/mumbo-org/mumbo/server/internal/audiomix"
	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/auth"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/mcp"
	"github.com/mumbo-org/mumbo/server/internal/message"
	"github.com/mumbo-org/mumbo/server/internal/nodes"
	"github.com/mumbo-org/mumbo/server/internal/observability"
	"github.com/mumbo-org/mumbo/server/internal/policy"
	"github.com/mumbo-org/mumbo/server/internal/presence"
	"github.com/mumbo-org/mumbo/server/internal/profile"
	"github.com/mumbo-org/mumbo/server/internal/rbac"
	"github.com/mumbo-org/mumbo/server/internal/retention"
	"github.com/mumbo-org/mumbo/server/internal/storage/migrate"
	"github.com/mumbo-org/mumbo/server/internal/storage/postgres"
	"github.com/mumbo-org/mumbo/server/internal/storage/sqlite"
	"github.com/mumbo-org/mumbo/server/internal/storage/sqlstore"
	"github.com/mumbo-org/mumbo/server/internal/users"
)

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

	var (
		store             *channel.Store
		nodePersistence   nodes.Persistence
		messageStore      message.MessageStore
		retentionStore    retention.Store
		policyStore       policy.Store
		aclStore          acl.Store
		auditStore        audit.Store
		adminSessionStore adminauth.SessionStore
		persistenceProbe  func(ctx context.Context) error
	)

	dbDriver := cfg.EffectiveDBDriver()
	if dbDriver == config.DBDriverSQLite || dbDriver == config.DBDriverPostgres {
		initCtx, cancelInit := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancelInit()

		var bundle *sqlstore.Bundle
		switch dbDriver {
		case config.DBDriverSQLite:
			bundle, err = sqlite.Open(initCtx, cfg.DBDSN)
		case config.DBDriverPostgres:
			bundle, err = postgres.Open(initCtx, cfg.DBDSN)
		}
		if err != nil {
			return err
		}
		defer func() { _ = bundle.Close() }()

		importRes, err := migrate.ImportLegacyJSON(initCtx, bundle.DB(), bundle.Dialect(), migrate.LegacyImportOptions{
			DataPath:    cfg.DataPath,
			PolicyPath:  cfg.PolicyPath,
			AuditPath:   cfg.AuditPath,
			ACLPath:     cfg.ACLPath,
			MessagePath: cfg.MessagePath,
		})
		if err != nil {
			return err
		}
		if importRes.TotalImported() > 0 {
			logger.Info("legacy JSON data imported into SQL database",
				"db_driver", dbDriver,
				"channels", importRes.Channels,
				"bans", importRes.Bans,
				"allowlist_entries", importRes.AllowlistEntries,
				"audit_entries", importRes.AuditEntries,
				"acls", importRes.ACLs,
				"messages", importRes.Messages,
			)
		}

		store, err = channel.NewPersistentStore(bundle.ChannelPersistence())
		if err != nil {
			return err
		}
		nodePersistence = bundle.MediaNodePersistence()
		messageStore = bundle.MessageStore()
		retentionStore = bundle.RetentionStore(retention.StoreOptions{
			MaxTTL: cfg.RetentionMaxTTL,
			Logger: logger,
		})
		policyStore = bundle.PolicyStore()
		aclStore = bundle.ACLStore()
		sqlAuditStore := bundle.AuditStore()
		defer func() { _ = sqlAuditStore.Close() }()
		auditStore = sqlAuditStore
		adminSessionStore = bundle.AdminSessionStore()
		persistenceProbe = bundle.Ping

		logger.Info("SQL persistence enabled", "db_driver", dbDriver, "channel_count", store.Count())
	} else {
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

		nodesPath := strings.TrimSpace(cfg.NodesPath)
		if nodesPath == "" && cfg.DataPath != "" {
			nodesPath = filepath.Join(filepath.Dir(cfg.DataPath), "media_nodes.json")
		}
		if nodesPath != "" {
			jsonNodes, err := nodes.NewJSONFilePersistence(nodesPath)
			if err != nil {
				return err
			}
			nodePersistence = jsonNodes
			logger.Info("media node persistence enabled", "nodes_path", nodesPath)
		} else {
			logger.Info("media node persistence disabled; using in-memory registry")
		}

		messagePath := strings.TrimSpace(cfg.MessagePath)
		if messagePath == "" && cfg.DataPath != "" {
			messagePath = filepath.Join(filepath.Dir(cfg.DataPath), "messages.json")
		}
		if messagePath != "" {
			jsonMessages, err := message.NewJSONFileStore(messagePath)
			if err != nil {
				return err
			}
			messageStore = jsonMessages
			logger.Info("message persistence enabled", "message_path", messagePath)
		} else {
			messageStore = message.NewMemoryStore()
			logger.Info("message persistence disabled; using in-memory store")
		}

		if cfg.DataPath != "" {
			retentionPath := filepath.Join(filepath.Dir(cfg.DataPath), "retention.json")
			jsonRetention, err := retention.NewJSONFileStore(retentionPath, retention.StoreOptions{
				MaxTTL: cfg.RetentionMaxTTL,
				Logger: logger,
			})
			if err != nil {
				return err
			}
			retentionStore = jsonRetention
			logger.Info("retention policy persistence enabled", "retention_path", retentionPath)
		} else {
			retentionStore = retention.NewMemoryStore(retention.StoreOptions{
				MaxTTL: cfg.RetentionMaxTTL,
				Logger: logger,
			})
			logger.Info("retention policy persistence disabled; using in-memory store")
		}

		if cfg.PolicyPath != "" {
			policyStore, err = policy.NewFileStore(cfg.PolicyPath)
			if err != nil {
				return err
			}
			logger.Info("policy persistence enabled", "policy_path", cfg.PolicyPath)
		} else {
			policyStore = policy.NewMemoryStore()
			logger.Info("policy persistence disabled; using in-memory store")
		}

		aclPath := cfg.ACLPath
		if aclPath == "" && cfg.DataPath != "" {
			aclPath = filepath.Join(filepath.Dir(cfg.DataPath), "acls.json")
		}
		if aclPath != "" {
			aclStore, err = acl.NewFileStore(aclPath)
			if err != nil {
				return err
			}
			logger.Info("channel ACL persistence enabled", "acl_path", aclPath)
		} else {
			aclStore = acl.NewMemoryStore()
			logger.Info("channel ACL persistence disabled; using in-memory store")
		}

		if cfg.AuditPath != "" {
			jsonlStore, err := audit.NewJSONLStore(cfg.AuditPath)
			if err != nil {
				return err
			}
			defer func() { _ = jsonlStore.Close() }()
			auditStore = jsonlStore
			logger.Info("audit log persistence enabled", "audit_path", cfg.AuditPath)
		} else {
			auditStore = audit.NewMemoryStore()
			logger.Info("audit log persistence disabled; using in-memory store")
		}
	}

	eventLog := events.NewLog(events.DefaultLogCapacity)
	publicEvents := api.NewPublicEventHub(0)
	liveSessions := api.NewLiveSessionRegistry()
	tracker := presence.NewTracker()
	mcpPresence := events.NewPresenceStoreWithBackend(tracker)
	startedAt := time.Now().UTC()
	var profileStore profile.ProfileStore
	profilePath := strings.TrimSpace(cfg.ProfilePath)
	if profilePath == "" && cfg.DataPath != "" {
		profilePath = filepath.Join(filepath.Dir(cfg.DataPath), "profiles.json")
	}
	if profilePath != "" {
		jsonProfiles, err := profile.NewJSONFileProfileStore(profilePath)
		if err != nil {
			return err
		}
		profileStore = jsonProfiles
		logger.Info("profile persistence enabled", "profile_path", profilePath)
	} else {
		profileStore = profile.NewMemoryProfileStore()
		logger.Info("profile persistence disabled; using in-memory store")
	}

	var avatarStorage profile.AvatarStorage
	avatarDir := strings.TrimSpace(cfg.AvatarDir)
	if avatarDir == "" && cfg.DataPath != "" {
		avatarDir = filepath.Join(filepath.Dir(cfg.DataPath), "avatars")
	}
	if avatarDir != "" {
		fileAvatars, err := profile.NewFileAvatarStorage(avatarDir, cfg.AvatarMaxBytes)
		if err != nil {
			return err
		}
		avatarStorage = fileAvatars
		logger.Info("avatar file storage enabled", "avatar_dir", avatarDir, "max_bytes", cfg.AvatarMaxBytes)
	} else {
		avatarStorage = profile.NewMemoryAvatarStorage(cfg.AvatarMaxBytes)
		logger.Info("avatar file storage disabled; using in-memory storage", "max_bytes", cfg.AvatarMaxBytes)
	}
	effectiveMsgRetentionTTL := cfg.MessageRetentionTTL
	effectiveAttRetentionTTL := cfg.AttachmentRetentionTTL
	if retentionStore != nil {
		if persistedPolicy, found, err := retentionStore.Get(context.Background()); err != nil {
			return err
		} else if found {
			effectiveMsgRetentionTTL = persistedPolicy.MessageRetentionTTL
			effectiveAttRetentionTTL = persistedPolicy.AttachmentRetentionTTL
			logger.Info("loaded persisted retention policy",
				"message_retention_seconds", int64(effectiveMsgRetentionTTL/time.Second),
				"attachment_retention_seconds", int64(effectiveAttRetentionTTL/time.Second),
			)
		}
	}

	var attachmentStore attachments.Store
	attachmentOpts := attachments.StoreOptions{
		OrphanTTL:         cfg.AttachmentOrphanTTL,
		RetentionTTL:      effectiveAttRetentionTTL,
		MaxTotalBytes:     cfg.AttachmentMaxTotalBytes,
		MaxUploaderBytes:  cfg.AttachmentMaxUploaderBytes,
		LiveVideoMaxBytes: cfg.AttachmentLiveVideoMaxBytes,
	}
	s3Cfg := cfg.AttachmentS3Config()
	if s3Cfg.Enabled() {
		s3Backend, err := attachments.NewS3ObjectBackend(s3Cfg)
		if err != nil {
			return err
		}
		objectStore, err := attachments.NewObjectStore(s3Backend, s3Cfg.Prefix, attachmentOpts)
		if err != nil {
			return err
		}
		attachmentStore = objectStore
		logger.Info("attachment persistence enabled",
			"backend", "s3",
			"bucket", s3Cfg.Bucket,
			"region", s3Backend.Region(),
			"prefix", strings.Trim(strings.TrimSpace(s3Cfg.Prefix), "/"),
			"path_style", s3Backend.PathStyle(),
			"endpoint", s3Backend.Endpoint(),
		)
	} else {
		attachmentDir := strings.TrimSpace(cfg.AttachmentDir)
		if attachmentDir == "" && cfg.DataPath != "" {
			attachmentDir = filepath.Join(filepath.Dir(cfg.DataPath), "attachments")
		}
		if attachmentDir != "" {
			diskAttachments, err := attachments.NewLocalDiskStore(attachmentDir, attachmentOpts)
			if err != nil {
				return err
			}
			attachmentStore = diskAttachments
			logger.Info("attachment persistence enabled", "backend", "local_disk", "attachment_dir", attachmentDir)
		} else {
			attachmentStore = attachments.NewMemoryStore(attachmentOpts)
			logger.Info("attachment persistence disabled; using in-memory store", "backend", "memory")
		}
	}

	var rbacStore rbac.Store
	rbacPath := cfg.RBACPath
	if rbacPath == "" && cfg.DataPath != "" {
		rbacPath = filepath.Join(filepath.Dir(cfg.DataPath), "rbac.json")
	}
	if rbacPath != "" {
		rbacStore, err = rbac.NewFileStore(rbacPath)
		if err != nil {
			return err
		}
		logger.Info("RBAC persistence enabled", "rbac_path", rbacPath)
	} else {
		rbacStore = rbac.NewMemoryStore()
		logger.Info("RBAC persistence disabled; using in-memory store")
	}

	var userStore users.Store
	usersPath := cfg.UsersPath
	if usersPath == "" && cfg.DataPath != "" {
		usersPath = filepath.Join(filepath.Dir(cfg.DataPath), "users.json")
	}
	if usersPath != "" {
		userStore, err = users.NewFileStore(usersPath)
		if err != nil {
			return err
		}
		logger.Info("registered users persistence enabled", "users_path", usersPath)
	} else {
		userStore = users.NewMemoryStore()
		logger.Info("registered users persistence disabled; using in-memory store")
	}

	var authStore auth.Store
	authPath := strings.TrimSpace(cfg.AuthPath)
	if authPath == "" && cfg.DataPath != "" {
		authPath = filepath.Join(filepath.Dir(cfg.DataPath), "auth.json")
	}
	if authPath != "" {
		fileAuthStore, err := auth.NewFileStore(authPath)
		if err != nil {
			return err
		}
		authStore = fileAuthStore
		logger.Info("auth persistence enabled", "auth_path", authPath, "auth_mode", cfg.EffectiveAuthMode())
	} else {
		authStore = auth.NewMemoryStore()
		logger.Info("auth persistence disabled; using in-memory store", "auth_mode", cfg.EffectiveAuthMode())
	}
	authSvc, err := auth.NewService(auth.Options{
		Store:                  authStore,
		Mode:                   cfg.EffectiveAuthMode(),
		InstancePassphraseHash: cfg.InstancePassphraseHash,
		AccessTokenTTL:         cfg.AuthAccessTokenTTL,
		RefreshTokenTTL:        cfg.AuthRefreshTokenTTL,
		AllowLocalAccounts:     cfg.AuthAllowLocalAccounts,
	})
	if err != nil {
		return err
	}
	webhookDiag := api.NewWebhookDiagnostics()

	nodeRegistry, err := nodes.NewRegistry(nodePersistence, nodes.RegistryOptions{
		TokenTTL:       cfg.TokenTTL,
		RPCTimeout:     cfg.LiveKitRPCTimeout,
		RPCMaxAttempts: cfg.LiveKitRPCMaxAttempts,
		RPCRetryBase:   cfg.LiveKitRPCRetryBaseDelay,
		RPCRetryMax:    cfg.LiveKitRPCRetryMaxDelay,
	})
	if err != nil {
		return err
	}
	if err := nodeRegistry.EnsureDefaultNode(nodes.DefaultNodeConfig{
		WSURL:         cfg.LiveKitURL,
		PublicWHIPURL: cfg.IngressPublicWHIPURL,
		APIKey:        cfg.LiveKitAPIKey,
		APISecret:     cfg.LiveKitAPISecret,
	}); err != nil {
		return err
	}
	logger.Info("media node registry initialized", "node_count", len(nodeRegistry.List()))

	// ADR-0009 server-side mixed downlink audio: node-aware mixer heartbeat
	// registry and per-listener preference store. Never log the shared secret.
	audioMix := audiomix.NewManager(audiomix.Options{HeartbeatTTL: cfg.EffectiveMixerHeartbeatTTL()})
	logger.Info("server audio mixer control plane initialized",
		"mixer_enabled", cfg.MixerEnabled,
		"mixer_auth_configured", cfg.MixerSharedSecretConfigured(),
		"mixer_heartbeat_ttl", cfg.EffectiveMixerHeartbeatTTL().String(),
	)

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	listChannelLive := func(channelID string) any {
		ch, err := store.Get(channelID)
		if err != nil {
			return nil
		}
		seen := make(map[string]presence.LiveStream)
		for _, room := range []string{ch.RoomName(), ch.LiveRoomName()} {
			if livekit.IsLoopbackRoom(room) {
				continue
			}
			for _, st := range tracker.ListLiveStreams(room) {
				if st.ChannelID == "" {
					st.ChannelID = ch.ID
				}
				seen[st.RoomName+"\x00"+st.StreamID] = st
			}
		}
		streams := make([]presence.LiveStream, 0, len(seen))
		for _, st := range seen {
			streams = append(streams, st)
		}
		return map[string]any{
			"channel_id":             ch.ID,
			"room_name":              ch.RoomName(),
			"e2ee_enabled":           ch.E2EEEnabled,
			"whip_available":         false,
			"max_concurrent_streams": cfg.EffectiveLiveMaxConcurrentStreams(),
			"active_count":           len(streams),
			"streams":                streams,
		}
	}
	listAllLive := func() any {
		out := make([]presence.LiveStream, 0)
		for _, st := range tracker.ListLiveStreams("") {
			if livekit.IsLoopbackRoom(st.RoomName) {
				continue
			}
			if st.ChannelID == "" {
				if ch, ok := store.GetByRoomName(st.RoomName); ok {
					st.ChannelID = ch.ID
				}
			}
			out = append(out, st)
		}
		return out
	}

	if mcpStdio {
		healthChecker := observability.NewChecker(observability.CheckerOptions{
			DataPath:         cfg.DataPath,
			RedisAddr:        cfg.RedisAddr,
			PersistenceProbe: persistenceProbe,
		})
		stdioTyping := newStdioTypingTracker(6 * time.Second)
		stdioRetentionCoord := retention.NewCoordinator(retention.CoordinatorOptions{
			Messages:               messageStore,
			Attachments:            attachmentStore,
			MessageRetentionTTL:    effectiveMsgRetentionTTL,
			AttachmentRetentionTTL: effectiveAttRetentionTTL,
			MaxTTL:                 cfg.RetentionMaxTTL,
			Logger:                 logger,
		})
		mcpServer := mcp.NewMumboServer(cfg, store, minter, eventLog, mcpPresence)
		mcpServer.SetDependencies(mcp.Dependencies{
			Nodes:           nodeRegistry,
			Policy:          policyStore,
			ACL:             aclStore,
			Audit:           auditStore,
			Health:          healthChecker,
			PresenceTracker: tracker,
			Messages:        messageStore,
			RBAC:            rbacStore,
			Users:           userStore,
			Profiles:        profileStore,
			Avatars:         avatarStorage,
			Attachments:     attachmentStore,
			Retention:       retentionStore,
			RetentionCoord:  stdioRetentionCoord,
			ListChannelLive: listChannelLive,
			ListAllLive:     listAllLive,
			Auth:            authSvc,
			OnMessageCreated: func(msg message.Message) {
				if ch, err := store.Get(msg.ChannelID); err == nil {
					publicEvents.PublishMessageCreated(msg, ch.RoomName())
				}
			},
			OnMessageUpdated: func(msg message.Message) {
				if ch, err := store.Get(msg.ChannelID); err == nil {
					publicEvents.PublishMessageUpdated(msg, ch.RoomName())
				}
			},
			OnMessageDeleted: func(msg message.Message) {
				if ch, err := store.Get(msg.ChannelID); err == nil {
					publicEvents.PublishMessageDeleted(msg, ch.RoomName())
				}
			},
			OnMessageReactionsUpdated: func(msg message.Message, emoji string, count int, actor, action string) {
				if ch, err := store.Get(msg.ChannelID); err == nil {
					publicEvents.PublishChannelMessageReactionsUpdated(msg, ch.RoomName(), emoji, count, actor, action)
				}
			},
			OnReadCursorUpdated: func(channelID, identity, lastReadID string) {
				ch, err := store.Get(channelID)
				if err != nil {
					return
				}
				cur, err := messageStore.GetReadCursor(identity, channelID)
				if err != nil {
					return
				}
				if cur.LastReadMessageID == "" {
					cur.LastReadMessageID = lastReadID
				}
				publicEvents.PublishChannelReadCursorUpdated(cur, ch.RoomName())
			},
			OnDirectMessageCreated: func(msg message.Message) {
				publicEvents.PublishDirectMessageCreated(msg)
			},
			OnDirectMessageUpdated: func(msg message.Message) {
				publicEvents.PublishDirectMessageUpdated(msg)
			},
			OnDirectMessageDeleted: func(msg message.Message) {
				publicEvents.PublishDirectMessageDeleted(msg)
			},
			OnDirectReactionsUpdated: func(msg message.Message, emoji string, count int, actor, action string) {
				publicEvents.PublishDirectMessageReactionsUpdated(msg, emoji, count, actor, action)
			},
			SetChannelTyping: func(channelID, identity string, isTyping bool) (*time.Time, bool, error) {
				ch, err := store.Get(channelID)
				if err != nil {
					return nil, false, err
				}
				exp, changed := stdioTyping.setChannel(ch.ID, identity, isTyping)
				if changed {
					publicEvents.PublishChannelTypingUpdated(ch.ID, ch.RoomName(), identity, isTyping, exp, api.ReaderProfile{})
				}
				return exp, changed, nil
			},
			SetDirectTyping: func(senderIdentity, peerIdentity string, isTyping bool) (*time.Time, bool, error) {
				sender := strings.TrimSpace(senderIdentity)
				peer := strings.TrimSpace(peerIdentity)
				if sender == "" || peer == "" {
					return nil, false, message.ErrInvalidInput
				}
				if sender == peer {
					return nil, false, errors.New("cannot send typing indicator to yourself")
				}
				exp, changed := stdioTyping.setDirect(sender, peer, isTyping)
				if changed {
					publicEvents.PublishDirectTypingUpdated(sender, peer, isTyping, exp, api.ReaderProfile{})
				}
				return exp, changed, nil
			},
			AuthMode:       string(cfg.EffectiveAuthMode()),
			AllowAnonymous: authSvc == nil || (!authSvc.RequiresSessionForToken() && !authSvc.HasInstancePassphrase()),
			WebhookDiag:    func() any { return webhookDiag.Snapshot() },
			StartedAt:      startedAt,
		})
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

	metrics := observability.NewMetrics(startedAt)

	reaper := api.NewTempChannelReaper(api.TempChannelReaperOptions{
		Channels:    store,
		Presence:    tracker,
		Rooms:       roomManager,
		ACL:         aclStore,
		EventLog:    eventLog,
		GracePeriod: cfg.TempChannelGracePeriod,
		Logger:      logger,
		Metrics:     metrics,
	})
	if cfg.TempChannelGracePeriod > 0 {
		reaperCtx, cancelReaper := context.WithCancel(ctx)
		reaperDone := make(chan struct{})
		go func() {
			defer close(reaperDone)
			observability.RecoverPanic(logger, metrics, "temp_reaper", func() {
				reaper.Run(reaperCtx)
			})
		}()
		defer func() {
			cancelReaper()
			<-reaperDone
		}()
		logger.Info("temporary channel reaper enabled", "grace_period", cfg.TempChannelGracePeriod.String())
	} else {
		logger.Info("temporary channel reaper disabled")
	}

	retentionCoord := retention.NewCoordinator(retention.CoordinatorOptions{
		Messages:               messageStore,
		Attachments:            attachmentStore,
		MessageRetentionTTL:    effectiveMsgRetentionTTL,
		AttachmentRetentionTTL: effectiveAttRetentionTTL,
		MaxTTL:                 cfg.RetentionMaxTTL,
		Logger:                 logger,
		Metrics:                metrics,
	})

	if cfg.MessageCleanupInterval > 0 {
		msgSweepCtx, cancelMsgSweep := context.WithCancel(ctx)
		msgSweepDone := make(chan struct{})
		go func() {
			defer close(msgSweepDone)
			observability.RecoverPanic(logger, metrics, "message_sweeper", func() {
				retentionCoord.RunMessageSweeper(msgSweepCtx, cfg.MessageCleanupInterval)
			})
		}()
		defer func() {
			cancelMsgSweep()
			<-msgSweepDone
		}()
		logger.Info("message retention sweeper enabled",
			"interval", cfg.MessageCleanupInterval.String(),
			"retention_ttl", effectiveMsgRetentionTTL.String(),
		)
	} else {
		logger.Info("message retention sweeper disabled")
	}

	if cfg.AttachmentCleanupInterval > 0 {
		attachmentCleaner := attachments.NewCleaner(attachmentStore, cfg.AttachmentCleanupInterval, logger)
		attachmentCleaner.SetMetrics(metrics)
		attachmentCleaner.SetOnSweep(func(removed int, freedBytes int64, sweptAt time.Time) {
			retentionCoord.RecordAttachmentSweep(removed, freedBytes, sweptAt)
		})
		cleanerCtx, cancelCleaner := context.WithCancel(ctx)
		cleanerDone := make(chan struct{})
		go func() {
			defer close(cleanerDone)
			observability.RecoverPanic(logger, metrics, "attachment_cleaner", func() {
				attachmentCleaner.Run(cleanerCtx)
			})
		}()
		defer func() {
			cancelCleaner()
			<-cleanerDone
		}()
		logger.Info("attachment retention cleaner enabled",
			"interval", cfg.AttachmentCleanupInterval.String(),
			"orphan_ttl", cfg.AttachmentOrphanTTL.String(),
			"retention_ttl", effectiveAttRetentionTTL.String(),
		)
	}

	whipReaper := api.NewWHIPReaper(api.WHIPReaperOptions{
		LiveSessions:   liveSessions,
		Presence:       tracker,
		Ingress:        roomManager,
		IngressForNode: nodeRegistry.IngressForNode,
		Channels:       store,
		PublicEvents:   publicEvents,
		EventLog:       eventLog,
		IdleTTL:        cfg.LiveWHIPIdleTTL,
		Logger:         logger,
		Metrics:        metrics,
	})
	if cfg.LiveWHIPIdleTTL > 0 {
		whipCtx, cancelWHIP := context.WithCancel(ctx)
		whipDone := make(chan struct{})
		go func() {
			defer close(whipDone)
			observability.RecoverPanic(logger, metrics, "whip_reaper", func() {
				whipReaper.Run(whipCtx)
			})
		}()
		defer func() {
			cancelWHIP()
			<-whipDone
		}()
		logger.Info("orphan WHIP ingress reaper enabled", "idle_ttl", cfg.LiveWHIPIdleTTL.String())
	} else {
		logger.Info("orphan WHIP ingress reaper disabled")
	}

	reconciler := presence.NewReconciler(presence.ReconcilerOptions{
		Tracker: tracker,
		Rooms:   roomManager,
		ResolveChannel: func(roomName string) string {
			if ch, ok := store.GetByRoomName(roomName); ok {
				return ch.ID
			}
			return ""
		},
		Interval: cfg.PresenceReconcileInterval,
		Timeout:  presence.ComputeReconcileTimeout(cfg.PresenceReconcileInterval),
		Metrics:  metrics,
		Logger:   logger,
		OnReconciled: func(context.Context) {
			reaper.Sweep()
		},
	})
	reconcileCtx, cancelReconcile := context.WithCancel(ctx)
	reconcileDone := make(chan struct{})
	go func() {
		defer close(reconcileDone)
		observability.RecoverPanic(logger, metrics, "presence_reconciler", func() {
			reconciler.Run(reconcileCtx)
		})
	}()
	defer func() {
		cancelReconcile()
		<-reconcileDone
	}()

	useDedicatedAdmin := cfg.AdminReady() && cfg.AdminListenAddr != "" && cfg.AdminListenAddr != cfg.ListenAddr
	var (
		adminSvc       *adminauth.Service
		adminUIHandler http.Handler
	)
	if cfg.AdminReady() {
		cookiePath := adminauth.SharedCookiePath
		if useDedicatedAdmin {
			cookiePath = adminauth.DefaultCookiePath
		}
		adminSvc, err = adminauth.NewService(adminauth.Options{
			BootstrapToken: cfg.AdminBootstrapToken,
			Store:          adminSessionStore,
			TrustedProxies: cfg.TrustedProxies,
			CookiePath:     cookiePath,
			CookieSecure:   cfg.AdminCookieSecure,
		})
		if err != nil {
			return err
		}
		adminUIHandler, err = adminui.NewHandler(adminui.Options{UIDir: cfg.AdminUIDir})
		if err != nil {
			return err
		}
	}

	healthChecker := observability.NewChecker(observability.CheckerOptions{
		DataPath:         cfg.DataPath,
		LiveKit:          roomManager,
		RedisAddr:        cfg.RedisAddr,
		PersistenceProbe: persistenceProbe,
		Metrics:          metrics,
		Logger:           logger,
	})

	var mcpServer *mcp.Server
	if cfg.MCPEnabled {
		mcpServer = mcp.NewMumboServer(cfg, store, minter, eventLog, mcpPresence)
		mcpServer.SetDependencies(mcp.Dependencies{
			Rooms:           roomManager,
			Egress:          roomManager,
			Ingress:         roomManager,
			Agents:          roomManager,
			Nodes:           nodeRegistry,
			Policy:          policyStore,
			ACL:             aclStore,
			Audit:           auditStore,
			Health:          healthChecker,
			PresenceTracker: tracker,
			Messages:        messageStore,
			RBAC:            rbacStore,
			Users:           userStore,
			Profiles:        profileStore,
			Avatars:         avatarStorage,
			Attachments:     attachmentStore,
			Retention:       retentionStore,
			RetentionCoord:  retentionCoord,
			ListChannelLive: listChannelLive,
			ListAllLive:     listAllLive,
			Auth:            authSvc,
			AuthMode:        string(cfg.EffectiveAuthMode()),
			AllowAnonymous:  authSvc == nil || (!authSvc.RequiresSessionForToken() && !authSvc.HasInstancePassphrase()),
			WebhookDiag:     func() any { return webhookDiag.Snapshot() },
			StartedAt:       startedAt,
		})
	}

	opts := []api.Option{
		api.WithChannelStore(store),
		api.WithMessageStore(messageStore),
		api.WithProfileStore(profileStore),
		api.WithAvatarStorage(avatarStorage),
		api.WithAttachmentStore(attachmentStore),
		api.WithRetentionStore(retentionStore),
		api.WithRetentionCoordinator(retentionCoord),
		api.WithTokenMinter(minter),
		api.WithRoomManager(roomManager),
		api.WithAgentDispatcher(roomManager),
		api.WithNodeRegistry(nodeRegistry),
		api.WithAudioMixManager(audioMix),
		api.WithPresenceTracker(tracker),
		api.WithPresenceReconciler(reconciler),
		api.WithEventLog(eventLog),
		api.WithPublicEventHub(publicEvents),
		api.WithLiveSessionRegistry(liveSessions),
		api.WithAuditStore(auditStore),
		api.WithWebhookDiagnostics(webhookDiag),
		api.WithPresenceStore(mcpPresence),
		api.WithHealthChecker(healthChecker),
		api.WithMetrics(metrics),
		api.WithStartedAt(startedAt),
		api.WithPolicyStore(policyStore),
		api.WithACLStore(aclStore),
		api.WithRBACStore(rbacStore),
		api.WithUserStore(userStore),
		api.WithAuthStore(authStore),
		api.WithAuthService(authSvc),
		api.WithAuditHook(newAuditHook(auditStore, logger)),
		api.WithPolicyAuditHook(newPolicyAuditHook(auditStore, logger)),
		api.WithDisconnectHook(newBanDisconnectHook(roomManager, tracker, logger)),
		api.WithSharedAdminRoutes(!useDedicatedAdmin),
	}
	if mcpServer != nil {
		opts = append(opts, api.WithMCPServer(mcpServer))
	}
	if adminSvc != nil {
		opts = append(opts, api.WithAdminService(adminSvc))
	}
	if adminUIHandler != nil {
		opts = append(opts, api.WithAdminUIHandler(adminUIHandler))
	}
	handler := api.NewHandlerWithOptions(
		cfg,
		store,
		minter,
		minter,
		logger,
		opts...,
	)

	srv := &http.Server{
		Addr:              cfg.ListenAddr,
		Handler:           handler,
		ReadHeaderTimeout: cfg.ReadHeaderTimeout,
		ReadTimeout:       cfg.ReadTimeout,
		WriteTimeout:      cfg.WriteTimeout,
		IdleTimeout:       cfg.IdleTimeout,
	}

	var adminSrv *http.Server
	if useDedicatedAdmin {
		adminHandler := api.NewAdminHandlerWithOptions(cfg, adminSvc, logger, opts...)
		if adminHandler != nil {
			adminSrv = &http.Server{
				Addr:              cfg.AdminListenAddr,
				Handler:           adminHandler,
				ReadHeaderTimeout: cfg.ReadHeaderTimeout,
				ReadTimeout:       cfg.ReadTimeout,
				WriteTimeout:      cfg.WriteTimeout,
				IdleTimeout:       cfg.IdleTimeout,
			}
		}
	}

	var extraSrvs []*http.Server
	if cfg.MetricsAddr != "" {
		metricsMux := http.NewServeMux()
		metricsMux.Handle("GET /metrics", metrics.Handler())
		extraSrvs = append(extraSrvs, &http.Server{
			Addr:              cfg.MetricsAddr,
			Handler:           metricsMux,
			ReadHeaderTimeout: cfg.ReadHeaderTimeout,
			ReadTimeout:       cfg.ReadTimeout,
			WriteTimeout:      cfg.WriteTimeout,
			IdleTimeout:       cfg.IdleTimeout,
		})
	}

	return serveHTTPServers(ctx, cfg, srv, adminSrv, logger, metrics, extraSrvs...)
}

var errHTTPServerPanic = errors.New("http server listener panicked")

func runHTTPListener(logger *slog.Logger, metrics *observability.Metrics, errCh chan<- error, fn func() error) {
	defer func() {
		if rec := recover(); rec != nil {
			observability.LogRecoveredPanic(logger, metrics, "http_server", rec)
			errCh <- errHTTPServerPanic
		}
	}()
	if err := fn(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		errCh <- err
	}
}

func serveHTTPServers(ctx context.Context, cfg config.Config, srv, adminSrv *http.Server, logger *slog.Logger, metrics *observability.Metrics, extra ...*http.Server) error {
	servers := 1 + len(extra)
	if adminSrv != nil {
		servers++
	}
	errCh := make(chan error, servers)

	go func() {
		runHTTPListener(logger, metrics, errCh, func() error {
			logger.Info("mumbo-server listening",
				"addr", srv.Addr,
				"livekit_url", cfg.LiveKitURL,
				"version", cfg.ServerVersion,
				"mcp_enabled", cfg.MCPEnabled,
				"mcp_path", cfg.MCPPath,
				"admin_enabled", cfg.AdminReady(),
				"admin_mount_path", cfg.AdminMountPath,
				"admin_ui_embedded", adminui.HasEmbedded(),
				"admin_ui_dir", cfg.AdminUIDir,
				"metrics_addr", cfg.MetricsAddr,
			)
			return srv.ListenAndServe()
		})
	}()

	if adminSrv != nil {
		go func() {
			runHTTPListener(logger, metrics, errCh, func() error {
				logger.Info("mumbo-server admin listener listening",
					"addr", adminSrv.Addr,
					"cookie_secure", cfg.AdminCookieSecure,
				)
				return adminSrv.ListenAndServe()
			})
		}()
	}

	for _, extraSrv := range extra {
		if extraSrv == nil {
			continue
		}
		go func(s *http.Server) {
			runHTTPListener(logger, metrics, errCh, func() error {
				logger.Info("mumbo-server auxiliary listener listening", "addr", s.Addr)
				return s.ListenAndServe()
			})
		}(extraSrv)
	}

	var firstErr error
	select {
	case firstErr = <-errCh:
	case <-ctx.Done():
		logger.Info("shutdown signal received, draining connections")
	}

	shutdownCtx, cancel := context.WithTimeout(context.Background(), cfg.ShutdownTimeout)
	defer cancel()

	var shutdownErrs []error
	if firstErr != nil {
		shutdownErrs = append(shutdownErrs, firstErr)
	}
	if err := srv.Shutdown(shutdownCtx); err != nil {
		shutdownErrs = append(shutdownErrs, err)
	}
	if adminSrv != nil {
		if err := adminSrv.Shutdown(shutdownCtx); err != nil {
			shutdownErrs = append(shutdownErrs, err)
		}
	}
	for _, extraSrv := range extra {
		if extraSrv == nil {
			continue
		}
		if err := extraSrv.Shutdown(shutdownCtx); err != nil {
			shutdownErrs = append(shutdownErrs, err)
		}
	}
	return errors.Join(shutdownErrs...)
}

type stdioTypingTracker struct {
	mu       sync.Mutex
	ttl      time.Duration
	channels map[string]map[string]time.Time
	direct   map[string]map[string]time.Time
}

func newStdioTypingTracker(ttl time.Duration) *stdioTypingTracker {
	return &stdioTypingTracker{
		ttl:      ttl,
		channels: make(map[string]map[string]time.Time),
		direct:   make(map[string]map[string]time.Time),
	}
}

func (t *stdioTypingTracker) set(buckets map[string]map[string]time.Time, bucketKey, identity string, isTyping bool) (*time.Time, bool) {
	now := time.Now().UTC()
	t.mu.Lock()
	defer t.mu.Unlock()
	bucket := buckets[bucketKey]
	for id, exp := range bucket {
		if !exp.After(now) {
			delete(bucket, id)
		}
	}
	if len(bucket) == 0 && bucket != nil {
		delete(buckets, bucketKey)
		bucket = nil
	}
	if !isTyping {
		if bucket == nil {
			return nil, false
		}
		exp, exists := bucket[identity]
		if !exists {
			return nil, false
		}
		delete(bucket, identity)
		if len(bucket) == 0 {
			delete(buckets, bucketKey)
		}
		return nil, exp.After(now)
	}
	if bucket == nil {
		bucket = make(map[string]time.Time)
		buckets[bucketKey] = bucket
	}
	exp := now.Add(t.ttl)
	bucket[identity] = exp
	return &exp, true
}

func (t *stdioTypingTracker) setChannel(channelID, identity string, isTyping bool) (*time.Time, bool) {
	return t.set(t.channels, strings.TrimSpace(channelID), strings.TrimSpace(identity), isTyping)
}

func (t *stdioTypingTracker) setDirect(sender, peer string, isTyping bool) (*time.Time, bool) {
	a, b := strings.TrimSpace(sender), strings.TrimSpace(peer)
	key := a + "\x00" + b
	if a > b {
		key = b + "\x00" + a
	}
	return t.set(t.direct, key, a, isTyping)
}
