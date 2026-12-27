package api

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/profile"
)

const maxAdminBioResetBodyBytes = 16 << 10 // 16 KiB

// WithProfileStore wires a custom profile.ProfileStore (for example, JSON file-backed
// or SQL-backed) for user profile metadata and bios.
func WithProfileStore(store profile.ProfileStore) Option {
	return func(s *Server) {
		s.profiles = store
	}
}

// WithAvatarStorage wires a custom pluggable profile.AvatarStorage backend (#26-D3=A)
// for raw validated avatar blobs.
func WithAvatarStorage(storage profile.AvatarStorage) Option {
	return func(s *Server) {
		s.avatars = storage
	}
}

type updateUserProfileRequest struct {
	DisplayName *string `json:"display_name,omitempty"`
	Bio         *string `json:"bio,omitempty"`
}

type avatarUploadResponse struct {
	UserID      string    `json:"user_id"`
	ContentType string    `json:"content_type"`
	ETag        string    `json:"etag"`
	SizeBytes   int64     `json:"size_bytes"`
	UpdatedAt   time.Time `json:"updated_at"`
}

type adminResetUserBioRequest struct {
	Reason string `json:"reason,omitempty"`
}

type adminResetUserBioResponse struct {
	UserID  string          `json:"user_id"`
	HadBio  bool            `json:"had_bio"`
	Profile profile.Profile `json:"profile"`
}

func (s *Server) effectiveAvatarMaxBytes() int64 {
	if s.cfg.AvatarMaxBytes > 0 {
		return s.cfg.AvatarMaxBytes
	}
	return profile.DefaultMaxAvatarBytes
}

func (s *Server) writeProfileError(w http.ResponseWriter, err error, op string) {
	switch {
	case errors.Is(err, profile.ErrBioTooLarge):
		writeError(w, http.StatusRequestEntityTooLarge, "bio_too_large", err.Error())
	case errors.Is(err, profile.ErrAvatarTooLarge):
		writeError(w, http.StatusRequestEntityTooLarge, "avatar_too_large", err.Error())
	case errors.Is(err, profile.ErrUnsupportedMediaType):
		writeError(w, http.StatusUnsupportedMediaType, "unsupported_media_type", err.Error())
	case errors.Is(err, profile.ErrAvatarNotFound):
		writeError(w, http.StatusNotFound, "avatar_not_found", err.Error())
	case errors.Is(err, profile.ErrInvalidInput):
		writeError(w, http.StatusBadRequest, "invalid_profile", err.Error())
	default:
		s.logger.Error(op+" failed", "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to "+op)
	}
}

func (s *Server) handleGetUserProfile(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.authenticateJoinToken(w, r); !ok {
		return
	}
	userID, err := profile.ValidateUserID(r.PathValue("id"))
	if err != nil {
		s.writeProfileError(w, err, "get user profile")
		return
	}
	prof, err := s.profiles.Get(r.Context(), userID)
	if err != nil {
		s.writeProfileError(w, err, "get user profile")
		return
	}
	writeJSON(w, http.StatusOK, prof)
}

func (s *Server) handlePatchUserProfile(w http.ResponseWriter, r *http.Request) {
	authIdentity, ok := s.authenticateJoinToken(w, r)
	if !ok {
		return
	}
	userID, err := profile.ValidateUserID(r.PathValue("id"))
	if err != nil {
		s.writeProfileError(w, err, "update user profile")
		return
	}
	if authIdentity != userID {
		writeError(w, http.StatusForbidden, "forbidden", "users may only update their own profile")
		return
	}
	if !s.enforceMessageAccessPolicy(w, r, "profile", userID, authIdentity) {
		return
	}

	var req updateUserProfileRequest
	if err := decodeJSONLimit(w, r, &req, maxJSONBodyBytes); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if req.DisplayName == nil && req.Bio == nil {
		writeError(w, http.StatusBadRequest, "invalid_request", "at least one of display_name or bio must be provided")
		return
	}

	updated, err := s.profiles.Patch(r.Context(), userID, profile.PatchInput{
		DisplayName: req.DisplayName,
		Bio:         req.Bio,
	})
	if err != nil {
		s.writeProfileError(w, err, "update user profile")
		return
	}
	writeJSON(w, http.StatusOK, updated)
}

func (s *Server) handlePutUserAvatar(w http.ResponseWriter, r *http.Request) {
	authIdentity, ok := s.authenticateJoinToken(w, r)
	if !ok {
		return
	}
	userID, err := profile.ValidateUserID(r.PathValue("id"))
	if err != nil {
		s.writeProfileError(w, err, "upload user avatar")
		return
	}
	if authIdentity != userID {
		writeError(w, http.StatusForbidden, "forbidden", "users may only update their own avatar")
		return
	}
	if !s.enforceMessageAccessPolicy(w, r, "avatar", userID, authIdentity) {
		return
	}

	maxBytes := s.effectiveAvatarMaxBytes()
	r.Body = http.MaxBytesReader(w, r.Body, maxBytes)
	data, err := io.ReadAll(r.Body)
	if err != nil {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) {
			writeError(w, http.StatusRequestEntityTooLarge, "avatar_too_large", "avatar exceeds maximum size")
			return
		}
		writeError(w, http.StatusBadRequest, "invalid_body", "failed to read avatar payload")
		return
	}
	if int64(len(data)) > maxBytes {
		writeError(w, http.StatusRequestEntityTooLarge, "avatar_too_large", "avatar exceeds maximum size")
		return
	}

	meta, err := s.avatars.Put(r.Context(), userID, data, r.Header.Get("Content-Type"))
	if err != nil {
		s.writeProfileError(w, err, "upload user avatar")
		return
	}
	if _, err := s.profiles.SetAvatarMeta(r.Context(), userID, meta); err != nil {
		s.writeProfileError(w, err, "update avatar metadata")
		return
	}

	w.Header().Set("ETag", profile.FormatHTTPETag(meta.ETag))
	w.Header().Set("X-Content-Type-Options", "nosniff")
	writeJSON(w, http.StatusOK, avatarUploadResponse{
		UserID:      meta.UserID,
		ContentType: meta.ContentType,
		ETag:        profile.FormatHTTPETag(meta.ETag),
		SizeBytes:   meta.SizeBytes,
		UpdatedAt:   meta.UpdatedAt,
	})
}

func (s *Server) handleGetUserAvatar(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.authenticateJoinToken(w, r); !ok {
		return
	}
	userID, err := profile.ValidateUserID(r.PathValue("id"))
	if err != nil {
		s.writeProfileError(w, err, "get user avatar")
		return
	}

	obj, err := s.avatars.Get(r.Context(), userID)
	if err != nil {
		s.writeProfileError(w, err, "get user avatar")
		return
	}

	httpETag := profile.FormatHTTPETag(obj.ETag)
	w.Header().Set("ETag", httpETag)
	w.Header().Set("Cache-Control", "private, max-age=0, must-revalidate")
	w.Header().Set("X-Content-Type-Options", "nosniff")

	if profile.MatchesIfNoneMatch(r.Header.Get("If-None-Match"), obj.ETag) {
		w.WriteHeader(http.StatusNotModified)
		return
	}

	w.Header().Set("Content-Type", obj.ContentType)
	w.Header().Set("Content-Length", strconv.FormatInt(int64(len(obj.Data)), 10))
	w.Header().Set("Content-Disposition", "inline")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(obj.Data)
}

func (s *Server) handleDeleteUserAvatar(w http.ResponseWriter, r *http.Request) {
	authIdentity, ok := s.authenticateJoinToken(w, r)
	if !ok {
		return
	}
	userID, err := profile.ValidateUserID(r.PathValue("id"))
	if err != nil {
		s.writeProfileError(w, err, "delete user avatar")
		return
	}
	if authIdentity != userID {
		writeError(w, http.StatusForbidden, "forbidden", "users may only delete their own avatar")
		return
	}

	if err := s.avatars.Delete(r.Context(), userID); err != nil {
		s.writeProfileError(w, err, "delete user avatar")
		return
	}
	if _, err := s.profiles.ClearAvatarMeta(r.Context(), userID); err != nil {
		s.writeProfileError(w, err, "clear avatar metadata")
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) handleAdminResetUserBio(w http.ResponseWriter, r *http.Request) {
	principal, ok := adminauth.PrincipalFromContext(r.Context())
	if !ok {
		writeError(w, http.StatusUnauthorized, "unauthorized", "authentication required")
		return
	}

	// Strictly target the path {id}; never mutate the caller's own bio.
	targetID, err := profile.ValidateUserID(r.PathValue("id"))
	if err != nil {
		s.writeProfileError(w, err, "reset user bio")
		return
	}

	var req adminResetUserBioRequest
	if r.Body != nil {
		rawBody, readErr := io.ReadAll(http.MaxBytesReader(w, r.Body, maxAdminBioResetBodyBytes))
		if readErr != nil {
			writeError(w, http.StatusBadRequest, "invalid_request", "failed to read request body")
			return
		}
		if len(bytes.TrimSpace(rawBody)) > 0 {
			dec := json.NewDecoder(bytes.NewReader(rawBody))
			dec.DisallowUnknownFields()
			if decErr := dec.Decode(&req); decErr != nil {
				writeError(w, http.StatusBadRequest, "invalid_request", decErr.Error())
				return
			}
			if decErr := dec.Decode(&struct{}{}); !errors.Is(decErr, io.EOF) {
				writeError(w, http.StatusBadRequest, "invalid_request", "request body must contain a single JSON object")
				return
			}
		}
	}

	res, err := s.profiles.ResetBio(r.Context(), targetID)
	if err != nil {
		s.writeProfileError(w, err, "reset user bio")
		return
	}

	if _, auditErr := audit.RecordAdminBioReset(r.Context(), s.auditStore, audit.AdminBioResetRecord{
		Actor:            principal.Subject,
		Role:             string(principal.Role),
		TargetUserID:     targetID,
		Reason:           strings.TrimSpace(req.Reason),
		ClientIP:         adminauth.ClientIP(r, s.cfg.TrustedProxies),
		HadBio:           res.HadBio,
		PreviousBioBytes: res.PreviousBioBytes,
	}); auditErr != nil {
		s.logger.Warn("failed to record admin bio reset audit entry", "target_user_id", targetID, "error", auditErr)
	}

	writeJSON(w, http.StatusOK, adminResetUserBioResponse{
		UserID:  targetID,
		HadBio:  res.HadBio,
		Profile: res.Profile,
	})
}
