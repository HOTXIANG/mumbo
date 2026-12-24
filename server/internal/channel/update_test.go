package channel

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
)

func strPtr(v string) *string { return &v }
func intPtr(v int) *int       { return &v }
func boolPtr(v bool) *bool    { return &v }

func TestStoreUpdateCycleRootAndPersistence(t *testing.T) {
	dataPath := filepath.Join(t.TempDir(), "channels.json")
	persist, err := NewJSONFilePersistence(dataPath)
	if err != nil {
		t.Fatalf("NewJSONFilePersistence: %v", err)
	}
	store, err := NewPersistentStore(persist)
	if err != nil {
		t.Fatalf("NewPersistentStore: %v", err)
	}

	// Create A -> B -> C hierarchy plus sibling D.
	chA, err := store.Create(CreateRequest{ParentID: RootChannelID, Name: "A", Position: 1})
	if err != nil {
		t.Fatalf("create A: %v", err)
	}
	chB, err := store.Create(CreateRequest{ParentID: chA.ID, Name: "B", Position: 1})
	if err != nil {
		t.Fatalf("create B: %v", err)
	}
	chC, err := store.Create(CreateRequest{ParentID: chB.ID, Name: "C", Position: 1})
	if err != nil {
		t.Fatalf("create C: %v", err)
	}
	chD, err := store.Create(CreateRequest{ParentID: RootChannelID, Name: "D", Position: 2})
	if err != nil {
		t.Fatalf("create D: %v", err)
	}

	// Root rename and reparent rejected.
	if _, err := store.Update(RootChannelID, UpdateRequest{Name: strPtr("Renamed Root")}); !errors.Is(err, ErrRootProtected) {
		t.Fatalf("expected ErrRootProtected on root rename, got %v", err)
	}
	if _, err := store.Update(RootChannelID, UpdateRequest{ParentID: strPtr(chA.ID)}); !errors.Is(err, ErrRootProtected) {
		t.Fatalf("expected ErrRootProtected on root reparent, got %v", err)
	}
	// Root description update is permitted.
	rootUpdated, err := store.Update(RootChannelID, UpdateRequest{Description: strPtr("Welcome")})
	if err != nil || rootUpdated.Description != "Welcome" {
		t.Fatalf("expected root description update to succeed, got %+v, %v", rootUpdated, err)
	}

	// Self-parent and descendant cycle rejected.
	if _, err := store.Update(chA.ID, UpdateRequest{ParentID: strPtr(chA.ID)}); !errors.Is(err, ErrCycleDetected) {
		t.Fatalf("expected ErrCycleDetected on self-parent, got %v", err)
	}
	if _, err := store.Update(chA.ID, UpdateRequest{ParentID: strPtr(chC.ID)}); !errors.Is(err, ErrCycleDetected) {
		t.Fatalf("expected ErrCycleDetected on descendant cycle, got %v", err)
	}

	// Duplicate sibling rejected.
	if _, err := store.Update(chD.ID, UpdateRequest{Name: strPtr("a")}); !errors.Is(err, ErrDuplicateName) {
		t.Fatalf("expected ErrDuplicateName, got %v", err)
	}

	// Missing parent / missing channel.
	if _, err := store.Update(chD.ID, UpdateRequest{ParentID: strPtr("does-not-exist")}); !errors.Is(err, ErrParentNotFound) {
		t.Fatalf("expected ErrParentNotFound, got %v", err)
	}
	if _, err := store.Update("missing", UpdateRequest{Name: strPtr("X")}); !errors.Is(err, ErrNotFound) {
		t.Fatalf("expected ErrNotFound, got %v", err)
	}

	// Invalid values rejected atomically without mutating state.
	if _, err := store.Update(chD.ID, UpdateRequest{Name: strPtr("Valid"), MaxUsers: intPtr(-1)}); !errors.Is(err, ErrInvalidInput) {
		t.Fatalf("expected ErrInvalidInput, got %v", err)
	}
	afterFail, _ := store.Get(chD.ID)
	if afterFail.Name != "D" {
		t.Fatalf("expected atomic rollback on invalid field, got name %q", afterFail.Name)
	}

	// Valid partial update persists across reload.
	updated, err := store.Update(chD.ID, UpdateRequest{
		Name:     strPtr("Lobby"),
		ParentID: strPtr(chA.ID),
		MaxUsers: intPtr(8),
		Position: intPtr(5),
	})
	if err != nil {
		t.Fatalf("Update chD: %v", err)
	}
	if updated.Name != "Lobby" || updated.ParentID == nil || *updated.ParentID != chA.ID || updated.MaxUsers != 8 || updated.Position != 5 {
		t.Fatalf("unexpected updated channel: %+v", updated)
	}

	reloaded, err := NewPersistentStore(persist)
	if err != nil {
		t.Fatalf("reload store: %v", err)
	}
	got, err := reloaded.Get(chD.ID)
	if err != nil {
		t.Fatalf("reloaded Get: %v", err)
	}
	if got.Name != "Lobby" || got.ParentID == nil || *got.ParentID != chA.ID || got.MaxUsers != 8 || got.Position != 5 {
		t.Fatalf("persisted update mismatch after reload: %+v", got)
	}
}

func TestStorePasswordTriStatePersistenceAndConcurrency(t *testing.T) {
	dataPath := filepath.Join(t.TempDir(), "channels.json")
	persist, err := NewJSONFilePersistence(dataPath)
	if err != nil {
		t.Fatalf("NewJSONFilePersistence: %v", err)
	}

	// Legacy JSON file without has_password / password_hash loads cleanly.
	legacy := `[{"id":"root","parent_id":null,"name":"Root","description":"Legacy","position":0,"max_users":0,"room_name":"mumbo-root","e2ee_enabled":false,"e2ee_mode":"none","created_at":"2026-01-01T00:00:00Z"}]`
	if err := os.WriteFile(dataPath, []byte(legacy), 0o600); err != nil {
		t.Fatalf("write legacy channels.json: %v", err)
	}

	store, err := NewPersistentStore(persist)
	if err != nil {
		t.Fatalf("NewPersistentStore(legacy): %v", err)
	}
	root, err := store.Get(RootChannelID)
	if err != nil || root.HasPassword || root.Temporary {
		t.Fatalf("expected legacy root without password/temporary, got %+v, %v", root, err)
	}

	const (
		pw1 = "first-secret-pw"
		pw2 = "second-secret-pw"
	)

	// Atomic create with password + temporary.
	ch, err := store.Create(CreateRequest{
		ParentID:  RootChannelID,
		Name:      "Private",
		Temporary: true,
		Password:  pw1,
	})
	if err != nil {
		t.Fatalf("Create password channel: %v", err)
	}
	if !ch.HasPassword || !ch.Temporary {
		t.Fatalf("expected has_password=true and temporary=true, got %+v", ch)
	}

	// Channel JSON serialization never emits password or password_hash.
	marshaled, err := json.Marshal(ch)
	if err != nil {
		t.Fatalf("marshal channel: %v", err)
	}
	if strings.Contains(string(marshaled), "password_hash") || strings.Contains(string(marshaled), `"password"`) || strings.Contains(string(marshaled), pw1) {
		t.Fatalf("channel JSON leaked password material: %s", string(marshaled))
	}

	// Persisted file stores hashed password (not plaintext).
	diskBytes, err := os.ReadFile(dataPath)
	if err != nil {
		t.Fatalf("read persisted channels.json: %v", err)
	}
	if strings.Contains(string(diskBytes), pw1) {
		t.Fatalf("persisted channels.json contains plaintext password")
	}
	if !strings.Contains(string(diskBytes), "pbkdf2-sha256$") {
		t.Fatalf("expected pbkdf2-sha256 hash in persisted channels.json")
	}

	// Password gates.
	if err := ch.VerifyPassword(""); !errors.Is(err, ErrPasswordRequired) {
		t.Fatalf("expected ErrPasswordRequired, got %v", err)
	}
	if err := ch.VerifyPassword("wrong"); !errors.Is(err, ErrInvalidPassword) {
		t.Fatalf("expected ErrInvalidPassword, got %v", err)
	}
	if err := ch.VerifyPassword(pw1); err != nil {
		t.Fatalf("expected valid password, got %v", err)
	}

	// Overlong password rejected.
	tooLong := strings.Repeat("a", MaxPasswordLength+1)
	if _, err := store.Create(CreateRequest{Name: "TooLong", Password: tooLong}); !errors.Is(err, ErrInvalidInput) {
		t.Fatalf("expected ErrInvalidInput for overlong password, got %v", err)
	}

	// Reload verifies password survives restart.
	reloaded, err := NewPersistentStore(persist)
	if err != nil {
		t.Fatalf("reload store: %v", err)
	}
	got, err := reloaded.Get(ch.ID)
	if err != nil {
		t.Fatalf("reloaded Get: %v", err)
	}
	if !got.HasPassword || !got.Temporary {
		t.Fatalf("expected persisted has_password=true and temporary=true, got %+v", got)
	}
	if err := got.VerifyPassword(pw1); err != nil {
		t.Fatalf("reloaded password verify failed: %v", err)
	}

	// Conflicting password + clear_password rejected atomically.
	if _, err := reloaded.Update(ch.ID, UpdateRequest{
		Name:          strPtr("ShouldNotChange"),
		Password:      strPtr(pw2),
		ClearPassword: boolPtr(true),
	}); !errors.Is(err, ErrInvalidInput) {
		t.Fatalf("expected ErrInvalidInput on conflicting password+clear_password, got %v", err)
	}
	still, _ := reloaded.Get(ch.ID)
	if still.Name != "Private" || still.VerifyPassword(pw1) != nil {
		t.Fatalf("conflicting update mutated channel state")
	}

	// Omitted password keeps existing password.
	kept, err := reloaded.Update(ch.ID, UpdateRequest{Description: strPtr("Keep pw")})
	if err != nil {
		t.Fatalf("update keep password: %v", err)
	}
	if !kept.HasPassword || kept.VerifyPassword(pw1) != nil {
		t.Fatalf("expected password preserved when omitted")
	}

	// Rotate password.
	rotated, err := reloaded.Update(ch.ID, UpdateRequest{Password: strPtr(pw2)})
	if err != nil {
		t.Fatalf("rotate password: %v", err)
	}
	if !rotated.HasPassword || rotated.VerifyPassword(pw1) == nil || rotated.VerifyPassword(pw2) != nil {
		t.Fatalf("password rotation mismatch")
	}

	// Clear via empty string "".
	clearedEmpty, err := reloaded.Update(ch.ID, UpdateRequest{Password: strPtr("")})
	if err != nil {
		t.Fatalf("clear via empty string: %v", err)
	}
	if clearedEmpty.HasPassword || clearedEmpty.VerifyPassword("") != nil {
		t.Fatalf("expected cleared password after empty string")
	}

	// Re-set then clear via clear_password: true.
	if _, err := reloaded.Update(ch.ID, UpdateRequest{Password: strPtr(pw1)}); err != nil {
		t.Fatalf("re-set password: %v", err)
	}
	clearedFlag, err := reloaded.Update(ch.ID, UpdateRequest{ClearPassword: boolPtr(true)})
	if err != nil {
		t.Fatalf("clear via flag: %v", err)
	}
	if clearedFlag.HasPassword || clearedFlag.VerifyPassword("") != nil {
		t.Fatalf("expected cleared password after clear_password=true")
	}

	// Root channel allows password set & clear.
	rootLocked, err := reloaded.Update(RootChannelID, UpdateRequest{Password: strPtr(pw1), MaxUsers: intPtr(10)})
	if err != nil || !rootLocked.HasPassword || rootLocked.MaxUsers != 10 {
		t.Fatalf("expected root password update to succeed, got %+v, %v", rootLocked, err)
	}
	if err := rootLocked.VerifyPassword(""); !errors.Is(err, ErrPasswordRequired) {
		t.Fatalf("expected ErrPasswordRequired on locked root, got %v", err)
	}
	if _, err := reloaded.Update(RootChannelID, UpdateRequest{ClearPassword: boolPtr(true)}); err != nil {
		t.Fatalf("expected root password clear to succeed, got %v", err)
	}

	// Concurrent Update and VerifyPassword under -race.
	var wg sync.WaitGroup
	for i := range 8 {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			pw := pw1
			if idx%2 == 1 {
				pw = pw2
			}
			_, _ = reloaded.Update(ch.ID, UpdateRequest{Password: strPtr(pw)})
			if cur, err := reloaded.Get(ch.ID); err == nil {
				_ = cur.VerifyPassword(pw)
			}
		}(i)
	}
	wg.Wait()
}

func TestVerifyPasswordHashRejectsMalformed(t *testing.T) {
	cases := []string{
		"",
		"not-a-hash",
		"bcrypt$10$abc$def",
		"pbkdf2-sha256$100$c2FsdHNhbHQ$ZGVyaXZlZA",
		"pbkdf2-sha256$99999999$c2FsdHNhbHQ$ZGVyaXZlZA",
		"pbkdf2-sha256$100000$short$ZGVyaXZlZA",
		"pbkdf2-sha256$100000$c2FsdHNhbHRzYWx0$!!!",
	}
	for _, encoded := range cases {
		if VerifyPasswordHash(encoded, "secret") {
			t.Fatalf("expected false for malformed hash %q", encoded)
		}
	}
}
