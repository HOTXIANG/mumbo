package api

import (
	"context"
	"errors"
	"net/http"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/HOTXIANG/mumbo/server/internal/acl"
	"github.com/HOTXIANG/mumbo/server/internal/adminauth"
	"github.com/HOTXIANG/mumbo/server/internal/channel"
	"github.com/HOTXIANG/mumbo/server/internal/livekit"
)

// WithACLStore wires a custom acl.Store for inherited channel ACL persistence.
func WithACLStore(store acl.Store) Option {
	return func(s *Server) {
		s.acl = store
	}
}

func (s *Server) registerAdminACLRoutes(mux *http.ServeMux) {
	if s.admin == nil {
		return
	}
	if s.acl == nil {
		s.acl = acl.NewMemoryStore()
	}
	wrap := func(minRole adminauth.Role, h http.HandlerFunc) http.Handler {
		return adminSecurityHeadersMiddleware(s.admin.RequireRole(minRole, h))
	}
	mux.Handle("GET /api/v1/admin/channels/{id}/acl", wrap(adminauth.RoleViewer, s.handleAdminGetChannelACL))
	mux.Handle("PUT /api/v1/admin/channels/{id}/acl", wrap(adminauth.RoleAdmin, s.handleAdminPutChannelACL))
}

type channelWithPermissions struct {
	channel.Channel
	MyPermissions *acl.EffectivePermissions `json:"my_permissions,omitempty"`
}

type channelACLResponse struct {
	ChannelID        string                   `json:"channel_id"`
	InheritParentACL bool                     `json:"inherit_parent_acl"`
	Rules            []acl.Rule               `json:"rules"`
	InheritedRules   []acl.InheritedRule      `json:"inherited_rules"`
	Version          int64                    `json:"version"`
	UpdatedAt        time.Time                `json:"updated_at"`
	EffectiveSummary acl.EffectivePermissions `json:"effective_summary"`
}

type putChannelACLRequest struct {
	InheritParentACL *bool      `json:"inherit_parent_acl,omitempty"`
	Rules            []acl.Rule `json:"rules"`
	Version          int64      `json:"version,omitempty"`
}

type aclSyncError struct {
	ChannelID string `json:"channel_id"`
	RoomName  string `json:"room_name"`
	Identity  string `json:"identity"`
	Action    string `json:"action"`
	Error     string `json:"error"`
}

type putChannelACLResponse struct {
	channelACLResponse
	AffectedChannelIDs []string       `json:"affected_channel_ids"`
	SyncedParticipants int            `json:"synced_participants"`
	SyncErrors         []aclSyncError `json:"sync_errors"`
}

func (s *Server) handleAdminGetChannelACL(w http.ResponseWriter, r *http.Request) {
	id := strings.TrimSpace(r.PathValue("id"))
	if id == "" {
		writeError(w, http.StatusBadRequest, "invalid_channel_id", "channel id is required")
		return
	}
	if s.channels == nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "channel store is not configured")
		return
	}
	if _, err := s.channels.Get(id); err != nil {
		if errors.Is(err, channel.ErrNotFound) {
			writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
			return
		}
		s.logger.Error("lookup channel for acl failed", "channel_id", id, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to look up channel")
		return
	}

	resp, err := s.buildChannelACLResponse(r.Context(), id, callerSubjectFromAdminRequest(r))
	if err != nil {
		s.writeACLError(w, err, "get channel acl")
		return
	}
	if resp.Version > 0 {
		setETag(w, resp.Version)
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleAdminPutChannelACL(w http.ResponseWriter, r *http.Request) {
	principal, _ := adminauth.PrincipalFromContext(r.Context())
	id := strings.TrimSpace(r.PathValue("id"))
	if id == "" {
		writeError(w, http.StatusBadRequest, "invalid_channel_id", "channel id is required")
		return
	}
	if s.channels == nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "channel store is not configured")
		return
	}
	if _, err := s.channels.Get(id); err != nil {
		if errors.Is(err, channel.ErrNotFound) {
			writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
			return
		}
		s.logger.Error("lookup channel for acl update failed", "channel_id", id, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to look up channel")
		return
	}

	var req putChannelACLRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}

	expectedVersion, err := resolveExpectedVersion(r.Header.Get("If-Match"), req.Version)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}

	inheritParent := true
	if req.InheritParentACL != nil {
		inheritParent = *req.InheritParentACL
	}

	if s.acl == nil {
		s.acl = acl.NewMemoryStore()
	}

	saved, err := s.acl.Put(r.Context(), acl.PutInput{
		ChannelID:        id,
		InheritParentACL: inheritParent,
		Rules:            req.Rules,
		ExpectedVersion:  expectedVersion,
	})
	if err != nil {
		s.writeACLError(w, err, "update channel acl")
		return
	}

	affectedIDs, syncedCount, syncErrors := s.syncChannelACLs(r.Context(), id)

	base, err := s.buildChannelACLResponse(r.Context(), id, callerSubjectFromAdminRequest(r))
	if err != nil {
		s.writeACLError(w, err, "build channel acl response")
		return
	}

	s.metrics.RecordModerationAction("update_channel_acl")
	s.emitPolicyAudit(r.Context(), "channel_acl_updated", principal, id, map[string]any{
		"channel_id":          id,
		"inherit_parent_acl":  saved.InheritParentACL,
		"rule_count":          len(saved.Rules),
		"version":             saved.Version,
		"affected_channels":   len(affectedIDs),
		"synced_participants": syncedCount,
		"sync_error_count":    len(syncErrors),
	})

	setETag(w, saved.Version)
	writeJSON(w, http.StatusOK, putChannelACLResponse{
		channelACLResponse: base,
		AffectedChannelIDs: affectedIDs,
		SyncedParticipants: syncedCount,
		SyncErrors:         syncErrors,
	})
}

func (s *Server) buildChannelACLResponse(ctx context.Context, channelID string, subject acl.Subject) (channelACLResponse, error) {
	path, err := s.channels.Ancestors(channelID)
	if err != nil {
		return channelACLResponse{}, err
	}
	allACLs := map[string]acl.ChannelACL{}
	if s.acl != nil {
		loaded, err := s.acl.List(ctx)
		if err != nil {
			return channelACLResponse{}, err
		}
		allACLs = loaded
	}

	current := acl.DefaultChannelACL(channelID)
	if stored, ok := allACLs[channelID]; ok {
		current = stored
	}
	rules := current.Rules
	if rules == nil {
		rules = []acl.Rule{}
	}
	inherited := acl.CollectInheritedRules(path, allACLs)
	if inherited == nil {
		inherited = []acl.InheritedRule{}
	}
	summary := acl.Evaluate(path, allACLs, subject)

	return channelACLResponse{
		ChannelID:        channelID,
		InheritParentACL: current.InheritParentACL,
		Rules:            rules,
		InheritedRules:   inherited,
		Version:          current.Version,
		UpdatedAt:        current.UpdatedAt,
		EffectiveSummary: summary,
	}, nil
}

func (s *Server) evaluateChannelPermissions(ctx context.Context, channelID string, subject acl.Subject) (acl.EffectivePermissions, error) {
	path, err := s.channels.Ancestors(channelID)
	if err != nil {
		return acl.EffectivePermissions{}, err
	}
	if s.acl == nil {
		return acl.Evaluate(path, nil, subject), nil
	}
	allACLs, err := s.acl.List(ctx)
	if err != nil {
		return acl.EffectivePermissions{}, err
	}
	return acl.Evaluate(path, allACLs, subject), nil
}

func (s *Server) syncChannelACLs(ctx context.Context, rootID string) ([]string, int, []aclSyncError) {
	affectedIDs, err := s.channels.DescendantIDs(rootID)
	if err != nil {
		affectedIDs = []string{rootID}
	}
	syncErrors := []aclSyncError{}
	if s.rooms == nil {
		return affectedIDs, 0, syncErrors
	}

	allACLs := map[string]acl.ChannelACL{}
	if s.acl != nil {
		loaded, err := s.acl.List(ctx)
		if err != nil {
			syncErrors = append(syncErrors, aclSyncError{
				ChannelID: rootID,
				Action:    "load_acls",
				Error:     err.Error(),
			})
			return affectedIDs, 0, syncErrors
		}
		allACLs = loaded
	}

	synced := 0
	for _, chID := range affectedIDs {
		ch, err := s.channels.Get(chID)
		if err != nil {
			continue
		}
		path, err := s.channels.Ancestors(chID)
		if err != nil {
			syncErrors = append(syncErrors, aclSyncError{
				ChannelID: ch.ID,
				RoomName:  ch.RoomName(),
				Action:    "resolve_ancestors",
				Error:     err.Error(),
			})
			continue
		}

		listCtx, listCancel := context.WithTimeout(ctx, roomCallTimeout)
		participants, err := s.rooms.ListParticipants(listCtx, ch.RoomName())
		listCancel()
		if err != nil {
			if livekit.IsUncreatedRoomError(err) || errors.Is(err, livekit.ErrRoomNotFound) {
				continue
			}
			syncErrors = append(syncErrors, aclSyncError{
				ChannelID: ch.ID,
				RoomName:  ch.RoomName(),
				Action:    "list_participants",
				Error:     err.Error(),
			})
			continue
		}

		for _, p := range participants {
			perms := acl.Evaluate(path, allACLs, acl.Subject{Identity: p.Identity})
			if !perms.Enter {
				rmCtx, rmCancel := context.WithTimeout(ctx, roomCallTimeout)
				err := s.rooms.RemoveParticipant(rmCtx, ch.RoomName(), p.Identity)
				rmCancel()
				if err != nil && !errors.Is(err, livekit.ErrParticipantNotFound) && !livekit.IsUncreatedRoomError(err) {
					syncErrors = append(syncErrors, aclSyncError{
						ChannelID: ch.ID,
						RoomName:  ch.RoomName(),
						Identity:  p.Identity,
						Action:    "remove_participant",
						Error:     err.Error(),
					})
					continue
				}
				if s.presence != nil {
					s.presence.RemoveParticipant(ch.RoomName(), p.Identity)
				}
				if s.eventLog != nil {
					s.eventLog.Record("acl_participant_removed", ch.ID, map[string]any{
						"channel_id": ch.ID,
						"room_name":  ch.RoomName(),
						"identity":   p.Identity,
						"reason":     "enter_denied_by_acl",
					})
				}
				synced++
				continue
			}

			sources := perms.PublishSources()
			canPublish := len(sources) > 0
			canPublishData := perms.CanPublishData()
			var canSubscribe *bool
			if s.presence != nil {
				if mod, ok := s.presence.GetModerationState(ch.RoomName(), p.Identity); ok {
					if mod.Deafened {
						canPublish = false
						sub := false
						canSubscribe = &sub
					} else if mod.Muted {
						canPublish = false
					}
				}
			}

			updCtx, updCancel := context.WithTimeout(ctx, roomCallTimeout)
			_, err := s.rooms.UpdateParticipant(updCtx, livekit.UpdateParticipantRequest{
				RoomName: ch.RoomName(),
				Identity: p.Identity,
				Permission: &livekit.ParticipantPermissionUpdate{
					CanSubscribe:      canSubscribe,
					CanPublish:        &canPublish,
					CanPublishData:    &canPublishData,
					CanPublishSources: sources,
					SetPublishSources: true,
				},
			})
			updCancel()
			if err != nil {
				if errors.Is(err, livekit.ErrParticipantNotFound) || livekit.IsUncreatedRoomError(err) {
					continue
				}
				syncErrors = append(syncErrors, aclSyncError{
					ChannelID: ch.ID,
					RoomName:  ch.RoomName(),
					Identity:  p.Identity,
					Action:    "update_participant",
					Error:     err.Error(),
				})
				continue
			}

			// Mute any actively published tracks whose source is now disallowed.
			tracks := p.Tracks
			if len(tracks) == 0 && len(p.AudioTracks) > 0 {
				tracks = make([]livekit.TrackSnapshot, len(p.AudioTracks))
				for i, at := range p.AudioTracks {
					if at.Source == "" {
						at.Source = "microphone"
					}
					tracks[i] = at
				}
			}
			for _, tr := range tracks {
				if tr.Muted || strings.TrimSpace(tr.SID) == "" {
					continue
				}
				source := strings.ToLower(strings.TrimSpace(tr.Source))
				if source == "" && strings.EqualFold(tr.Type, "audio") {
					source = "microphone"
				}
				if source == "" || perms.AllowsTrackSource(source) {
					continue
				}
				muteCtx, muteCancel := context.WithTimeout(ctx, roomCallTimeout)
				mErr := s.rooms.MutePublishedTrack(muteCtx, ch.RoomName(), p.Identity, tr.SID, true)
				muteCancel()
				if mErr != nil && !errors.Is(mErr, livekit.ErrParticipantNotFound) && !livekit.IsUncreatedRoomError(mErr) {
					syncErrors = append(syncErrors, aclSyncError{
						ChannelID: ch.ID,
						RoomName:  ch.RoomName(),
						Identity:  p.Identity,
						Action:    "mute_published_track",
						Error:     mErr.Error(),
					})
				}
			}
			synced++
		}
	}

	return affectedIDs, synced, syncErrors
}

func (s *Server) writeACLError(w http.ResponseWriter, err error, op string) {
	switch {
	case errors.Is(err, acl.ErrInvalidInput):
		writeError(w, http.StatusBadRequest, "invalid_acl", err.Error())
	case errors.Is(err, acl.ErrConflict):
		writeError(w, http.StatusConflict, "version_conflict", err.Error())
	case errors.Is(err, acl.ErrNotFound), errors.Is(err, channel.ErrNotFound):
		writeError(w, http.StatusNotFound, "not_found", err.Error())
	default:
		s.logger.Error(op+" failed", "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to "+op)
	}
}

func callerSubjectFromAdminRequest(r *http.Request) acl.Subject {
	if q := strings.TrimSpace(r.URL.Query().Get("identity")); q != "" && utf8.RuneCountInString(q) <= maxIdentityLength {
		role := strings.TrimSpace(r.URL.Query().Get("role"))
		if role != "" {
			return acl.Subject{
				Identity: q,
				Roles:    []string{role},
			}
		}
		return acl.Subject{Identity: q}
	}
	principal, ok := adminauth.PrincipalFromContext(r.Context())
	if !ok {
		return acl.Subject{}
	}
	return acl.Subject{
		Identity: principal.Subject,
		Roles:    []string{string(principal.Role)},
		IsAdmin:  principal.Role.Allows(adminauth.RoleAdmin),
	}
}

func callerIdentityFromPublicRequest(r *http.Request) string {
	identity := strings.TrimSpace(r.URL.Query().Get("identity"))
	if identity == "" {
		identity = strings.TrimSpace(r.Header.Get("X-Mumbo-Identity"))
	}
	if utf8.RuneCountInString(identity) > maxIdentityLength {
		return ""
	}
	return identity
}
