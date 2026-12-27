package api

import (
	"context"
	"errors"
	"net/http"
	"net/netip"
	"net/url"
	"strconv"
	"strings"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/attachments"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/message"
	"github.com/mumbo-org/mumbo/server/internal/policy"
)

// WithMessageStore wires a custom message.MessageStore (for example, JSON file-backed
// or SQL-backed) for control-plane chat history, tree broadcasts, direct messages, and read cursors.
func WithMessageStore(store message.MessageStore) Option {
	return func(s *Server) {
		s.messages = store
	}
}

// WithMessageRateLimiter overrides the per-IP sliding-window limiter for channel
// and direct message writes. A non-positive limitPerMin disables limiting.
func WithMessageRateLimiter(limitPerMin int) Option {
	return func(s *Server) {
		s.messageLimiter = newClientRateLimiter(limitPerMin, defaultRateLimitWindow, nil)
	}
}

// WithTreeBroadcastRateLimiter overrides the per-IP sliding-window limiter for
// POST /api/v1/channels/{id}/messages/tree. A non-positive limitPerMin disables limiting.
func WithTreeBroadcastRateLimiter(limitPerMin int) Option {
	return func(s *Server) {
		s.treeBroadcastLimiter = newClientRateLimiter(limitPerMin, defaultRateLimitWindow, nil)
	}
}

// defaultMentionAllRateLimitPerMin caps @all mention sends per sender identity per minute.
const defaultMentionAllRateLimitPerMin = 6

// WithMentionAllRateLimiter overrides the per-identity sliding-window limiter for
// messages with mention_all=true. A non-positive limitPerMin disables @all limiting.
func WithMentionAllRateLimiter(limitPerMin int) Option {
	return func(s *Server) {
		s.mentionAllLimiter = newClientRateLimiter(limitPerMin, defaultRateLimitWindow, nil)
	}
}

type createMessageRequest struct {
	ClientMsgID       string         `json:"client_msg_id"`
	SenderIdentity    string         `json:"sender_identity,omitempty"`
	SenderDisplayName string         `json:"sender_display_name,omitempty"`
	Body              string         `json:"body"`
	Format            message.Format `json:"format,omitempty"`
	ReplyToID         string         `json:"reply_to_id,omitempty"`
	AttachmentIDs     []string       `json:"attachment_ids,omitempty"`
	MentionIdentities []string       `json:"mention_identities,omitempty"`
	MentionAll        bool           `json:"mention_all,omitempty"`
}

type updateMessageRequest struct {
	Body              string          `json:"body"`
	Format            *message.Format `json:"format,omitempty"`
	MentionIdentities *[]string       `json:"mention_identities,omitempty"`
	MentionAll        *bool           `json:"mention_all,omitempty"`
}

type messageDeleteResponse struct {
	Message        message.Message `json:"message"`
	Deleted        bool            `json:"deleted"`
	AlreadyDeleted bool            `json:"already_deleted"`
}

type messageReactionResponse struct {
	MessageID string                    `json:"message_id"`
	Scope     message.Scope             `json:"scope"`
	ChannelID string                    `json:"channel_id,omitempty"`
	Emoji     string                    `json:"emoji"`
	Count     int                       `json:"count"`
	Action    string                    `json:"action"`
	Changed   bool                      `json:"changed"`
	Reactions []message.ReactionSummary `json:"reactions"`
}

type messageMutationResponse struct {
	Message      message.Message `json:"message"`
	Deduplicated bool            `json:"deduplicated"`
}

type treeBroadcastResponse struct {
	RootChannelID string            `json:"root_channel_id"`
	ChannelIDs    []string          `json:"channel_ids"`
	Messages      []message.Message `json:"messages"`
	Count         int               `json:"count"`
	Deduplicated  bool              `json:"deduplicated"`
}

type messageListResponse struct {
	Messages    []message.Message    `json:"messages"`
	NextCursor  string               `json:"next_cursor,omitempty"`
	HasMore     bool                 `json:"has_more"`
	ReadCursor  *message.ReadCursor  `json:"read_cursor,omitempty"`
	ReadCursors []message.ReadCursor `json:"read_cursors,omitempty"`
}

type channelReadCursorsResponse struct {
	ChannelID    string               `json:"channel_id"`
	ReadCursors  []message.ReadCursor `json:"read_cursors"`
	TotalReaders int                  `json:"total_readers"`
}

type directReadCursorResponse struct {
	PeerIdentity string                   `json:"peer_identity"`
	SelfCursor   message.DirectReadCursor `json:"self_cursor"`
	PeerCursor   *message.PeerReadReceipt `json:"peer_cursor,omitempty"`
}

type directMessageListResponse struct {
	Messages   []message.Message         `json:"messages"`
	NextCursor string                    `json:"next_cursor,omitempty"`
	HasMore    bool                      `json:"has_more"`
	SelfCursor *message.DirectReadCursor `json:"self_cursor,omitempty"`
	PeerCursor *message.PeerReadReceipt  `json:"peer_cursor,omitempty"`
}

type directConversationListResponse struct {
	Conversations []message.DirectConversation `json:"conversations"`
}

func (s *Server) presenceDisplayNameMap() map[string]string {
	if s.presence == nil {
		return nil
	}
	participants := s.presence.ListParticipants()
	names := make(map[string]string, len(participants))
	for _, p := range participants {
		if name := strings.TrimSpace(p.DisplayName); name != "" && p.Identity != "" {
			if _, exists := names[p.Identity]; !exists {
				names[p.Identity] = name
			}
		}
	}
	return names
}

// resolveReaderProfile resolves display_name, has_avatar, and avatar_etag with
// precedence: profiles -> presence -> users. All stores are nil-guarded so bare
// &Server{} instances in tests never panic. Avatar fields come strictly from profiles.
func (s *Server) resolveReaderProfile(ctx context.Context, identity string, presenceNames map[string]string) ReaderProfile {
	id := strings.TrimSpace(identity)
	if id == "" {
		return ReaderProfile{}
	}
	var rp ReaderProfile
	if s.profiles != nil {
		if p, err := s.profiles.Get(ctx, id); err == nil {
			rp.DisplayName = strings.TrimSpace(p.DisplayName)
			if p.HasAvatar {
				rp.HasAvatar = true
				rp.AvatarETag = strings.TrimSpace(p.AvatarETag)
			}
		}
	}
	if rp.DisplayName == "" {
		if presenceNames != nil {
			rp.DisplayName = strings.TrimSpace(presenceNames[id])
		} else if s.presence != nil {
			for _, part := range s.presence.ListParticipants() {
				if part.Identity == id {
					if name := strings.TrimSpace(part.DisplayName); name != "" {
						rp.DisplayName = name
						break
					}
				}
			}
		}
	}
	if rp.DisplayName == "" && s.users != nil {
		if u, err := s.users.GetByIdentity(ctx, id); err == nil {
			rp.DisplayName = strings.TrimSpace(u.DisplayName)
		}
	}
	return rp
}

func applyReaderProfileToCursor(cur *message.ReadCursor, rp ReaderProfile) {
	if cur == nil {
		return
	}
	cur.DisplayName = rp.DisplayName
	cur.HasAvatar = rp.HasAvatar
	if rp.HasAvatar {
		cur.AvatarETag = rp.AvatarETag
	} else {
		cur.AvatarETag = ""
	}
}

func (s *Server) enrichReadCursor(ctx context.Context, cur message.ReadCursor) message.ReadCursor {
	rp := s.resolveReaderProfile(ctx, cur.Identity, nil)
	applyReaderProfileToCursor(&cur, rp)
	return cur
}

func (s *Server) enrichReadCursors(ctx context.Context, cursors []message.ReadCursor) []message.ReadCursor {
	if len(cursors) == 0 {
		return cursors
	}
	presenceNames := s.presenceDisplayNameMap()
	cache := make(map[string]ReaderProfile, len(cursors))
	out := make([]message.ReadCursor, len(cursors))
	for i, cur := range cursors {
		rp, ok := cache[cur.Identity]
		if !ok {
			rp = s.resolveReaderProfile(ctx, cur.Identity, presenceNames)
			cache[cur.Identity] = rp
		}
		applyReaderProfileToCursor(&cur, rp)
		out[i] = cur
	}
	return out
}

func (s *Server) enrichDirectConversations(ctx context.Context, convs []message.DirectConversation) []message.DirectConversation {
	if len(convs) == 0 {
		return convs
	}
	presenceNames := s.presenceDisplayNameMap()
	cache := make(map[string]ReaderProfile, len(convs))
	out := make([]message.DirectConversation, len(convs))
	for i, conv := range convs {
		rp, ok := cache[conv.PeerIdentity]
		if !ok {
			rp = s.resolveReaderProfile(ctx, conv.PeerIdentity, presenceNames)
			cache[conv.PeerIdentity] = rp
		}
		conv.PeerDisplayName = rp.DisplayName
		conv.PeerHasAvatar = rp.HasAvatar
		if rp.HasAvatar {
			conv.PeerAvatarETag = rp.AvatarETag
		} else {
			conv.PeerAvatarETag = ""
		}
		out[i] = conv
	}
	return out
}

func (s *Server) buildPeerReadReceipt(ctx context.Context, peerCur message.DirectReadCursor) *message.PeerReadReceipt {
	if peerCur.LastReadMessageID == "" {
		return nil
	}
	rp := s.resolveReaderProfile(ctx, peerCur.Identity, nil)
	avatarETag := ""
	if rp.HasAvatar {
		avatarETag = rp.AvatarETag
	}
	return &message.PeerReadReceipt{
		Identity:          peerCur.Identity,
		LastReadMessageID: peerCur.LastReadMessageID,
		LastReadSeq:       peerCur.LastReadSeq,
		UpdatedAt:         peerCur.UpdatedAt,
		DisplayName:       rp.DisplayName,
		HasAvatar:         rp.HasAvatar,
		AvatarETag:        avatarETag,
	}
}

type setReadCursorRequest struct {
	Identity          string `json:"identity,omitempty"`
	LastReadMessageID string `json:"last_read_message_id"`
}

// authenticateJoinToken validates Authorization: Bearer <join JWT> and returns
// the authenticated participant identity. It fails closed with 401 when missing
// or invalid and never leaks raw tokens in errors or logs.
func (s *Server) authenticateJoinToken(w http.ResponseWriter, r *http.Request) (string, bool) {
	identity, _, ok := s.authenticateJoinTokenWithRoom(w, r)
	return identity, ok
}

func (s *Server) optionalJoinTokenIdentity(w http.ResponseWriter, r *http.Request) (string, bool, bool) {
	rawHeader := strings.TrimSpace(r.Header.Get("Authorization"))
	if rawHeader == "" {
		return "", false, true
	}
	id, ok := s.authenticateJoinToken(w, r)
	if !ok {
		return "", false, false
	}
	return id, true, true
}

func (s *Server) enforceMessageAccessPolicy(w http.ResponseWriter, r *http.Request, scope, target, identity string) bool {
	if s.policy == nil {
		return true
	}
	rawClientIP := adminauth.ClientIP(r, s.cfg.TrustedProxies)
	var clientAddr netip.Addr
	if parsed, ok := policy.ParseClientAddr(rawClientIP); ok {
		clientAddr = parsed
	}
	decision, err := s.policy.CheckAccess(r.Context(), identity, clientAddr)
	if err != nil {
		s.logger.Error("message access policy check failed", "scope", scope, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to evaluate access policy")
		return false
	}
	if decision.Allowed {
		return true
	}
	if s.eventLog != nil {
		s.eventLog.Record("message_denied", target, map[string]any{
			"scope":  scope,
			"code":   decision.Code,
			"ban_id": decision.BanID,
		})
	}
	writeError(w, http.StatusForbidden, decision.Code, decision.Reason)
	return false
}

// verifyClaimedSenderMatches ensures callers cannot spoof another participant's
// identity in request bodies, query params, or headers.
func verifyClaimedSenderMatches(w http.ResponseWriter, authIdentity string, claimed ...string) bool {
	for _, c := range claimed {
		trimmed := strings.TrimSpace(c)
		if trimmed != "" && trimmed != authIdentity {
			writeError(w, http.StatusForbidden, "forbidden", "authenticated identity does not match requested participant")
			return false
		}
	}
	return true
}

// verifyDirectMessageAccess rejects any third-party parameter trying to inspect
// a direct-message conversation that does not belong to authIdentity.
func verifyDirectMessageAccess(w http.ResponseWriter, r *http.Request, authIdentity, peerIdentity string, bodySender string) bool {
	q := r.URL.Query()
	if !verifyClaimedSenderMatches(
		w,
		authIdentity,
		bodySender,
		r.Header.Get("X-Mumbo-Identity"),
		q.Get("sender_identity"),
		q.Get("from"),
		q.Get("as"),
		q.Get("participant"),
		q.Get("identity"),
	) {
		return false
	}
	for _, key := range []string{"peer", "other", "with", "conversation_with", "recipient_identity"} {
		if val := strings.TrimSpace(q.Get(key)); val != "" && val != peerIdentity && val != authIdentity {
			writeError(w, http.StatusForbidden, "forbidden", "access to third-party direct messages is forbidden")
			return false
		}
	}
	if hdrPeer := strings.TrimSpace(r.Header.Get("X-Mumbo-Peer")); hdrPeer != "" && hdrPeer != peerIdentity && hdrPeer != authIdentity {
		writeError(w, http.StatusForbidden, "forbidden", "access to third-party direct messages is forbidden")
		return false
	}
	return true
}

func parseMessageListOptions(r *http.Request) (message.ListOptions, error) {
	opts := message.ListOptions{
		Before: strings.TrimSpace(r.URL.Query().Get("before")),
		Limit:  message.DefaultListLimit,
	}
	if rawLimit := strings.TrimSpace(r.URL.Query().Get("limit")); rawLimit != "" {
		parsed, err := strconv.Atoi(rawLimit)
		if err != nil || parsed < 1 || parsed > message.MaxListLimit {
			return message.ListOptions{}, message.ErrInvalidInput
		}
		opts.Limit = parsed
	}
	return opts, nil
}

// verifyDirectMessageSearchAccess mirrors verifyDirectMessageAccess while permitting
// the "from" query parameter as a sender filter strictly restricted to the two
// conversation participants ({authIdentity, peerIdentity}).
func verifyDirectMessageSearchAccess(w http.ResponseWriter, r *http.Request, authIdentity, peerIdentity string) bool {
	q := r.URL.Query()
	if !verifyClaimedSenderMatches(
		w,
		authIdentity,
		r.Header.Get("X-Mumbo-Identity"),
		q.Get("sender_identity"),
		q.Get("as"),
		q.Get("participant"),
		q.Get("identity"),
	) {
		return false
	}
	if from := strings.TrimSpace(q.Get("from")); from != "" && from != authIdentity && from != peerIdentity {
		writeError(w, http.StatusForbidden, "forbidden", "access to third-party direct messages is forbidden")
		return false
	}
	for _, key := range []string{"peer", "other", "with", "conversation_with", "recipient_identity"} {
		if val := strings.TrimSpace(q.Get(key)); val != "" && val != peerIdentity && val != authIdentity {
			writeError(w, http.StatusForbidden, "forbidden", "access to third-party direct messages is forbidden")
			return false
		}
	}
	if hdrPeer := strings.TrimSpace(r.Header.Get("X-Mumbo-Peer")); hdrPeer != "" && hdrPeer != peerIdentity && hdrPeer != authIdentity {
		writeError(w, http.StatusForbidden, "forbidden", "access to third-party direct messages is forbidden")
		return false
	}
	return true
}

func (s *Server) parseMessageSearchOptions(r *http.Request) (message.SearchOptions, string, string) {
	listOpts, err := parseMessageListOptions(r)
	if err != nil {
		return message.SearchOptions{}, "invalid_limit", "limit must be an integer between 1 and 100"
	}
	query, err := message.NormalizeSearchQuery(r.URL.Query().Get("q"))
	if err != nil {
		return message.SearchOptions{}, "invalid_message", err.Error()
	}
	has, err := message.NormalizeSearchHas(r.URL.Query().Get("has"))
	if err != nil {
		return message.SearchOptions{}, "invalid_message", err.Error()
	}
	opts := message.SearchOptions{
		Query:  query,
		From:   strings.TrimSpace(r.URL.Query().Get("from")),
		Has:    has,
		Before: listOpts.Before,
		Limit:  listOpts.Limit,
	}
	if resolved, retErr := s.resolveEffectiveRetention(r.Context()); retErr == nil && resolved.msgTTL > 0 {
		opts.NotBefore = time.Now().UTC().Add(-resolved.msgTTL)
	}
	return opts, "", ""
}

func (s *Server) writeMessageError(w http.ResponseWriter, err error, op string) {
	switch {
	case errors.Is(err, message.ErrBodyTooLarge):
		writeError(w, http.StatusRequestEntityTooLarge, "message_too_large", err.Error())
	case errors.Is(err, message.ErrInvalidCursor):
		writeError(w, http.StatusBadRequest, "invalid_cursor", err.Error())
	case errors.Is(err, message.ErrInvalidInput):
		writeError(w, http.StatusBadRequest, "invalid_message", err.Error())
	case errors.Is(err, message.ErrIdempotencyConflict):
		writeError(w, http.StatusConflict, "client_msg_id_conflict", err.Error())
	case errors.Is(err, message.ErrMessageDeleted):
		writeError(w, http.StatusConflict, "message_deleted", err.Error())
	case errors.Is(err, message.ErrReactionLimitExceeded):
		writeError(w, http.StatusConflict, "reaction_limit_exceeded", err.Error())
	case errors.Is(err, message.ErrNotFound):
		writeError(w, http.StatusNotFound, "message_not_found", err.Error())
	default:
		s.logger.Error(op+" failed", "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to "+op)
	}
}

func (s *Server) checkMentionAllRateLimit(w http.ResponseWriter, r *http.Request, scope, authIdentity string) bool {
	if s.mentionAllLimiter == nil || s.mentionAllLimiter.max <= 0 {
		return true
	}
	key := strings.TrimSpace(authIdentity)
	if key == "" {
		key = adminauth.ClientIP(r, s.cfg.TrustedProxies)
	}
	allowed, retryAfter := s.mentionAllLimiter.Allow(key)
	if allowed {
		return true
	}
	secs := retryAfterSeconds(retryAfter)
	w.Header().Set("Retry-After", strconv.Itoa(secs))
	if s.eventLog != nil {
		s.eventLog.Record("rate_limited", "mention_all", map[string]any{
			"scope":               "mention_all",
			"target_scope":        scope,
			"method":              r.Method,
			"retry_after_seconds": secs,
		})
	}
	if s.logger != nil {
		s.logger.Warn("mention_all rate limit exceeded", "scope", scope, "retry_after_seconds", secs)
	}
	writeError(w, http.StatusTooManyRequests, "rate_limited", "too many @all mentions; retry later")
	return false
}

func (s *Server) attachReactions(msgs []message.Message, viewerIdentity string) error {
	if s.messages == nil || len(msgs) == 0 {
		return nil
	}
	ids := make([]string, len(msgs))
	for i := range msgs {
		ids[i] = msgs[i].ID
	}
	byMsg, err := s.messages.GetReactionsBatch(ids, viewerIdentity)
	if err != nil {
		return err
	}
	for i := range msgs {
		if rxs := byMsg[msgs[i].ID]; len(rxs) > 0 {
			msgs[i].Reactions = rxs
		}
	}
	return nil
}

func extractReactionEmojiParam(r *http.Request) (string, error) {
	rawPath := r.URL.RawPath
	if rawPath == "" {
		rawPath = r.URL.Path
	}
	const marker = "/reactions/"
	idx := strings.LastIndex(rawPath, marker)
	if idx < 0 {
		return "", message.ErrInvalidInput
	}
	segment := rawPath[idx+len(marker):]
	if segment == "" || strings.Contains(segment, "/") {
		return "", message.ErrInvalidInput
	}
	decoded, err := url.PathUnescape(segment)
	if err != nil {
		return "", message.ErrInvalidInput
	}
	if strings.ContainsAny(decoded, `/\`) {
		return "", message.ErrInvalidInput
	}
	return message.ValidateReactionEmoji(decoded)
}

func (s *Server) handleListChannelMessages(w http.ResponseWriter, r *http.Request) {
	channelID := strings.TrimSpace(r.PathValue("id"))
	ch, err := s.channels.Get(channelID)
	if err != nil {
		if errors.Is(err, channel.ErrNotFound) {
			writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
			return
		}
		s.logger.Error("lookup channel failed", "channel_id", channelID, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to look up channel")
		return
	}

	callerID, tokenRoom, ok := s.authenticateJoinTokenWithRoom(w, r)
	if !ok {
		return
	}
	if !s.requireChannelContentAccess(w, r, s.newChannelViewer(r, callerID, tokenRoom), ch, false) {
		return
	}

	opts, err := parseMessageListOptions(r)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_limit", "limit must be an integer between 1 and 100")
		return
	}

	res, err := s.messages.ListChannelMessages(channelID, opts)
	if err != nil {
		s.writeMessageError(w, err, "list channel messages")
		return
	}
	if err := s.attachReactions(res.Messages, callerID); err != nil {
		s.writeMessageError(w, err, "load channel message reactions")
		return
	}

	resp := messageListResponse{
		Messages:   res.Messages,
		NextCursor: res.NextCursor,
		HasMore:    res.HasMore,
	}
	if cur, err := s.messages.GetReadCursor(callerID, channelID); err == nil {
		cur = s.enrichReadCursor(r.Context(), cur)
		resp.ReadCursor = &cur
	}
	if cursors, err := s.messages.ListChannelReadCursors(channelID); err == nil && len(cursors) > 0 {
		resp.ReadCursors = s.enrichReadCursors(r.Context(), cursors)
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleSearchChannelMessages(w http.ResponseWriter, r *http.Request) {
	channelID := strings.TrimSpace(r.PathValue("id"))
	ch, err := s.channels.Get(channelID)
	if err != nil {
		if errors.Is(err, channel.ErrNotFound) {
			writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
			return
		}
		s.logger.Error("lookup channel failed", "channel_id", channelID, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to look up channel")
		return
	}

	callerID, tokenRoom, ok := s.authenticateJoinTokenWithRoom(w, r)
	if !ok {
		return
	}
	if !s.enforceMessageAccessPolicy(w, r, string(message.ScopeChannel), ch.ID, callerID) {
		return
	}
	if !s.requireChannelContentAccess(w, r, s.newChannelViewer(r, callerID, tokenRoom), ch, false) {
		return
	}

	opts, errCode, errMsg := s.parseMessageSearchOptions(r)
	if errCode != "" {
		writeError(w, http.StatusBadRequest, errCode, errMsg)
		return
	}

	// Never log, emit metrics, or record audit entries containing search text opts.Query.
	res, err := s.messages.SearchChannelMessages(ch.ID, opts)
	if err != nil {
		s.writeMessageError(w, err, "search channel messages")
		return
	}
	if err := s.attachReactions(res.Messages, callerID); err != nil {
		s.writeMessageError(w, err, "load channel message reactions")
		return
	}

	writeJSON(w, http.StatusOK, messageListResponse{
		Messages:   res.Messages,
		NextCursor: res.NextCursor,
		HasMore:    res.HasMore,
	})
}

func (s *Server) handleCreateChannelMessage(w http.ResponseWriter, r *http.Request) {
	channelID := strings.TrimSpace(r.PathValue("id"))
	ch, err := s.channels.Get(channelID)
	if err != nil {
		if errors.Is(err, channel.ErrNotFound) {
			writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
			return
		}
		s.logger.Error("lookup channel failed", "channel_id", channelID, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to look up channel")
		return
	}

	authIdentity, tokenRoom, ok := s.authenticateJoinTokenWithRoom(w, r)
	if !ok {
		return
	}

	var req createMessageRequest
	if err := decodeJSONLimit(w, r, &req, maxJSONBodyBytes); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if !verifyClaimedSenderMatches(w, authIdentity, req.SenderIdentity) {
		return
	}
	if !s.enforceMessageAccessPolicy(w, r, string(message.ScopeChannel), ch.ID, authIdentity) {
		return
	}
	if !s.requireChannelContentAccess(w, r, s.newChannelViewer(r, authIdentity, tokenRoom), ch, true) {
		return
	}
	if !s.validateMessageAttachments(w, r.Context(), req.AttachmentIDs, authIdentity, attachments.ScopeChannel, ch.ID, "", attachmentEncryptionPolicy{
		forbidPlaintext: ch.E2EEEnabled,
		forbidEncrypted: !ch.E2EEEnabled,
	}) {
		return
	}
	if req.MentionAll && !s.checkMentionAllRateLimit(w, r, string(message.ScopeChannel), authIdentity) {
		return
	}

	msg, dup, err := s.messages.Create(message.CreateInput{
		ClientMsgID:       req.ClientMsgID,
		Scope:             message.ScopeChannel,
		ChannelID:         ch.ID,
		SenderIdentity:    authIdentity,
		SenderDisplayName: req.SenderDisplayName,
		Body:              req.Body,
		Format:            req.Format,
		ReplyToID:         req.ReplyToID,
		AttachmentIDs:     req.AttachmentIDs,
		MentionIdentities: req.MentionIdentities,
		MentionAll:        req.MentionAll,
	})
	if err != nil {
		s.writeMessageError(w, err, "create channel message")
		return
	}

	if !dup {
		if len(msg.AttachmentIDs) > 0 {
			if err := s.attachments.BindMessage(r.Context(), attachments.BindRequest{
				AttachmentIDs:    msg.AttachmentIDs,
				UploaderIdentity: authIdentity,
				Scope:            attachments.ScopeChannel,
				ChannelID:        ch.ID,
				MessageID:        msg.ID,
			}); err != nil {
				s.logger.Warn("failed to bind channel message attachments", "message_id", msg.ID, "error", err)
			}
		}
		s.publicEvents.PublishMessageCreated(msg, ch.RoomName())
		var senderProfile ReaderProfile
		var hasSenderProfile bool
		prev, prevErr := s.messages.GetReadCursor(authIdentity, ch.ID)
		if cur, curErr := s.messages.SetReadCursor(authIdentity, ch.ID, msg.ID); curErr != nil {
			s.logger.Warn("failed to auto-advance sender channel read cursor", "channel_id", ch.ID, "message_id", msg.ID, "error", curErr)
		} else if prevErr != nil || prev.LastReadMessageID == "" || cur.LastReadSeq > prev.LastReadSeq {
			senderProfile = s.resolveReaderProfile(r.Context(), authIdentity, nil)
			hasSenderProfile = true
			applyReaderProfileToCursor(&cur, senderProfile)
			s.publicEvents.PublishChannelReadCursorUpdated(cur, ch.RoomName())
		}
		if s.typing.clearChannelTyping(ch.ID, authIdentity) {
			if !hasSenderProfile {
				senderProfile = s.resolveReaderProfile(r.Context(), authIdentity, nil)
			}
			s.publicEvents.PublishChannelTypingUpdated(ch.ID, ch.RoomName(), authIdentity, false, nil, senderProfile)
		}
		s.eventLog.Record("message_created", ch.ID, map[string]any{
			"message_id":      msg.ID,
			"channel_id":      ch.ID,
			"scope":           string(msg.Scope),
			"sender_identity": msg.SenderIdentity,
			"format":          string(msg.Format),
			"source":          "http",
		})
		writeJSON(w, http.StatusCreated, messageMutationResponse{Message: msg, Deduplicated: false})
		return
	}
	writeJSON(w, http.StatusOK, messageMutationResponse{Message: msg, Deduplicated: true})
}

func (s *Server) handleCreateTreeBroadcastMessage(w http.ResponseWriter, r *http.Request) {
	rootID := strings.TrimSpace(r.PathValue("id"))
	root, err := s.channels.Get(rootID)
	if err != nil {
		if errors.Is(err, channel.ErrNotFound) {
			writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
			return
		}
		s.logger.Error("lookup channel failed", "channel_id", rootID, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to look up channel")
		return
	}

	authIdentity, tokenRoom, ok := s.authenticateJoinTokenWithRoom(w, r)
	if !ok {
		return
	}

	var req createMessageRequest
	if err := decodeJSONLimit(w, r, &req, maxJSONBodyBytes); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if !verifyClaimedSenderMatches(w, authIdentity, req.SenderIdentity) {
		return
	}
	if !s.enforceMessageAccessPolicy(w, r, string(message.ScopeTree), rootID, authIdentity) {
		return
	}
	viewer := s.newChannelViewer(r, authIdentity, tokenRoom)
	if !s.requireChannelContentAccess(w, r, viewer, root, true) {
		return
	}
	allChannels := s.channels.List()
	targets, roomsByID := collectChannelSubtree(allChannels, rootID)
	targets, err = s.accessibleBroadcastTargets(r.Context(), viewer, rootID, targets)
	if err != nil {
		s.logger.Error("tree broadcast access check failed", "root_channel_id", rootID, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to evaluate channel access")
		return
	}
	encPolicy := subtreeAttachmentEncryptionPolicy(allChannels, targets)
	if !s.validateMessageAttachments(w, r.Context(), req.AttachmentIDs, authIdentity, attachments.ScopeTree, rootID, "", encPolicy) {
		return
	}
	if len(targets) > message.MaxTreeBroadcastChannels {
		writeError(w, http.StatusRequestEntityTooLarge, "tree_too_large", "target channel subtree exceeds broadcast limit")
		return
	}
	if req.MentionAll && !s.checkMentionAllRateLimit(w, r, string(message.ScopeTree), authIdentity) {
		return
	}

	msgs, dup, err := s.messages.CreateTreeBroadcast(message.TreeBroadcastInput{
		ClientMsgID:       req.ClientMsgID,
		RootChannelID:     rootID,
		TargetChannelIDs:  targets,
		SenderIdentity:    authIdentity,
		SenderDisplayName: req.SenderDisplayName,
		Body:              req.Body,
		Format:            req.Format,
		ReplyToID:         req.ReplyToID,
		AttachmentIDs:     req.AttachmentIDs,
		MentionIdentities: req.MentionIdentities,
		MentionAll:        req.MentionAll,
	})
	if err != nil {
		s.writeMessageError(w, err, "broadcast tree message")
		return
	}

	if !dup {
		if len(req.AttachmentIDs) > 0 && len(msgs) > 0 {
			if err := s.attachments.BindMessage(r.Context(), attachments.BindRequest{
				AttachmentIDs:    msgs[0].AttachmentIDs,
				UploaderIdentity: authIdentity,
				Scope:            attachments.ScopeTree,
				ChannelID:        rootID,
				MessageID:        msgs[0].ID,
			}); err != nil {
				s.logger.Warn("failed to bind tree broadcast attachments", "root_channel_id", rootID, "error", err)
			}
		}
		for _, m := range msgs {
			s.publicEvents.PublishMessageCreated(m, roomsByID[m.ChannelID])
		}
		s.eventLog.Record("message_created", rootID, map[string]any{
			"root_channel_id": rootID,
			"scope":           string(message.ScopeTree),
			"channel_count":   len(msgs),
			"sender_identity": authIdentity,
			"source":          "http",
		})
		writeJSON(w, http.StatusCreated, treeBroadcastResponse{
			RootChannelID: rootID,
			ChannelIDs:    targets,
			Messages:      msgs,
			Count:         len(msgs),
			Deduplicated:  false,
		})
		return
	}
	writeJSON(w, http.StatusOK, treeBroadcastResponse{
		RootChannelID: rootID,
		ChannelIDs:    targets,
		Messages:      msgs,
		Count:         len(msgs),
		Deduplicated:  true,
	})
}

func (s *Server) handleListDirectConversations(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	authIdentity, ok := s.authenticateDirectMessageCaller(w, r)
	if !ok {
		return
	}
	if !verifyDirectMessageAccess(w, r, authIdentity, "", "") {
		return
	}
	if !s.enforceMessageAccessPolicy(w, r, string(message.ScopeDirect), "direct", authIdentity) {
		return
	}

	opts, err := parseMessageListOptions(r)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_limit", "limit must be an integer between 1 and 100")
		return
	}

	convs, err := s.messages.ListDirectConversations(authIdentity, opts.Limit)
	if err != nil {
		s.writeMessageError(w, err, "list direct conversations")
		return
	}
	if convs == nil {
		convs = []message.DirectConversation{}
	} else {
		convs = s.enrichDirectConversations(r.Context(), convs)
	}
	writeJSON(w, http.StatusOK, directConversationListResponse{Conversations: convs})
}

func (s *Server) handleListDirectMessages(w http.ResponseWriter, r *http.Request) {
	peerIdentity := strings.TrimSpace(r.PathValue("identity"))
	if peerIdentity == "" {
		writeError(w, http.StatusBadRequest, "invalid_identity", "peer identity is required")
		return
	}
	authIdentity, ok := s.authenticateDirectMessageCaller(w, r)
	if !ok {
		return
	}
	if !verifyDirectMessageAccess(w, r, authIdentity, peerIdentity, "") {
		return
	}
	if !s.enforceMessageAccessPolicy(w, r, string(message.ScopeDirect), "direct", authIdentity) {
		return
	}

	opts, err := parseMessageListOptions(r)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_limit", "limit must be an integer between 1 and 100")
		return
	}

	w.Header().Set("Cache-Control", "no-store")
	res, err := s.messages.ListDirectMessages(authIdentity, peerIdentity, opts)
	if err != nil {
		s.writeMessageError(w, err, "list direct messages")
		return
	}
	if err := s.attachReactions(res.Messages, authIdentity); err != nil {
		s.writeMessageError(w, err, "load direct message reactions")
		return
	}
	resp := directMessageListResponse{
		Messages:   res.Messages,
		NextCursor: res.NextCursor,
		HasMore:    res.HasMore,
	}
	if selfCur, err := s.messages.GetDirectReadCursor(authIdentity, peerIdentity); err == nil {
		resp.SelfCursor = &selfCur
	}
	if peerCur, err := s.messages.GetDirectReadCursor(peerIdentity, authIdentity); err == nil {
		resp.PeerCursor = s.buildPeerReadReceipt(r.Context(), peerCur)
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleSearchDirectMessages(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	peerIdentity := strings.TrimSpace(r.PathValue("identity"))
	if peerIdentity == "" {
		writeError(w, http.StatusBadRequest, "invalid_identity", "peer identity is required")
		return
	}
	authIdentity, ok := s.authenticateDirectMessageCaller(w, r)
	if !ok {
		return
	}
	if !verifyDirectMessageSearchAccess(w, r, authIdentity, peerIdentity) {
		return
	}
	if !s.enforceMessageAccessPolicy(w, r, string(message.ScopeDirect), "direct", authIdentity) {
		return
	}

	opts, errCode, errMsg := s.parseMessageSearchOptions(r)
	if errCode != "" {
		writeError(w, http.StatusBadRequest, errCode, errMsg)
		return
	}

	// Never log, emit metrics, or record audit entries containing search text,
	// DM content, or peer identities.
	res, err := s.messages.SearchDirectMessages(authIdentity, peerIdentity, opts)
	if err != nil {
		s.writeMessageError(w, err, "search direct messages")
		return
	}
	if err := s.attachReactions(res.Messages, authIdentity); err != nil {
		s.writeMessageError(w, err, "load direct message reactions")
		return
	}

	writeJSON(w, http.StatusOK, directMessageListResponse{
		Messages:   res.Messages,
		NextCursor: res.NextCursor,
		HasMore:    res.HasMore,
	})
}

func (s *Server) handleCreateDirectMessage(w http.ResponseWriter, r *http.Request) {
	peerIdentity := strings.TrimSpace(r.PathValue("identity"))
	if peerIdentity == "" {
		writeError(w, http.StatusBadRequest, "invalid_identity", "recipient identity is required")
		return
	}
	authIdentity, ok := s.authenticateDirectMessageCaller(w, r)
	if !ok {
		return
	}

	var req createMessageRequest
	if err := decodeJSONLimit(w, r, &req, maxJSONBodyBytes); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if !verifyDirectMessageAccess(w, r, authIdentity, peerIdentity, req.SenderIdentity) {
		return
	}
	if req.MentionAll {
		writeError(w, http.StatusBadRequest, "invalid_message", "mention_all is not allowed on direct messages")
		return
	}
	if !s.enforceMessageAccessPolicy(w, r, string(message.ScopeDirect), "direct", authIdentity) {
		return
	}
	if !s.validateMessageAttachments(w, r.Context(), req.AttachmentIDs, authIdentity, attachments.ScopeDirect, "", peerIdentity, attachmentEncryptionPolicy{}) {
		return
	}

	w.Header().Set("Cache-Control", "no-store")
	msg, dup, err := s.messages.Create(message.CreateInput{
		ClientMsgID:       req.ClientMsgID,
		Scope:             message.ScopeDirect,
		SenderIdentity:    authIdentity,
		SenderDisplayName: req.SenderDisplayName,
		RecipientIdentity: peerIdentity,
		Body:              req.Body,
		Format:            req.Format,
		ReplyToID:         req.ReplyToID,
		AttachmentIDs:     req.AttachmentIDs,
		MentionIdentities: req.MentionIdentities,
		MentionAll:        req.MentionAll,
	})
	if err != nil {
		s.writeMessageError(w, err, "create direct message")
		return
	}

	// Never publish direct message content or private metadata to public SSE or logs.
	if !dup {
		if len(msg.AttachmentIDs) > 0 {
			if err := s.attachments.BindMessage(r.Context(), attachments.BindRequest{
				AttachmentIDs:     msg.AttachmentIDs,
				UploaderIdentity:  authIdentity,
				Scope:             attachments.ScopeDirect,
				RecipientIdentity: peerIdentity,
				MessageID:         msg.ID,
			}); err != nil {
				s.logger.Warn("failed to bind direct message attachments", "message_id", msg.ID, "error", err)
			}
		}
		// Strictly private SSE fan-out (ephemeral direct_message_created + best-effort
		// sender DM cursor auto-advance); never log DM message IDs, previews, peer
		// identities, or errors to eventLog, auditStore, or slog.
		s.publicEvents.PublishDirectMessageCreated(msg)
		var senderProfile ReaderProfile
		var hasSenderProfile bool
		if selfCur, advanced, curErr := s.messages.SetDirectReadCursor(authIdentity, peerIdentity, msg.ID); curErr == nil && advanced {
			senderProfile = s.resolveReaderProfile(r.Context(), authIdentity, nil)
			hasSenderProfile = true
			s.publicEvents.PublishDirectReadCursorUpdatedWithProfile(authIdentity, peerIdentity, selfCur, senderProfile)
		}
		if s.typing.clearDirectTyping(authIdentity, peerIdentity) {
			if !hasSenderProfile {
				senderProfile = s.resolveReaderProfile(r.Context(), authIdentity, nil)
			}
			s.publicEvents.PublishDirectTypingUpdated(authIdentity, peerIdentity, false, nil, senderProfile)
		}
		writeJSON(w, http.StatusCreated, messageMutationResponse{Message: msg, Deduplicated: false})
		return
	}
	writeJSON(w, http.StatusOK, messageMutationResponse{Message: msg, Deduplicated: true})
}

func (s *Server) cleanupUnreferencedAttachments(ctx context.Context, attachmentIDs []string, scope message.Scope) {
	if s.attachments == nil || len(attachmentIDs) == 0 {
		return
	}
	for _, attID := range attachmentIDs {
		referenced, err := s.messages.HasAttachmentReference(attID)
		if err != nil {
			if scope != message.ScopeDirect {
				s.logger.Warn("failed to check attachment reference on message delete", "attachment_id", attID, "error", err)
			}
			continue
		}
		if referenced {
			continue
		}
		if err := s.attachments.Delete(ctx, attID); err != nil && !errors.Is(err, attachments.ErrNotFound) {
			if scope != message.ScopeDirect {
				s.logger.Warn("failed to delete unreferenced attachment on message delete", "attachment_id", attID, "error", err)
			}
		}
	}
}

func (s *Server) handleUpdateChannelMessage(w http.ResponseWriter, r *http.Request) {
	channelID := strings.TrimSpace(r.PathValue("id"))
	messageID := strings.TrimSpace(r.PathValue("messageId"))
	ch, err := s.channels.Get(channelID)
	if err != nil {
		if errors.Is(err, channel.ErrNotFound) {
			writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
			return
		}
		s.logger.Error("lookup channel failed", "channel_id", channelID, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to look up channel")
		return
	}

	authIdentity, tokenRoom, ok := s.authenticateJoinTokenWithRoom(w, r)
	if !ok {
		return
	}
	if !s.enforceMessageAccessPolicy(w, r, string(message.ScopeChannel), ch.ID, authIdentity) {
		return
	}
	if !s.requireChannelContentAccess(w, r, s.newChannelViewer(r, authIdentity, tokenRoom), ch, true) {
		return
	}

	existing, err := s.messages.Get(messageID)
	if err != nil {
		s.writeMessageError(w, err, "get channel message")
		return
	}
	if (existing.Scope != message.ScopeChannel && existing.Scope != message.ScopeTree) || existing.ChannelID != ch.ID {
		writeError(w, http.StatusNotFound, "message_not_found", "message not found in channel")
		return
	}
	// Editing is strictly author-only; manage_messages never grants edit access.
	if existing.SenderIdentity != authIdentity {
		writeError(w, http.StatusForbidden, "forbidden", "only the message author may edit this message")
		return
	}

	var req updateMessageRequest
	if err := decodeJSONLimit(w, r, &req, maxJSONBodyBytes); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if existing.DeletedAt != nil {
		writeError(w, http.StatusConflict, "message_deleted", message.ErrMessageDeleted.Error())
		return
	}
	if req.MentionAll != nil && *req.MentionAll && !existing.MentionAll && !s.checkMentionAllRateLimit(w, r, string(existing.Scope), authIdentity) {
		return
	}

	updated, err := s.messages.Update(message.UpdateInput{
		ID:                messageID,
		Scope:             message.ScopeChannel,
		ChannelID:         ch.ID,
		Body:              req.Body,
		Format:            req.Format,
		MentionIdentities: req.MentionIdentities,
		MentionAll:        req.MentionAll,
	})
	if err != nil {
		s.writeMessageError(w, err, "update channel message")
		return
	}

	s.publicEvents.PublishMessageUpdated(updated, ch.RoomName())
	s.eventLog.Record("message_updated", ch.ID, map[string]any{
		"message_id":      updated.ID,
		"channel_id":      ch.ID,
		"scope":           string(updated.Scope),
		"sender_identity": updated.SenderIdentity,
		"format":          string(updated.Format),
		"source":          "http",
	})
	if rxs, rxErr := s.messages.GetReactionsBatch([]string{updated.ID}, authIdentity); rxErr == nil {
		updated.Reactions = rxs[updated.ID]
	}
	writeJSON(w, http.StatusOK, messageMutationResponse{Message: updated, Deduplicated: false})
}

func (s *Server) handleDeleteChannelMessage(w http.ResponseWriter, r *http.Request) {
	channelID := strings.TrimSpace(r.PathValue("id"))
	messageID := strings.TrimSpace(r.PathValue("messageId"))
	ch, err := s.channels.Get(channelID)
	if err != nil {
		if errors.Is(err, channel.ErrNotFound) {
			writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
			return
		}
		s.logger.Error("lookup channel failed", "channel_id", channelID, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to look up channel")
		return
	}

	authIdentity, tokenRoom, ok := s.authenticateJoinTokenWithRoom(w, r)
	if !ok {
		return
	}
	if !s.enforceMessageAccessPolicy(w, r, string(message.ScopeChannel), ch.ID, authIdentity) {
		return
	}
	if !s.requireChannelContentAccess(w, r, s.newChannelViewer(r, authIdentity, tokenRoom), ch, false) {
		return
	}

	existing, err := s.messages.Get(messageID)
	if err != nil {
		s.writeMessageError(w, err, "get channel message")
		return
	}
	if (existing.Scope != message.ScopeChannel && existing.Scope != message.ScopeTree) || existing.ChannelID != ch.ID {
		writeError(w, http.StatusNotFound, "message_not_found", "message not found in channel")
		return
	}

	if existing.SenderIdentity != authIdentity {
		if _, deactivated := s.resolveRBACSubject(r.Context(), authIdentity, nil, false); deactivated {
			writeError(w, http.StatusForbidden, "user_deactivated", "user account is deactivated")
			return
		}
		perms, err := s.evaluateChannelPermissions(r.Context(), ch.ID, acl.Subject{Identity: authIdentity})
		if err != nil {
			s.logger.Error("channel ACL evaluation failed for message delete", "channel_id", ch.ID, "error", err)
			writeError(w, http.StatusInternalServerError, "internal_error", "failed to evaluate channel ACL")
			return
		}
		if !perms.ManageMessages {
			writeError(w, http.StatusForbidden, "forbidden", "manage_messages permission is required to delete another user's message")
			return
		}
	}

	res, err := s.messages.Delete(message.DeleteInput{
		ID:        messageID,
		Scope:     message.ScopeChannel,
		ChannelID: ch.ID,
	})
	if err != nil {
		s.writeMessageError(w, err, "delete channel message")
		return
	}

	if !res.AlreadyDeleted {
		s.cleanupUnreferencedAttachments(r.Context(), res.ClearedAttachmentIDs, res.Message.Scope)
		s.publicEvents.PublishMessageDeleted(res.Message, ch.RoomName())
		s.eventLog.Record("message_deleted", ch.ID, map[string]any{
			"message_id":      res.Message.ID,
			"channel_id":      ch.ID,
			"scope":           string(res.Message.Scope),
			"sender_identity": res.Message.SenderIdentity,
			"deleted_by":      authIdentity,
			"source":          "http",
		})
	}
	writeJSON(w, http.StatusOK, messageDeleteResponse{
		Message:        res.Message,
		Deleted:        true,
		AlreadyDeleted: res.AlreadyDeleted,
	})
}

func (s *Server) handleUpdateDirectMessage(w http.ResponseWriter, r *http.Request) {
	peerIdentity := strings.TrimSpace(r.PathValue("identity"))
	messageID := strings.TrimSpace(r.PathValue("messageId"))
	if peerIdentity == "" {
		writeError(w, http.StatusBadRequest, "invalid_identity", "peer identity is required")
		return
	}
	authIdentity, ok := s.authenticateDirectMessageCaller(w, r)
	if !ok {
		return
	}
	if !verifyDirectMessageAccess(w, r, authIdentity, peerIdentity, "") {
		return
	}
	if !s.enforceMessageAccessPolicy(w, r, string(message.ScopeDirect), "direct", authIdentity) {
		return
	}

	w.Header().Set("Cache-Control", "no-store")
	existing, err := s.messages.Get(messageID)
	if err != nil {
		s.writeMessageError(w, err, "get direct message")
		return
	}
	if existing.Scope != message.ScopeDirect ||
		(existing.SenderIdentity != authIdentity || existing.RecipientIdentity != peerIdentity) &&
			(existing.SenderIdentity != peerIdentity || existing.RecipientIdentity != authIdentity) {
		writeError(w, http.StatusNotFound, "message_not_found", "direct message not found in conversation")
		return
	}
	if existing.SenderIdentity != authIdentity {
		writeError(w, http.StatusForbidden, "forbidden", "only the message author may edit this direct message")
		return
	}

	var req updateMessageRequest
	if err := decodeJSONLimit(w, r, &req, maxJSONBodyBytes); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if req.MentionAll != nil && *req.MentionAll {
		writeError(w, http.StatusBadRequest, "invalid_message", "mention_all is not allowed on direct messages")
		return
	}
	if existing.DeletedAt != nil {
		writeError(w, http.StatusConflict, "message_deleted", message.ErrMessageDeleted.Error())
		return
	}

	updated, err := s.messages.Update(message.UpdateInput{
		ID:                messageID,
		Scope:             message.ScopeDirect,
		IdentityA:         authIdentity,
		IdentityB:         peerIdentity,
		Body:              req.Body,
		Format:            req.Format,
		MentionIdentities: req.MentionIdentities,
		MentionAll:        req.MentionAll,
	})
	if err != nil {
		s.writeMessageError(w, err, "update direct message")
		return
	}

	// Strictly private SSE fan-out; never log DM content or metadata.
	s.publicEvents.PublishDirectMessageUpdated(updated)
	if rxs, rxErr := s.messages.GetReactionsBatch([]string{updated.ID}, authIdentity); rxErr == nil {
		updated.Reactions = rxs[updated.ID]
	}
	writeJSON(w, http.StatusOK, messageMutationResponse{Message: updated, Deduplicated: false})
}

func (s *Server) handleDeleteDirectMessage(w http.ResponseWriter, r *http.Request) {
	peerIdentity := strings.TrimSpace(r.PathValue("identity"))
	messageID := strings.TrimSpace(r.PathValue("messageId"))
	if peerIdentity == "" {
		writeError(w, http.StatusBadRequest, "invalid_identity", "peer identity is required")
		return
	}
	authIdentity, ok := s.authenticateDirectMessageCaller(w, r)
	if !ok {
		return
	}
	if !verifyDirectMessageAccess(w, r, authIdentity, peerIdentity, "") {
		return
	}
	if !s.enforceMessageAccessPolicy(w, r, string(message.ScopeDirect), "direct", authIdentity) {
		return
	}

	w.Header().Set("Cache-Control", "no-store")
	existing, err := s.messages.Get(messageID)
	if err != nil {
		s.writeMessageError(w, err, "get direct message")
		return
	}
	if existing.Scope != message.ScopeDirect ||
		(existing.SenderIdentity != authIdentity || existing.RecipientIdentity != peerIdentity) &&
			(existing.SenderIdentity != peerIdentity || existing.RecipientIdentity != authIdentity) {
		writeError(w, http.StatusNotFound, "message_not_found", "direct message not found in conversation")
		return
	}
	// manage_messages NEVER applies to direct messages.
	if existing.SenderIdentity != authIdentity {
		writeError(w, http.StatusForbidden, "forbidden", "only the message author may delete this direct message")
		return
	}

	res, err := s.messages.Delete(message.DeleteInput{
		ID:        messageID,
		Scope:     message.ScopeDirect,
		IdentityA: authIdentity,
		IdentityB: peerIdentity,
	})
	if err != nil {
		s.writeMessageError(w, err, "delete direct message")
		return
	}

	if !res.AlreadyDeleted {
		s.cleanupUnreferencedAttachments(r.Context(), res.ClearedAttachmentIDs, message.ScopeDirect)
		// Strictly private SSE fan-out; never log DM content or metadata.
		s.publicEvents.PublishDirectMessageDeleted(res.Message)
	}
	writeJSON(w, http.StatusOK, messageDeleteResponse{
		Message:        res.Message,
		Deleted:        true,
		AlreadyDeleted: res.AlreadyDeleted,
	})
}

func (s *Server) handleAddChannelReaction(w http.ResponseWriter, r *http.Request) {
	s.handleChannelReaction(w, r, true)
}

func (s *Server) handleRemoveChannelReaction(w http.ResponseWriter, r *http.Request) {
	s.handleChannelReaction(w, r, false)
}

func (s *Server) handleChannelReaction(w http.ResponseWriter, r *http.Request, add bool) {
	channelID := strings.TrimSpace(r.PathValue("id"))
	messageID := strings.TrimSpace(r.PathValue("messageId"))
	ch, err := s.channels.Get(channelID)
	if err != nil {
		if errors.Is(err, channel.ErrNotFound) {
			writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
			return
		}
		s.logger.Error("lookup channel failed", "channel_id", channelID, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to look up channel")
		return
	}

	authIdentity, tokenRoom, ok := s.authenticateJoinTokenWithRoom(w, r)
	if !ok {
		return
	}
	if !s.enforceMessageAccessPolicy(w, r, string(message.ScopeChannel), ch.ID, authIdentity) {
		return
	}
	if !s.requireChannelContentAccess(w, r, s.newChannelViewer(r, authIdentity, tokenRoom), ch, true) {
		return
	}

	emoji, err := extractReactionEmojiParam(r)
	if err != nil {
		s.writeMessageError(w, err, "validate reaction emoji")
		return
	}

	in := message.ReactionInput{
		MessageID: messageID,
		Scope:     message.ScopeChannel,
		ChannelID: ch.ID,
		Identity:  authIdentity,
		Emoji:     emoji,
	}
	var (
		res    message.ReactionResult
		action string
	)
	if add {
		action = "added"
		res, err = s.messages.AddReaction(in)
	} else {
		action = "removed"
		res, err = s.messages.RemoveReaction(in)
	}
	if err != nil {
		s.writeMessageError(w, err, "update channel reaction")
		return
	}

	if res.Changed {
		s.publicEvents.PublishChannelMessageReactionsUpdated(res.Message, ch.RoomName(), res.Emoji, res.Count, authIdentity, action)
		s.eventLog.Record("message_reactions_updated", ch.ID, map[string]any{
			"message_id": res.Message.ID,
			"channel_id": ch.ID,
			"scope":      "channel",
			"emoji":      res.Emoji,
			"count":      res.Count,
			"actor":      authIdentity,
			"action":     action,
			"source":     "http",
		})
	}

	byMsg, err := s.messages.GetReactionsBatch([]string{res.Message.ID}, authIdentity)
	if err != nil {
		s.writeMessageError(w, err, "load channel message reactions")
		return
	}
	reactions := byMsg[res.Message.ID]
	if reactions == nil {
		reactions = []message.ReactionSummary{}
	}
	writeJSON(w, http.StatusOK, messageReactionResponse{
		MessageID: res.Message.ID,
		Scope:     message.ScopeChannel,
		ChannelID: ch.ID,
		Emoji:     res.Emoji,
		Count:     res.Count,
		Action:    action,
		Changed:   res.Changed,
		Reactions: reactions,
	})
}

func (s *Server) handleAddDirectReaction(w http.ResponseWriter, r *http.Request) {
	s.handleDirectReaction(w, r, true)
}

func (s *Server) handleRemoveDirectReaction(w http.ResponseWriter, r *http.Request) {
	s.handleDirectReaction(w, r, false)
}

func (s *Server) handleDirectReaction(w http.ResponseWriter, r *http.Request, add bool) {
	w.Header().Set("Cache-Control", "no-store")
	peerIdentity := strings.TrimSpace(r.PathValue("identity"))
	messageID := strings.TrimSpace(r.PathValue("messageId"))
	if peerIdentity == "" {
		writeError(w, http.StatusBadRequest, "invalid_identity", "peer identity is required")
		return
	}
	authIdentity, ok := s.authenticateDirectMessageCaller(w, r)
	if !ok {
		return
	}
	if !verifyDirectMessageAccess(w, r, authIdentity, peerIdentity, "") {
		return
	}
	if !s.enforceMessageAccessPolicy(w, r, string(message.ScopeDirect), "direct", authIdentity) {
		return
	}

	emoji, err := extractReactionEmojiParam(r)
	if err != nil {
		s.writeMessageError(w, err, "validate reaction emoji")
		return
	}

	in := message.ReactionInput{
		MessageID: messageID,
		Scope:     message.ScopeDirect,
		IdentityA: authIdentity,
		IdentityB: peerIdentity,
		Identity:  authIdentity,
		Emoji:     emoji,
	}
	var (
		res    message.ReactionResult
		action string
	)
	if add {
		action = "added"
		res, err = s.messages.AddReaction(in)
	} else {
		action = "removed"
		res, err = s.messages.RemoveReaction(in)
	}
	if err != nil {
		s.writeMessageError(w, err, "update direct reaction")
		return
	}

	// Strictly private SSE fan-out; never log DM metadata, emoji, or participant IDs.
	if res.Changed {
		s.publicEvents.PublishDirectMessageReactionsUpdated(res.Message, res.Emoji, res.Count, authIdentity, action)
	}

	byMsg, err := s.messages.GetReactionsBatch([]string{res.Message.ID}, authIdentity)
	if err != nil {
		s.writeMessageError(w, err, "load direct message reactions")
		return
	}
	reactions := byMsg[res.Message.ID]
	if reactions == nil {
		reactions = []message.ReactionSummary{}
	}
	writeJSON(w, http.StatusOK, messageReactionResponse{
		MessageID: res.Message.ID,
		Scope:     message.ScopeDirect,
		Emoji:     res.Emoji,
		Count:     res.Count,
		Action:    action,
		Changed:   res.Changed,
		Reactions: reactions,
	})
}

func (s *Server) handleGetReadCursor(w http.ResponseWriter, r *http.Request) {
	channelID := strings.TrimSpace(r.PathValue("id"))
	ch, err := s.channels.Get(channelID)
	if err != nil {
		if errors.Is(err, channel.ErrNotFound) {
			writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
			return
		}
		s.logger.Error("lookup channel failed", "channel_id", channelID, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to look up channel")
		return
	}
	authIdentity, tokenRoom, ok := s.authenticateJoinTokenWithRoom(w, r)
	if !ok {
		return
	}
	if !verifyClaimedSenderMatches(w, authIdentity, r.URL.Query().Get("identity"), r.Header.Get("X-Mumbo-Identity")) {
		return
	}
	if !s.enforceMessageAccessPolicy(w, r, "read_cursor", channelID, authIdentity) {
		return
	}
	if !s.requireChannelContentAccess(w, r, s.newChannelViewer(r, authIdentity, tokenRoom), ch, false) {
		return
	}
	cur, err := s.messages.GetReadCursor(authIdentity, channelID)
	if err != nil {
		s.writeMessageError(w, err, "get read cursor")
		return
	}
	cur = s.enrichReadCursor(r.Context(), cur)
	writeJSON(w, http.StatusOK, cur)
}

func (s *Server) handleSetReadCursor(w http.ResponseWriter, r *http.Request) {
	channelID := strings.TrimSpace(r.PathValue("id"))
	ch, err := s.channels.Get(channelID)
	if err != nil {
		if errors.Is(err, channel.ErrNotFound) {
			writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
			return
		}
		s.logger.Error("lookup channel failed", "channel_id", channelID, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to look up channel")
		return
	}
	authIdentity, tokenRoom, ok := s.authenticateJoinTokenWithRoom(w, r)
	if !ok {
		return
	}

	var req setReadCursorRequest
	if err := decodeJSONLimit(w, r, &req, maxJSONBodyBytes); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if !verifyClaimedSenderMatches(w, authIdentity, req.Identity) {
		return
	}
	if !s.enforceMessageAccessPolicy(w, r, "read_cursor", channelID, authIdentity) {
		return
	}
	if !s.requireChannelContentAccess(w, r, s.newChannelViewer(r, authIdentity, tokenRoom), ch, false) {
		return
	}

	prev, prevErr := s.messages.GetReadCursor(authIdentity, channelID)
	cur, err := s.messages.SetReadCursor(authIdentity, channelID, req.LastReadMessageID)
	if err != nil {
		s.writeMessageError(w, err, "set read cursor")
		return
	}
	cur = s.enrichReadCursor(r.Context(), cur)
	if prevErr != nil || prev.LastReadMessageID == "" || cur.LastReadSeq > prev.LastReadSeq {
		s.publicEvents.PublishChannelReadCursorUpdated(cur, ch.RoomName())
	}
	writeJSON(w, http.StatusOK, cur)
}

func (s *Server) handleListChannelReadCursors(w http.ResponseWriter, r *http.Request) {
	channelID := strings.TrimSpace(r.PathValue("id"))
	ch, err := s.channels.Get(channelID)
	if err != nil {
		if errors.Is(err, channel.ErrNotFound) {
			writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
			return
		}
		s.logger.Error("lookup channel failed", "channel_id", channelID, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to look up channel")
		return
	}
	authIdentity, tokenRoom, ok := s.authenticateJoinTokenWithRoom(w, r)
	if !ok {
		return
	}
	if !verifyClaimedSenderMatches(w, authIdentity, r.URL.Query().Get("identity"), r.Header.Get("X-Mumbo-Identity")) {
		return
	}
	if !s.enforceMessageAccessPolicy(w, r, "read_cursor", channelID, authIdentity) {
		return
	}
	if !s.requireChannelContentAccess(w, r, s.newChannelViewer(r, authIdentity, tokenRoom), ch, false) {
		return
	}
	cursors, err := s.messages.ListChannelReadCursors(channelID)
	if err != nil {
		s.writeMessageError(w, err, "list channel read cursors")
		return
	}
	if cursors == nil {
		cursors = []message.ReadCursor{}
	} else {
		cursors = s.enrichReadCursors(r.Context(), cursors)
	}
	writeJSON(w, http.StatusOK, channelReadCursorsResponse{
		ChannelID:    channelID,
		ReadCursors:  cursors,
		TotalReaders: len(cursors),
	})
}

func (s *Server) handleGetDirectReadCursor(w http.ResponseWriter, r *http.Request) {
	peerIdentity := strings.TrimSpace(r.PathValue("identity"))
	if peerIdentity == "" {
		writeError(w, http.StatusBadRequest, "invalid_identity", "peer identity is required")
		return
	}
	authIdentity, ok := s.authenticateDirectMessageCaller(w, r)
	if !ok {
		return
	}
	if !verifyDirectMessageAccess(w, r, authIdentity, peerIdentity, "") {
		return
	}
	if !s.enforceMessageAccessPolicy(w, r, string(message.ScopeDirect), "direct", authIdentity) {
		return
	}

	w.Header().Set("Cache-Control", "no-store")
	selfCur, err := s.messages.GetDirectReadCursor(authIdentity, peerIdentity)
	if err != nil {
		s.writeMessageError(w, err, "get direct read cursor")
		return
	}
	peerCur, err := s.messages.GetDirectReadCursor(peerIdentity, authIdentity)
	if err != nil {
		s.writeMessageError(w, err, "get peer direct read cursor")
		return
	}
	writeJSON(w, http.StatusOK, directReadCursorResponse{
		PeerIdentity: peerIdentity,
		SelfCursor:   selfCur,
		PeerCursor:   s.buildPeerReadReceipt(r.Context(), peerCur),
	})
}

func (s *Server) handleSetDirectReadCursor(w http.ResponseWriter, r *http.Request) {
	peerIdentity := strings.TrimSpace(r.PathValue("identity"))
	if peerIdentity == "" {
		writeError(w, http.StatusBadRequest, "invalid_identity", "peer identity is required")
		return
	}
	authIdentity, ok := s.authenticateDirectMessageCaller(w, r)
	if !ok {
		return
	}

	var req setReadCursorRequest
	if err := decodeJSONLimit(w, r, &req, maxJSONBodyBytes); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if !verifyDirectMessageAccess(w, r, authIdentity, peerIdentity, req.Identity) {
		return
	}
	if !s.enforceMessageAccessPolicy(w, r, string(message.ScopeDirect), "direct", authIdentity) {
		return
	}

	w.Header().Set("Cache-Control", "no-store")
	selfCur, advanced, err := s.messages.SetDirectReadCursor(authIdentity, peerIdentity, req.LastReadMessageID)
	if err != nil {
		s.writeMessageError(w, err, "set direct read cursor")
		return
	}
	peerCur, err := s.messages.GetDirectReadCursor(peerIdentity, authIdentity)
	if err != nil {
		s.writeMessageError(w, err, "get peer direct read cursor")
		return
	}
	// Strictly private SSE fan-out; never logged to eventLog, auditStore, or slog.
	if advanced {
		rp := s.resolveReaderProfile(r.Context(), authIdentity, nil)
		s.publicEvents.PublishDirectReadCursorUpdatedWithProfile(authIdentity, peerIdentity, selfCur, rp)
	}
	writeJSON(w, http.StatusOK, directReadCursorResponse{
		PeerIdentity: peerIdentity,
		SelfCursor:   selfCur,
		PeerCursor:   s.buildPeerReadReceipt(r.Context(), peerCur),
	})
}

func collectChannelSubtree(all []channel.Channel, rootID string) ([]string, map[string]string) {
	children := make(map[string][]channel.Channel)
	roomsByID := make(map[string]string, len(all))
	for _, ch := range all {
		roomsByID[ch.ID] = ch.RoomName()
		if ch.ParentID != nil && *ch.ParentID != "" {
			children[*ch.ParentID] = append(children[*ch.ParentID], ch)
		}
	}

	var ids []string
	visited := make(map[string]struct{})
	var walk func(id string)
	walk = func(id string) {
		if _, seen := visited[id]; seen {
			return
		}
		visited[id] = struct{}{}
		ids = append(ids, id)
		for _, child := range children[id] {
			walk(child.ID)
		}
	}
	walk(rootID)
	return ids, roomsByID
}

func subtreeAttachmentEncryptionPolicy(all []channel.Channel, targetIDs []string) attachmentEncryptionPolicy {
	byID := make(map[string]channel.Channel, len(all))
	for _, ch := range all {
		byID[ch.ID] = ch
	}
	var policy attachmentEncryptionPolicy
	for _, id := range targetIDs {
		ch, ok := byID[id]
		if !ok {
			continue
		}
		if ch.E2EEEnabled {
			policy.forbidPlaintext = true
		} else {
			policy.forbidEncrypted = true
		}
	}
	return policy
}
