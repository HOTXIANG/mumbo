package api

import (
	"context"
	"errors"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/audiomix"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/presence"
)

// defaultAudioMixRateLimitPerMin bounds per-IP preference mutations (PUT/DELETE)
// so split-out toggles stay responsive without enabling wakeup storms.
const defaultAudioMixRateLimitPerMin = 240

// WithAudioMixManager wires a shared ADR-0009 mixer registry / preference store.
func WithAudioMixManager(m *audiomix.Manager) Option {
	return func(s *Server) {
		s.audioMix = m
	}
}

// serverCapabilities is the additive, non-sensitive capability object on GET /api/v1/server.
type serverCapabilities struct {
	ServerAudioMix           bool   `json:"server_audio_mix"`
	DefaultDownlinkAudioMode string `json:"default_downlink_audio_mode"`
}

// audioMixDescriptor is the additive JoinTokenResponse.audio_mix object.
type audioMixDescriptor struct {
	Mode          string `json:"mode"`
	Reason        string `json:"reason"`
	MixerIdentity string `json:"mixer_identity"`
	MixTrackName  string `json:"mix_track_name"`
	SampleRateHz  int    `json:"sample_rate_hz"`
	Channels      int    `json:"channels"`
}

type audioMixPreferencesResponse struct {
	ChannelID        string                                `json:"channel_id"`
	RoomName         string                                `json:"room_name"`
	ListenerIdentity string                                `json:"listener_identity"`
	Mode             string                                `json:"mode"`
	Reason           string                                `json:"reason"`
	PreferredMode    string                                `json:"preferred_mode,omitempty"`
	MixerIdentity    string                                `json:"mixer_identity"`
	MixTrackName     string                                `json:"mix_track_name"`
	SampleRateHz     int                                   `json:"sample_rate_hz"`
	Channels         int                                   `json:"channels"`
	Speakers         map[string]audiomix.SpeakerPreference `json:"speakers"`
	Revision         uint64                                `json:"revision"`
	AppliedRevision  uint64                                `json:"applied_revision"`
	SyncState        string                                `json:"sync_state"`
	UpdatedAt        *time.Time                            `json:"updated_at,omitempty"`
}

type audioMixSpeakerUpdate struct {
	Volume *float64 `json:"volume,omitempty"`
	Muted  *bool    `json:"muted,omitempty"`
	Split  *bool    `json:"split,omitempty"`
}

type audioMixPreferencesUpdateRequest struct {
	Identity string                            `json:"identity,omitempty"`
	Mode     *string                           `json:"mode,omitempty"`
	Speakers *map[string]audioMixSpeakerUpdate `json:"speakers,omitempty"`
}

// mixerAvailableForNode reports whether a healthy mixer worker covers nodeID
// and server mixing is enabled with a configured shared secret.
func (s *Server) mixerAvailableForNode(nodeID string) bool {
	if !s.cfg.MixerEnabled || !s.cfg.MixerSharedSecretConfigured() || s.audioMix == nil {
		return false
	}
	return s.audioMix.HealthyForNode(nodeID)
}

func (s *Server) mixerHealthyWorkers() int {
	if !s.cfg.MixerEnabled || !s.cfg.MixerSharedSecretConfigured() || s.audioMix == nil {
		return 0
	}
	return s.audioMix.HealthyWorkerCount()
}

func (s *Server) serverAudioMixCapabilities() serverCapabilities {
	caps := serverCapabilities{DefaultDownlinkAudioMode: audiomix.ModeDirect}
	if s.mixerHealthyWorkers() > 0 {
		caps.ServerAudioMix = true
		caps.DefaultDownlinkAudioMode = audiomix.ModeMixed
	}
	return caps
}

func channelIsE2EE(ch channel.Channel) bool {
	return ch.E2EEEnabled || (ch.E2EEMode != "" && ch.E2EEMode != channel.E2EEModeNone)
}

// resolveAudioMixMode applies the deterministic ADR-0009 precedence:
// E2EE > mixer availability > client override > default mixed.
func (s *Server) resolveAudioMixMode(ch channel.Channel, voiceNodeID, requested string) (mode, reason string) {
	switch {
	case channelIsE2EE(ch):
		return audiomix.ModeDirect, audiomix.ReasonE2EE
	case !s.mixerAvailableForNode(voiceNodeID):
		return audiomix.ModeDirect, audiomix.ReasonMixerUnavailable
	case requested == audiomix.ModeDirect:
		return audiomix.ModeDirect, audiomix.ReasonClientOverride
	default:
		return audiomix.ModeMixed, audiomix.ReasonDefault
	}
}

// storedPreferredMode returns the listener's stored explicit mode ("" when none).
func (s *Server) storedPreferredMode(ch channel.Channel, identity string) string {
	if s.audioMix == nil || strings.TrimSpace(identity) == "" {
		return ""
	}
	return s.audioMix.Get(ch.RoomName(), identity).Mode
}

// buildAudioMixDescriptor resolves the effective audio_mix for identity. When the
// caller omits preferred_audio_mix_mode, the listener's stored preferred mode
// (set by an earlier token request or PUT) is used so the token, GET
// preferences, and mixer assignments never disagree.
func (s *Server) buildAudioMixDescriptor(ch channel.Channel, voiceNodeID, identity, requested string) *audioMixDescriptor {
	if requested == "" {
		requested = s.storedPreferredMode(ch, identity)
	}
	mode, reason := s.resolveAudioMixMode(ch, voiceNodeID, requested)
	return &audioMixDescriptor{
		Mode:          mode,
		Reason:        reason,
		MixerIdentity: livekit.MixerIdentity,
		MixTrackName:  livekit.MixTrackName(identity),
		SampleRateHz:  livekit.MixerSampleRateHz,
		Channels:      livekit.MixerChannels,
	}
}

// parsePreferredAudioMixMode validates an optional preferred_audio_mix_mode.
func parsePreferredAudioMixMode(w http.ResponseWriter, raw string) (string, bool) {
	mode := strings.TrimSpace(raw)
	if mode == "" || audiomix.IsValidMode(mode) {
		return mode, true
	}
	writeError(w, http.StatusBadRequest, "invalid_audio_mix_mode", `preferred_audio_mix_mode must be "mixed" or "direct"`)
	return "", false
}

// rejectReservedMixerIdentity writes 403 reserved_identity when identity is mumbo-mixer.
func rejectReservedMixerIdentity(w http.ResponseWriter, identity string) bool {
	if livekit.IsMixerIdentity(identity) {
		writeError(w, http.StatusForbidden, "reserved_identity", "identity is reserved for the server audio mixer")
		return true
	}
	return false
}

// finalizeTokenAudioMix attaches the effective audio_mix descriptor and records
// an explicit preferred mode so the owning mixer learns it.
func (s *Server) finalizeTokenAudioMix(resp *joinTokenResponse, ch channel.Channel, voiceNodeID, requested string) {
	if resp == nil {
		return
	}
	if requested != "" && s.audioMix != nil {
		if _, _, err := s.audioMix.SetPreferredMode(ch.RoomName(), resp.Identity, requested); err != nil {
			if !errors.Is(err, audiomix.ErrStoreFull) {
				s.logger.Warn("record preferred audio mix mode failed", "channel_id", ch.ID, "error", err)
			}
			// The mixer never learned the request; report the mode it will
			// actually apply (the stored one) so token, preferences, and
			// assignments stay consistent.
			requested = ""
		}
	}
	resp.AudioMix = s.buildAudioMixDescriptor(ch, voiceNodeID, resp.Identity, requested)
}

// wireAudioMixListeners keeps mixer assignments change-driven.
func (s *Server) wireAudioMixListeners() {
	if s.audioMix == nil {
		return
	}
	mgr := s.audioMix
	if s.channels != nil {
		// Track E2EE state so the mixer is evicted only on a non-E2EE -> E2EE
		// transition, not on every later update of an already-E2EE channel.
		var e2eeMu sync.Mutex
		e2ee := make(map[string]bool)
		for _, ch := range s.channels.List() {
			if channelIsE2EE(ch) {
				e2ee[ch.ID] = true
			}
		}
		s.channels.AddChangeListener(func(ev channel.ChangeEvent) {
			switch ev.Type {
			case channel.EventDeleted:
				e2eeMu.Lock()
				delete(e2ee, ev.ChannelID)
				e2eeMu.Unlock()
				if ev.Channel != nil {
					mgr.DeleteRoom(ev.Channel.RoomName())
				}
			case channel.EventCreated, channel.EventUpdated:
				if ev.Channel != nil {
					now := channelIsE2EE(*ev.Channel)
					e2eeMu.Lock()
					was := e2ee[ev.Channel.ID]
					if now {
						e2ee[ev.Channel.ID] = true
					} else {
						delete(e2ee, ev.Channel.ID)
					}
					e2eeMu.Unlock()
					if now && !was && ev.Type == channel.EventUpdated {
						s.evictMixerFromRoom(*ev.Channel)
					}
				}
			}
			mgr.Bump()
		})
	}
	if s.presence != nil {
		mgr.SetLivenessCheck(s.presence.HasParticipant)
		s.presence.AddChangeListener(func(presence.ChangeEvent) {
			mgr.Bump()
		})
	}
}

// evictMixerFromRoom fail-closes a channel that switched to E2EE while live by
// removing any hidden mumbo-mixer participant from its voice room. It runs
// asynchronously so channel updates never block on LiveKit; "not found" is ignored.
func (s *Server) evictMixerFromRoom(ch channel.Channel) {
	voiceRT, _, _, err := s.resolveChannelNodes(ch)
	if err != nil || voiceRT.Rooms == nil {
		return
	}
	rooms := voiceRT.Rooms
	room := ch.RoomName()
	channelID := ch.ID
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), roomCallTimeout)
		defer cancel()
		err := rooms.RemoveParticipant(ctx, room, livekit.MixerIdentity)
		if err != nil && !errors.Is(err, livekit.ErrParticipantNotFound) && !livekit.IsUncreatedRoomError(err) && !errors.Is(err, livekit.ErrRoomNotFound) {
			s.logger.Warn("evict server mixer from E2EE channel failed", "channel_id", channelID, "room_name", room, "error", err)
			return
		}
		if err == nil {
			s.eventLog.Record("mixer_evicted_e2ee", channelID, map[string]any{"channel_id": channelID, "room_name": room})
		}
	}()
}

// authorizeAudioMixRequest authenticates the caller's unexpired join JWT for the
// channel's voice room and returns the channel, voice node ID, and identity.
func (s *Server) authorizeAudioMixRequest(w http.ResponseWriter, r *http.Request) (channel.Channel, string, string, bool) {
	id := strings.TrimSpace(r.PathValue("id"))
	ch, err := s.channels.Get(id)
	if err != nil {
		if errors.Is(err, channel.ErrNotFound) {
			writeError(w, http.StatusNotFound, "channel_not_found", err.Error())
			return channel.Channel{}, "", "", false
		}
		s.logger.Error("lookup channel failed", "channel_id", id, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to look up channel")
		return channel.Channel{}, "", "", false
	}
	voiceRT, _, _, err := s.resolveChannelNodes(ch)
	if err != nil {
		writeNodeRegistryError(w, err)
		return channel.Channel{}, "", "", false
	}
	authIdentity, tokenRoom, ok := s.authenticateJoinTokenWithVerifier(w, r, voiceRT.IdentityVerifier)
	if !ok {
		return channel.Channel{}, "", "", false
	}
	if tokenRoom != ch.RoomName() {
		writeError(w, http.StatusForbidden, "forbidden", "join token room does not match target channel")
		return channel.Channel{}, "", "", false
	}
	if !verifyAudioMixIdentityClaims(w, authIdentity, r.URL.Query().Get("identity"), r.Header.Get("X-Mumbo-Identity")) {
		return channel.Channel{}, "", "", false
	}
	return ch, voiceRT.Node.ID, authIdentity, true
}

func verifyAudioMixIdentityClaims(w http.ResponseWriter, authIdentity string, claimed ...string) bool {
	for _, c := range claimed {
		if trimmed := strings.TrimSpace(c); trimmed != "" && trimmed != authIdentity {
			writeError(w, http.StatusForbidden, "identity_mismatch", "authenticated identity does not match requested listener")
			return false
		}
	}
	return true
}

func (s *Server) buildAudioMixPreferencesResponse(ch channel.Channel, voiceNodeID string, pref audiomix.Preference) audioMixPreferencesResponse {
	mode, reason := s.resolveAudioMixMode(ch, voiceNodeID, pref.Mode)
	speakers := pref.Speakers
	if speakers == nil {
		speakers = map[string]audiomix.SpeakerPreference{}
	}
	resp := audioMixPreferencesResponse{
		ChannelID:        ch.ID,
		RoomName:         ch.RoomName(),
		ListenerIdentity: pref.ListenerIdentity,
		Mode:             mode,
		Reason:           reason,
		PreferredMode:    pref.Mode,
		MixerIdentity:    livekit.MixerIdentity,
		MixTrackName:     livekit.MixTrackName(pref.ListenerIdentity),
		SampleRateHz:     livekit.MixerSampleRateHz,
		Channels:         livekit.MixerChannels,
		Speakers:         speakers,
		Revision:         pref.Revision,
		AppliedRevision:  pref.AppliedRevision,
		SyncState:        audiomix.SyncState(reason, pref),
	}
	if !pref.UpdatedAt.IsZero() {
		ts := pref.UpdatedAt.UTC()
		resp.UpdatedAt = &ts
	}
	return resp
}

func (s *Server) writeAudioMixStoreError(w http.ResponseWriter, err error) {
	switch {
	case errors.Is(err, audiomix.ErrStoreFull):
		writeError(w, http.StatusServiceUnavailable, "audio_mix_store_full", "audio mix preference capacity exhausted; retry later")
	case errors.Is(err, audiomix.ErrInvalidInput):
		writeError(w, http.StatusBadRequest, "invalid_audio_mix_preference", err.Error())
	default:
		s.logger.Error("audio mix preference update failed", "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to update audio mix preferences")
	}
}

func (s *Server) handleGetAudioMixPreferences(w http.ResponseWriter, r *http.Request) {
	ch, nodeID, identity, ok := s.authorizeAudioMixRequest(w, r)
	if !ok {
		return
	}
	pref := s.audioMix.Get(ch.RoomName(), identity)
	w.Header().Set("Cache-Control", "no-store")
	writeJSON(w, http.StatusOK, s.buildAudioMixPreferencesResponse(ch, nodeID, pref))
}

func (s *Server) handlePutAudioMixPreferences(w http.ResponseWriter, r *http.Request) {
	ch, nodeID, identity, ok := s.authorizeAudioMixRequest(w, r)
	if !ok {
		return
	}
	var req audioMixPreferencesUpdateRequest
	if err := decodeJSON(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if !verifyAudioMixIdentityClaims(w, identity, req.Identity) {
		return
	}
	var mode *string
	if req.Mode != nil {
		m := strings.TrimSpace(*req.Mode)
		if !audiomix.IsValidMode(m) {
			writeError(w, http.StatusBadRequest, "invalid_audio_mix_mode", `mode must be "mixed" or "direct"`)
			return
		}
		mode = &m
	}
	var speakers map[string]audiomix.SpeakerPreference
	if req.Speakers != nil {
		raw := *req.Speakers
		if len(raw) > audiomix.MaxSpeakers {
			writeError(w, http.StatusBadRequest, "invalid_audio_mix_preference", "speakers map exceeds 128 entries")
			return
		}
		speakers = make(map[string]audiomix.SpeakerPreference, len(raw))
		for key, upd := range raw {
			pref := audiomix.SpeakerPreference{Volume: audiomix.DefaultVolume}
			if upd.Volume != nil {
				pref.Volume = *upd.Volume
			}
			if upd.Muted != nil {
				pref.Muted = *upd.Muted
			}
			if upd.Split != nil {
				pref.Split = *upd.Split
			}
			speakers[key] = pref
		}
		if err := audiomix.ValidateSpeakers(speakers); err != nil {
			writeError(w, http.StatusBadRequest, "invalid_audio_mix_preference", err.Error())
			return
		}
	}
	if channelIsE2EE(ch) && mode != nil && *mode == audiomix.ModeMixed {
		writeError(w, http.StatusConflict, "e2ee_mix_forbidden", "server-side mixing is forbidden on E2EE channels")
		return
	}
	pref, err := s.audioMix.Update(ch.RoomName(), identity, mode, speakers)
	if err != nil {
		s.writeAudioMixStoreError(w, err)
		return
	}
	s.eventLog.Record("audio_mix_preferences_updated", ch.ID, map[string]any{
		"channel_id":    ch.ID,
		"room_name":     ch.RoomName(),
		"identity":      identity,
		"revision":      pref.Revision,
		"speaker_count": len(pref.Speakers),
	})
	w.Header().Set("Cache-Control", "no-store")
	writeJSON(w, http.StatusOK, s.buildAudioMixPreferencesResponse(ch, nodeID, pref))
}

func (s *Server) handleDeleteAudioMixPreferences(w http.ResponseWriter, r *http.Request) {
	ch, nodeID, identity, ok := s.authorizeAudioMixRequest(w, r)
	if !ok {
		return
	}
	pref, err := s.audioMix.Reset(ch.RoomName(), identity)
	if err != nil {
		s.writeAudioMixStoreError(w, err)
		return
	}
	s.eventLog.Record("audio_mix_preferences_reset", ch.ID, map[string]any{
		"channel_id": ch.ID,
		"room_name":  ch.RoomName(),
		"identity":   identity,
		"revision":   pref.Revision,
	})
	w.Header().Set("Cache-Control", "no-store")
	writeJSON(w, http.StatusOK, s.buildAudioMixPreferencesResponse(ch, nodeID, pref))
}
