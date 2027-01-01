package api

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/message"
	"github.com/mumbo-org/mumbo/server/internal/presence"
)

const (
	defaultPublicEventCapacity   = 256
	defaultPublicSubscriberQueue = 64
)

// PublicEventType enumerates the client-facing real-time event types pushed
// over GET /api/v1/events.
const (
	PublicEventChannelCreated          = "channel_created"
	PublicEventChannelUpdated          = "channel_updated"
	PublicEventChannelDeleted          = "channel_deleted"
	PublicEventPresenceUpdated         = "presence_updated"
	PublicEventMessageCreated          = "message_created"
	PublicEventMessageUpdated          = "message_updated"
	PublicEventMessageDeleted          = "message_deleted"
	PublicEventDirectMessageCreated    = "direct_message_created"
	PublicEventDirectMessageUpdated    = "direct_message_updated"
	PublicEventDirectMessageDeleted    = "direct_message_deleted"
	PublicEventLiveStreamStarted       = "live_stream_started"
	PublicEventLiveStreamUpdated       = "live_stream_updated"
	PublicEventLiveStreamEnded         = "live_stream_ended"
	PublicEventReadCursorUpdated       = "read_cursor_updated"
	PublicEventTypingUpdated           = "typing_updated"
	PublicEventMessageReactionsUpdated = "message_reactions_updated"
)

// ReaderProfile holds optional API-resolved reader profile metadata attached to
// read_cursor_updated SSE payloads without coupling PublicEventHub to server stores.
type ReaderProfile struct {
	DisplayName string
	HasAvatar   bool
	AvatarETag  string
}

// ReadCursorUpdatedPayload is emitted inside read_cursor_updated SSE events.
// It intentionally omits unread_count so private badge counts are never broadcast.
type ReadCursorUpdatedPayload struct {
	Scope             string    `json:"scope"` // "channel" | "direct"
	Identity          string    `json:"identity"`
	ChannelID         string    `json:"channel_id,omitempty"`
	PeerIdentity      string    `json:"peer_identity,omitempty"`
	LastReadMessageID string    `json:"last_read_message_id"`
	LastReadSeq       uint64    `json:"last_read_seq,omitempty"`
	UpdatedAt         time.Time `json:"updated_at"`
	DisplayName       string    `json:"display_name,omitempty"`
	HasAvatar         bool      `json:"has_avatar,omitempty"`
	AvatarETag        string    `json:"avatar_etag,omitempty"`
}

// TypingUpdatedPayload is emitted inside strictly ephemeral typing_updated SSE events.
type TypingUpdatedPayload struct {
	Scope        string     `json:"scope"` // "channel" | "direct"
	Identity     string     `json:"identity"`
	ChannelID    string     `json:"channel_id,omitempty"`
	PeerIdentity string     `json:"peer_identity,omitempty"`
	IsTyping     bool       `json:"is_typing"`
	ExpiresAt    *time.Time `json:"expires_at,omitempty"`
	UpdatedAt    time.Time  `json:"updated_at"`
	DisplayName  string     `json:"display_name,omitempty"`
	HasAvatar    bool       `json:"has_avatar,omitempty"`
	AvatarETag   string     `json:"avatar_etag,omitempty"`
}

// MessageReactionsUpdatedPayload is emitted inside message_reactions_updated SSE events.
// It intentionally omits reacted_by_me because that value differs per viewer.
type MessageReactionsUpdatedPayload struct {
	MessageID    string    `json:"message_id"`
	Scope        string    `json:"scope"` // "channel" | "direct"
	ChannelID    string    `json:"channel_id,omitempty"`
	PeerIdentity string    `json:"peer_identity,omitempty"`
	Emoji        string    `json:"emoji"`
	Count        int       `json:"count"`
	Actor        string    `json:"actor"`
	Action       string    `json:"action"` // "added" | "removed"
	UpdatedAt    time.Time `json:"updated_at"`
}

// PublicEvent is the JSON payload emitted for each Server-Sent Event frame on
// GET /api/v1/events. It intentionally contains only public channel metadata,
// public channel/tree messages, participant presence snapshots, sanitized
// live stream metadata, and read cursor updates (direct messages, direct
// read cursors, and all typing_updated events are strictly ephemeral, never
// enter the ring buffer, and private DM variants are only delivered to
// authenticated DM participants; never secrets, JWTs, stream keys, WHIP
// URLs, or admin telemetry).
type PublicEvent struct {
	ID           uint64                          `json:"id"`
	Timestamp    time.Time                       `json:"timestamp"`
	Type         string                          `json:"type"`
	ChannelID    string                          `json:"channel_id,omitempty"`
	RoomName     string                          `json:"room_name,omitempty"`
	Identity     string                          `json:"identity,omitempty"`
	Action       string                          `json:"action,omitempty"`
	Channel      *channel.Channel                `json:"channel,omitempty"`
	Participants *[]presence.Participant         `json:"participants,omitempty"`
	Message      *message.Message                `json:"message,omitempty"`
	LiveStream   *presence.LiveStream            `json:"live_stream,omitempty"`
	ReadCursor   *ReadCursorUpdatedPayload       `json:"read_cursor,omitempty"`
	Typing       *TypingUpdatedPayload           `json:"typing,omitempty"`
	Reaction     *MessageReactionsUpdatedPayload `json:"reaction,omitempty"`
}

type publicEventSub struct {
	events       <-chan PublicEvent
	hub          *PublicEventHub
	ch           chan PublicEvent
	types        map[string]struct{}
	authIdentity string
	dropped      atomic.Uint64
	closeOnce    sync.Once
}

func (sub *publicEventSub) takeDropped() uint64 {
	if sub == nil {
		return 0
	}
	return sub.dropped.Swap(0)
}

func (sub *publicEventSub) close() {
	if sub == nil {
		return
	}
	sub.closeOnce.Do(func() {
		if sub.hub != nil {
			sub.hub.unsubscribe(sub)
		}
	})
}

func (sub *publicEventSub) matches(eventType string) bool {
	if len(sub.types) == 0 {
		return true
	}
	_, ok := sub.types[eventType]
	return ok
}

// PublicEventHub is a thread-safe, bounded ring-buffer broadcast hub for
// client-facing channel and presence events. Slow subscribers drop their oldest
// unread frame and never block producers.
type PublicEventHub struct {
	mu       sync.RWMutex
	capacity int
	nextID   uint64
	items    []PublicEvent
	subs     map[*publicEventSub]struct{}
	now      func() time.Time
}

// NewPublicEventHub constructs a bounded PublicEventHub.
func NewPublicEventHub(capacity int) *PublicEventHub {
	if capacity <= 0 {
		capacity = defaultPublicEventCapacity
	}
	return &PublicEventHub{
		capacity: capacity,
		nextID:   1,
		items:    make([]PublicEvent, 0, capacity),
		subs:     make(map[*publicEventSub]struct{}),
		now:      func() time.Time { return time.Now().UTC() },
	}
}

// SubscriberCount returns the number of currently active SSE subscribers.
func (h *PublicEventHub) SubscriberCount() int {
	if h == nil {
		return 0
	}
	h.mu.RLock()
	defer h.mu.RUnlock()
	return len(h.subs)
}

// Publish appends ev to the ring buffer and delivers a copy non-blockingly to
// every matching subscriber.
func (h *PublicEventHub) Publish(ev PublicEvent) PublicEvent {
	if h == nil {
		return PublicEvent{}
	}
	ev.Type = sanitizeSSEField(ev.Type)
	if ev.Type == PublicEventDirectMessageCreated ||
		ev.Type == PublicEventDirectMessageUpdated ||
		ev.Type == PublicEventDirectMessageDeleted ||
		ev.Type == PublicEventTypingUpdated ||
		!isAllowedPublicEventType(ev.Type) {
		return PublicEvent{}
	}
	// Fail closed: private direct messages, direct read cursors, and ephemeral typing updates must never enter the public SSE hub.
	if ev.Message != nil && (ev.Message.Scope == message.ScopeDirect || ev.Message.RecipientIdentity != "") {
		return PublicEvent{}
	}
	if ev.ReadCursor != nil && (ev.ReadCursor.Scope == "direct" || ev.ReadCursor.PeerIdentity != "") {
		return PublicEvent{}
	}
	if ev.Typing != nil {
		return PublicEvent{}
	}
	if ev.Reaction != nil && (ev.Reaction.Scope == "direct" || ev.Reaction.PeerIdentity != "") {
		return PublicEvent{}
	}

	h.mu.Lock()
	defer h.mu.Unlock()

	ev.ID = h.nextID
	ev.Timestamp = h.now()
	h.nextID++
	ev = clonePublicEvent(ev)

	if len(h.items) >= h.capacity {
		copy(h.items, h.items[1:])
		h.items[len(h.items)-1] = ev
	} else {
		h.items = append(h.items, ev)
	}

	for sub := range h.subs {
		if !sub.matches(ev.Type) {
			continue
		}
		select {
		case sub.ch <- clonePublicEvent(ev):
		default:
			// Drop oldest unread event so slow clients never stall mutations.
			select {
			case <-sub.ch:
				sub.dropped.Add(1)
			default:
			}
			select {
			case sub.ch <- clonePublicEvent(ev):
			default:
				sub.dropped.Add(1)
			}
		}
	}
	return clonePublicEvent(ev)
}

func (h *PublicEventHub) subscribeWithReplay(afterID uint64, bufferSize int, types []string) ([]PublicEvent, bool, *publicEventSub) {
	return h.subscribeWithReplayForIdentity(afterID, bufferSize, types, "")
}

func (h *PublicEventHub) subscribeWithReplayForIdentity(afterID uint64, bufferSize int, types []string, authIdentity string) ([]PublicEvent, bool, *publicEventSub) {
	if bufferSize <= 0 {
		bufferSize = defaultPublicSubscriberQueue
	}
	typeSet := makePublicEventFilter(types)
	ch := make(chan PublicEvent, bufferSize)
	sub := &publicEventSub{
		events:       ch,
		hub:          h,
		ch:           ch,
		types:        typeSet,
		authIdentity: strings.TrimSpace(authIdentity),
	}

	h.mu.Lock()
	defer h.mu.Unlock()

	var (
		replayed []PublicEvent
		gap      bool
	)
	if afterID > 0 {
		replayed, gap = h.listAfterLocked(afterID, typeSet)
	}
	h.subs[sub] = struct{}{}
	return replayed, gap, sub
}

func (h *PublicEventHub) listAfterLocked(afterID uint64, typeSet map[string]struct{}) ([]PublicEvent, bool) {
	if afterID == 0 {
		return nil, false
	}
	if len(h.items) == 0 {
		gap := h.nextID > afterID+1 || afterID >= h.nextID
		return nil, gap
	}
	oldestID := h.items[0].ID
	gap := oldestID > afterID+1 || afterID >= h.nextID
	matched := make([]PublicEvent, 0, len(h.items))
	for _, ev := range h.items {
		if ev.ID <= afterID {
			continue
		}
		if len(typeSet) > 0 {
			if _, ok := typeSet[ev.Type]; !ok {
				continue
			}
		}
		matched = append(matched, clonePublicEvent(ev))
	}
	return matched, gap
}

func (h *PublicEventHub) unsubscribe(sub *publicEventSub) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if _, ok := h.subs[sub]; ok {
		delete(h.subs, sub)
		close(sub.ch)
	}
}

// PublishChannelChange converts a channel.ChangeEvent into a PublicEvent and broadcasts it.
func (h *PublicEventHub) PublishChannelChange(ev channel.ChangeEvent) {
	if h == nil {
		return
	}
	pub := PublicEvent{
		Type:      string(ev.Type),
		ChannelID: ev.ChannelID,
	}
	if ev.Channel != nil {
		pub.RoomName = ev.Channel.RoomName()
		if ev.Type != channel.EventDeleted {
			copied := clonePublicChannel(*ev.Channel)
			pub.Channel = &copied
		}
	}
	h.Publish(pub)
}

// PublishPresenceChange converts a presence.ChangeEvent into a PublicEvent and broadcasts it.
func (h *PublicEventHub) PublishPresenceChange(ev presence.ChangeEvent) {
	if h == nil || livekit.IsLoopbackRoom(ev.RoomName) {
		return
	}
	// Never emit join/leave SSE events for the hidden server mixer (ADR-0009).
	if livekit.IsMixerIdentity(ev.Identity) {
		return
	}
	list := make([]presence.Participant, 0, len(ev.Participants))
	for _, p := range ev.Participants {
		if livekit.IsLoopbackRoom(p.RoomName) || livekit.IsMixerIdentity(p.Identity) {
			continue
		}
		list = append(list, p)
	}
	h.Publish(PublicEvent{
		Type:         PublicEventPresenceUpdated,
		Action:       ev.Action,
		ChannelID:    ev.ChannelID,
		RoomName:     ev.RoomName,
		Identity:     ev.Identity,
		Participants: &list,
	})
}

// PublishMessageCreated broadcasts a public channel/tree message on GET /api/v1/events.
// Direct messages are strictly refused and never emitted publicly.
func (h *PublicEventHub) PublishMessageCreated(msg message.Message, roomName string) {
	if h == nil || msg.Scope == message.ScopeDirect || msg.RecipientIdentity != "" {
		return
	}
	copied := cloneMessage(msg)
	h.Publish(PublicEvent{
		Type:      PublicEventMessageCreated,
		ChannelID: msg.ChannelID,
		RoomName:  roomName,
		Identity:  msg.SenderIdentity,
		Message:   &copied,
	})
}

// PublishMessageUpdated broadcasts an edited public channel/tree message on GET /api/v1/events.
// Direct messages are strictly refused and never emitted publicly.
func (h *PublicEventHub) PublishMessageUpdated(msg message.Message, roomName string) {
	if h == nil || msg.Scope == message.ScopeDirect || msg.RecipientIdentity != "" {
		return
	}
	copied := cloneMessage(msg)
	h.Publish(PublicEvent{
		Type:      PublicEventMessageUpdated,
		ChannelID: msg.ChannelID,
		RoomName:  roomName,
		Identity:  msg.SenderIdentity,
		Message:   &copied,
	})
}

// PublishMessageDeleted scrubs deleted content (body, mentions, attachment_ids, edited_at)
// from all buffered replay events matching msg.ID and atomically broadcasts message_deleted.
// Direct messages are strictly refused and never emitted publicly.
func (h *PublicEventHub) PublishMessageDeleted(msg message.Message, roomName string) {
	if h == nil || msg.Scope == message.ScopeDirect || msg.RecipientIdentity != "" {
		return
	}
	copied := cloneMessage(msg)
	copied.Body = ""
	copied.MentionIdentities = nil
	copied.MentionAll = false
	copied.AttachmentIDs = nil
	copied.EditedAt = nil

	ev := PublicEvent{
		Type:      PublicEventMessageDeleted,
		ChannelID: msg.ChannelID,
		RoomName:  roomName,
		Identity:  msg.SenderIdentity,
		Message:   &copied,
	}

	h.mu.Lock()
	defer h.mu.Unlock()

	for i := range h.items {
		if h.items[i].Message != nil && h.items[i].Message.ID == msg.ID {
			h.items[i].Message.Body = ""
			h.items[i].Message.MentionIdentities = nil
			h.items[i].Message.MentionAll = false
			h.items[i].Message.AttachmentIDs = nil
			h.items[i].Message.EditedAt = nil
			if copied.DeletedAt != nil {
				ts := copied.DeletedAt.UTC()
				h.items[i].Message.DeletedAt = &ts
			}
		}
	}

	ev.ID = h.nextID
	ev.Timestamp = h.now()
	h.nextID++
	ev = clonePublicEvent(ev)

	if len(h.items) >= h.capacity {
		copy(h.items, h.items[1:])
		h.items[len(h.items)-1] = ev
	} else {
		h.items = append(h.items, ev)
	}

	for sub := range h.subs {
		if !sub.matches(ev.Type) {
			continue
		}
		select {
		case sub.ch <- clonePublicEvent(ev):
		default:
			select {
			case <-sub.ch:
				sub.dropped.Add(1)
			default:
			}
			select {
			case sub.ch <- clonePublicEvent(ev):
			default:
				sub.dropped.Add(1)
			}
		}
	}
}

// PublishDirectMessageUpdated delivers an ephemeral direct_message_updated event
// exclusively to authenticated SSE subscribers of sender_identity and recipient_identity.
func (h *PublicEventHub) PublishDirectMessageUpdated(msg message.Message) {
	if h == nil || msg.Scope != message.ScopeDirect || msg.SenderIdentity == "" || msg.RecipientIdentity == "" {
		return
	}
	copied := cloneMessage(msg)
	ev := PublicEvent{
		ID:        0,
		Timestamp: h.now(),
		Type:      PublicEventDirectMessageUpdated,
		Identity:  msg.SenderIdentity,
		Message:   &copied,
	}
	h.deliverPrivateEvent(ev, msg.SenderIdentity, msg.RecipientIdentity)
}

// PublishDirectMessageDeleted delivers an ephemeral direct_message_deleted event
// exclusively to authenticated SSE subscribers of sender_identity and recipient_identity.
func (h *PublicEventHub) PublishDirectMessageDeleted(msg message.Message) {
	if h == nil || msg.Scope != message.ScopeDirect || msg.SenderIdentity == "" || msg.RecipientIdentity == "" {
		return
	}
	copied := cloneMessage(msg)
	copied.Body = ""
	copied.MentionIdentities = nil
	copied.MentionAll = false
	copied.AttachmentIDs = nil
	copied.EditedAt = nil
	ev := PublicEvent{
		ID:        0,
		Timestamp: h.now(),
		Type:      PublicEventDirectMessageDeleted,
		Identity:  msg.SenderIdentity,
		Message:   &copied,
	}
	h.deliverPrivateEvent(ev, msg.SenderIdentity, msg.RecipientIdentity)
}

// PublishChannelMessageReactionsUpdated broadcasts a public channel/tree message
// reaction change on GET /api/v1/events. Direct messages are strictly refused.
// The payload intentionally omits reacted_by_me.
func (h *PublicEventHub) PublishChannelMessageReactionsUpdated(msg message.Message, roomName, emoji string, count int, actor, action string) {
	if h == nil || msg.Scope == message.ScopeDirect || msg.RecipientIdentity != "" || msg.ChannelID == "" {
		return
	}
	now := h.now()
	h.Publish(PublicEvent{
		Type:      PublicEventMessageReactionsUpdated,
		ChannelID: msg.ChannelID,
		RoomName:  roomName,
		Identity:  actor,
		Action:    action,
		Reaction: &MessageReactionsUpdatedPayload{
			MessageID: msg.ID,
			Scope:     "channel",
			ChannelID: msg.ChannelID,
			Emoji:     emoji,
			Count:     count,
			Actor:     actor,
			Action:    action,
			UpdatedAt: now,
		},
	})
}

// PublishDirectMessageReactionsUpdated delivers an ephemeral message_reactions_updated
// event exclusively to authenticated SSE subscribers of the two DM participants.
// It never enters the ring buffer, never increments nextID, and never logs.
// The payload intentionally omits reacted_by_me.
func (h *PublicEventHub) PublishDirectMessageReactionsUpdated(msg message.Message, emoji string, count int, actor, action string) {
	if h == nil || msg.Scope != message.ScopeDirect || msg.SenderIdentity == "" || msg.RecipientIdentity == "" {
		return
	}
	peerIdentity := msg.RecipientIdentity
	if actor == msg.RecipientIdentity {
		peerIdentity = msg.SenderIdentity
	}
	now := h.now()
	ev := PublicEvent{
		ID:        0,
		Timestamp: now,
		Type:      PublicEventMessageReactionsUpdated,
		Identity:  actor,
		Action:    action,
		Reaction: &MessageReactionsUpdatedPayload{
			MessageID:    msg.ID,
			Scope:        "direct",
			PeerIdentity: peerIdentity,
			Emoji:        emoji,
			Count:        count,
			Actor:        actor,
			Action:       action,
			UpdatedAt:    now,
		},
	}
	h.deliverPrivateEvent(ev, msg.SenderIdentity, msg.RecipientIdentity)
}

// PublishChannelReadCursorUpdated broadcasts a public channel read cursor update
// on GET /api/v1/events without exposing unread_count.
func (h *PublicEventHub) PublishChannelReadCursorUpdated(cur message.ReadCursor, roomName string) {
	if h == nil || cur.ChannelID == "" || cur.Identity == "" || cur.LastReadMessageID == "" {
		return
	}
	updatedAt := cur.UpdatedAt
	if updatedAt.IsZero() {
		updatedAt = h.now()
	}
	avatarETag := ""
	if cur.HasAvatar {
		avatarETag = cur.AvatarETag
	}
	h.Publish(PublicEvent{
		Type:      PublicEventReadCursorUpdated,
		ChannelID: cur.ChannelID,
		RoomName:  roomName,
		Identity:  cur.Identity,
		ReadCursor: &ReadCursorUpdatedPayload{
			Scope:             "channel",
			Identity:          cur.Identity,
			ChannelID:         cur.ChannelID,
			LastReadMessageID: cur.LastReadMessageID,
			LastReadSeq:       cur.LastReadSeq,
			UpdatedAt:         updatedAt.UTC(),
			DisplayName:       cur.DisplayName,
			HasAvatar:         cur.HasAvatar,
			AvatarETag:        avatarETag,
		},
	})
}

// PublishDirectMessageCreated delivers an ephemeral direct_message_created event
// exclusively to authenticated SSE subscribers of sender_identity and recipient_identity.
// It never writes to the ring buffer, never increments nextID, and never logs.
func (h *PublicEventHub) PublishDirectMessageCreated(msg message.Message) {
	if h == nil || msg.Scope != message.ScopeDirect || msg.SenderIdentity == "" || msg.RecipientIdentity == "" {
		return
	}
	copied := cloneMessage(msg)
	ev := PublicEvent{
		ID:        0,
		Timestamp: h.now(),
		Type:      PublicEventDirectMessageCreated,
		Identity:  msg.SenderIdentity,
		Message:   &copied,
	}
	h.deliverPrivateEvent(ev, msg.SenderIdentity, msg.RecipientIdentity)
}

// PublishDirectReadCursorUpdated delivers an ephemeral read_cursor_updated event
// exclusively to authenticated SSE subscribers of readerIdentity and peerIdentity.
// It never writes to the ring buffer, never increments nextID, and never logs.
func (h *PublicEventHub) PublishDirectReadCursorUpdated(readerIdentity, peerIdentity string, cur message.DirectReadCursor) {
	h.PublishDirectReadCursorUpdatedWithProfile(readerIdentity, peerIdentity, cur, ReaderProfile{})
}

// PublishDirectReadCursorUpdatedWithProfile delivers an ephemeral read_cursor_updated
// event with pre-resolved reader profile metadata exclusively to authenticated SSE
// subscribers of readerIdentity and peerIdentity. It never writes to the ring buffer,
// never increments nextID, and never logs.
func (h *PublicEventHub) PublishDirectReadCursorUpdatedWithProfile(readerIdentity, peerIdentity string, cur message.DirectReadCursor, profile ReaderProfile) {
	if h == nil || readerIdentity == "" || peerIdentity == "" || cur.LastReadMessageID == "" {
		return
	}
	updatedAt := cur.UpdatedAt
	if updatedAt.IsZero() {
		updatedAt = h.now()
	}
	avatarETag := ""
	if profile.HasAvatar {
		avatarETag = profile.AvatarETag
	}
	ev := PublicEvent{
		ID:        0,
		Timestamp: h.now(),
		Type:      PublicEventReadCursorUpdated,
		Identity:  readerIdentity,
		ReadCursor: &ReadCursorUpdatedPayload{
			Scope:             "direct",
			Identity:          readerIdentity,
			PeerIdentity:      peerIdentity,
			LastReadMessageID: cur.LastReadMessageID,
			LastReadSeq:       cur.LastReadSeq,
			UpdatedAt:         updatedAt.UTC(),
			DisplayName:       profile.DisplayName,
			HasAvatar:         profile.HasAvatar,
			AvatarETag:        avatarETag,
		},
	}
	h.deliverPrivateEvent(ev, readerIdentity, peerIdentity)
}

// PublishChannelTypingUpdated delivers an ephemeral channel typing_updated event
// (ID: 0, SSE id: line omitted) to all matching SSE subscribers. It never writes
// to the ring buffer, never increments nextID, and never logs.
func (h *PublicEventHub) PublishChannelTypingUpdated(channelID, roomName, identity string, isTyping bool, expiresAt *time.Time, profile ReaderProfile) {
	if h == nil {
		return
	}
	chID := strings.TrimSpace(channelID)
	id := strings.TrimSpace(identity)
	if chID == "" || id == "" {
		return
	}
	updatedAt := h.now()
	var expCopy *time.Time
	if isTyping && expiresAt != nil {
		v := expiresAt.UTC()
		expCopy = &v
	}
	avatarETag := ""
	if profile.HasAvatar {
		avatarETag = profile.AvatarETag
	}
	ev := PublicEvent{
		ID:        0,
		Timestamp: updatedAt,
		Type:      PublicEventTypingUpdated,
		ChannelID: chID,
		RoomName:  roomName,
		Identity:  id,
		Typing: &TypingUpdatedPayload{
			Scope:       "channel",
			Identity:    id,
			ChannelID:   chID,
			IsTyping:    isTyping,
			ExpiresAt:   expCopy,
			UpdatedAt:   updatedAt,
			DisplayName: profile.DisplayName,
			HasAvatar:   profile.HasAvatar,
			AvatarETag:  avatarETag,
		},
	}
	h.deliverEphemeralPublicEvent(ev)
}

// PublishDirectTypingUpdated delivers an ephemeral direct typing_updated event
// (ID: 0, SSE id: line omitted) exclusively to authenticated SSE subscribers of
// senderIdentity and peerIdentity. It never writes to the ring buffer, never
// increments nextID, and never logs.
func (h *PublicEventHub) PublishDirectTypingUpdated(senderIdentity, peerIdentity string, isTyping bool, expiresAt *time.Time, profile ReaderProfile) {
	if h == nil {
		return
	}
	sender := strings.TrimSpace(senderIdentity)
	peer := strings.TrimSpace(peerIdentity)
	if sender == "" || peer == "" {
		return
	}
	updatedAt := h.now()
	var expCopy *time.Time
	if isTyping && expiresAt != nil {
		v := expiresAt.UTC()
		expCopy = &v
	}
	avatarETag := ""
	if profile.HasAvatar {
		avatarETag = profile.AvatarETag
	}
	ev := PublicEvent{
		ID:        0,
		Timestamp: updatedAt,
		Type:      PublicEventTypingUpdated,
		Identity:  sender,
		Typing: &TypingUpdatedPayload{
			Scope:        "direct",
			Identity:     sender,
			PeerIdentity: peer,
			IsTyping:     isTyping,
			ExpiresAt:    expCopy,
			UpdatedAt:    updatedAt,
			DisplayName:  profile.DisplayName,
			HasAvatar:    profile.HasAvatar,
			AvatarETag:   avatarETag,
		},
	}
	h.deliverPrivateEvent(ev, sender, peer)
}

func (h *PublicEventHub) deliverEphemeralPublicEvent(ev PublicEvent) {
	h.mu.RLock()
	defer h.mu.RUnlock()

	for sub := range h.subs {
		if !sub.matches(ev.Type) {
			continue
		}
		select {
		case sub.ch <- clonePublicEvent(ev):
		default:
			select {
			case <-sub.ch:
				sub.dropped.Add(1)
			default:
			}
			select {
			case sub.ch <- clonePublicEvent(ev):
			default:
				sub.dropped.Add(1)
			}
		}
	}
}

func (h *PublicEventHub) deliverPrivateEvent(ev PublicEvent, identityA, identityB string) {
	h.mu.RLock()
	defer h.mu.RUnlock()

	for sub := range h.subs {
		if sub.authIdentity == "" {
			continue
		}
		if sub.authIdentity != identityA && sub.authIdentity != identityB {
			continue
		}
		if !sub.matches(ev.Type) {
			continue
		}
		select {
		case sub.ch <- clonePublicEvent(ev):
		default:
			select {
			case <-sub.ch:
				sub.dropped.Add(1)
			default:
			}
			select {
			case sub.ch <- clonePublicEvent(ev):
			default:
				sub.dropped.Add(1)
			}
		}
	}
}

// PublishLiveStreamChange converts a presence.LiveStreamChangeEvent into a
// sanitized PublicEvent and broadcasts it over GET /api/v1/events.
// Private loopback rooms are strictly dropped.
func (h *PublicEventHub) PublishLiveStreamChange(ev presence.LiveStreamChangeEvent) {
	if h == nil {
		return
	}
	roomName := strings.TrimSpace(ev.RoomName)
	if roomName == "" {
		roomName = strings.TrimSpace(ev.Stream.RoomName)
	}
	if livekit.IsLoopbackRoom(roomName) || livekit.IsLoopbackRoom(ev.Stream.RoomName) {
		return
	}
	stream := clonePublicLiveStream(ev.Stream)
	if stream.RoomName == "" {
		stream.RoomName = roomName
	}
	channelID := strings.TrimSpace(ev.ChannelID)
	if channelID == "" {
		channelID = stream.ChannelID
	}
	if stream.ChannelID == "" {
		stream.ChannelID = channelID
	}
	h.Publish(PublicEvent{
		Type:       strings.TrimSpace(ev.Action),
		ChannelID:  channelID,
		RoomName:   roomName,
		Identity:   stream.ParticipantIdentity,
		LiveStream: &stream,
	})
}

func (s *Server) handleEventsStream(w http.ResponseWriter, r *http.Request) {
	if s.publicEvents == nil {
		writeError(w, http.StatusServiceUnavailable, "events_unavailable", "event stream is not configured")
		return
	}

	// Authenticate optional Bearer join JWT via Authorization header ONLY (never query string).
	// Without a token the stream carries channel metadata and presence only.
	var viewer channelViewer
	directIdentity := ""
	if strings.TrimSpace(r.Header.Get("Authorization")) != "" {
		authIdentity, tokenRoom, ok := s.authenticateJoinTokenWithRoom(w, r)
		if !ok {
			return
		}
		viewer = s.newChannelViewer(r, authIdentity, tokenRoom)
		allowed, err := s.directMessagesAllowed(r.Context(), authIdentity)
		if err != nil {
			s.logger.Error("direct message account check failed", "error", "auth store error")
			writeError(w, http.StatusInternalServerError, "internal_error", "failed to verify account")
			return
		}
		if allowed {
			directIdentity = authIdentity
		}
	}

	var afterID uint64
	if rawLastID := strings.TrimSpace(r.Header.Get("Last-Event-ID")); rawLastID != "" {
		parsed, err := strconv.ParseUint(rawLastID, 10, 64)
		if err != nil {
			writeError(w, http.StatusBadRequest, "invalid_last_event_id", "Last-Event-ID must be a non-negative integer")
			return
		}
		afterID = parsed
	}

	types := parseSSETypeFilters(r.URL.Query()["types"])
	heartbeatInterval := s.sseHeartbeat
	if heartbeatInterval <= 0 {
		heartbeatInterval = defaultSSEHeartbeat
	}

	// Clear per-response write deadline so SSE connections survive past the
	// server's default WriteTimeout.
	rc := http.NewResponseController(w)
	if err := rc.SetWriteDeadline(time.Time{}); err != nil && !errors.Is(err, http.ErrNotSupported) {
		s.logger.Warn("failed to clear SSE write deadline", "error", err)
	}

	headers := w.Header()
	headers.Set("Content-Type", "text/event-stream; charset=utf-8")
	headers.Set("Cache-Control", "no-store, no-transform")
	headers.Set("Connection", "keep-alive")
	headers.Set("X-Accel-Buffering", "no")
	w.WriteHeader(http.StatusOK)

	if err := flushSSE(rc); err != nil && !errors.Is(err, http.ErrNotSupported) {
		return
	}

	replayed, gap, sub := s.publicEvents.subscribeWithReplayForIdentity(afterID, s.publicSubBuffer(), types, directIdentity)
	defer sub.close()

	if gap {
		if err := writeSSELagEvent(w, map[string]any{
			"reason":   "replay_gap",
			"after_id": afterID,
		}); err != nil {
			return
		}
	}
	for _, ev := range replayed {
		if !s.canReceivePublicEvent(r.Context(), viewer, ev) {
			continue
		}
		if err := writePublicSSEEvent(w, ev); err != nil {
			return
		}
	}
	if _, err := io.WriteString(w, ": connected\n\n"); err != nil {
		return
	}
	if err := flushSSE(rc); err != nil && !errors.Is(err, http.ErrNotSupported) {
		return
	}

	ticker := time.NewTicker(heartbeatInterval)
	defer ticker.Stop()

	ctx := r.Context()
	for {
		select {
		case <-ctx.Done():
			return
		case ev, ok := <-sub.events:
			if !ok {
				return
			}
			if dropped := sub.takeDropped(); dropped > 0 {
				if err := writeSSELagEvent(w, map[string]any{
					"reason":  "slow_consumer",
					"dropped": dropped,
				}); err != nil {
					return
				}
			}
			if !s.canReceivePublicEvent(ctx, viewer, ev) {
				continue
			}
			if err := writePublicSSEEvent(w, ev); err != nil {
				return
			}
			if err := flushSSE(rc); err != nil && !errors.Is(err, http.ErrNotSupported) {
				return
			}
		case <-ticker.C:
			if dropped := sub.takeDropped(); dropped > 0 {
				if err := writeSSELagEvent(w, map[string]any{
					"reason":  "slow_consumer",
					"dropped": dropped,
				}); err != nil {
					return
				}
			}
			if _, err := io.WriteString(w, ": keepalive\n\n"); err != nil {
				return
			}
			if err := flushSSE(rc); err != nil && !errors.Is(err, http.ErrNotSupported) {
				return
			}
		}
	}
}

func (s *Server) publicSubBuffer() int {
	if s.publicEventSubBuf > 0 {
		return s.publicEventSubBuf
	}
	return defaultPublicSubscriberQueue
}

func writePublicSSEEvent(w io.Writer, ev PublicEvent) error {
	payload, err := json.Marshal(ev)
	if err != nil {
		return err
	}
	evType := sanitizeSSEField(ev.Type)
	if evType == "" {
		evType = "message"
	}
	if ev.ID == 0 {
		_, err = fmt.Fprintf(w, "event: %s\ndata: %s\n\n", evType, payload)
		return err
	}
	_, err = fmt.Fprintf(w, "id: %d\nevent: %s\ndata: %s\n\n", ev.ID, evType, payload)
	return err
}

func isAllowedPublicEventType(evType string) bool {
	switch evType {
	case PublicEventChannelCreated,
		PublicEventChannelUpdated,
		PublicEventChannelDeleted,
		PublicEventPresenceUpdated,
		PublicEventMessageCreated,
		PublicEventMessageUpdated,
		PublicEventMessageDeleted,
		PublicEventLiveStreamStarted,
		PublicEventLiveStreamUpdated,
		PublicEventLiveStreamEnded,
		PublicEventReadCursorUpdated,
		PublicEventMessageReactionsUpdated:
		return true
	default:
		return false
	}
}

func makePublicEventFilter(types []string) map[string]struct{} {
	if len(types) == 0 {
		return nil
	}
	var set map[string]struct{}
	for _, t := range types {
		name := strings.TrimSpace(t)
		if name == "" {
			continue
		}
		if set == nil {
			set = make(map[string]struct{})
		}
		set[name] = struct{}{}
	}
	return set
}

func clonePublicEvent(ev PublicEvent) PublicEvent {
	if ev.Channel != nil {
		c := clonePublicChannel(*ev.Channel)
		ev.Channel = &c
	}
	if ev.Participants != nil {
		list := make([]presence.Participant, len(*ev.Participants))
		copy(list, *ev.Participants)
		ev.Participants = &list
	}
	if ev.Message != nil {
		m := cloneMessage(*ev.Message)
		ev.Message = &m
	}
	if ev.LiveStream != nil {
		s := clonePublicLiveStream(*ev.LiveStream)
		ev.LiveStream = &s
	}
	if ev.ReadCursor != nil {
		rc := *ev.ReadCursor
		ev.ReadCursor = &rc
	}
	if ev.Typing != nil {
		tp := *ev.Typing
		if tp.ExpiresAt != nil {
			v := tp.ExpiresAt.UTC()
			tp.ExpiresAt = &v
		}
		ev.Typing = &tp
	}
	if ev.Reaction != nil {
		rx := *ev.Reaction
		rx.UpdatedAt = rx.UpdatedAt.UTC()
		ev.Reaction = &rx
	}
	return ev
}

func clonePublicLiveStream(s presence.LiveStream) presence.LiveStream {
	if s.EnableTranscoding != nil {
		v := *s.EnableTranscoding
		s.EnableTranscoding = &v
	}
	if s.HasStreamKey != nil {
		v := *s.HasStreamKey
		s.HasStreamKey = &v
	}
	if s.StartedAt != nil {
		v := s.StartedAt.UTC()
		s.StartedAt = &v
	}
	if s.UpdatedAt != nil {
		v := s.UpdatedAt.UTC()
		s.UpdatedAt = &v
	}
	return s
}

func cloneMessage(m message.Message) message.Message {
	m.AttachmentIDs = slices.Clone(m.AttachmentIDs)
	m.MentionIdentities = slices.Clone(m.MentionIdentities)
	if m.EditedAt != nil {
		v := m.EditedAt.UTC()
		m.EditedAt = &v
	}
	if m.DeletedAt != nil {
		v := m.DeletedAt.UTC()
		m.DeletedAt = &v
	}
	return m
}

func clonePublicChannel(ch channel.Channel) channel.Channel {
	if ch.ParentID != nil {
		p := *ch.ParentID
		ch.ParentID = &p
	}
	return ch
}
