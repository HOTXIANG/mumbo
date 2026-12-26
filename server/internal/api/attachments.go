package api

import (
	"context"
	"errors"
	"fmt"
	"io"
	"mime"
	"net/http"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/HOTXIANG/mumbo/server/internal/acl"
	"github.com/HOTXIANG/mumbo/server/internal/attachments"
	"github.com/HOTXIANG/mumbo/server/internal/channel"
	"github.com/HOTXIANG/mumbo/server/internal/livekit"
)

const multipartOverheadBytes = 256 << 10 // 256 KiB for multipart framing headers & small form fields

// WithAttachmentStore wires a pluggable attachments.Store (local disk, memory, or S3-compatible).
func WithAttachmentStore(store attachments.Store) Option {
	return func(s *Server) {
		s.attachments = store
	}
}

// WithAttachmentUploadRateLimiter overrides the per-IP sliding-window limiter for
// POST /api/v1/attachments. A non-positive limitPerMin disables limiting.
func WithAttachmentUploadRateLimiter(limitPerMin int, now func() time.Time) Option {
	return func(s *Server) {
		s.attachmentUploadLimiter = newClientRateLimiter(limitPerMin, defaultRateLimitWindow, now)
	}
}

type attachmentResponse struct {
	ID        string     `json:"id"`
	MIMEType  string     `json:"mime_type"`
	Width     int        `json:"width"`
	Height    int        `json:"height"`
	SizeBytes int64      `json:"size_bytes"`
	URL       string     `json:"url"`
	ThumbURL  string     `json:"thumb_url"`
	Encrypted bool       `json:"encrypted,omitempty"`
	CreatedAt time.Time  `json:"created_at"`
	ExpiresAt *time.Time `json:"expires_at,omitempty"`
}

type attachmentEncryptionPolicy struct {
	forbidPlaintext bool
	forbidEncrypted bool
}

func (s *Server) authenticateJoinTokenWithRoom(w http.ResponseWriter, r *http.Request) (string, string, bool) {
	rawHeader := strings.TrimSpace(r.Header.Get("Authorization"))
	if rawHeader == "" || !strings.HasPrefix(strings.ToLower(rawHeader), "bearer ") {
		writeError(w, http.StatusUnauthorized, "unauthorized", "valid bearer join token is required")
		return "", "", false
	}
	rawToken := strings.TrimSpace(rawHeader[len("bearer "):])
	if rawToken == "" {
		writeError(w, http.StatusUnauthorized, "unauthorized", "valid bearer join token is required")
		return "", "", false
	}
	verifier, ok := s.minter.(livekit.IdentityTokenVerifier)
	if !ok {
		writeError(w, http.StatusServiceUnavailable, "auth_unavailable", "token verifier is not configured")
		return "", "", false
	}
	identity, roomName, err := verifier.VerifyActiveJoinToken(rawToken)
	if err != nil {
		writeError(w, http.StatusUnauthorized, "unauthorized", "invalid or expired bearer join token")
		return "", "", false
	}
	return identity, roomName, true
}

func (s *Server) attachmentMaxBytes() int64 {
	if s.cfg.AttachmentMaxBytes > 0 {
		return s.cfg.AttachmentMaxBytes
	}
	return attachments.DefaultMaxBytes
}

func (s *Server) attachmentThumbMaxDim() int {
	if s.cfg.AttachmentThumbMaxDim > 0 {
		return s.cfg.AttachmentThumbMaxDim
	}
	return attachments.DefaultThumbMaxDimension
}

func (s *Server) handleUploadAttachment(w http.ResponseWriter, r *http.Request) {
	authIdentity, tokenRoom, ok := s.authenticateJoinTokenWithRoom(w, r)
	if !ok {
		return
	}
	if !s.enforceMessageAccessPolicy(w, r, "attachment_upload", "attachments", authIdentity) {
		return
	}

	maxBytes := s.attachmentMaxBytes()
	rawBytes, channelID, recipientIdentity, encrypted, err := readUploadedAttachment(w, r, maxBytes)
	if err != nil {
		var maxErr *http.MaxBytesError
		switch {
		case errors.As(err, &maxErr), errors.Is(err, attachments.ErrTooLarge):
			writeError(w, http.StatusRequestEntityTooLarge, "attachment_too_large", fmt.Sprintf("attachment exceeds maximum size of %d bytes", maxBytes))
		case errors.Is(err, attachments.ErrUnsupportedMediaType):
			writeError(w, http.StatusUnsupportedMediaType, "unsupported_media_type", err.Error())
		default:
			writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		}
		return
	}

	if channelID != "" && recipientIdentity != "" {
		writeError(w, http.StatusBadRequest, "invalid_request", "specify at most one of channel_id or recipient_identity")
		return
	}

	scope := attachments.ScopeUnbound
	if channelID != "" {
		ch, err := s.channels.Get(channelID)
		if err != nil {
			if errors.Is(err, channel.ErrNotFound) {
				writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
				return
			}
			s.logger.Error("lookup channel for attachment upload failed", "channel_id", channelID, "error", err)
			writeError(w, http.StatusInternalServerError, "internal_error", "failed to look up channel")
			return
		}
		if !s.checkChannelAttachmentAccess(w, r.Context(), ch, authIdentity, tokenRoom, true) {
			return
		}
		if ch.E2EEEnabled && !encrypted {
			writeError(w, http.StatusConflict, "e2ee_attachment_plaintext_forbidden", "plaintext attachments are forbidden on E2EE-enabled channels")
			return
		}
		if !ch.E2EEEnabled && encrypted {
			writeError(w, http.StatusConflict, "e2ee_not_enabled", "encrypted attachments are only supported on E2EE-enabled channels or direct messages")
			return
		}
		scope = attachments.ScopeChannel
	} else if recipientIdentity != "" {
		if !isValidIdentityString(recipientIdentity) {
			writeError(w, http.StatusBadRequest, "invalid_identity", "recipient_identity is invalid")
			return
		}
		scope = attachments.ScopeDirect
	} else if encrypted {
		writeError(w, http.StatusBadRequest, "invalid_request", "encrypted attachments require channel_id (E2EE channel) or recipient_identity")
		return
	}

	var processed attachments.ProcessedImage
	if encrypted {
		processed, err = attachments.ProcessEncryptedBlob(rawBytes, maxBytes)
		if err != nil {
			switch {
			case errors.Is(err, attachments.ErrTooLarge):
				writeError(w, http.StatusRequestEntityTooLarge, "attachment_too_large", err.Error())
			case errors.Is(err, attachments.ErrInvalidEncryptedBlob):
				writeError(w, http.StatusBadRequest, "invalid_encrypted_blob", err.Error())
			default:
				s.logger.Error("process encrypted attachment failed", "error", err)
				writeError(w, http.StatusInternalServerError, "internal_error", "failed to process encrypted attachment")
			}
			return
		}
	} else {
		processed, err = attachments.ProcessImage(rawBytes, attachments.ProcessOptions{
			MaxBytes:          maxBytes,
			ThumbMaxDimension: s.attachmentThumbMaxDim(),
		})
		if err != nil {
			switch {
			case errors.Is(err, attachments.ErrTooLarge):
				writeError(w, http.StatusRequestEntityTooLarge, "attachment_too_large", err.Error())
			case errors.Is(err, attachments.ErrUnsupportedMediaType):
				writeError(w, http.StatusUnsupportedMediaType, "unsupported_media_type", err.Error())
			case errors.Is(err, attachments.ErrInvalidImage), errors.Is(err, attachments.ErrImageTooLargeDimensions):
				writeError(w, http.StatusBadRequest, "invalid_image", err.Error())
			default:
				s.logger.Error("process uploaded attachment failed", "error", err)
				writeError(w, http.StatusInternalServerError, "internal_error", "failed to process image attachment")
			}
			return
		}
	}

	id := attachments.NewID()
	meta := attachments.Metadata{
		ID:                id,
		MIMEType:          processed.MIMEType,
		ThumbMIMEType:     processed.ThumbMIMEType,
		Width:             processed.Width,
		Height:            processed.Height,
		ThumbWidth:        processed.ThumbWidth,
		ThumbHeight:       processed.ThumbHeight,
		SizeBytes:         int64(len(processed.Original)),
		ThumbSizeBytes:    int64(len(processed.Thumb)),
		ETag:              processed.ETag,
		ThumbETag:         processed.ThumbETag,
		UploaderIdentity:  authIdentity,
		Scope:             scope,
		ChannelID:         channelID,
		RecipientIdentity: recipientIdentity,
		Encrypted:         encrypted,
	}

	stored, err := s.attachments.Put(r.Context(), meta, processed.Original, processed.Thumb)
	if err != nil {
		switch {
		case errors.Is(err, attachments.ErrStorageFull):
			writeError(w, http.StatusInsufficientStorage, "storage_full", "attachment storage quota exceeded")
		case errors.Is(err, attachments.ErrQuotaExceeded):
			writeError(w, http.StatusRequestEntityTooLarge, "attachment_quota_exceeded", "uploader attachment storage quota exceeded")
		default:
			s.logger.Error("store attachment failed", "attachment_id", id, "error", err)
			writeError(w, http.StatusInternalServerError, "internal_error", "failed to store attachment")
		}
		return
	}

	if s.eventLog != nil && scope != attachments.ScopeDirect {
		fields := map[string]any{
			"attachment_id": stored.ID,
			"mime_type":     stored.MIMEType,
			"width":         stored.Width,
			"height":        stored.Height,
			"size_bytes":    stored.SizeBytes,
			"source":        "http",
		}
		if stored.Encrypted {
			fields["encrypted"] = true
		}
		s.eventLog.Record("attachment_uploaded", stored.ID, fields)
	}

	var expiresAt *time.Time
	if !stored.ExpiresAt.IsZero() {
		exp := stored.ExpiresAt
		expiresAt = &exp
	}

	thumbURL := "/api/v1/attachments/" + stored.ID + "?variant=thumb"
	if stored.Encrypted {
		thumbURL = ""
	}

	writeJSON(w, http.StatusCreated, attachmentResponse{
		ID:        stored.ID,
		MIMEType:  stored.MIMEType,
		Width:     stored.Width,
		Height:    stored.Height,
		SizeBytes: stored.SizeBytes,
		URL:       "/api/v1/attachments/" + stored.ID,
		ThumbURL:  thumbURL,
		Encrypted: stored.Encrypted,
		CreatedAt: stored.CreatedAt,
		ExpiresAt: expiresAt,
	})
}

func (s *Server) handleDownloadAttachment(w http.ResponseWriter, r *http.Request) {
	id := strings.TrimSpace(r.PathValue("id"))
	if !attachments.IsValidID(id) {
		writeError(w, http.StatusBadRequest, "invalid_attachment_id", "invalid attachment id")
		return
	}

	variant, err := attachments.ParseVariant(r.URL.Query().Get("variant"))
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_variant", err.Error())
		return
	}

	authIdentity, tokenRoom, ok := s.authenticateJoinTokenWithRoom(w, r)
	if !ok {
		return
	}
	if !s.enforceMessageAccessPolicy(w, r, "attachment_download", id, authIdentity) {
		return
	}

	meta, err := s.attachments.GetMetadata(r.Context(), id)
	if err != nil {
		switch {
		case errors.Is(err, attachments.ErrInvalidID):
			writeError(w, http.StatusBadRequest, "invalid_attachment_id", err.Error())
		case errors.Is(err, attachments.ErrExpired):
			writeError(w, http.StatusGone, "attachment_expired", "attachment has expired")
		case errors.Is(err, attachments.ErrNotFound):
			writeError(w, http.StatusNotFound, "attachment_not_found", "attachment not found")
		default:
			s.logger.Error("get attachment metadata failed", "attachment_id", id, "error", err)
			writeError(w, http.StatusInternalServerError, "internal_error", "failed to load attachment")
		}
		return
	}

	if !s.enforceAttachmentDownloadAccess(w, r.Context(), meta, authIdentity, tokenRoom) {
		return
	}

	if meta.Encrypted && variant == attachments.VariantThumb {
		writeError(w, http.StatusNotFound, "variant_unavailable", "thumbnail variant is unavailable for encrypted attachments")
		return
	}

	mimeType := meta.MIMEType
	etag := meta.ETag
	if meta.Encrypted {
		mimeType = attachments.EncryptedMIMEType
	} else if variant == attachments.VariantThumb {
		mimeType = meta.ThumbMIMEType
		etag = meta.ThumbETag
	}

	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Content-Security-Policy", "default-src 'none'")
	if meta.Encrypted {
		w.Header().Set("Content-Disposition", fmt.Sprintf("attachment; filename=%q", meta.ID+"."+attachments.ExtensionForMIME(mimeType)))
		w.Header().Set("Cache-Control", "private, no-store")
	} else {
		w.Header().Set("Content-Disposition", fmt.Sprintf("inline; filename=%q", meta.ID+"."+attachments.ExtensionForMIME(mimeType)))
		w.Header().Set("Cache-Control", "private, max-age=300, must-revalidate")
	}
	if etag != "" {
		w.Header().Set("ETag", etag)
		if etagMatches(r.Header.Get("If-None-Match"), etag) {
			w.WriteHeader(http.StatusNotModified)
			return
		}
	}

	_, rc, err := s.attachments.Open(r.Context(), id, variant)
	if err != nil {
		if errors.Is(err, attachments.ErrVariantUnavailable) {
			writeError(w, http.StatusNotFound, "variant_unavailable", "thumbnail variant is unavailable for encrypted attachments")
			return
		}
		if errors.Is(err, attachments.ErrExpired) {
			writeError(w, http.StatusGone, "attachment_expired", "attachment has expired")
			return
		}
		if errors.Is(err, attachments.ErrNotFound) {
			writeError(w, http.StatusNotFound, "attachment_not_found", "attachment not found")
			return
		}
		s.logger.Error("open attachment blob failed", "attachment_id", id, "variant", variant, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to read attachment")
		return
	}
	defer func() { _ = rc.Close() }()

	w.Header().Set("Content-Type", mimeType)
	w.WriteHeader(http.StatusOK)
	_, _ = io.Copy(w, rc)
}

func (s *Server) enforceAttachmentDownloadAccess(w http.ResponseWriter, ctx context.Context, meta attachments.Metadata, authIdentity, tokenRoom string) bool {
	switch meta.Scope {
	case attachments.ScopeUnbound:
		if meta.UploaderIdentity != authIdentity {
			writeError(w, http.StatusForbidden, "forbidden", "only the uploader may access an unreferenced attachment")
			return false
		}
		return true

	case attachments.ScopeDirect:
		if authIdentity != meta.UploaderIdentity && authIdentity != meta.RecipientIdentity {
			writeError(w, http.StatusForbidden, "forbidden", "access to third-party direct message attachment is forbidden")
			return false
		}
		return true

	case attachments.ScopeChannel, attachments.ScopeTree:
		ch, err := s.channels.Get(meta.ChannelID)
		if err != nil {
			if errors.Is(err, channel.ErrNotFound) {
				writeError(w, http.StatusNotFound, "attachment_not_found", "attachment channel not found")
				return false
			}
			s.logger.Error("lookup channel for attachment download failed", "channel_id", meta.ChannelID, "error", err)
			writeError(w, http.StatusInternalServerError, "internal_error", "failed to verify channel access")
			return false
		}
		isOwner := meta.UploaderIdentity == authIdentity
		return s.checkChannelAttachmentAccess(w, ctx, ch, authIdentity, tokenRoom, !isOwner)

	default:
		writeError(w, http.StatusForbidden, "forbidden", "unknown attachment scope")
		return false
	}
}

func (s *Server) checkChannelAttachmentAccess(w http.ResponseWriter, ctx context.Context, ch channel.Channel, authIdentity, tokenRoom string, enforcePasswordRoom bool) bool {
	perms, err := s.evaluateChannelPermissions(ctx, ch.ID, acl.Subject{Identity: authIdentity})
	if err != nil {
		s.logger.Error("evaluate channel ACL for attachment failed", "channel_id", ch.ID, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to evaluate channel permissions")
		return false
	}
	if !perms.Enter {
		writeError(w, http.StatusForbidden, "forbidden", "channel access denied by ACL")
		return false
	}
	if enforcePasswordRoom && ch.HasPassword {
		inRoom := tokenRoom == ch.RoomName() || s.isIdentityPresentInRoom(ch.RoomName(), authIdentity)
		if !inRoom {
			writeError(w, http.StatusForbidden, "forbidden", "membership in password-protected channel is required")
			return false
		}
	}
	return true
}

func (s *Server) isIdentityPresentInRoom(roomName, identity string) bool {
	if s.presence == nil {
		return false
	}
	for _, p := range s.presence.ListParticipants() {
		if p.RoomName == roomName && p.Identity == identity {
			return true
		}
	}
	return false
}

func (s *Server) validateMessageAttachments(w http.ResponseWriter, ctx context.Context, ids []string, uploader string, scope attachments.Scope, channelID, recipientID string, encPolicy attachmentEncryptionPolicy) bool {
	if len(ids) == 0 {
		return true
	}
	if len(ids) > attachments.MaxAttachmentsPerMessage {
		writeError(w, http.StatusBadRequest, "invalid_attachment_id", fmt.Sprintf("at most %d attachments are allowed per message", attachments.MaxAttachmentsPerMessage))
		return false
	}
	err := s.attachments.ValidateForMessage(ctx, attachments.BindRequest{
		AttachmentIDs:     ids,
		UploaderIdentity:  uploader,
		Scope:             scope,
		ChannelID:         channelID,
		RecipientIdentity: recipientID,
	})
	if err != nil {
		switch {
		case errors.Is(err, attachments.ErrInvalidID):
			writeError(w, http.StatusBadRequest, "invalid_attachment_id", err.Error())
		case errors.Is(err, attachments.ErrExpired):
			writeError(w, http.StatusGone, "attachment_expired", "attachment has expired")
		case errors.Is(err, attachments.ErrNotFound):
			writeError(w, http.StatusNotFound, "attachment_not_found", err.Error())
		case errors.Is(err, attachments.ErrForbidden):
			writeError(w, http.StatusForbidden, "forbidden", err.Error())
		case errors.Is(err, attachments.ErrAlreadyBound):
			writeError(w, http.StatusConflict, "attachment_scope_conflict", err.Error())
		default:
			s.logger.Error("validate message attachments failed", "error", err)
			writeError(w, http.StatusInternalServerError, "internal_error", "failed to validate attachments")
		}
		return false
	}
	if !encPolicy.forbidPlaintext && !encPolicy.forbidEncrypted {
		return true
	}
	for _, id := range ids {
		meta, err := s.attachments.GetMetadata(ctx, id)
		if err != nil {
			switch {
			case errors.Is(err, attachments.ErrInvalidID):
				writeError(w, http.StatusBadRequest, "invalid_attachment_id", err.Error())
			case errors.Is(err, attachments.ErrExpired):
				writeError(w, http.StatusGone, "attachment_expired", "attachment has expired")
			case errors.Is(err, attachments.ErrNotFound):
				writeError(w, http.StatusNotFound, "attachment_not_found", err.Error())
			default:
				s.logger.Error("load attachment metadata for message bind failed", "attachment_id", id, "error", err)
				writeError(w, http.StatusInternalServerError, "internal_error", "failed to validate attachments")
			}
			return false
		}
		if encPolicy.forbidPlaintext && !meta.Encrypted {
			writeError(w, http.StatusConflict, "e2ee_attachment_plaintext_forbidden", "plaintext attachments cannot be bound to E2EE-enabled channels")
			return false
		}
		if encPolicy.forbidEncrypted && meta.Encrypted {
			writeError(w, http.StatusConflict, "encrypted_attachment_channel_mismatch", "encrypted attachments cannot be bound to non-E2EE channels")
			return false
		}
	}
	return true
}

func parseEncryptedFlag(raw string) (bool, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return false, nil
	}
	val, err := strconv.ParseBool(trimmed)
	if err != nil {
		return false, errors.New("invalid 'encrypted' parameter; must be a boolean")
	}
	return val, nil
}

func readUploadedAttachment(w http.ResponseWriter, r *http.Request, maxBytes int64) ([]byte, string, string, bool, error) {
	ct := strings.TrimSpace(r.Header.Get("Content-Type"))
	mediaType, _, _ := mime.ParseMediaType(ct)

	if strings.EqualFold(mediaType, "multipart/form-data") {
		r.Body = http.MaxBytesReader(w, r.Body, maxBytes+multipartOverheadBytes)
		if err := r.ParseMultipartForm(min(maxBytes, 4<<20)); err != nil {
			return nil, "", "", false, err
		}
		if r.MultipartForm != nil {
			defer func() { _ = r.MultipartForm.RemoveAll() }()
		}
		file, _, err := r.FormFile("file")
		if err != nil {
			return nil, "", "", false, errors.New("multipart form field 'file' is required")
		}
		defer func() { _ = file.Close() }()

		data, err := io.ReadAll(io.LimitReader(file, maxBytes+1))
		if err != nil {
			return nil, "", "", false, err
		}
		if int64(len(data)) > maxBytes {
			return nil, "", "", false, attachments.ErrTooLarge
		}
		channelID := strings.TrimSpace(r.FormValue("channel_id"))
		recipientID := strings.TrimSpace(r.FormValue("recipient_identity"))
		encrypted, err := parseEncryptedFlag(r.FormValue("encrypted"))
		if err != nil {
			return nil, "", "", false, err
		}
		return data, channelID, recipientID, encrypted, nil
	}

	// Allow direct binary uploads with query parameters for optional scope and encryption mode.
	r.Body = http.MaxBytesReader(w, r.Body, maxBytes+1)
	data, err := io.ReadAll(io.LimitReader(r.Body, maxBytes+1))
	if err != nil {
		return nil, "", "", false, err
	}
	if int64(len(data)) > maxBytes {
		return nil, "", "", false, attachments.ErrTooLarge
	}
	channelID := strings.TrimSpace(r.URL.Query().Get("channel_id"))
	recipientID := strings.TrimSpace(r.URL.Query().Get("recipient_identity"))
	encrypted, err := parseEncryptedFlag(r.URL.Query().Get("encrypted"))
	if err != nil {
		return nil, "", "", false, err
	}
	return data, channelID, recipientID, encrypted, nil
}

func isValidIdentityString(raw string) bool {
	if raw == "" || !utf8.ValidString(raw) || utf8.RuneCountInString(raw) > maxIdentityLength {
		return false
	}
	for _, r := range raw {
		if unicode.IsControl(r) {
			return false
		}
	}
	return true
}

func etagMatches(ifNoneMatch, etag string) bool {
	if strings.TrimSpace(ifNoneMatch) == "" || etag == "" {
		return false
	}
	for _, part := range strings.Split(ifNoneMatch, ",") {
		candidate := strings.TrimSpace(part)
		if candidate == "*" || candidate == etag || strings.TrimPrefix(candidate, "W/") == etag {
			return true
		}
	}
	return false
}
