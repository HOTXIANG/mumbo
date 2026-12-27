package sqlstore_test

import (
	"context"
	"path/filepath"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/nodes"
	"github.com/mumbo-org/mumbo/server/internal/storage/migrate"
	"github.com/mumbo-org/mumbo/server/internal/storage/sqlite"
)

func TestMediaNodesMigrationV7IdempotentAndRoundTrip(t *testing.T) {
	ctx := context.Background()
	dbPath := filepath.Join(t.TempDir(), "mumbo.db")
	bundle, err := sqlite.Open(ctx, dbPath)
	if err != nil {
		t.Fatalf("sqlite.Open: %v", err)
	}
	defer func() { _ = bundle.Close() }()

	// Re-run migrations to verify idempotency.
	if err := migrate.Up(ctx, bundle.DB(), bundle.Dialect()); err != nil {
		t.Fatalf("second migrate.Up failed: %v", err)
	}
	ver, err := migrate.AppliedVersion(ctx, bundle.DB())
	if err != nil || ver != migrate.CurrentVersion() || ver < 7 {
		t.Fatalf("expected applied migration >= 7 (%d), got %d err=%v", migrate.CurrentVersion(), ver, err)
	}

	now := time.Now().UTC().Truncate(time.Second)
	probeAt := now.Add(-5 * time.Second)
	nodeStore := bundle.MediaNodePersistence()
	items := []nodes.MediaNode{
		{
			ID:              "default",
			Name:            "Default Node",
			Region:          "us-west",
			WSURL:           "ws://localhost:7880",
			APIKey:          "key-def",
			APISecret:       "secret-def",
			Capabilities:    []string{"voice", "stream"},
			Enabled:         true,
			IsDefault:       true,
			HealthStatus:    nodes.HealthHealthy,
			HealthLatencyMs: 12,
			LastProbeAt:     &probeAt,
			CreatedAt:       now,
			UpdatedAt:       now,
		},
		{
			ID:            "eu-stream",
			Name:          "EU Stream",
			Region:        "eu-central",
			WSURL:         "wss://eu-stream.example.com",
			PublicWHIPURL: "https://whip.eu.example.com",
			APIKey:        "key-eu",
			APISecret:     "secret-eu",
			Capabilities:  []string{"stream"},
			Enabled:       true,
			Priority:      10,
			MaxRooms:      50,
			HealthStatus:  nodes.HealthUnknown,
			CreatedAt:     now,
			UpdatedAt:     now,
		},
	}
	if err := nodeStore.Save(items); err != nil {
		t.Fatalf("nodeStore.Save: %v", err)
	}
	loaded, err := nodeStore.Load()
	if err != nil || len(loaded) != 2 {
		t.Fatalf("expected 2 loaded media nodes, got %d err=%v", len(loaded), err)
	}
	if loaded[0].ID != "default" || !loaded[0].IsDefault || loaded[0].APISecret != "secret-def" {
		t.Fatalf("unexpected loaded default node: %+v", loaded[0])
	}
	if loaded[1].ID != "eu-stream" || loaded[1].PublicWHIPURL != "https://whip.eu.example.com" || loaded[1].MaxRooms != 50 {
		t.Fatalf("unexpected loaded eu-stream node: %+v", loaded[1])
	}

	// Duplicate non-empty api_key must be rejected by unique index.
	dup := append([]nodes.MediaNode{}, items...)
	dup[1].APIKey = "key-def"
	if err := nodeStore.Save(dup); err == nil {
		t.Fatalf("expected unique index violation for duplicate api_key")
	}

	// Channel voice_node_id / stream_node_id round-trip.
	chStore, err := channel.NewPersistentStore(bundle.ChannelPersistence())
	if err != nil {
		t.Fatalf("NewPersistentStore: %v", err)
	}
	ch, err := chStore.Create(channel.CreateRequest{
		Name:         "SplitChan",
		VoiceNodeID:  "default",
		StreamNodeID: "eu-stream",
	})
	if err != nil {
		t.Fatalf("Create channel: %v", err)
	}
	chStore2, err := channel.NewPersistentStore(bundle.ChannelPersistence())
	if err != nil {
		t.Fatalf("reload channel store: %v", err)
	}
	got, err := chStore2.Get(ch.ID)
	if err != nil || got.VoiceNodeID != "default" || got.StreamNodeID != "eu-stream" {
		t.Fatalf("unexpected reloaded channel node bindings: %+v err=%v", got, err)
	}
}
