package nodes

import (
	"context"
	"fmt"
	"slices"
	"sort"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/mumbo-org/mumbo/server/internal/livekit"
)

// ClientBundle groups the live per-node LiveKit runtime clients constructed for
// a MediaNode.
type ClientBundle struct {
	Minter           livekit.TokenMinter
	Verifier         livekit.WebhookVerifier
	IdentityVerifier livekit.IdentityTokenVerifier
	PreviousVerifier livekit.PreviousTokenVerifier
	Rooms            livekit.RoomManager
	Ingress          livekit.IngressManager
	IngressCreator   livekit.IngressSecretCreator
	Egress           livekit.EgressManager
	Agents           livekit.AgentDispatcher
}

// NodeRuntime exposes an immutable snapshot of a MediaNode alongside its active
// runtime clients.
type NodeRuntime struct {
	Node MediaNode
	ClientBundle
}

// ClientFactory constructs live LiveKit clients for a node. Production defaults
// to livekit.NewMinter + livekit.NewTwirpRoomManager; tests may override this
// to run offline with fakes.
type ClientFactory func(node MediaNode) (ClientBundle, error)

// RegistryOptions configures a Registry.
type RegistryOptions struct {
	TokenTTL         time.Duration
	RPCTimeout       time.Duration
	RPCMaxAttempts   int
	RPCRetryBase     time.Duration
	RPCRetryMax      time.Duration
	ProbeTimeout     time.Duration
	ClientFactory    ClientFactory
	Now              func() time.Time
	AllowEmptySecret bool // Reserved strictly for unit tests using custom ClientFactory.
}

// Registry is a thread-safe Media Node Registry with hot-reloadable per-node
// LiveKit runtimes and unique api_key indexing for iss-keyed webhook verification.
type Registry struct {
	mu               sync.RWMutex
	persistence      Persistence
	opts             RegistryOptions
	now              func() time.Time
	factory          ClientFactory
	nodes            map[string]MediaNode
	runtimes         map[string]NodeRuntime
	byAPIKey         map[string]string // api_key -> nodeID
	defaultID        string
	allowEmptySecret bool
}

// NewRegistry loads persisted nodes (when p != nil) and builds live runtimes.
func NewRegistry(p Persistence, opts RegistryOptions) (*Registry, error) {
	nowFn := opts.Now
	if nowFn == nil {
		nowFn = func() time.Time { return time.Now().UTC() }
	}
	if opts.ProbeTimeout <= 0 {
		opts.ProbeTimeout = DefaultProbeTimeout
	}
	factory := opts.ClientFactory
	if factory == nil {
		factory = defaultClientFactory(opts)
	}

	r := &Registry{
		persistence:      p,
		opts:             opts,
		now:              nowFn,
		factory:          factory,
		nodes:            make(map[string]MediaNode),
		runtimes:         make(map[string]NodeRuntime),
		byAPIKey:         make(map[string]string),
		allowEmptySecret: opts.AllowEmptySecret,
	}

	if p != nil {
		loaded, err := p.Load()
		if err != nil {
			return nil, fmt.Errorf("load media nodes: %w", err)
		}
		for _, n := range loaded {
			if err := r.installLoadedNodeLocked(n); err != nil {
				return nil, fmt.Errorf("load media node %q: %w", n.ID, err)
			}
		}
	}
	return r, nil
}

func defaultClientFactory(opts RegistryOptions) ClientFactory {
	tokenTTL := opts.TokenTTL
	if tokenTTL <= 0 {
		tokenTTL = 2 * time.Hour
	}
	return func(node MediaNode) (ClientBundle, error) {
		minter, err := livekit.NewMinter(node.APIKey, node.APISecret, tokenTTL)
		if err != nil {
			return ClientBundle{}, err
		}
		var roomOpts []livekit.RoomManagerOption
		if opts.RPCTimeout > 0 {
			roomOpts = append(roomOpts, livekit.WithHTTPTimeout(opts.RPCTimeout))
		}
		if opts.RPCMaxAttempts > 0 {
			roomOpts = append(roomOpts, livekit.WithMaxAttempts(opts.RPCMaxAttempts))
		}
		if opts.RPCRetryBase > 0 {
			roomOpts = append(roomOpts, livekit.WithRetryBaseDelay(opts.RPCRetryBase))
		}
		if opts.RPCRetryMax > 0 {
			roomOpts = append(roomOpts, livekit.WithRetryMaxDelay(opts.RPCRetryMax))
		}
		rm, err := livekit.NewTwirpRoomManager(node.EffectiveAPIURL(), node.APIKey, node.APISecret, roomOpts...)
		if err != nil {
			return ClientBundle{}, err
		}
		return ClientBundle{
			Minter:           minter,
			Verifier:         minter,
			IdentityVerifier: minter,
			PreviousVerifier: minter,
			Rooms:            rm,
			Ingress:          rm,
			IngressCreator:   rm,
			Egress:           rm,
			Agents:           rm,
		}, nil
	}
}

func (r *Registry) installLoadedNodeLocked(n MediaNode) error {
	id, err := ValidateNodeID(n.ID)
	if err != nil {
		return err
	}
	if _, dup := r.nodes[id]; dup {
		return fmt.Errorf("%w: %s", ErrAlreadyExists, id)
	}
	wsURL, err := ValidateWSURL(n.WSURL)
	if err != nil {
		return err
	}
	apiURL, err := ValidateHTTPURL("api_url", n.APIURL)
	if err != nil {
		return err
	}
	publicWHIP, err := ValidateHTTPURL("public_whip_url", n.PublicWHIPURL)
	if err != nil {
		return err
	}
	caps, err := NormalizeCapabilities(n.Capabilities)
	if err != nil {
		return err
	}
	apiKey := strings.TrimSpace(n.APIKey)
	if apiKey != "" {
		if existingID, taken := r.byAPIKey[apiKey]; taken && existingID != id {
			return fmt.Errorf("%w: %s", ErrDuplicateAPIKey, existingID)
		}
	}

	cleaned := cloneNode(n)
	cleaned.ID = id
	cleaned.Name = strings.TrimSpace(cleaned.Name)
	if cleaned.Name == "" {
		cleaned.Name = id
	}
	cleaned.Region = strings.TrimSpace(cleaned.Region)
	cleaned.WSURL = wsURL
	cleaned.APIURL = apiURL
	cleaned.PublicWHIPURL = publicWHIP
	cleaned.APIKey = apiKey
	cleaned.APISecret = strings.TrimSpace(n.APISecret)
	cleaned.Capabilities = caps
	cleaned.HealthStatus = normalizeHealthStatus(cleaned.HealthStatus)
	if cleaned.CreatedAt.IsZero() {
		cleaned.CreatedAt = r.now().UTC()
	}
	if cleaned.UpdatedAt.IsZero() {
		cleaned.UpdatedAt = cleaned.CreatedAt
	}

	bundle, err := r.factory(cleaned)
	if err != nil {
		return err
	}
	r.nodes[id] = cleaned
	r.runtimes[id] = NodeRuntime{Node: cloneNode(cleaned), ClientBundle: bundle}
	if apiKey != "" {
		r.byAPIKey[apiKey] = id
	}
	if cleaned.IsDefault {
		r.defaultID = id
	}
	return nil
}

// EnsureDefaultNode auto-seeds the default media node (`id: "default"`) from
// single-node environment config when the registry is empty or has no default node.
func (r *Registry) EnsureDefaultNode(cfg DefaultNodeConfig) error {
	r.mu.Lock()
	defer r.mu.Unlock()

	if r.defaultID != "" {
		if _, ok := r.nodes[r.defaultID]; ok {
			return nil
		}
	}
	if existing, ok := r.nodes[DefaultNodeID]; ok {
		prev := cloneNode(existing)
		existing.IsDefault = true
		existing.Enabled = true
		existing.UpdatedAt = r.now().UTC()
		r.nodes[DefaultNodeID] = existing
		rt := r.runtimes[DefaultNodeID]
		rt.Node = cloneNode(existing)
		r.runtimes[DefaultNodeID] = rt
		r.defaultID = DefaultNodeID
		if r.persistence != nil {
			if err := r.persistence.Save(r.listLocked()); err != nil {
				r.nodes[DefaultNodeID] = prev
				rt.Node = prev
				r.runtimes[DefaultNodeID] = rt
				r.defaultID = ""
				return fmt.Errorf("persist default media node promotion: %w", err)
			}
		}
		return nil
	}

	wsURL, err := ValidateWSURL(cfg.WSURL)
	if err != nil {
		return err
	}
	apiURL, err := ValidateHTTPURL("api_url", cfg.APIURL)
	if err != nil {
		return err
	}
	publicWHIP, err := ValidateHTTPURL("public_whip_url", cfg.PublicWHIPURL)
	if err != nil {
		return err
	}
	apiKey := strings.TrimSpace(cfg.APIKey)
	apiSecret := strings.TrimSpace(cfg.APISecret)
	if apiKey == "" || (!r.allowEmptySecret && apiSecret == "") {
		return fmt.Errorf("%w: default node requires api_key and api_secret", ErrInvalidInput)
	}
	if existingID, taken := r.byAPIKey[apiKey]; taken {
		return fmt.Errorf("%w: %s", ErrDuplicateAPIKey, existingID)
	}

	name := strings.TrimSpace(cfg.Name)
	if name == "" {
		name = "Default Media Node"
	}
	now := r.now().UTC()
	node := MediaNode{
		ID:            DefaultNodeID,
		Name:          name,
		Region:        strings.TrimSpace(cfg.Region),
		WSURL:         wsURL,
		APIURL:        apiURL,
		PublicWHIPURL: publicWHIP,
		APIKey:        apiKey,
		APISecret:     apiSecret,
		Capabilities:  []string{CapabilityVoice, CapabilityStream},
		Enabled:       true,
		IsDefault:     true,
		Priority:      0,
		MaxRooms:      0,
		HealthStatus:  HealthUnknown,
		CreatedAt:     now,
		UpdatedAt:     now,
	}

	bundle, err := r.factory(node)
	if err != nil {
		return fmt.Errorf("build default media node clients: %w", err)
	}
	r.nodes[node.ID] = node
	r.runtimes[node.ID] = NodeRuntime{Node: cloneNode(node), ClientBundle: bundle}
	r.byAPIKey[apiKey] = node.ID
	r.defaultID = node.ID
	if r.persistence != nil {
		if err := r.persistence.Save(r.listLocked()); err != nil {
			delete(r.nodes, node.ID)
			delete(r.runtimes, node.ID)
			delete(r.byAPIKey, apiKey)
			r.defaultID = ""
			return fmt.Errorf("persist default media node: %w", err)
		}
	}
	return nil
}

// List returns all media nodes sorted deterministically (default first, then
// ascending priority, then ID).
func (r *Registry) List() []MediaNode {
	r.mu.RLock()
	defer r.mu.RUnlock()
	return r.listLocked()
}

func (r *Registry) listLocked() []MediaNode {
	out := make([]MediaNode, 0, len(r.nodes))
	for _, n := range r.nodes {
		out = append(out, cloneNode(n))
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].IsDefault != out[j].IsDefault {
			return out[i].IsDefault
		}
		if out[i].Priority != out[j].Priority {
			return out[i].Priority < out[j].Priority
		}
		return out[i].ID < out[j].ID
	})
	return out
}

// Get returns a copy of the media node with the given ID.
func (r *Registry) Get(id string) (MediaNode, error) {
	id = strings.TrimSpace(id)
	if id == "" {
		return MediaNode{}, ErrNotFound
	}
	r.mu.RLock()
	defer r.mu.RUnlock()
	n, ok := r.nodes[id]
	if !ok {
		return MediaNode{}, ErrNotFound
	}
	return cloneNode(n), nil
}

// GetRuntime returns the immutable NodeRuntime snapshot for nodeID.
func (r *Registry) GetRuntime(nodeID string) (NodeRuntime, bool) {
	nodeID = strings.TrimSpace(nodeID)
	if nodeID == "" {
		return NodeRuntime{}, false
	}
	r.mu.RLock()
	defer r.mu.RUnlock()
	rt, ok := r.runtimes[nodeID]
	if !ok {
		return NodeRuntime{}, false
	}
	rt.Node = cloneNode(rt.Node)
	return rt, true
}

// DefaultNode returns the default NodeRuntime snapshot.
func (r *Registry) DefaultNode() (NodeRuntime, bool) {
	r.mu.RLock()
	defer r.mu.RUnlock()
	if r.defaultID != "" {
		if rt, ok := r.runtimes[r.defaultID]; ok {
			rt.Node = cloneNode(rt.Node)
			return rt, true
		}
	}
	if rt, ok := r.runtimes[DefaultNodeID]; ok {
		rt.Node = cloneNode(rt.Node)
		return rt, true
	}
	return NodeRuntime{}, false
}

// Create validates, persists, and hot-loads a new media node.
func (r *Registry) Create(req CreateRequest) (MediaNode, error) {
	id, err := ValidateNodeID(req.ID)
	if err != nil {
		return MediaNode{}, err
	}
	name := strings.TrimSpace(req.Name)
	if name == "" {
		return MediaNode{}, fmt.Errorf("%w: name is required", ErrInvalidInput)
	}
	if utf8.RuneCountInString(name) > MaxNodeNameLength {
		return MediaNode{}, fmt.Errorf("%w: name exceeds %d characters", ErrInvalidInput, MaxNodeNameLength)
	}
	region := strings.TrimSpace(req.Region)
	if utf8.RuneCountInString(region) > MaxRegionLength {
		return MediaNode{}, fmt.Errorf("%w: region exceeds %d characters", ErrInvalidInput, MaxRegionLength)
	}
	wsURL, err := ValidateWSURL(req.WSURL)
	if err != nil {
		return MediaNode{}, err
	}
	apiURL, err := ValidateHTTPURL("api_url", req.APIURL)
	if err != nil {
		return MediaNode{}, err
	}
	publicWHIP, err := ValidateHTTPURL("public_whip_url", req.PublicWHIPURL)
	if err != nil {
		return MediaNode{}, err
	}
	apiKey := strings.TrimSpace(req.APIKey)
	if apiKey == "" {
		return MediaNode{}, fmt.Errorf("%w: api_key is required", ErrInvalidInput)
	}
	apiSecret := strings.TrimSpace(req.APISecret)
	if !r.allowEmptySecret && apiSecret == "" {
		return MediaNode{}, fmt.Errorf("%w: api_secret is required", ErrInvalidInput)
	}
	caps, err := NormalizeCapabilities(req.Capabilities)
	if err != nil {
		return MediaNode{}, err
	}
	if req.MaxRooms < 0 {
		return MediaNode{}, fmt.Errorf("%w: max_rooms must be non-negative", ErrInvalidInput)
	}
	enabled := true
	if req.Enabled != nil {
		enabled = *req.Enabled
	}

	now := r.now().UTC()
	node := MediaNode{
		ID:            id,
		Name:          name,
		Region:        region,
		WSURL:         wsURL,
		APIURL:        apiURL,
		PublicWHIPURL: publicWHIP,
		APIKey:        apiKey,
		APISecret:     apiSecret,
		Capabilities:  caps,
		Enabled:       enabled,
		IsDefault:     false,
		Priority:      req.Priority,
		MaxRooms:      req.MaxRooms,
		HealthStatus:  HealthUnknown,
		CreatedAt:     now,
		UpdatedAt:     now,
	}

	bundle, err := r.factory(node)
	if err != nil {
		return MediaNode{}, fmt.Errorf("%w: failed to initialize node clients", ErrInvalidInput)
	}

	r.mu.Lock()
	defer r.mu.Unlock()
	if _, exists := r.nodes[id]; exists {
		return MediaNode{}, ErrAlreadyExists
	}
	if _, taken := r.byAPIKey[apiKey]; taken {
		return MediaNode{}, ErrDuplicateAPIKey
	}
	r.nodes[id] = node
	r.runtimes[id] = NodeRuntime{Node: cloneNode(node), ClientBundle: bundle}
	r.byAPIKey[apiKey] = id
	if r.persistence != nil {
		if err := r.persistence.Save(r.listLocked()); err != nil {
			delete(r.nodes, id)
			delete(r.runtimes, id)
			delete(r.byAPIKey, apiKey)
			return MediaNode{}, fmt.Errorf("persist media node creation: %w", err)
		}
	}
	return cloneNode(node), nil
}

// UpdateOutcome reports the updated node plus redacted change metadata for audit logging.
type UpdateOutcome struct {
	Node          MediaNode
	ChangedFields []string
	SecretRotated bool
}

// Update applies a partial update to an existing media node, hot-reloading its
// runtime clients atomically if connection settings or credentials change.
func (r *Registry) Update(id string, req UpdateRequest) (UpdateOutcome, error) {
	id = strings.TrimSpace(id)
	if id == "" {
		return UpdateOutcome{}, ErrNotFound
	}

	r.mu.Lock()
	defer r.mu.Unlock()

	prev, ok := r.nodes[id]
	if !ok {
		return UpdateOutcome{}, ErrNotFound
	}
	prevRT := r.runtimes[id]

	next := cloneNode(prev)
	changed := make([]string, 0, 8)
	rebuildClients := false
	secretRotated := false

	if req.Name != nil {
		name := strings.TrimSpace(*req.Name)
		if name == "" {
			return UpdateOutcome{}, fmt.Errorf("%w: name must not be empty", ErrInvalidInput)
		}
		if utf8.RuneCountInString(name) > MaxNodeNameLength {
			return UpdateOutcome{}, fmt.Errorf("%w: name exceeds %d characters", ErrInvalidInput, MaxNodeNameLength)
		}
		if name != prev.Name {
			next.Name = name
			changed = append(changed, "name")
		}
	}
	if req.Region != nil {
		region := strings.TrimSpace(*req.Region)
		if utf8.RuneCountInString(region) > MaxRegionLength {
			return UpdateOutcome{}, fmt.Errorf("%w: region exceeds %d characters", ErrInvalidInput, MaxRegionLength)
		}
		if region != prev.Region {
			next.Region = region
			changed = append(changed, "region")
		}
	}
	if req.WSURL != nil {
		wsURL, err := ValidateWSURL(*req.WSURL)
		if err != nil {
			return UpdateOutcome{}, err
		}
		if wsURL != prev.WSURL {
			next.WSURL = wsURL
			changed = append(changed, "ws_url")
			rebuildClients = true
		}
	}
	if req.APIURL != nil {
		apiURL, err := ValidateHTTPURL("api_url", *req.APIURL)
		if err != nil {
			return UpdateOutcome{}, err
		}
		if apiURL != prev.APIURL {
			next.APIURL = apiURL
			changed = append(changed, "api_url")
			rebuildClients = true
		}
	}
	if req.PublicWHIPURL != nil {
		publicWHIP, err := ValidateHTTPURL("public_whip_url", *req.PublicWHIPURL)
		if err != nil {
			return UpdateOutcome{}, err
		}
		if publicWHIP != prev.PublicWHIPURL {
			next.PublicWHIPURL = publicWHIP
			changed = append(changed, "public_whip_url")
		}
	}
	if req.APIKey != nil {
		apiKey := strings.TrimSpace(*req.APIKey)
		if apiKey == "" {
			return UpdateOutcome{}, fmt.Errorf("%w: api_key must not be empty", ErrInvalidInput)
		}
		if apiKey != prev.APIKey {
			if existingID, taken := r.byAPIKey[apiKey]; taken && existingID != id {
				return UpdateOutcome{}, ErrDuplicateAPIKey
			}
			next.APIKey = apiKey
			changed = append(changed, "api_key_rotated")
			rebuildClients = true
		}
	}
	if req.APISecret != nil {
		apiSecret := strings.TrimSpace(*req.APISecret)
		if apiSecret != "" {
			if apiSecret != prev.APISecret {
				secretRotated = true
				changed = append(changed, "secret_rotated")
				rebuildClients = true
			}
			next.APISecret = apiSecret
		}
	}
	if req.Capabilities != nil {
		caps, err := NormalizeCapabilities(*req.Capabilities)
		if err != nil {
			return UpdateOutcome{}, err
		}
		if !slices.Equal(caps, prev.Capabilities) {
			next.Capabilities = caps
			changed = append(changed, "capabilities")
		}
	}
	if req.Enabled != nil {
		if prev.IsDefault && !*req.Enabled {
			return UpdateOutcome{}, ErrDefaultNodeProtected
		}
		if *req.Enabled != prev.Enabled {
			next.Enabled = *req.Enabled
			changed = append(changed, "enabled")
		}
	}
	if req.Priority != nil && *req.Priority != prev.Priority {
		next.Priority = *req.Priority
		changed = append(changed, "priority")
	}
	if req.MaxRooms != nil {
		if *req.MaxRooms < 0 {
			return UpdateOutcome{}, fmt.Errorf("%w: max_rooms must be non-negative", ErrInvalidInput)
		}
		if *req.MaxRooms != prev.MaxRooms {
			next.MaxRooms = *req.MaxRooms
			changed = append(changed, "max_rooms")
		}
	}

	if len(changed) == 0 {
		return UpdateOutcome{Node: cloneNode(prev)}, nil
	}

	next.UpdatedAt = r.now().UTC()
	nextRT := prevRT
	if rebuildClients {
		bundle, err := r.factory(next)
		if err != nil {
			return UpdateOutcome{}, fmt.Errorf("%w: failed to rebuild node clients", ErrInvalidInput)
		}
		nextRT = NodeRuntime{Node: cloneNode(next), ClientBundle: bundle}
	} else {
		nextRT.Node = cloneNode(next)
	}

	r.nodes[id] = next
	r.runtimes[id] = nextRT
	if prev.APIKey != next.APIKey {
		if prev.APIKey != "" {
			delete(r.byAPIKey, prev.APIKey)
		}
		if next.APIKey != "" {
			r.byAPIKey[next.APIKey] = id
		}
	}

	if r.persistence != nil {
		if err := r.persistence.Save(r.listLocked()); err != nil {
			r.nodes[id] = prev
			r.runtimes[id] = prevRT
			if prev.APIKey != next.APIKey {
				if next.APIKey != "" {
					delete(r.byAPIKey, next.APIKey)
				}
				if prev.APIKey != "" {
					r.byAPIKey[prev.APIKey] = id
				}
			}
			return UpdateOutcome{}, fmt.Errorf("persist media node update: %w", err)
		}
	}

	return UpdateOutcome{
		Node:          cloneNode(next),
		ChangedFields: changed,
		SecretRotated: secretRotated,
	}, nil
}

// Delete removes a non-default media node and drops its runtime clients.
func (r *Registry) Delete(id string) error {
	id = strings.TrimSpace(id)
	if id == "" {
		return ErrNotFound
	}
	r.mu.Lock()
	defer r.mu.Unlock()

	prev, ok := r.nodes[id]
	if !ok {
		return ErrNotFound
	}
	if prev.IsDefault {
		return ErrDefaultNodeProtected
	}
	prevRT := r.runtimes[id]

	delete(r.nodes, id)
	delete(r.runtimes, id)
	if prev.APIKey != "" {
		delete(r.byAPIKey, prev.APIKey)
	}

	if r.persistence != nil {
		if err := r.persistence.Save(r.listLocked()); err != nil {
			r.nodes[id] = prev
			r.runtimes[id] = prevRT
			if prev.APIKey != "" {
				r.byAPIKey[prev.APIKey] = id
			}
			return fmt.Errorf("persist media node deletion: %w", err)
		}
	}
	return nil
}

// ValidateChannelBinding verifies that explicit voiceNodeID and streamNodeID
// values exist, are enabled, and advertise the required capabilities.
func (r *Registry) ValidateChannelBinding(voiceNodeID, streamNodeID string) error {
	r.mu.RLock()
	defer r.mu.RUnlock()

	if vid := strings.TrimSpace(voiceNodeID); vid != "" {
		n, ok := r.nodes[vid]
		if !ok {
			return fmt.Errorf("%w: voice_node_id %q", ErrNotFound, vid)
		}
		if !n.Enabled {
			return fmt.Errorf("%w: voice_node_id %q", ErrNodeDisabled, vid)
		}
		if !n.HasCapability(CapabilityVoice) {
			return fmt.Errorf("%w: voice_node_id %q must advertise \"voice\"", ErrCapabilityMismatch, vid)
		}
	}
	if sid := strings.TrimSpace(streamNodeID); sid != "" {
		n, ok := r.nodes[sid]
		if !ok {
			return fmt.Errorf("%w: stream_node_id %q", ErrNotFound, sid)
		}
		if !n.Enabled {
			return fmt.Errorf("%w: stream_node_id %q", ErrNodeDisabled, sid)
		}
		if !n.HasCapability(CapabilityStream) {
			return fmt.Errorf("%w: stream_node_id %q must advertise \"stream\"", ErrCapabilityMismatch, sid)
		}
	}
	return nil
}

// ResolveVoiceNode resolves the effective voice NodeRuntime for a channel.
func (r *Registry) ResolveVoiceNode(voiceNodeID string) (NodeRuntime, error) {
	r.mu.RLock()
	defer r.mu.RUnlock()

	targetID := strings.TrimSpace(voiceNodeID)
	if targetID == "" {
		targetID = r.defaultID
		if targetID == "" {
			targetID = DefaultNodeID
		}
	}
	rt, ok := r.runtimes[targetID]
	if !ok {
		return NodeRuntime{}, fmt.Errorf("%w: %s", ErrNotFound, targetID)
	}
	if !rt.Node.Enabled {
		return NodeRuntime{}, fmt.Errorf("%w: %s", ErrNodeDisabled, targetID)
	}
	if !rt.Node.HasCapability(CapabilityVoice) {
		return NodeRuntime{}, fmt.Errorf("%w: %s", ErrCapabilityMismatch, targetID)
	}
	rt.Node = cloneNode(rt.Node)
	return rt, nil
}

// ResolveStreamNode resolves the effective stream NodeRuntime for a channel.
// When streamNodeID is empty, it prefers the channel's voice node (keeping
// sharded channels unsplit) if that node advertises "stream", otherwise falls
// back to the default node.
func (r *Registry) ResolveStreamNode(voiceNodeID, streamNodeID string) (NodeRuntime, error) {
	r.mu.RLock()
	defer r.mu.RUnlock()

	if sid := strings.TrimSpace(streamNodeID); sid != "" {
		rt, ok := r.runtimes[sid]
		if !ok {
			return NodeRuntime{}, fmt.Errorf("%w: %s", ErrNotFound, sid)
		}
		if !rt.Node.Enabled {
			return NodeRuntime{}, fmt.Errorf("%w: %s", ErrNodeDisabled, sid)
		}
		if !rt.Node.HasCapability(CapabilityStream) {
			return NodeRuntime{}, fmt.Errorf("%w: %s", ErrCapabilityMismatch, sid)
		}
		rt.Node = cloneNode(rt.Node)
		return rt, nil
	}

	if vid := strings.TrimSpace(voiceNodeID); vid != "" {
		if rt, ok := r.runtimes[vid]; ok && rt.Node.Enabled && rt.Node.HasCapability(CapabilityStream) {
			rt.Node = cloneNode(rt.Node)
			return rt, nil
		}
	}

	defaultID := r.defaultID
	if defaultID == "" {
		defaultID = DefaultNodeID
	}
	rt, ok := r.runtimes[defaultID]
	if !ok {
		return NodeRuntime{}, fmt.Errorf("%w: %s", ErrNotFound, defaultID)
	}
	if !rt.Node.Enabled {
		return NodeRuntime{}, fmt.Errorf("%w: %s", ErrNodeDisabled, defaultID)
	}
	if !rt.Node.HasCapability(CapabilityStream) {
		return NodeRuntime{}, fmt.Errorf("%w: %s", ErrCapabilityMismatch, defaultID)
	}
	rt.Node = cloneNode(rt.Node)
	return rt, nil
}

// VerifyWebhook resolves the unique node owning the webhook JWT's iss (api_key)
// and delegates signature + body-hash verification strictly to that node's verifier.
// Unknown keys and disabled nodes are rejected without blind secret fallback.
func (r *Registry) VerifyWebhook(authHeader string, body []byte) (string, error) {
	apiKey, err := livekit.PeekWebhookAPIKey(authHeader)
	if err != nil {
		return "", err
	}

	r.mu.RLock()
	nodeID, ok := r.byAPIKey[apiKey]
	var rt NodeRuntime
	if ok {
		rt, ok = r.runtimes[nodeID]
	}
	r.mu.RUnlock()

	if !ok {
		return "", ErrWebhookNodeNotFound
	}
	if !rt.Node.Enabled {
		return rt.Node.ID, ErrNodeDisabled
	}
	if rt.Verifier == nil {
		return rt.Node.ID, livekit.ErrInvalidWebhookAuth
	}
	if err := rt.Verifier.Verify(authHeader, body); err != nil {
		return rt.Node.ID, err
	}
	return rt.Node.ID, nil
}

// IngressForNode returns the IngressManager for nodeID (falling back to nil if
// unknown or unconfigured).
func (r *Registry) IngressForNode(nodeID string) livekit.IngressManager {
	if r == nil {
		return nil
	}
	rt, ok := r.GetRuntime(nodeID)
	if !ok {
		return nil
	}
	return rt.Ingress
}

// StreamNodeTargets returns all enabled nodes advertising the "stream" capability
// with a non-nil IngressManager for multi-node orphan WHIP reconciliation.
func (r *Registry) StreamNodeTargets() []NodeRuntime {
	if r == nil {
		return nil
	}
	r.mu.RLock()
	defer r.mu.RUnlock()
	out := make([]NodeRuntime, 0, len(r.runtimes))
	for _, n := range r.listLocked() {
		if !n.Enabled || !n.HasCapability(CapabilityStream) {
			continue
		}
		if rt, ok := r.runtimes[n.ID]; ok && rt.Ingress != nil {
			rt.Node = cloneNode(rt.Node)
			out = append(out, rt)
		}
	}
	return out
}

// Probe performs a bounded-timeout Twirp ListRooms health check against nodeID,
// persists the updated health snapshot, and returns a sanitized ProbeResult.
func (r *Registry) Probe(ctx context.Context, id string) (ProbeResult, error) {
	id = strings.TrimSpace(id)
	if id == "" {
		return ProbeResult{}, ErrNotFound
	}

	r.mu.RLock()
	rt, ok := r.runtimes[id]
	timeout := r.opts.ProbeTimeout
	r.mu.RUnlock()
	if !ok {
		return ProbeResult{}, ErrNotFound
	}
	if timeout <= 0 {
		timeout = DefaultProbeTimeout
	}

	start := time.Now()
	probedAt := r.now().UTC()
	status := HealthUnhealthy
	roomCount := 0
	errMsg := ""

	if rt.Rooms == nil {
		errMsg = "room manager is not configured for node"
	} else {
		probeCtx, cancel := context.WithTimeout(ctx, timeout)
		rooms, err := rt.Rooms.ListRooms(probeCtx)
		cancel()
		if err != nil {
			status = HealthUnhealthy
			errMsg = "probe RPC failed"
		} else {
			status = HealthHealthy
			roomCount = len(rooms)
		}
	}
	latencyMs := time.Since(start).Milliseconds()
	if latencyMs < 0 {
		latencyMs = 0
	}

	r.mu.Lock()
	if cur, exists := r.nodes[id]; exists {
		cur.HealthStatus = status
		cur.HealthLatencyMs = latencyMs
		ts := probedAt
		cur.LastProbeAt = &ts
		cur.UpdatedAt = probedAt
		r.nodes[id] = cur
		if curRT, rtOK := r.runtimes[id]; rtOK {
			curRT.Node = cloneNode(cur)
			r.runtimes[id] = curRT
		}
		if r.persistence != nil {
			_ = r.persistence.Save(r.listLocked())
		}
	}
	r.mu.Unlock()

	return ProbeResult{
		NodeID:       id,
		Status:       status,
		LatencyMs:    latencyMs,
		RoomCount:    roomCount,
		ErrorMessage: errMsg,
		ProbedAt:     probedAt,
	}, nil
}
