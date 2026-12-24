package channel

import (
	"errors"
	"fmt"
	"path/filepath"
	"strings"
	"sync"
	"testing"
)

func TestStoreInitializesRoot(t *testing.T) {
	store := NewStore()
	if store.Count() != 1 {
		t.Fatalf("expected 1 channel, got %d", store.Count())
	}
	root, err := store.Get(RootChannelID)
	if err != nil {
		t.Fatalf("Get(root): %v", err)
	}
	if root.ParentID != nil {
		t.Fatalf("expected root ParentID to be nil, got %v", *root.ParentID)
	}
	if root.RoomName() != "mumbo-root" {
		t.Fatalf("expected RoomName mumbo-root, got %q", root.RoomName())
	}
	if root.AllowScreenShare || root.AllowVideo {
		t.Fatalf("expected root channel to default to audio-only, got screen_share=%v video=%v", root.AllowScreenShare, root.AllowVideo)
	}
}

func TestStoreMediaFlagsCreateAndUpdate(t *testing.T) {
	store := NewStore()

	defCh, err := store.Create(CreateRequest{Name: "Voice Only"})
	if err != nil {
		t.Fatalf("Create default: %v", err)
	}
	if defCh.AllowScreenShare || defCh.AllowVideo {
		t.Fatalf("expected default channel to be audio-only, got %+v", defCh)
	}

	mediaCh, err := store.Create(CreateRequest{
		Name:             "Stage",
		AllowScreenShare: true,
		AllowVideo:       true,
	})
	if err != nil {
		t.Fatalf("Create media channel: %v", err)
	}
	if !mediaCh.AllowScreenShare || !mediaCh.AllowVideo {
		t.Fatalf("expected media flags true, got %+v", mediaCh)
	}

	allowScreen := true
	allowVideo := false
	updated, err := store.Update(defCh.ID, UpdateRequest{
		AllowScreenShare: &allowScreen,
		AllowVideo:       &allowVideo,
	})
	if err != nil {
		t.Fatalf("Update media flags: %v", err)
	}
	if !updated.AllowScreenShare || updated.AllowVideo {
		t.Fatalf("unexpected updated media flags: %+v", updated)
	}
}

func TestStoreCreateListOrderAndDelete(t *testing.T) {
	store := NewStore()

	lobby, err := store.Create(CreateRequest{
		Name:        "Lobby",
		Description: "Welcome room",
		Position:    2,
	})
	if err != nil {
		t.Fatalf("Create lobby: %v", err)
	}
	if lobby.ParentID == nil || *lobby.ParentID != RootChannelID {
		t.Fatalf("expected default parent root, got %+v", lobby.ParentID)
	}
	if !strings.HasPrefix(lobby.RoomName(), DefaultRoomPrefix) {
		t.Fatalf("expected room prefix %q, got %q", DefaultRoomPrefix, lobby.RoomName())
	}

	general, err := store.Create(CreateRequest{
		ParentID: RootChannelID,
		Name:     "General",
		Position: 1,
		MaxUsers: 32,
	})
	if err != nil {
		t.Fatalf("Create general: %v", err)
	}

	sub, err := store.Create(CreateRequest{
		ParentID: general.ID,
		Name:     "Squad 1",
		Position: 0,
	})
	if err != nil {
		t.Fatalf("Create sub: %v", err)
	}

	list := store.List()
	if len(list) != 4 {
		t.Fatalf("expected 4 channels, got %d", len(list))
	}
	gotOrder := []string{list[0].ID, list[1].ID, list[2].ID, list[3].ID}
	wantOrder := []string{RootChannelID, general.ID, sub.ID, lobby.ID}
	for i := range wantOrder {
		if gotOrder[i] != wantOrder[i] {
			t.Fatalf("order[%d]: want %q, got %q (full: %v)", i, wantOrder[i], gotOrder[i], gotOrder)
		}
	}

	if err := store.Delete(RootChannelID); !errors.Is(err, ErrRootProtected) {
		t.Fatalf("expected ErrRootProtected, got %v", err)
	}
	if err := store.Delete(general.ID); !errors.Is(err, ErrHasChildren) {
		t.Fatalf("expected ErrHasChildren, got %v", err)
	}
	if err := store.Delete("missing"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("expected ErrNotFound, got %v", err)
	}
	if err := store.Delete(sub.ID); err != nil {
		t.Fatalf("Delete sub: %v", err)
	}
	if err := store.Delete(general.ID); err != nil {
		t.Fatalf("Delete general: %v", err)
	}
	if store.Count() != 2 {
		t.Fatalf("expected 2 channels left, got %d", store.Count())
	}
}

func TestStoreValidationAndDuplicates(t *testing.T) {
	store := NewStore()

	if _, err := store.Create(CreateRequest{Name: "   "}); !errors.Is(err, ErrInvalidInput) {
		t.Fatalf("expected ErrInvalidInput for blank name, got %v", err)
	}
	if _, err := store.Create(CreateRequest{Name: "Test", ParentID: "nope"}); !errors.Is(err, ErrParentNotFound) {
		t.Fatalf("expected ErrParentNotFound, got %v", err)
	}
	if _, err := store.Create(CreateRequest{Name: "Test", Position: -1}); !errors.Is(err, ErrInvalidInput) {
		t.Fatalf("expected ErrInvalidInput for negative position, got %v", err)
	}
	if _, err := store.Create(CreateRequest{Name: "Test", MaxUsers: -1}); !errors.Is(err, ErrInvalidInput) {
		t.Fatalf("expected ErrInvalidInput for negative max_users, got %v", err)
	}
	if _, err := store.Create(CreateRequest{Name: "Alpha"}); err != nil {
		t.Fatalf("Create Alpha: %v", err)
	}
	if _, err := store.Create(CreateRequest{Name: "alpha"}); !errors.Is(err, ErrDuplicateName) {
		t.Fatalf("expected ErrDuplicateName, got %v", err)
	}
}

func TestStoreConcurrentAccess(t *testing.T) {
	store := NewStore()
	const workers = 16

	var wg sync.WaitGroup
	wg.Add(workers)
	for i := range workers {
		go func(idx int) {
			defer wg.Done()
			ch, err := store.Create(CreateRequest{
				Name:     fmt.Sprintf("Room %d", idx),
				Position: idx,
			})
			if err != nil {
				t.Errorf("Create(%d): %v", idx, err)
				return
			}
			_ = store.List()
			if _, err := store.Get(ch.ID); err != nil {
				t.Errorf("Get(%s): %v", ch.ID, err)
			}
		}(i)
	}
	wg.Wait()

	if got := store.Count(); got != workers+1 {
		t.Fatalf("expected %d channels, got %d", workers+1, got)
	}
}

func TestStoreReset(t *testing.T) {
	store := NewStore()
	if _, err := store.Create(CreateRequest{Name: "General"}); err != nil {
		t.Fatalf("Create General: %v", err)
	}
	if _, err := store.Create(CreateRequest{Name: "Music"}); err != nil {
		t.Fatalf("Create Music: %v", err)
	}
	if store.Count() != 3 {
		t.Fatalf("expected 3 channels before reset, got %d", store.Count())
	}

	if err := store.Reset(); err != nil {
		t.Fatalf("Reset: %v", err)
	}

	if store.Count() != 1 {
		t.Fatalf("expected 1 channel after reset, got %d", store.Count())
	}
	root, err := store.Get(RootChannelID)
	if err != nil {
		t.Fatalf("Get(root) after reset: %v", err)
	}
	if root.RoomName() != "mumbo-root" {
		t.Fatalf("expected room mumbo-root, got %q", root.RoomName())
	}
}

func TestStoreResetPersistenceAndReload(t *testing.T) {
	path := filepath.Join(t.TempDir(), "channels.json")
	p, err := NewJSONFilePersistence(path)
	if err != nil {
		t.Fatalf("NewJSONFilePersistence: %v", err)
	}

	store, err := NewPersistentStore(p)
	if err != nil {
		t.Fatalf("NewPersistentStore: %v", err)
	}
	ch, err := store.Create(CreateRequest{Name: "General"})
	if err != nil {
		t.Fatalf("Create General: %v", err)
	}
	if store.Count() != 2 {
		t.Fatalf("expected 2 channels before reset, got %d", store.Count())
	}

	if err := store.Reset(); err != nil {
		t.Fatalf("Reset: %v", err)
	}
	if store.Count() != 1 {
		t.Fatalf("expected 1 channel after reset, got %d", store.Count())
	}

	reloaded, err := NewPersistentStore(p)
	if err != nil {
		t.Fatalf("reload NewPersistentStore: %v", err)
	}
	if reloaded.Count() != 1 {
		t.Fatalf("expected 1 channel after reload, got %d", reloaded.Count())
	}
	if _, err := reloaded.Get(RootChannelID); err != nil {
		t.Fatalf("Get(root) after reload: %v", err)
	}
	if _, err := reloaded.Get(ch.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("expected channel %q to be absent after reload, got %v", ch.ID, err)
	}

	// Verify rollback on persistence write failure.
	saveErr := errors.New("disk full")
	fp := &failingPersistence{}
	memStore, err := NewPersistentStore(fp)
	if err != nil {
		t.Fatalf("NewPersistentStore(fp): %v", err)
	}
	keep, err := memStore.Create(CreateRequest{Name: "KeepMe"})
	if err != nil {
		t.Fatalf("Create KeepMe: %v", err)
	}
	fp.saveErr = saveErr
	if err := memStore.Reset(); !errors.Is(err, saveErr) {
		t.Fatalf("expected save error on Reset, got %v", err)
	}
	if memStore.Count() != 2 {
		t.Fatalf("expected Reset rollback to keep count 2, got %d", memStore.Count())
	}
	if _, err := memStore.Get(keep.ID); err != nil {
		t.Fatalf("expected Reset rollback to retain channel %q, got %v", keep.ID, err)
	}
}

func TestStoreE2EEPolicyNormalization(t *testing.T) {
	store := NewStore()

	root, err := store.Get(RootChannelID)
	if err != nil {
		t.Fatalf("Get(root): %v", err)
	}
	if root.E2EEEnabled || root.E2EEMode != E2EEModeNone {
		t.Fatalf("expected root E2EE disabled/none, got enabled=%v mode=%q", root.E2EEEnabled, root.E2EEMode)
	}

	plain, err := store.Create(CreateRequest{Name: "Plain"})
	if err != nil {
		t.Fatalf("Create Plain: %v", err)
	}
	if plain.E2EEEnabled || plain.E2EEMode != E2EEModeNone {
		t.Fatalf("expected plain channel E2EE disabled/none, got enabled=%v mode=%q", plain.E2EEEnabled, plain.E2EEMode)
	}

	shared, err := store.Create(CreateRequest{Name: "Secret", E2EEEnabled: true})
	if err != nil {
		t.Fatalf("Create Secret: %v", err)
	}
	if !shared.E2EEEnabled || shared.E2EEMode != E2EEModeSFrameSharedKey {
		t.Fatalf("expected default E2EE mode %q, got enabled=%v mode=%q", E2EEModeSFrameSharedKey, shared.E2EEEnabled, shared.E2EEMode)
	}

	ratchet, err := store.Create(CreateRequest{Name: "Ratchet", E2EEEnabled: true, E2EEMode: E2EEModeSFrameRatchet})
	if err != nil {
		t.Fatalf("Create Ratchet: %v", err)
	}
	if !ratchet.E2EEEnabled || ratchet.E2EEMode != E2EEModeSFrameRatchet {
		t.Fatalf("expected E2EE mode %q, got enabled=%v mode=%q", E2EEModeSFrameRatchet, ratchet.E2EEEnabled, ratchet.E2EEMode)
	}

	invalidCases := []struct {
		name string
		req  CreateRequest
	}{
		{name: "enabled with none", req: CreateRequest{Name: "Bad1", E2EEEnabled: true, E2EEMode: E2EEModeNone}},
		{name: "disabled with shared key", req: CreateRequest{Name: "Bad2", E2EEEnabled: false, E2EEMode: E2EEModeSFrameSharedKey}},
		{name: "unknown mode", req: CreateRequest{Name: "Bad3", E2EEEnabled: true, E2EEMode: E2EEMode("custom_cipher")}},
	}
	for _, tc := range invalidCases {
		if _, err := store.Create(tc.req); !errors.Is(err, ErrInvalidInput) {
			t.Fatalf("%s: expected ErrInvalidInput, got %v", tc.name, err)
		}
	}
}

func TestAncestorsAndDescendantIDs(t *testing.T) {
	store := NewStore()
	parent, err := store.Create(CreateRequest{ParentID: RootChannelID, Name: "Parent"})
	if err != nil {
		t.Fatalf("create parent: %v", err)
	}
	child, err := store.Create(CreateRequest{ParentID: parent.ID, Name: "Child"})
	if err != nil {
		t.Fatalf("create child: %v", err)
	}
	grandchild, err := store.Create(CreateRequest{ParentID: child.ID, Name: "Grandchild"})
	if err != nil {
		t.Fatalf("create grandchild: %v", err)
	}

	path, err := store.Ancestors(grandchild.ID)
	if err != nil {
		t.Fatalf("Ancestors: %v", err)
	}
	if len(path) != 4 || path[0].ID != RootChannelID || path[1].ID != parent.ID || path[2].ID != child.ID || path[3].ID != grandchild.ID {
		t.Fatalf("unexpected ancestor path: %+v", path)
	}
	if _, err := store.Ancestors("missing"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("expected ErrNotFound for missing ancestors, got %v", err)
	}

	desc, err := store.DescendantIDs(parent.ID)
	if err != nil {
		t.Fatalf("DescendantIDs: %v", err)
	}
	if len(desc) != 3 || desc[0] != parent.ID || desc[1] != child.ID || desc[2] != grandchild.ID {
		t.Fatalf("unexpected descendant IDs: %v", desc)
	}
	if _, err := store.DescendantIDs("missing"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("expected ErrNotFound for missing descendants, got %v", err)
	}
}

func TestTemporaryLeafHelpersAndDeleteIfTemporaryLeaf(t *testing.T) {
	path := filepath.Join(t.TempDir(), "channels.json")
	pers, err := NewJSONFilePersistence(path)
	if err != nil {
		t.Fatalf("NewJSONFilePersistence: %v", err)
	}
	store, err := NewPersistentStore(pers)
	if err != nil {
		t.Fatalf("NewPersistentStore: %v", err)
	}

	perm, err := store.Create(CreateRequest{Name: "Permanent"})
	if err != nil {
		t.Fatalf("create permanent: %v", err)
	}
	tempParent, err := store.Create(CreateRequest{Name: "TempParent", Temporary: true})
	if err != nil {
		t.Fatalf("create tempParent: %v", err)
	}
	tempChild, err := store.Create(CreateRequest{ParentID: tempParent.ID, Name: "TempChild", Temporary: true})
	if err != nil {
		t.Fatalf("create tempChild: %v", err)
	}
	tempLeaf, err := store.Create(CreateRequest{Name: "TempLeaf", Temporary: true})
	if err != nil {
		t.Fatalf("create tempLeaf: %v", err)
	}

	if store.IsTemporaryLeaf(RootChannelID) {
		t.Fatal("root must never be a temporary leaf")
	}
	if store.IsTemporaryLeaf(perm.ID) {
		t.Fatal("permanent channel must never be a temporary leaf")
	}
	if store.IsTemporaryLeaf(tempParent.ID) {
		t.Fatal("temporary channel with children must not be a temporary leaf")
	}
	if !store.IsTemporaryLeaf(tempChild.ID) || !store.IsTemporaryLeaf(tempLeaf.ID) {
		t.Fatal("expected tempChild and tempLeaf to be temporary leaves")
	}

	leaves := store.TemporaryLeafChannels()
	if len(leaves) != 2 {
		t.Fatalf("expected 2 temporary leaves, got %d (%+v)", len(leaves), leaves)
	}

	var deletedEvents []ChangeEvent
	store.AddChangeListener(func(ev ChangeEvent) {
		if ev.Type == EventDeleted {
			deletedEvents = append(deletedEvents, ev)
		}
	})

	if _, err := store.DeleteIfTemporaryLeaf(RootChannelID); !errors.Is(err, ErrRootProtected) {
		t.Fatalf("expected ErrRootProtected, got %v", err)
	}
	if _, err := store.DeleteIfTemporaryLeaf(perm.ID); !errors.Is(err, ErrNotTemporary) {
		t.Fatalf("expected ErrNotTemporary, got %v", err)
	}
	if _, err := store.DeleteIfTemporaryLeaf(tempParent.ID); !errors.Is(err, ErrHasChildren) {
		t.Fatalf("expected ErrHasChildren, got %v", err)
	}
	if _, err := store.DeleteIfTemporaryLeaf("missing"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("expected ErrNotFound, got %v", err)
	}

	deleted, err := store.DeleteIfTemporaryLeaf(tempChild.ID)
	if err != nil {
		t.Fatalf("DeleteIfTemporaryLeaf(tempChild): %v", err)
	}
	if deleted.ID != tempChild.ID {
		t.Fatalf("unexpected deleted channel: %+v", deleted)
	}
	if !store.IsTemporaryLeaf(tempParent.ID) {
		t.Fatal("tempParent should become eligible once its only child is removed")
	}
	if len(deletedEvents) != 1 || deletedEvents[0].ChannelID != tempChild.ID {
		t.Fatalf("expected 1 EventDeleted for %q, got %+v", tempChild.ID, deletedEvents)
	}

	// Verify deletion persisted to disk.
	reloaded, err := NewPersistentStore(pers)
	if err != nil {
		t.Fatalf("reload store: %v", err)
	}
	if _, err := reloaded.Get(tempChild.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("expected tempChild deleted after reload, got %v", err)
	}
}
