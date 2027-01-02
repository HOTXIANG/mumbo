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

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/attachments"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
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
	ID                  string     `json:"id"`
	MIMEType            string     `json:"mime_type"`
	Width               int        `json:"width"`
	Height              int        `json:"height"`
	SizeBytes           int64      `json:"size_bytes"`
	URL                 string     `json:"url"`
	ThumbURL            string     `json:"thumb_url"`
	Encrypted           bool       `json:"encrypted,omitempty"`
	IsHDR               bool       `json:"is_hdr,omitempty"`
	HDRFormat           string     `json:"hdr_format,omitempty"`
	MediaKind           string     `json:"media_kind,omitempty"`
	LiveVideoMIMEType   string     `json:"live_video_mime_type,omitempty"`
	LiveVideoSizeBytes  int64      `json:"live_video_size_bytes,omitempty"`
	LiveVideoETag       string     `json:"live_video_etag,omitempty"`
	LiveVideoDurationMS int64      `json:"live_video_duration_ms,omitempty"`
	LiveVideoURL        string     `json:"live_video_url,omitempty"`
	CreatedAt           time.Time  `json:"created_at"`
	ExpiresAt           *time.Time `json:"expires_at,omitempty"`
}

func buildAttachmentResponse(stored attachments.Metadata) attachmentResponse {
	var expiresAt *time.Time
	if !stored.ExpiresAt.IsZero() {
		exp := stored.ExpiresAt
		expiresAt = &exp
	}

	thumbURL := "/api/v1/attachments/" + stored.ID + "?variant=thumb"
	if stored.Encrypted {
		thumbURL = ""
	}

	resp := attachmentResponse{
		ID:        stored.ID,
		MIMEType:  stored.MIMEType,
		Width:     stored.Width,
		Height:    stored.Height,
		SizeBytes: stored.SizeBytes,
		URL:       "/api/v1/attachments/" + stored.ID,
		ThumbURL:  thumbURL,
		Encrypted: stored.Encrypted,
		IsHDR:     stored.IsHDR,
		HDRFormat: stored.HDRFormat,
		MediaKind: stored.MediaKind,
		CreatedAt: stored.CreatedAt,
		ExpiresAt: expiresAt,
	}
	if stored.LiveVideoSizeBytes > 0 {
		resp.LiveVideoMIMEType = stored.LiveVideoMIMEType
		resp.LiveVideoSizeBytes = stored.LiveVideoSizeBytes
		resp.LiveVideoETag = stored.LiveVideoETag
		resp.LiveVideoDurationMS = stored.LiveVideoDurationMS
		resp.LiveVideoURL = "/api/v1/attachments/" + stored.ID + "?variant=live_video"
	}
	return resp
}

type attachmentEncryptionPolicy struct {
	forbidPlaintext bool
	forbidEncrypted bool
}

func (s *Server) authenticateJoinTokenWithRoom(w http.ResponseWriter, r *http.Request) (string, string, bool) {
	verifier, _ := s.minter.(livekit.IdentityTokenVerifier)
	return s.authenticateJoinTokenWithVerifier(w, r, verifier)
}

func (s *Server) authenticateJoinTokenWithVerifier(w http.ResponseWriter, r *http.Request, verifier livekit.IdentityTokenVerifier) (string, string, bool) {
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
	if verifier == nil {
		writeError(w, http.StatusServiceUnavailable, "auth_unavailable", "token verifier is not configured")
		return "", "", false
	}
	identity, roomName, err := verifier.VerifyActiveJoinToken(rawToken)
	if err != nil {
		writeError(w, http.StatusUnauthorized, "unauthorized", "invalid or expired bearer join token")
		return "", "", false
	}
	// Loopback tokens are issued for any requested name without a login or
	// channel check, so they never authenticate control-plane requests.
	if livekit.IsLoopbackRoom(roomName) {
		writeError(w, http.StatusForbidden, "forbidden", "loopback tokens cannot be used for this request")
		return "", "", false
	}
	// Hidden server mixer tokens (ADR-0009) are media-plane only and never
	// authenticate control-plane requests (messages, read cursors, uploads, ...).
	if livekit.IsMixerIdentity(identity) {
		writeError(w, http.StatusForbidden, "reserved_identity", "mixer tokens cannot be used for this request")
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

func (s *Server) attachmentLiveVideoMaxBytes() int64 {
	if s.cfg.AttachmentLiveVideoMaxBytes > 0 {
		return s.cfg.AttachmentLiveVideoMaxBytes
	}
	return attachments.DefaultLiveVideoMaxBytes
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
		if !s.requireDirectMessagesAllowed(w, r, authIdentity) {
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

	id, err := attachments.GenerateID()
	if err != nil {
		s.logger.Error("generate attachment id failed", "error", "rng failure")
		writeError(w, http.StatusInternalServerError, "internal_error", "internal server error")
		return
	}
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
		IsHDR:             processed.IsHDR,
		HDRFormat:         processed.HDRFormat,
		MediaKind:         attachments.MediaKindImage,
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
		if stored.IsHDR {
			fields["is_hdr"] = true
			fields["hdr_format"] = stored.HDRFormat
		}
		s.eventLog.Record("attachment_uploaded", stored.ID, fields)
	}

	writeJSON(w, http.StatusCreated, buildAttachmentResponse(stored))
}

func (s *Server) handleUploadLiveVideo(w http.ResponseWriter, r *http.Request) {
	id := strings.TrimSpace(r.PathValue("id"))
	if !attachments.IsValidID(id) {
		writeError(w, http.StatusBadRequest, "invalid_attachment_id", "invalid attachment id")
		return
	}

	authIdentity, tokenRoom, ok := s.authenticateJoinTokenWithRoom(w, r)
	if !ok {
		return
	}
	if !s.enforceMessageAccessPolicy(w, r, "attachment_live_video_upload", id, authIdentity) {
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
			s.logger.Error("get attachment metadata for live video upload failed", "attachment_id", id, "error", err)
			writeError(w, http.StatusInternalServerError, "internal_error", "failed to load attachment")
		}
		return
	}

	if meta.UploaderIdentity != authIdentity {
		writeError(w, http.StatusForbidden, "forbidden", "only the uploader may attach a live video")
		return
	}

	if meta.Scope == attachments.ScopeChannel || meta.Scope == attachments.ScopeTree {
		ch, chErr := s.channels.Get(meta.ChannelID)
		if chErr != nil {
			if errors.Is(chErr, channel.ErrNotFound) {
				writeError(w, http.StatusNotFound, "channel_not_found", chErr.Error())
				return
			}
			s.logger.Error("lookup channel for live video upload failed", "channel_id", meta.ChannelID, "error", chErr)
			writeError(w, http.StatusInternalServerError, "internal_error", "failed to look up channel")
			return
		}
		if !s.checkChannelAttachmentAccess(w, r.Context(), ch, authIdentity, tokenRoom, true) {
			return
		}
		if ch.E2EEEnabled && !meta.Encrypted {
			writeError(w, http.StatusConflict, "e2ee_attachment_plaintext_forbidden", "plaintext attachments are forbidden on E2EE-enabled channels")
			return
		}
	}

	liveStore, ok := s.attachments.(attachments.LiveVideoStore)
	if !ok {
		writeError(w, http.StatusNotImplemented, "not_implemented", "attachment store does not support live video variants")
		return
	}

	maxBytes := s.attachmentLiveVideoMaxBytes()
	rawBytes, encrypted, encryptedSet, err := readUploadedLiveVideo(w, r, maxBytes)
	if err != nil {
		var maxErr *http.MaxBytesError
		switch {
		case errors.As(err, &maxErr), errors.Is(err, attachments.ErrTooLarge):
			writeError(w, http.StatusRequestEntityTooLarge, "attachment_too_large", fmt.Sprintf("live video exceeds maximum size of %d bytes", maxBytes))
		case errors.Is(err, attachments.ErrUnsupportedMediaType):
			writeError(w, http.StatusUnsupportedMediaType, "unsupported_media_type", err.Error())
		default:
			writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		}
		return
	}

	if meta.Encrypted {
		if encryptedSet && !encrypted {
			writeError(w, http.StatusConflict, "e2ee_attachment_plaintext_forbidden", "plaintext live video cannot be attached to an encrypted attachment")
			return
		}
		encrypted = true
	} else if encrypted {
		writeError(w, http.StatusConflict, "encryption_mode_mismatch", "encrypted live video cannot be attached to a plaintext attachment")
		return
	}

	var processed attachments.ProcessedLiveVideo
	if encrypted {
		processed, err = attachments.ProcessEncryptedLiveVideoBlob(rawBytes, maxBytes)
		if err != nil {
			switch {
			case errors.Is(err, attachments.ErrTooLarge):
				writeError(w, http.StatusRequestEntityTooLarge, "attachment_too_large", err.Error())
			case errors.Is(err, attachments.ErrInvalidEncryptedBlob):
				writeError(w, http.StatusBadRequest, "invalid_encrypted_blob", err.Error())
			default:
				s.logger.Error("process encrypted live video failed", "error", err)
				writeError(w, http.StatusInternalServerError, "internal_error", "failed to process encrypted live video")
			}
			return
		}
	} else {
		processed, err = attachments.ProcessLiveVideo(rawBytes, maxBytes, attachments.MaxLiveVideoDurationMS)
		if err != nil {
			switch {
			case errors.Is(err, attachments.ErrTooLarge):
				writeError(w, http.StatusRequestEntityTooLarge, "attachment_too_large", err.Error())
			case errors.Is(err, attachments.ErrUnsupportedMediaType):
				writeError(w, http.StatusUnsupportedMediaType, "unsupported_media_type", err.Error())
			case errors.Is(err, attachments.ErrVideoTooLong):
				writeError(w, http.StatusBadRequest, "video_too_long", err.Error())
			case errors.Is(err, attachments.ErrInvalidVideo):
				writeError(w, http.StatusBadRequest, "invalid_video", err.Error())
			default:
				s.logger.Error("process live video failed", "error", err)
				writeError(w, http.StatusInternalServerError, "internal_error", "failed to process live video")
			}
			return
		}
	}

	stored, err := liveStore.PutLiveVideo(r.Context(), id, processed)
	if err != nil {
		switch {
		case errors.Is(err, attachments.ErrInvalidID):
			writeError(w, http.StatusBadRequest, "invalid_attachment_id", err.Error())
		case errors.Is(err, attachments.ErrExpired):
			writeError(w, http.StatusGone, "attachment_expired", "attachment has expired")
		case errors.Is(err, attachments.ErrNotFound):
			writeError(w, http.StatusNotFound, "attachment_not_found", "attachment not found")
		case errors.Is(err, attachments.ErrE2EEPlaintextForbidden):
			writeError(w, http.StatusConflict, "e2ee_attachment_plaintext_forbidden", err.Error())
		case errors.Is(err, attachments.ErrLiveVideoNotAllowed):
			writeError(w, http.StatusConflict, "encryption_mode_mismatch", err.Error())
		case errors.Is(err, attachments.ErrStorageFull):
			writeError(w, http.StatusInsufficientStorage, "storage_full", "attachment storage quota exceeded")
		case errors.Is(err, attachments.ErrQuotaExceeded):
			writeError(w, http.StatusRequestEntityTooLarge, "attachment_quota_exceeded", "uploader attachment storage quota exceeded")
		default:
			s.logger.Error("store live video failed", "attachment_id", id, "error", err)
			writeError(w, http.StatusInternalServerError, "internal_error", "failed to store live video")
		}
		return
	}

	if s.eventLog != nil && stored.Scope != attachments.ScopeDirect {
		fields := map[string]any{
			"attachment_id":          stored.ID,
			"media_kind":             stored.MediaKind,
			"live_video_mime_type":   stored.LiveVideoMIMEType,
			"live_video_size_bytes":  stored.LiveVideoSizeBytes,
			"live_video_duration_ms": stored.LiveVideoDurationMS,
			"source":                 "http",
		}
		if stored.Encrypted {
			fields["encrypted"] = true
		}
		s.eventLog.Record("attachment_live_video_uploaded", stored.ID, fields)
	}

	writeJSON(w, http.StatusOK, buildAttachmentResponse(stored))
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

	if meta.Scope == attachments.ScopeDirect && !s.requireDirectMessagesAllowed(w, r, authIdentity) {
		return
	}
	if !s.enforceAttachmentDownloadAccess(w, r.Context(), meta, authIdentity, tokenRoom) {
		return
	}

	if variant == attachments.VariantLiveVideo {
		s.serveLiveVideoVariant(w, r, meta)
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

func (s *Server) serveLiveVideoVariant(w http.ResponseWriter, r *http.Request, meta attachments.Metadata) {
	if meta.LiveVideoSizeBytes <= 0 {
		writeError(w, http.StatusNotFound, "variant_unavailable", "live video variant is unavailable for this attachment")
		return
	}

	mimeType := meta.LiveVideoMIMEType
	if meta.Encrypted {
		mimeType = attachments.EncryptedMIMEType
	} else if mimeType == "" {
		mimeType = "video/mp4"
	}
	etag := meta.LiveVideoETag
	totalSize := meta.LiveVideoSizeBytes

	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Content-Security-Policy", "default-src 'none'")
	w.Header().Set("Accept-Ranges", "bytes")
	if meta.Encrypted {
		w.Header().Set("Content-Disposition", fmt.Sprintf("attachment; filename=%q", meta.ID+".live.enc"))
		w.Header().Set("Cache-Control", "private, no-store")
	} else {
		w.Header().Set("Content-Disposition", fmt.Sprintf("inline; filename=%q", meta.ID+"."+attachments.ExtensionForMIME(mimeType)))
		w.Header().Set("Cache-Control", "private, max-age=300, must-revalidate")
	}
	if etag != "" {
		w.Header().Set("ETag", etag)
		if r.Header.Get("Range") == "" && etagMatches(r.Header.Get("If-None-Match"), etag) {
			w.WriteHeader(http.StatusNotModified)
			return
		}
	}

	rawRange := strings.TrimSpace(r.Header.Get("Range"))
	if rawRange == "" {
		_, rc, err := s.attachments.Open(r.Context(), meta.ID, attachments.VariantLiveVideo)
		if err != nil {
			s.writeLiveVideoOpenError(w, meta.ID, err)
			return
		}
		defer func() { _ = rc.Close() }()

		w.Header().Set("Content-Type", mimeType)
		w.Header().Set("Content-Length", strconv.FormatInt(totalSize, 10))
		w.WriteHeader(http.StatusOK)
		_, _ = io.Copy(w, rc)
		return
	}

	start, end, ok := parseSingleByteRange(rawRange, totalSize)
	if !ok {
		w.Header().Set("Content-Range", fmt.Sprintf("bytes */%d", totalSize))
		w.WriteHeader(http.StatusRequestedRangeNotSatisfiable)
		return
	}

	var (
		rc           io.ReadCloser
		resolvedSize int64
		err          error
	)
	if ro, hasRange := s.attachments.(attachments.RangeOpener); hasRange {
		_, rc, resolvedSize, err = ro.OpenRange(r.Context(), meta.ID, attachments.VariantLiveVideo, start, end)
	} else {
		_, rc, err = s.attachments.Open(r.Context(), meta.ID, attachments.VariantLiveVideo)
		if err == nil {
			if rs, canSeek := rc.(io.Seeker); canSeek {
				if _, serr := rs.Seek(start, io.SeekStart); serr != nil {
					_ = rc.Close()
					err = serr
				}
			} else if start > 0 {
				if _, cerr := io.CopyN(io.Discard, rc, start); cerr != nil {
					_ = rc.Close()
					err = cerr
				}
			}
			if err == nil {
				rc = struct {
					io.Reader
					io.Closer
				}{
					Reader: io.LimitReader(rc, end-start+1),
					Closer: rc,
				}
				resolvedSize = totalSize
			}
		}
	}
	if err != nil {
		if errors.Is(err, attachments.ErrRangeNotSatisfiable) {
			if resolvedSize <= 0 {
				resolvedSize = totalSize
			}
			w.Header().Set("Content-Range", fmt.Sprintf("bytes */%d", resolvedSize))
			w.WriteHeader(http.StatusRequestedRangeNotSatisfiable)
			return
		}
		s.writeLiveVideoOpenError(w, meta.ID, err)
		return
	}
	defer func() { _ = rc.Close() }()

	if resolvedSize <= 0 {
		resolvedSize = totalSize
	}
	partLen := end - start + 1
	w.Header().Set("Content-Type", mimeType)
	w.Header().Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", start, end, resolvedSize))
	w.Header().Set("Content-Length", strconv.FormatInt(partLen, 10))
	w.WriteHeader(http.StatusPartialContent)
	_, _ = io.CopyN(w, rc, partLen)
}

func (s *Server) writeLiveVideoOpenError(w http.ResponseWriter, id string, err error) {
	switch {
	case errors.Is(err, attachments.ErrVariantUnavailable):
		writeError(w, http.StatusNotFound, "variant_unavailable", "live video variant is unavailable for this attachment")
	case errors.Is(err, attachments.ErrExpired):
		writeError(w, http.StatusGone, "attachment_expired", "attachment has expired")
	case errors.Is(err, attachments.ErrNotFound):
		writeError(w, http.StatusNotFound, "attachment_not_found", "attachment not found")
	default:
		s.logger.Error("open live video blob failed", "attachment_id", id, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to read live video")
	}
}

func parseSingleByteRange(raw string, totalSize int64) (int64, int64, bool) {
	if totalSize <= 0 {
		return 0, 0, false
	}
	const prefix = "bytes="
	if len(raw) < len(prefix) || !strings.EqualFold(raw[:len(prefix)], prefix) {
		return 0, 0, false
	}
	spec := strings.TrimSpace(raw[len(prefix):])
	if spec == "" || strings.Contains(spec, ",") {
		return 0, 0, false
	}
	startStr, endStr, found := strings.Cut(spec, "-")
	if !found {
		return 0, 0, false
	}
	startStr = strings.TrimSpace(startStr)
	endStr = strings.TrimSpace(endStr)

	// Suffix byte-range-spec: bytes=-<suffix-length>
	if startStr == "" {
		if endStr == "" {
			return 0, 0, false
		}
		suffixLen, err := strconv.ParseInt(endStr, 10, 64)
		if err != nil || suffixLen <= 0 {
			return 0, 0, false
		}
		if suffixLen >= totalSize {
			return 0, totalSize - 1, true
		}
		return totalSize - suffixLen, totalSize - 1, true
	}

	start, err := strconv.ParseInt(startStr, 10, 64)
	if err != nil || start < 0 || start >= totalSize {
		return 0, 0, false
	}
	if endStr == "" {
		return start, totalSize - 1, true
	}
	end, err := strconv.ParseInt(endStr, 10, 64)
	if err != nil || end < start {
		return 0, 0, false
	}
	if end >= totalSize {
		end = totalSize - 1
	}
	return start, end, true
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
		inRoom := tokenRoom == ch.RoomName()
		// Presence only counts for server-issued accounts: a guest can request a
		// token under the name of someone who is currently in the channel.
		if !inRoom && s.auth != nil {
			hasAccount, err := s.auth.HasUser(ctx, authIdentity)
			if err != nil {
				s.logger.Error("verify account for attachment failed", "channel_id", ch.ID, "error", "auth store error")
				writeError(w, http.StatusInternalServerError, "internal_error", "failed to verify account")
				return false
			}
			inRoom = hasAccount && s.isIdentityPresentInRoom(ch.RoomName(), authIdentity)
		}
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

func readUploadedLiveVideo(w http.ResponseWriter, r *http.Request, maxBytes int64) ([]byte, bool, bool, error) {
	ct := strings.TrimSpace(r.Header.Get("Content-Type"))
	mediaType, _, _ := mime.ParseMediaType(ct)

	if strings.EqualFold(mediaType, "multipart/form-data") {
		r.Body = http.MaxBytesReader(w, r.Body, maxBytes+multipartOverheadBytes)
		if err := r.ParseMultipartForm(min(maxBytes, 4<<20)); err != nil {
			return nil, false, false, err
		}
		if r.MultipartForm != nil {
			defer func() { _ = r.MultipartForm.RemoveAll() }()
		}
		file, _, err := r.FormFile("file")
		if err != nil {
			return nil, false, false, errors.New("multipart form field 'file' is required")
		}
		defer func() { _ = file.Close() }()

		data, err := io.ReadAll(io.LimitReader(file, maxBytes+1))
		if err != nil {
			return nil, false, false, err
		}
		if int64(len(data)) > maxBytes {
			return nil, false, false, attachments.ErrTooLarge
		}
		rawEnc := strings.TrimSpace(r.FormValue("encrypted"))
		encryptedSet := rawEnc != ""
		encrypted, err := parseEncryptedFlag(rawEnc)
		if err != nil {
			return nil, false, false, err
		}
		return data, encrypted, encryptedSet, nil
	}

	if mediaType != "" &&
		!strings.EqualFold(mediaType, "video/mp4") &&
		!strings.EqualFold(mediaType, "video/quicktime") &&
		!strings.EqualFold(mediaType, attachments.EncryptedMIMEType) {
		return nil, false, false, attachments.ErrUnsupportedMediaType
	}

	r.Body = http.MaxBytesReader(w, r.Body, maxBytes+1)
	data, err := io.ReadAll(io.LimitReader(r.Body, maxBytes+1))
	if err != nil {
		return nil, false, false, err
	}
	if int64(len(data)) > maxBytes {
		return nil, false, false, attachments.ErrTooLarge
	}
	rawEnc := strings.TrimSpace(r.URL.Query().Get("encrypted"))
	encryptedSet := rawEnc != ""
	encrypted, err := parseEncryptedFlag(rawEnc)
	if err != nil {
		return nil, false, false, err
	}
	return data, encrypted, encryptedSet, nil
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
