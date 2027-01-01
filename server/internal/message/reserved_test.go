package message

import (
	"errors"
	"testing"
	"time"
)

func TestReadCursorsRejectAndHideMixer(t *testing.T) {
	s := NewMemoryStore()
	msg, _, err := s.Create(CreateInput{
		ClientMsgID:    "44444444-4444-4444-8444-444444444444",
		Scope:          ScopeChannel,
		ChannelID:      "root",
		SenderIdentity: "alice",
		Body:           "hello",
		Format:         FormatPlain,
	})
	if err != nil {
		t.Fatalf("Create: %v", err)
	}
	if _, err := s.SetReadCursor("mumbo-mixer", "root", msg.ID); !errors.Is(err, ErrInvalidInput) {
		t.Fatalf("SetReadCursor mixer err = %v", err)
	}
	if _, err := s.GetReadCursor("Mumbo-Mixer", "root"); !errors.Is(err, ErrInvalidInput) {
		t.Fatalf("GetReadCursor mixer err = %v", err)
	}
	if _, err := s.SetReadCursor("alice", "root", msg.ID); err != nil {
		t.Fatalf("SetReadCursor alice: %v", err)
	}
	// Simulate a legacy persisted mixer cursor; it must never count as a reader.
	s.mu.Lock()
	s.readCursors[readCursorKey("mumbo-mixer", "root")] = persistedReadCursor{Identity: "mumbo-mixer", ChannelID: "root", LastReadMessageID: msg.ID, LastReadSeq: msg.Seq, UpdatedAt: time.Now()}
	s.mu.Unlock()
	cursors, err := s.ListChannelReadCursors("root")
	if err != nil || len(cursors) != 1 || cursors[0].Identity != "alice" {
		t.Fatalf("ListChannelReadCursors = %+v err=%v", cursors, err)
	}
}
