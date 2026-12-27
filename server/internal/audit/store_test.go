package audit

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/events"
)

func TestJSONLStorePersistenceFiltersPaginationAndRedaction(t *testing.T) {
	const fakeJWT = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhZG1pbiJ9.sig_xyz_999"
	path := filepath.Join(t.TempDir(), "nested", "audit.jsonl")

	store, err := NewJSONLStore(path)
	if err != nil {
		t.Fatalf("NewJSONLStore: %v", err)
	}

	base := time.Date(2026, 12, 24, 12, 0, 0, 0, time.UTC)
	entries := []Entry{
		{
			Timestamp: base,
			Actor:     "alice",
			Role:      "admin",
			Action:    "admin.login",
			Target:    "session",
			Reason:    "with " + fakeJWT,
			ClientIP:  "203.0.113.10",
			Outcome:   "success",
			Metadata: map[string]any{
				"token":  "super-secret-token",
				"cookie": "mumbo_admin_session=secret-cookie",
				"nested": map[string]any{
					"api_key": "raw-api-key",
					"note":    "ok",
				},
			},
		},
		{
			Timestamp: base.Add(1 * time.Minute),
			Actor:     "bob",
			Role:      "moderator",
			Action:    "channel.patch",
			Target:    "ch-1",
			Outcome:   "success",
		},
		{
			Timestamp: base.Add(2 * time.Minute),
			Actor:     "alice",
			Role:      "admin",
			Action:    "channel.patch",
			Target:    "ch-2",
			Outcome:   "denied",
			Reason:    "policy",
		},
	}

	ctx := context.Background()
	for _, e := range entries {
		if _, err := store.Append(ctx, e); err != nil {
			t.Fatalf("Append: %v", err)
		}
	}
	if err := store.Close(); err != nil {
		t.Fatalf("Close: %v", err)
	}

	// Verify on-disk JSONL does not contain any secret or raw JWT.
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("ReadFile: %v", err)
	}
	disk := string(raw)
	for _, secret := range []string{fakeJWT, "super-secret-token", "secret-cookie", "raw-api-key"} {
		if strings.Contains(disk, secret) {
			t.Fatalf("on-disk JSONL leaked secret %q: %s", secret, disk)
		}
	}

	// Reopen and verify durability + monotonic ID continuation.
	reopened, err := NewJSONLStore(path)
	if err != nil {
		t.Fatalf("reopen NewJSONLStore: %v", err)
	}
	defer reopened.Close()

	appended, err := reopened.Append(ctx, Entry{
		Timestamp: base.Add(3 * time.Minute),
		Actor:     "alice",
		Role:      "admin",
		Action:    "admin.logout",
		Target:    "session",
		Outcome:   "success",
	})
	if err != nil {
		t.Fatalf("Append after reopen: %v", err)
	}
	if appended.ID != "4" {
		t.Fatalf("expected monotonic ID 4 after reopen, got %q", appended.ID)
	}

	// Cursor pagination newest-first (page size 2).
	page1, err := reopened.Query(ctx, Query{Limit: 2})
	if err != nil {
		t.Fatalf("Query page1: %v", err)
	}
	if len(page1.Entries) != 2 || page1.Entries[0].ID != "4" || page1.Entries[1].ID != "3" || page1.NextCursor != "3" {
		t.Fatalf("unexpected page1: %+v", page1)
	}

	page2, err := reopened.Query(ctx, Query{Limit: 2, Cursor: page1.NextCursor})
	if err != nil {
		t.Fatalf("Query page2: %v", err)
	}
	if len(page2.Entries) != 2 || page2.Entries[0].ID != "2" || page2.Entries[1].ID != "1" || page2.NextCursor != "" {
		t.Fatalf("unexpected page2: %+v", page2)
	}

	// Filters.
	filtered, err := reopened.Query(ctx, Query{
		Actor:  "alice",
		Action: "channel.patch",
		Target: "ch-2",
		Since:  base.Add(90 * time.Second),
		Until:  base.Add(150 * time.Second),
	})
	if err != nil {
		t.Fatalf("Query filtered: %v", err)
	}
	if len(filtered.Entries) != 1 || filtered.Entries[0].ID != "3" {
		t.Fatalf("unexpected filtered entries: %+v", filtered.Entries)
	}

	// Verify redacted fields on queried entry 1.
	e1 := page2.Entries[1]
	if e1.Reason != "with "+events.RedactedValue {
		t.Fatalf("expected redacted reason, got %q", e1.Reason)
	}
	if e1.Metadata["token"] != events.RedactedValue || e1.Metadata["cookie"] != events.RedactedValue {
		t.Fatalf("expected redacted metadata keys, got %#v", e1.Metadata)
	}
	nested := e1.Metadata["nested"].(map[string]any)
	if nested["api_key"] != events.RedactedValue || nested["note"] != "ok" {
		t.Fatalf("unexpected nested metadata: %#v", nested)
	}

	// Invalid cursor rejected.
	if _, err := reopened.Query(ctx, Query{Cursor: "does-not-exist"}); !errors.Is(err, ErrInvalidCursor) {
		t.Fatalf("expected ErrInvalidCursor, got %v", err)
	}
}

func TestMemoryStoreBoundedAndRedacted(t *testing.T) {
	store := NewMemoryStoreWithLimit(2)
	ctx := context.Background()

	_, _ = store.Append(ctx, Entry{Actor: "a", Action: "one", Target: "t", Metadata: map[string]any{"password": "pw1"}})
	_, _ = store.Append(ctx, Entry{Actor: "b", Action: "two", Target: "t", Metadata: map[string]any{"secret": "s2"}})
	_, _ = store.Append(ctx, Entry{Actor: "c", Action: "three", Target: "t", Metadata: map[string]any{"jwt": "eyJaaa.eyJbbb.ccc"}})

	page, err := store.Query(ctx, Query{Limit: 10})
	if err != nil {
		t.Fatalf("Query: %v", err)
	}
	if len(page.Entries) != 2 || page.Entries[0].Action != "three" || page.Entries[1].Action != "two" {
		t.Fatalf("unexpected bounded entries: %+v", page.Entries)
	}
	if page.Entries[0].Metadata["jwt"] != events.RedactedValue || page.Entries[1].Metadata["secret"] != events.RedactedValue {
		t.Fatalf("expected redacted metadata in memory store: %+v", page.Entries)
	}
}

func TestRecordAdminBioResetRedaction(t *testing.T) {
	ctx := context.Background()
	store := NewMemoryStore()
	entry, err := RecordAdminBioReset(ctx, store, AdminBioResetRecord{
		Actor:            "mod-1",
		Role:             "moderator",
		TargetUserID:     "user-42",
		Reason:           "cleanup Bearer tok-secret-123",
		ClientIP:         "198.51.100.7",
		HadBio:           true,
		PreviousBioBytes: 58,
	})
	if err != nil {
		t.Fatalf("RecordAdminBioReset: %v", err)
	}
	if entry.Action != ActionAdminUserBioReset || entry.Target != "user-42" || entry.Actor != "mod-1" {
		t.Fatalf("unexpected entry: %+v", entry)
	}
	if strings.Contains(entry.Reason, "tok-secret-123") || !strings.Contains(entry.Reason, events.RedactedValue) {
		t.Fatalf("expected bearer token in reason to be redacted, got %q", entry.Reason)
	}
	if entry.Metadata["bio_redacted"] != true || entry.Metadata["had_bio"] != true {
		t.Fatalf("unexpected metadata: %+v", entry.Metadata)
	}
}
