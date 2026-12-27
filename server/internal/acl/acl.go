// Package acl implements structured, inherited channel ACL evaluation for Mumbo.
//
// Permissions use explicit string identifiers (never integer bitmasks) and are
// evaluated from root to target channel. Within each channel level, explicit
// rules are processed in order with deny taking precedence over allow. Setting
// inherit_parent_acl=false on a channel truncates ordinary rule inheritance from
// its ancestors. The server Admin role implicitly retains write_acl to prevent
// administrative lockout.
package acl

import (
	"errors"
	"fmt"
	"slices"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
)

const (
	// MaxRuleIDLength is the maximum rune length for an ACL rule ID.
	MaxRuleIDLength = 64
	// MaxTargetLength is the maximum rune length for an ACL rule target.
	MaxTargetLength = 128
	// MaxRulesPerChannel bounds rule count per channel to prevent unbounded payloads.
	MaxRulesPerChannel = 256
)

// Permission identifies a single structured channel ACL capability.
type Permission string

const (
	PermTraverse         Permission = "traverse"
	PermEnter            Permission = "enter"
	PermSpeak            Permission = "speak"
	PermTextMessage      Permission = "text_message"
	PermScreenShare      Permission = "screen_share"
	PermScreenShareAudio Permission = "screen_share_audio"
	PermCamera           Permission = "camera"
	PermWriteACL         Permission = "write_acl"
	PermMove             Permission = "move"
	PermManageMessages   Permission = "manage_messages"
	// PermCreateInvite allows creating invite links for a channel.
	PermCreateInvite Permission = "create_invite"
)

var allPermissions = []Permission{
	PermTraverse,
	PermEnter,
	PermSpeak,
	PermTextMessage,
	PermScreenShare,
	PermScreenShareAudio,
	PermCamera,
	PermWriteACL,
	PermMove,
	PermManageMessages,
	PermCreateInvite,
}

var validPermissionSet = map[Permission]struct{}{
	PermTraverse:         {},
	PermEnter:            {},
	PermSpeak:            {},
	PermTextMessage:      {},
	PermScreenShare:      {},
	PermScreenShareAudio: {},
	PermCamera:           {},
	PermWriteACL:         {},
	PermMove:             {},
	PermManageMessages:   {},
	PermCreateInvite:     {},
}

// AllPermissions returns a copy of all supported permission identifiers in canonical order.
func AllPermissions() []Permission {
	return slices.Clone(allPermissions)
}

// Valid reports whether p is a recognized ACL permission name.
func (p Permission) Valid() bool {
	_, ok := validPermissionSet[p]
	return ok
}

// TargetType specifies which principal class an ACL rule matches.
type TargetType string

const (
	TargetEveryone TargetType = "everyone"
	TargetRole     TargetType = "role"
	TargetIdentity TargetType = "identity"
)

// Valid reports whether t is a supported rule target type.
func (t TargetType) Valid() bool {
	return t == TargetEveryone || t == TargetRole || t == TargetIdentity
}

// Sentinel errors returned by ACL validation and storage operations.
var (
	ErrInvalidInput = errors.New("invalid acl input")
	ErrConflict     = errors.New("acl version conflict")
	ErrNotFound     = errors.New("acl entry not found")
)

// Rule represents one allow/deny entry attached to a channel ACL.
type Rule struct {
	ID                string       `json:"id"`
	TargetType        TargetType   `json:"target_type"`
	Target            string       `json:"target,omitempty"`
	InheritToChildren bool         `json:"inherit_to_children"`
	Allow             []Permission `json:"allow,omitempty"`
	Deny              []Permission `json:"deny,omitempty"`
}

// ChannelACL stores the explicit ACL configuration for a single channel.
type ChannelACL struct {
	ChannelID        string    `json:"channel_id"`
	InheritParentACL bool      `json:"inherit_parent_acl"`
	Rules            []Rule    `json:"rules"`
	Version          int64     `json:"version"`
	UpdatedAt        time.Time `json:"updated_at"`
}

// InheritedRule identifies a rule inherited from an ancestor channel.
type InheritedRule struct {
	SourceChannelID string `json:"source_channel_id"`
	Rule            Rule   `json:"rule"`
}

// Subject describes the caller or participant for whom ACLs are evaluated.
type Subject struct {
	Identity string
	Roles    []string
	IsAdmin  bool
}

func (s Subject) isAdmin() bool {
	if s.IsAdmin {
		return true
	}
	for _, r := range s.Roles {
		if strings.EqualFold(strings.TrimSpace(r), "admin") {
			return true
		}
	}
	return false
}

// EffectivePermissions summarizes the evaluated permissions for a subject on a channel.
type EffectivePermissions struct {
	Traverse         bool `json:"traverse"`
	Enter            bool `json:"enter"`
	Speak            bool `json:"speak"`
	TextMessage      bool `json:"text_message"`
	ScreenShare      bool `json:"screen_share"`
	ScreenShareAudio bool `json:"screen_share_audio"`
	Camera           bool `json:"camera"`
	WriteACL         bool `json:"write_acl"`
	Move             bool `json:"move"`
	ManageMessages   bool `json:"manage_messages"`
	CreateInvite     bool `json:"create_invite"`
}

// Get returns the boolean value of permission p.
func (e EffectivePermissions) Get(p Permission) bool {
	switch p {
	case PermTraverse:
		return e.Traverse
	case PermEnter:
		return e.Enter
	case PermSpeak:
		return e.Speak
	case PermTextMessage:
		return e.TextMessage
	case PermScreenShare:
		return e.ScreenShare
	case PermScreenShareAudio:
		return e.ScreenShareAudio
	case PermCamera:
		return e.Camera
	case PermWriteACL:
		return e.WriteACL
	case PermMove:
		return e.Move
	case PermManageMessages:
		return e.ManageMessages
	case PermCreateInvite:
		return e.CreateInvite
	default:
		return false
	}
}

// Set updates the boolean value of permission p.
func (e *EffectivePermissions) Set(p Permission, allowed bool) {
	switch p {
	case PermTraverse:
		e.Traverse = allowed
	case PermEnter:
		e.Enter = allowed
	case PermSpeak:
		e.Speak = allowed
	case PermTextMessage:
		e.TextMessage = allowed
	case PermScreenShare:
		e.ScreenShare = allowed
	case PermScreenShareAudio:
		e.ScreenShareAudio = allowed
	case PermCamera:
		e.Camera = allowed
	case PermWriteACL:
		e.WriteACL = allowed
	case PermMove:
		e.Move = allowed
	case PermManageMessages:
		e.ManageMessages = allowed
	case PermCreateInvite:
		e.CreateInvite = allowed
	}
}

// ToList returns granted permission names in canonical order.
func (e EffectivePermissions) ToList() []Permission {
	out := make([]Permission, 0, len(allPermissions))
	for _, p := range allPermissions {
		if e.Get(p) {
			out = append(out, p)
		}
	}
	return out
}

// PublishSources maps effective media permissions to LiveKit VideoGrant.canPublishSources.
func (e EffectivePermissions) PublishSources() []string {
	return livekit.PublishSourcesForPermissions(e.Speak, e.ScreenShare, e.ScreenShareAudio, e.Camera)
}

// CanPublish reports whether at least one media track source is permitted.
func (e EffectivePermissions) CanPublish() bool {
	return e.Speak || e.ScreenShare || e.ScreenShareAudio || e.Camera
}

// CanPublishData reports whether LiveKit data/text messaging is permitted.
func (e EffectivePermissions) CanPublishData() bool {
	return e.TextMessage
}

// AllowsTrackSource reports whether a LiveKit TrackSource string is allowed.
func (e EffectivePermissions) AllowsTrackSource(source string) bool {
	switch strings.ToLower(strings.TrimSpace(source)) {
	case "microphone":
		return e.Speak
	case "screen_share":
		return e.ScreenShare
	case "screen_share_audio":
		return e.ScreenShareAudio
	case "camera":
		return e.Camera
	default:
		return false
	}
}

// DefaultChannelACL returns the default inherited, empty ACL for a channel.
func DefaultChannelACL(channelID string) ChannelACL {
	return ChannelACL{
		ChannelID:        strings.TrimSpace(channelID),
		InheritParentACL: true,
		Rules:            []Rule{},
		Version:          0,
	}
}

// DefaultEffectivePermissions returns the backward-compatible MVP defaults for ch.
func DefaultEffectivePermissions(ch channel.Channel) EffectivePermissions {
	return EffectivePermissions{
		Traverse:         true,
		Enter:            true,
		Speak:            true,
		TextMessage:      true,
		ScreenShare:      ch.AllowScreenShare,
		ScreenShareAudio: ch.AllowScreenShare,
		Camera:           ch.AllowVideo,
		WriteACL:         false,
		Move:             false,
	}
}

// Evaluate computes effective permissions for subject along an ordered
// root -> ... -> target channel path.
//
// Semantics:
//   - Starts from backward-compatible channel defaults (allow_screen_share / allow_video).
//   - Walks ancestors from target backwards to find the nearest inherit_parent_acl=false
//     boundary; ordinary rules from strictly above that boundary are truncated.
//   - Applies matching rules from boundary -> target. For ancestors, only rules with
//     inherit_to_children=true apply.
//   - Within each channel level, matching rules are processed in explicit order with
//     deny winning over allow for the same permission at that level.
//   - Server Admin subjects always implicitly hold write_acl=true to prevent lockout.
func Evaluate(path []channel.Channel, aclByChannel map[string]ChannelACL, subject Subject) EffectivePermissions {
	if len(path) == 0 {
		perms := EffectivePermissions{
			Traverse:    true,
			Enter:       true,
			Speak:       true,
			TextMessage: true,
		}
		if subject.isAdmin() {
			perms.WriteACL = true
		}
		return perms
	}

	target := path[len(path)-1]
	perms := DefaultEffectivePermissions(target)

	startIdx := 0
	for i := len(path) - 1; i >= 0; i-- {
		if cfg, ok := aclByChannel[path[i].ID]; ok && !cfg.InheritParentACL {
			startIdx = i
			break
		}
	}

	for i := startIdx; i < len(path); i++ {
		cfg, ok := aclByChannel[path[i].ID]
		if !ok || len(cfg.Rules) == 0 {
			continue
		}
		isTarget := i == len(path)-1
		var levelAllow, levelDeny []Permission
		for _, rule := range cfg.Rules {
			if !isTarget && !rule.InheritToChildren {
				continue
			}
			if !ruleMatches(rule, subject) {
				continue
			}
			levelAllow = append(levelAllow, rule.Allow...)
			levelDeny = append(levelDeny, rule.Deny...)
		}
		for _, p := range levelAllow {
			if p.Valid() {
				perms.Set(p, true)
			}
		}
		// Deny strictly takes precedence over allow at the same channel level.
		for _, p := range levelDeny {
			if p.Valid() {
				perms.Set(p, false)
			}
		}
	}

	// Anti-lockout guarantee: server Admin role implicitly owns write_acl.
	if subject.isAdmin() {
		perms.WriteACL = true
	}

	return perms
}

// CollectInheritedRules returns read-only ancestor rules currently inherited by
// the target channel (last element of path), stopping at inherit_parent_acl=false.
func CollectInheritedRules(path []channel.Channel, aclByChannel map[string]ChannelACL) []InheritedRule {
	out := []InheritedRule{}
	if len(path) <= 1 {
		return out
	}

	startIdx := 0
	for i := len(path) - 1; i >= 0; i-- {
		if cfg, ok := aclByChannel[path[i].ID]; ok && !cfg.InheritParentACL {
			startIdx = i
			break
		}
	}

	// If the target itself disables parent inheritance, no ancestor rules apply.
	if startIdx == len(path)-1 {
		return out
	}

	for i := startIdx; i < len(path)-1; i++ {
		cfg, ok := aclByChannel[path[i].ID]
		if !ok {
			continue
		}
		for _, r := range cfg.Rules {
			if !r.InheritToChildren {
				continue
			}
			out = append(out, InheritedRule{
				SourceChannelID: path[i].ID,
				Rule:            cloneRule(r),
			})
		}
	}
	return out
}

func ruleMatches(rule Rule, subject Subject) bool {
	switch rule.TargetType {
	case TargetEveryone:
		return true
	case TargetRole:
		target := strings.TrimSpace(rule.Target)
		if target == "" {
			return false
		}
		for _, role := range subject.Roles {
			if strings.EqualFold(strings.TrimSpace(role), target) {
				return true
			}
		}
		if subject.IsAdmin && strings.EqualFold("admin", target) {
			return true
		}
		return false
	case TargetIdentity:
		target := strings.TrimSpace(rule.Target)
		if target == "" || strings.TrimSpace(subject.Identity) == "" {
			return false
		}
		return strings.EqualFold(strings.TrimSpace(subject.Identity), target)
	default:
		return false
	}
}

// NormalizeAndValidateRules validates and normalizes a slice of ACL rules.
// Unknown permission names or target types fail closed with ErrInvalidInput.
func NormalizeAndValidateRules(rules []Rule) ([]Rule, error) {
	if len(rules) > MaxRulesPerChannel {
		return nil, fmt.Errorf("%w: too many ACL rules (%d > %d)", ErrInvalidInput, len(rules), MaxRulesPerChannel)
	}
	out := make([]Rule, 0, len(rules))
	seenIDs := make(map[string]struct{}, len(rules))

	for i, raw := range rules {
		id := strings.TrimSpace(raw.ID)
		if id == "" {
			id = fmt.Sprintf("rule_%d", i+1)
		}
		if utf8.RuneCountInString(id) > MaxRuleIDLength {
			return nil, fmt.Errorf("%w: rule id %q exceeds %d characters", ErrInvalidInput, id, MaxRuleIDLength)
		}
		if _, dup := seenIDs[id]; dup {
			return nil, fmt.Errorf("%w: duplicate rule id %q", ErrInvalidInput, id)
		}
		seenIDs[id] = struct{}{}

		targetType := TargetType(strings.ToLower(strings.TrimSpace(string(raw.TargetType))))
		if !targetType.Valid() {
			return nil, fmt.Errorf("%w: unsupported target_type %q (expected everyone, role, or identity)", ErrInvalidInput, raw.TargetType)
		}

		target := strings.TrimSpace(raw.Target)
		switch targetType {
		case TargetEveryone:
			if target != "" {
				return nil, fmt.Errorf("%w: rule %q with target_type everyone must have empty target", ErrInvalidInput, id)
			}
		case TargetRole:
			if target == "" {
				return nil, fmt.Errorf("%w: rule %q with target_type role requires target", ErrInvalidInput, id)
			}
			if utf8.RuneCountInString(target) > MaxTargetLength {
				return nil, fmt.Errorf("%w: rule %q target exceeds %d characters", ErrInvalidInput, id, MaxTargetLength)
			}
			target = strings.ToLower(target)
		case TargetIdentity:
			if target == "" {
				return nil, fmt.Errorf("%w: rule %q with target_type identity requires target", ErrInvalidInput, id)
			}
			if utf8.RuneCountInString(target) > MaxTargetLength {
				return nil, fmt.Errorf("%w: rule %q target exceeds %d characters", ErrInvalidInput, id, MaxTargetLength)
			}
		}

		allow, err := normalizePermissions(id, "allow", raw.Allow)
		if err != nil {
			return nil, err
		}
		deny, err := normalizePermissions(id, "deny", raw.Deny)
		if err != nil {
			return nil, err
		}

		out = append(out, Rule{
			ID:                id,
			TargetType:        targetType,
			Target:            target,
			InheritToChildren: raw.InheritToChildren,
			Allow:             allow,
			Deny:              deny,
		})
	}
	return out, nil
}

func normalizePermissions(ruleID, field string, perms []Permission) ([]Permission, error) {
	if len(perms) == 0 {
		return nil, nil
	}
	seen := make(map[Permission]struct{}, len(perms))
	out := make([]Permission, 0, len(perms))
	for _, raw := range perms {
		p := Permission(strings.ToLower(strings.TrimSpace(string(raw))))
		if !p.Valid() {
			return nil, fmt.Errorf("%w: rule %q %s contains unknown permission %q", ErrInvalidInput, ruleID, field, raw)
		}
		if _, dup := seen[p]; dup {
			continue
		}
		seen[p] = struct{}{}
		out = append(out, p)
	}
	return out, nil
}

func cloneRule(r Rule) Rule {
	out := r
	if len(r.Allow) > 0 {
		out.Allow = slices.Clone(r.Allow)
	}
	if len(r.Deny) > 0 {
		out.Deny = slices.Clone(r.Deny)
	}
	return out
}

func cloneChannelACL(a ChannelACL) ChannelACL {
	out := a
	out.Rules = make([]Rule, len(a.Rules))
	for i, r := range a.Rules {
		out.Rules[i] = cloneRule(r)
	}
	return out
}
