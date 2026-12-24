package channel

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
)

type failingPersistence struct {
	loaded  []Channel
	loadErr error
	saveErr error
	saves   int
}

func (f *failingPersistence) Load() ([]Channel, error) {
	if f.loadErr != nil {
		return nil, f.loadErr
	}
	return f.loaded, nil
}

func (f *failingPersistence) Save(_ []Channel) error {
	f.saves++
	return f.saveErr
}

func TestJSONFilePersistenceRoundTrip(t *testing.T) {
	path := filepath.Join(t.TempDir(), "nested", "channels.json")
	p, err := NewJSONFilePersistence(path)
	if err != nil {
		t.Fatalf("NewJSONFilePersistence: %v", err)
	}

	// Missing file loads cleanly as empty.
	loaded, err := p.Load()
	if err != nil {
		t.Fatalf("Load missing file: %v", err)
	}
	if loaded != nil {
		t.Fatalf("expected nil slice for missing file, got %+v", loaded)
	}

	store, err := NewPersistentStore(p)
	if err != nil {
		t.Fatalf("NewPersistentStore: %v", err)
	}
	if store.Count() != 1 {
		t.Fatalf("expected root channel on empty store, got %d", store.Count())
	}

	lobby, err := store.Create(CreateRequest{
		Name:        "Lobby",
		Description: "Hangout",
		Position:    1,
		MaxUsers:    10,
	})
	if err != nil {
		t.Fatalf("Create lobby: %v", err)
	}
	sub, err := store.Create(CreateRequest{
		ParentID: lobby.ID,
		Name:     "Alpha",
		Position: 0,
	})
	if err != nil {
		t.Fatalf("Create sub: %v", err)
	}

	// Verify no leftover temp files remain next to target JSON.
	entries, err := os.ReadDir(filepath.Dir(path))
	if err != nil {
		t.Fatalf("ReadDir: %v", err)
	}
	if len(entries) != 1 || entries[0].Name() != "channels.json" {
		t.Fatalf("unexpected files in data dir: %+v", entries)
	}

	// Re-open store from disk and verify channels survived restart.
	reloaded, err := NewPersistentStore(p)
	if err != nil {
		t.Fatalf("reload NewPersistentStore: %v", err)
	}
	if reloaded.Count() != 3 {
		t.Fatalf("expected 3 channels after reload, got %d", reloaded.Count())
	}
	gotLobby, ok := reloaded.GetByRoomName(lobby.RoomName())
	if !ok || gotLobby.ID != lobby.ID || gotLobby.MaxUsers != 10 {
		t.Fatalf("GetByRoomName(%q) failed: ok=%v ch=%+v", lobby.RoomName(), ok, gotLobby)
	}
	if _, ok := reloaded.GetByRoomName("mumbo-does-not-exist"); ok {
		t.Fatalf("expected false for unknown room name")
	}

	// Delete persists across restart.
	if err := reloaded.Delete(sub.ID); err != nil {
		t.Fatalf("Delete sub: %v", err)
	}
	afterDelete, err := NewPersistentStore(p)
	if err != nil {
		t.Fatalf("reload after delete: %v", err)
	}
	if afterDelete.Count() != 2 {
		t.Fatalf("expected 2 channels after delete reload, got %d", afterDelete.Count())
	}
	if _, err := afterDelete.Get(sub.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("expected deleted channel to be absent, got %v", err)
	}
}

func TestPersistentStoreRollbackOnSaveFailure(t *testing.T) {
	saveErr := errors.New("disk full")
	fp := &failingPersistence{saveErr: saveErr}

	store, err := NewPersistentStore(fp)
	if err != nil {
		t.Fatalf("NewPersistentStore: %v", err)
	}
	if _, err := store.Create(CreateRequest{Name: "Temp"}); !errors.Is(err, saveErr) {
		t.Fatalf("expected save error on Create, got %v", err)
	}
	if store.Count() != 1 {
		t.Fatalf("expected Create rollback to keep count 1, got %d", store.Count())
	}

	// Allow one save so we can test Delete rollback.
	fp.saveErr = nil
	ch, err := store.Create(CreateRequest{Name: "KeepMe"})
	if err != nil {
		t.Fatalf("Create KeepMe: %v", err)
	}
	fp.saveErr = saveErr
	if err := store.Delete(ch.ID); !errors.Is(err, saveErr) {
		t.Fatalf("expected save error on Delete, got %v", err)
	}
	if _, err := store.Get(ch.ID); err != nil {
		t.Fatalf("expected Delete rollback to retain channel, got %v", err)
	}
}

func TestJSONFilePersistenceInvalidInput(t *testing.T) {
	if _, err := NewJSONFilePersistence("   "); err == nil {
		t.Fatalf("expected error for blank path")
	}
	if _, err := NewPersistentStore(nil); err == nil {
		t.Fatalf("expected error for nil persistence")
	}

	badPath := filepath.Join(t.TempDir(), "corrupt.json")
	if err := os.WriteFile(badPath, []byte("{not-json"), 0o600); err != nil {
		t.Fatalf("WriteFile: %v", err)
	}
	p, err := NewJSONFilePersistence(badPath)
	if err != nil {
		t.Fatalf("NewJSONFilePersistence: %v", err)
	}
	if _, err := p.Load(); err == nil {
		t.Fatalf("expected error loading corrupt JSON")
	}
}
