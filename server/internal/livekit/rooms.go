package livekit

import (
	"context"
	"errors"
	"fmt"
	"math"
	"math/rand/v2"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/livekit/protocol/auth"
	lkproto "github.com/livekit/protocol/livekit"
	"github.com/twitchtv/twirp"
)

const (
	defaultRoomMaxAttempts    = 3
	defaultRoomRetryBaseDelay = 100 * time.Millisecond
	defaultRoomRetryMaxDelay  = 2 * time.Second
	defaultRoomTokenTTL       = time.Minute
	defaultRoomHTTPTimeout    = 5 * time.Second
)

func newDefaultHTTPClient(timeout time.Duration) *http.Client {
	if timeout <= 0 {
		timeout = defaultRoomHTTPTimeout
	}
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.MaxIdleConns = 100
	transport.MaxIdleConnsPerHost = 20
	transport.IdleConnTimeout = 90 * time.Second
	transport.TLSHandshakeTimeout = 5 * time.Second
	return &http.Client{
		Timeout:   timeout,
		Transport: transport,
	}
}

// RoomSnapshot captures minimal live room state from LiveKit.
type RoomSnapshot struct {
	Name            string
	NumParticipants uint32
	MaxParticipants uint32
	Metadata        string
}

// TrackSnapshot captures minimal live track state from LiveKit.
type TrackSnapshot struct {
	SID    string
	Type   string
	Source string
	Muted  bool
}

// TrackStatsSnapshot captures structured per-track metadata from LiveKit
// RoomService.GetParticipant for operator diagnostics.
type TrackStatsSnapshot struct {
	SID       string   `json:"sid"`
	Name      string   `json:"name,omitempty"`
	Type      string   `json:"type"`
	Source    string   `json:"source"`
	MimeType  string   `json:"mime_type,omitempty"`
	Codecs    []string `json:"codecs,omitempty"`
	Muted     bool     `json:"muted"`
	Simulcast bool     `json:"simulcast"`
	Width     uint32   `json:"width,omitempty"`
	Height    uint32   `json:"height,omitempty"`
}

// ParticipantStatsPermission captures core publish/subscribe permissions from LiveKit.
type ParticipantStatsPermission struct {
	CanPublish     bool `json:"can_publish"`
	CanSubscribe   bool `json:"can_subscribe"`
	CanPublishData bool `json:"can_publish_data"`
}

// ParticipantStatsSnapshot captures structured participant state and track metadata
// from LiveKit RoomService.GetParticipant.
type ParticipantStatsSnapshot struct {
	Identity    string                     `json:"identity"`
	Name        string                     `json:"name"`
	SID         string                     `json:"sid"`
	RoomName    string                     `json:"room_name"`
	State       string                     `json:"state"`
	JoinedAt    time.Time                  `json:"joined_at"`
	IsPublisher bool                       `json:"is_publisher"`
	Region      string                     `json:"region,omitempty"`
	Permission  ParticipantStatsPermission `json:"permission"`
	Tracks      []TrackStatsSnapshot       `json:"tracks"`
}

// ParticipantInspector fetches a single participant's track and permission snapshot
// from LiveKit RoomService.GetParticipant.
type ParticipantInspector interface {
	GetParticipant(ctx context.Context, roomName, identity string) (*ParticipantStatsSnapshot, error)
}

// ParticipantSnapshot captures minimal live participant state from LiveKit.
type ParticipantSnapshot struct {
	Identity            string
	Name                string
	RoomName            string
	Metadata            string
	Attributes          map[string]string
	IsMuted             bool
	CanSubscribe        bool
	CanPublish          bool
	CanPublishData      bool
	CanPublishSources   []string
	CanUpdateMetadata   bool
	CanSubscribeMetrics bool
	Hidden              bool
	Agent               bool
	Recorder            bool
	AudioTracks         []TrackSnapshot
	Tracks              []TrackSnapshot
	JoinedAt            time.Time
}

// RoomManager manages LiveKit room lifecycle, queries live room state, and
// performs room moderation and ACL actions via LiveKit RoomService RPCs.
type RoomManager interface {
	EnsureRoom(ctx context.Context, roomName string, maxUsers int) error
	DeleteRoom(ctx context.Context, roomName string) error
	ListRooms(ctx context.Context) ([]RoomSnapshot, error)
	ListParticipants(ctx context.Context, roomName string) ([]ParticipantSnapshot, error)
	RemoveParticipant(ctx context.Context, roomName, identity string) error
	MutePublishedTrack(ctx context.Context, roomName, identity, trackSID string, muted bool) error
	UpdateParticipant(ctx context.Context, req UpdateParticipantRequest) (*ParticipantSnapshot, error)
	MoveParticipant(ctx context.Context, roomName, identity, destinationRoom string) error
	PerformRpc(ctx context.Context, roomName, destinationIdentity, method, payload string, responseTimeoutMs uint32) (string, error)
	UpdateRoomMetadata(ctx context.Context, roomName, metadata string) (*RoomSnapshot, error)
	UpdateSubscriptions(ctx context.Context, roomName, identity string, trackSIDs []string, subscribe bool) error
	SendData(ctx context.Context, roomName string, data []byte, kind lkproto.DataPacket_Kind, topic string, destinationIdentities []string) error
}

// RoomManagerOption configures a TwirpRoomManager.
type RoomManagerOption func(*TwirpRoomManager)

// WithHTTPClient overrides the underlying HTTP client used for Twirp requests.
func WithHTTPClient(client lkproto.HTTPClient) RoomManagerOption {
	return func(m *TwirpRoomManager) {
		if client != nil {
			m.httpClient = client
		}
	}
}

// WithMaxAttempts overrides the maximum number of attempts per RPC call.
func WithMaxAttempts(attempts int) RoomManagerOption {
	return func(m *TwirpRoomManager) {
		if attempts > 0 {
			m.maxAttempts = attempts
		}
	}
}

// WithRetryBaseDelay overrides the initial exponential backoff delay between retries.
func WithRetryBaseDelay(delay time.Duration) RoomManagerOption {
	return func(m *TwirpRoomManager) {
		if delay >= 0 {
			m.retryBaseDelay = delay
		}
	}
}

// WithRetryMaxDelay overrides the maximum backoff cap between retries.
func WithRetryMaxDelay(delay time.Duration) RoomManagerOption {
	return func(m *TwirpRoomManager) {
		if delay >= 0 {
			m.retryMaxDelay = delay
		}
	}
}

// WithHTTPTimeout overrides the default HTTP client timeout for Twirp requests
// when a custom HTTP client is not supplied.
func WithHTTPTimeout(timeout time.Duration) RoomManagerOption {
	return func(m *TwirpRoomManager) {
		if timeout > 0 {
			m.httpTimeout = timeout
		}
	}
}

// WithJitterSource overrides the [0,1) random source used for full-jitter backoff.
func WithJitterSource(fn func() float64) RoomManagerOption {
	return func(m *TwirpRoomManager) {
		if fn != nil {
			m.jitterFn = fn
		}
	}
}

// WithAdminTokenTTL overrides the validity duration of signed Twirp admin JWTs.
func WithAdminTokenTTL(ttl time.Duration) RoomManagerOption {
	return func(m *TwirpRoomManager) {
		if ttl > 0 {
			m.tokenTTL = ttl
		}
	}
}

// TwirpRoomManager implements RoomManager via LiveKit's Twirp RoomService API.
type TwirpRoomManager struct {
	baseURL        string
	apiKey         string
	apiSecret      string
	tokenTTL       time.Duration
	maxAttempts    int
	retryBaseDelay time.Duration
	retryMaxDelay  time.Duration
	httpTimeout    time.Duration
	jitterFn       func() float64
	httpClient     lkproto.HTTPClient
	client         lkproto.RoomService
	egressClient   lkproto.Egress
	ingressClient  lkproto.Ingress
	agents         lkproto.AgentDispatchService
}

// NormalizeHTTPBaseURL converts ws:// and wss:// URLs into http:// and https://
// base URLs suitable for LiveKit Twirp RPC calls.
func NormalizeHTTPBaseURL(raw string) (string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", errors.New("livekit URL must not be empty")
	}
	u, err := url.Parse(trimmed)
	if err != nil {
		return "", fmt.Errorf("invalid livekit URL %q: %w", raw, err)
	}
	switch strings.ToLower(u.Scheme) {
	case "ws":
		u.Scheme = "http"
	case "wss":
		u.Scheme = "https"
	case "http", "https":
		u.Scheme = strings.ToLower(u.Scheme)
	default:
		return "", fmt.Errorf("unsupported livekit URL scheme %q", u.Scheme)
	}
	if u.Host == "" {
		return "", fmt.Errorf("livekit URL %q must include a host", raw)
	}
	u.RawQuery = ""
	u.Fragment = ""
	return strings.TrimRight(u.String(), "/"), nil
}

// NewTwirpRoomManager constructs a TwirpRoomManager targeting the given LiveKit URL.
func NewTwirpRoomManager(livekitURL, apiKey, apiSecret string, opts ...RoomManagerOption) (*TwirpRoomManager, error) {
	baseURL, err := NormalizeHTTPBaseURL(livekitURL)
	if err != nil {
		return nil, err
	}
	apiKey = strings.TrimSpace(apiKey)
	apiSecret = strings.TrimSpace(apiSecret)
	if apiKey == "" || apiSecret == "" {
		return nil, ErrInvalidCredentials
	}

	m := &TwirpRoomManager{
		baseURL:        baseURL,
		apiKey:         apiKey,
		apiSecret:      apiSecret,
		tokenTTL:       defaultRoomTokenTTL,
		maxAttempts:    defaultRoomMaxAttempts,
		retryBaseDelay: defaultRoomRetryBaseDelay,
		retryMaxDelay:  defaultRoomRetryMaxDelay,
		httpTimeout:    defaultRoomHTTPTimeout,
		jitterFn:       rand.Float64,
	}
	for _, opt := range opts {
		if opt != nil {
			opt(m)
		}
	}
	if m.httpClient == nil {
		m.httpClient = newDefaultHTTPClient(m.httpTimeout)
	}
	m.client = lkproto.NewRoomServiceProtobufClient(m.baseURL, m.httpClient)
	m.egressClient = lkproto.NewEgressProtobufClient(m.baseURL, m.httpClient)
	m.ingressClient = lkproto.NewIngressProtobufClient(m.baseURL, m.httpClient)
	m.agents = lkproto.NewAgentDispatchServiceProtobufClient(m.baseURL, m.httpClient)
	return m, nil
}

// BaseURL returns the normalized HTTP(S) base URL used for Twirp RPC calls.
func (m *TwirpRoomManager) BaseURL() string {
	return m.baseURL
}

// EnsureRoom creates a LiveKit room with the given capacity, treating an
// already-existing room as success.
func (m *TwirpRoomManager) EnsureRoom(ctx context.Context, roomName string, maxUsers int) error {
	roomName = strings.TrimSpace(roomName)
	if roomName == "" {
		return errors.New("room name must not be empty")
	}
	if maxUsers < 0 {
		return errors.New("max users must be non-negative")
	}
	var maxParticipants uint32
	if maxUsers > 0 {
		if uint64(maxUsers) > math.MaxUint32 {
			maxParticipants = math.MaxUint32
		} else {
			maxParticipants = uint32(maxUsers)
		}
	}

	grant := &auth.VideoGrant{RoomCreate: true}
	return m.doWithRetry(ctx, grant, func(callCtx context.Context) error {
		_, err := m.client.CreateRoom(callCtx, &lkproto.CreateRoomRequest{
			Name:            roomName,
			MaxParticipants: maxParticipants,
		})
		if isTwirpCode(err, twirp.AlreadyExists) {
			return nil
		}
		return err
	})
}

// DeleteRoom removes a LiveKit room, treating a missing room as success.
func (m *TwirpRoomManager) DeleteRoom(ctx context.Context, roomName string) error {
	roomName = strings.TrimSpace(roomName)
	if roomName == "" {
		return errors.New("room name must not be empty")
	}

	grant := &auth.VideoGrant{RoomCreate: true}
	return m.doWithRetry(ctx, grant, func(callCtx context.Context) error {
		_, err := m.client.DeleteRoom(callCtx, &lkproto.DeleteRoomRequest{
			Room: roomName,
		})
		if isTwirpCode(err, twirp.NotFound) {
			return nil
		}
		return err
	})
}

// ListRooms returns all active LiveKit rooms.
func (m *TwirpRoomManager) ListRooms(ctx context.Context) ([]RoomSnapshot, error) {
	var snapshots []RoomSnapshot
	grant := &auth.VideoGrant{RoomList: true}
	err := m.doWithRetry(ctx, grant, func(callCtx context.Context) error {
		resp, err := m.client.ListRooms(callCtx, &lkproto.ListRoomsRequest{})
		if err != nil {
			return err
		}
		rooms := resp.GetRooms()
		snapshots = make([]RoomSnapshot, 0, len(rooms))
		for _, r := range rooms {
			if r == nil {
				continue
			}
			snapshots = append(snapshots, RoomSnapshot{
				Name:            r.GetName(),
				NumParticipants: r.GetNumParticipants(),
				MaxParticipants: r.GetMaxParticipants(),
				Metadata:        r.GetMetadata(),
			})
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return snapshots, nil
}

// ListParticipants returns all active participants in a LiveKit room.
func (m *TwirpRoomManager) ListParticipants(ctx context.Context, roomName string) ([]ParticipantSnapshot, error) {
	roomName = strings.TrimSpace(roomName)
	if roomName == "" {
		return nil, errors.New("room name must not be empty")
	}

	snapshots := []ParticipantSnapshot{}
	grant := &auth.VideoGrant{
		RoomAdmin: true,
		Room:      roomName,
	}
	err := m.doWithRetry(ctx, grant, func(callCtx context.Context) error {
		resp, err := m.client.ListParticipants(callCtx, &lkproto.ListParticipantsRequest{
			Room: roomName,
		})
		if err != nil {
			if IsUncreatedRoomError(err) {
				snapshots = []ParticipantSnapshot{}
				return nil
			}
			return err
		}
		participants := resp.GetParticipants()
		snapshots = make([]ParticipantSnapshot, 0, len(participants))
		for _, p := range participants {
			if p == nil || strings.TrimSpace(p.GetIdentity()) == "" {
				continue
			}
			snapshots = append(snapshots, participantSnapshotFromProto(roomName, p))
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return snapshots, nil
}

var _ TokenRevoker = (*TwirpRoomManager)(nil)
var _ ParticipantInspector = (*TwirpRoomManager)(nil)

// GetParticipant retrieves a single participant's track and permission snapshot
// via LiveKit RoomService.GetParticipant.
func (m *TwirpRoomManager) GetParticipant(ctx context.Context, roomName, identity string) (*ParticipantStatsSnapshot, error) {
	roomName = strings.TrimSpace(roomName)
	identity = strings.TrimSpace(identity)
	if roomName == "" {
		return nil, errors.New("room name must not be empty")
	}
	if identity == "" {
		return nil, errors.New("participant identity must not be empty")
	}

	grant := &auth.VideoGrant{
		RoomAdmin: true,
		Room:      roomName,
	}
	var snapshot *ParticipantStatsSnapshot
	err := m.doWithRetry(ctx, grant, func(callCtx context.Context) error {
		info, err := m.client.GetParticipant(callCtx, &lkproto.RoomParticipantIdentity{
			Room:     roomName,
			Identity: identity,
		})
		if err != nil {
			if IsUncreatedRoomError(err) {
				return fmt.Errorf("%w: %w", ErrParticipantNotFound, err)
			}
			return err
		}
		if info == nil || strings.TrimSpace(info.GetIdentity()) == "" {
			return ErrParticipantNotFound
		}
		snap := participantStatsSnapshotFromProto(roomName, info)
		snapshot = &snap
		return nil
	})
	if err != nil {
		return nil, err
	}
	return snapshot, nil
}

func participantStatsSnapshotFromProto(roomName string, p *lkproto.ParticipantInfo) ParticipantStatsSnapshot {
	displayName := strings.TrimSpace(p.GetName())
	if displayName == "" {
		displayName = p.GetIdentity()
	}
	perm := ParticipantStatsPermission{
		CanPublish:     true,
		CanSubscribe:   true,
		CanPublishData: true,
	}
	if rawPerm := p.GetPermission(); rawPerm != nil {
		perm.CanPublish = rawPerm.GetCanPublish()
		perm.CanSubscribe = rawPerm.GetCanSubscribe()
		perm.CanPublishData = rawPerm.GetCanPublishData()
	}

	rawTracks := p.GetTracks()
	tracks := make([]TrackStatsSnapshot, 0, len(rawTracks))
	for _, t := range rawTracks {
		if t == nil {
			continue
		}
		var codecs []string
		if rawCodecs := t.GetCodecs(); len(rawCodecs) > 0 {
			seen := make(map[string]struct{}, len(rawCodecs))
			codecs = make([]string, 0, len(rawCodecs))
			for _, c := range rawCodecs {
				if c == nil {
					continue
				}
				mime := strings.TrimSpace(c.GetMimeType())
				if mime == "" {
					continue
				}
				if _, dup := seen[mime]; dup {
					continue
				}
				seen[mime] = struct{}{}
				codecs = append(codecs, mime)
			}
		}
		tracks = append(tracks, TrackStatsSnapshot{
			SID:       strings.TrimSpace(t.GetSid()),
			Name:      strings.TrimSpace(t.GetName()),
			Type:      strings.ToLower(t.GetType().String()),
			Source:    strings.ToLower(t.GetSource().String()),
			MimeType:  strings.TrimSpace(t.GetMimeType()),
			Codecs:    codecs,
			Muted:     t.GetMuted(),
			Simulcast: t.GetSimulcast(), //nolint:staticcheck // preserve LiveKit TrackInfo.simulcast flag for SFU/client compatibility
			Width:     t.GetWidth(),
			Height:    t.GetHeight(),
		})
	}

	return ParticipantStatsSnapshot{
		Identity:    strings.TrimSpace(p.GetIdentity()),
		Name:        displayName,
		SID:         strings.TrimSpace(p.GetSid()),
		RoomName:    roomName,
		State:       strings.ToLower(p.GetState().String()),
		JoinedAt:    participantJoinedAt(p),
		IsPublisher: p.GetIsPublisher(),
		Region:      strings.TrimSpace(p.GetRegion()),
		Permission:  perm,
		Tracks:      tracks,
	}
}

// RevokeParticipantTokens removes a participant from a LiveKit room and passes
// an optional revoke_token_ts cutoff to invalidate existing join tokens when
// token_revocation is enabled on the LiveKit SFU. Missing participants are
// treated as success to keep revocations idempotent.
func (m *TwirpRoomManager) RevokeParticipantTokens(ctx context.Context, req TokenRevocationRequest) error {
	roomName := strings.TrimSpace(req.RoomName)
	identity := strings.TrimSpace(req.Identity)
	if roomName == "" || identity == "" {
		return ErrInvalidRevocationRequest
	}
	revokeTokenTs, err := NormalizeRevokeTokenTs(req.RevokeBefore, time.Now())
	if err != nil {
		return err
	}

	grant := &auth.VideoGrant{
		RoomAdmin: true,
		Room:      roomName,
	}
	return m.doWithRetry(ctx, grant, func(callCtx context.Context) error {
		_, err := m.client.RemoveParticipant(callCtx, &lkproto.RoomParticipantIdentity{
			Room:          roomName,
			Identity:      identity,
			RevokeTokenTs: revokeTokenTs,
		})
		if isTwirpCode(err, twirp.NotFound) {
			return nil
		}
		return err
	})
}

func (m *TwirpRoomManager) doWithRetry(ctx context.Context, grant *auth.VideoGrant, fn func(context.Context) error) error {
	var lastErr error
	for attempt := range m.maxAttempts {
		if err := ctx.Err(); err != nil {
			return err
		}
		callCtx, err := m.withAuthHeader(ctx, grant)
		if err != nil {
			return err
		}
		err = fn(callCtx)
		if err == nil {
			return nil
		}
		lastErr = err
		if !isRetryableError(err) || attempt == m.maxAttempts-1 {
			return err
		}
		delay := m.computeRetryDelay(attempt)
		if delay <= 0 {
			continue
		}
		timer := time.NewTimer(delay)
		select {
		case <-ctx.Done():
			timer.Stop()
			return ctx.Err()
		case <-timer.C:
		}
	}
	return lastErr
}

func (m *TwirpRoomManager) computeRetryDelay(attempt int) time.Duration {
	if m.retryBaseDelay <= 0 || attempt < 0 {
		return 0
	}
	var capDelay time.Duration
	if attempt >= 62 || m.retryBaseDelay > time.Duration(math.MaxInt64>>attempt) {
		capDelay = time.Duration(math.MaxInt64)
	} else {
		capDelay = m.retryBaseDelay << attempt
	}
	if m.retryMaxDelay > 0 && capDelay > m.retryMaxDelay {
		capDelay = m.retryMaxDelay
	}
	if m.jitterFn == nil {
		return capDelay
	}
	sample := m.jitterFn()
	if sample < 0 {
		sample = 0
	} else if sample > 1 {
		sample = 1
	}
	return time.Duration(float64(capDelay) * sample)
}

func (m *TwirpRoomManager) withAuthHeader(ctx context.Context, grant *auth.VideoGrant) (context.Context, error) {
	token, err := auth.NewAccessToken(m.apiKey, m.apiSecret).
		SetValidFor(m.tokenTTL).
		SetVideoGrant(grant).
		ToJWT()
	if err != nil {
		return nil, fmt.Errorf("sign livekit room service token: %w", err)
	}
	headers := make(http.Header)
	headers.Set("Authorization", "Bearer "+token)
	return twirp.WithHTTPRequestHeaders(ctx, headers)
}

// IsUncreatedRoomError matches LiveKit RPC errors indicating that a room does
// not exist yet: ErrRoomNotFound, twirp.NotFound, or LiveKit v1.14.1's psrpc
// ErrNoResponse (HTTP 503 / twirp.Unavailable with msg "no response from servers").
func IsUncreatedRoomError(err error) bool {
	if errors.Is(err, ErrRoomNotFound) || isTwirpCode(err, twirp.NotFound) {
		return true
	}
	var twErr twirp.Error
	if !errors.As(err, &twErr) || twErr.Code() != twirp.Unavailable {
		return false
	}
	return strings.EqualFold(strings.TrimSpace(twErr.Msg()), "no response from servers")
}

func isTwirpCode(err error, code twirp.ErrorCode) bool {
	if err == nil {
		return false
	}
	var twErr twirp.Error
	return errors.As(err, &twErr) && twErr.Code() == code
}

func isRetryableError(err error) bool {
	if errors.Is(err, context.Canceled) ||
		errors.Is(err, context.DeadlineExceeded) ||
		errors.Is(err, ErrParticipantNotFound) ||
		IsUncreatedRoomError(err) ||
		isUnsupportedRPCError(err) {
		return false
	}
	var twErr twirp.Error
	if errors.As(err, &twErr) {
		switch twErr.Code() {
		case twirp.InvalidArgument,
			twirp.Unauthenticated,
			twirp.PermissionDenied,
			twirp.FailedPrecondition,
			twirp.Unimplemented,
			twirp.AlreadyExists,
			twirp.NotFound:
			return false
		}
	}
	return true
}

func participantAudioMuted(p *lkproto.ParticipantInfo) bool {
	hasAudio := false
	for _, t := range p.GetTracks() {
		if t == nil {
			continue
		}
		if t.GetType() == lkproto.TrackType_AUDIO {
			hasAudio = true
			if !t.GetMuted() {
				return false
			}
		}
	}
	return hasAudio
}

func participantJoinedAt(p *lkproto.ParticipantInfo) time.Time {
	if ms := p.GetJoinedAtMs(); ms > 0 {
		return time.UnixMilli(ms).UTC()
	}
	if sec := p.GetJoinedAt(); sec > 0 {
		return time.Unix(sec, 0).UTC()
	}
	return time.Now().UTC()
}
