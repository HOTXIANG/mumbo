// Package rbac implements hierarchical server-level RBAC roles and per-channel
// role permission overrides layered on top of channel ACLs.
//
// Built-in server roles follow a fixed hierarchy:
//
//	owner (100) > admin (80) > moderator (60) > member (40) > guest (10)
//
// Custom roles may be assigned any rank in [1, 99]. Evaluation is strictly
// deterministic: higher-rank roles take precedence over lower-rank roles, and
// within the same rank, explicit deny wins over allow. Server owner and admin
// roles always retain write_acl to prevent administrative lockout.
package rbac

import (
	"errors"
	"fmt"
	"slices"
	"sort"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/channel"
)

const (
	// Built-in system role identifiers.
	RoleOwner     = "owner"
	RoleAdmin     = "admin"
	RoleModerator = "moderator"
	RoleMember    = "member"
	RoleGuest     = "guest"

	// RankOwner is the highest server role rank.
	RankOwner = 100
	// RankAdmin is the built-in admin role rank.
	RankAdmin = 80
	// RankModerator is the built-in moderator role rank.
	RankModerator = 60
	// RankMember is the built-in member role rank.
	RankMember = 40
	// RankGuest is the built-in guest role rank.
	RankGuest = 10

	// MinCustomRank and MaxCustomRank bound custom role hierarchy ranks.
	MinCustomRank = 1
	MaxCustomRank = 99

	// MaxRoleIDLength is the maximum rune length for a role identifier.
	MaxRoleIDLength = 64
	// MaxRoleNameLength is the maximum rune length for a role display name.
	MaxRoleNameLength = 64
	// MaxRoleDescriptionLength is the maximum rune length for a role description.
	MaxRoleDescriptionLength = 256
	// MaxOverridesPerChannel bounds per-channel role override count.
	MaxOverridesPerChannel = 128
)

// Sentinel errors returned by RBAC validation and storage operations.
var (
	ErrInvalidInput        = errors.New("invalid rbac input")
	ErrNotFound            = errors.New("rbac resource not found")
	ErrAlreadyExists       = errors.New("rbac role already exists")
	ErrConflict            = errors.New("rbac version conflict")
	ErrSystemRoleProtected = errors.New("built-in system role cannot be deleted")
)

// Role defines a server-level hierarchical RBAC role.
type Role struct {
	ID          string           `json:"id"`
	Name        string           `json:"name"`
	Description string           `json:"description,omitempty"`
	Rank        int              `json:"rank"`
	IsSystem    bool             `json:"is_system"`
	Allow       []acl.Permission `json:"allow,omitempty"`
	Deny        []acl.Permission `json:"deny,omitempty"`
	Version     int64            `json:"version"`
	CreatedAt   time.Time        `json:"created_at"`
	UpdatedAt   time.Time        `json:"updated_at"`
}

// ChannelRoleOverride defines a per-channel permission override for a role.
type ChannelRoleOverride struct {
	RoleID            string           `json:"role_id"`
	InheritToChildren bool             `json:"inherit_to_children"`
	Allow             []acl.Permission `json:"allow,omitempty"`
	Deny              []acl.Permission `json:"deny,omitempty"`
}

// ChannelRoleOverrides holds all explicit role overrides attached to a channel.
type ChannelRoleOverrides struct {
	ChannelID     string                `json:"channel_id"`
	InheritParent bool                  `json:"inherit_parent"`
	Overrides     []ChannelRoleOverride `json:"overrides"`
	Version       int64                 `json:"version"`
	UpdatedAt     time.Time             `json:"updated_at"`
}

// InheritedChannelRoleOverride identifies a role override inherited from an ancestor channel.
type InheritedChannelRoleOverride struct {
	SourceChannelID string              `json:"source_channel_id"`
	Override        ChannelRoleOverride `json:"override"`
}

// Subject describes the principal for whom effective permissions are evaluated.
type Subject struct {
	Identity string
	RoleIDs  []string
	IsAdmin  bool
}

func (s Subject) hasAdminLockoutProtection() bool {
	if s.IsAdmin {
		return true
	}
	for _, id := range s.RoleIDs {
		norm := NormalizeRoleID(id)
		if norm == RoleOwner || norm == RoleAdmin {
			return true
		}
	}
	return false
}

// NormalizeRoleID canonicalizes a role identifier to trimmed lowercase.
func NormalizeRoleID(id string) string {
	return strings.ToLower(strings.TrimSpace(id))
}

// IsSystemRoleID reports whether id is one of the 5 built-in system roles.
func IsSystemRoleID(id string) bool {
	switch NormalizeRoleID(id) {
	case RoleOwner, RoleAdmin, RoleModerator, RoleMember, RoleGuest:
		return true
	default:
		return false
	}
}

// ValidateRoleID checks that a role identifier is a safe lowercase slug.
func ValidateRoleID(id string) (string, error) {
	norm := NormalizeRoleID(id)
	if norm == "" {
		return "", fmt.Errorf("%w: role id is required", ErrInvalidInput)
	}
	if utf8.RuneCountInString(norm) > MaxRoleIDLength {
		return "", fmt.Errorf("%w: role id exceeds %d characters", ErrInvalidInput, MaxRoleIDLength)
	}
	for i := 0; i < len(norm); i++ {
		c := norm[i]
		isLower := c >= 'a' && c <= 'z'
		isDigit := c >= '0' && c <= '9'
		isSep := c == '-' || c == '_'
		if !isLower && !isDigit && !isSep {
			return "", fmt.Errorf("%w: role id %q must contain only lowercase letters, digits, '-' or '_'", ErrInvalidInput, id)
		}
	}
	return norm, nil
}

// DefaultSystemRoles returns the 5 built-in hierarchical server roles.
func DefaultSystemRoles(now time.Time) []Role {
	ts := now.UTC()
	return []Role{
		{
			ID:          RoleOwner,
			Name:        "Owner",
			Description: "Full server ownership and administrative authority.",
			Rank:        RankOwner,
			IsSystem:    true,
			Allow:       acl.AllPermissions(),
			Deny:        []acl.Permission{},
			Version:     1,
			CreatedAt:   ts,
			UpdatedAt:   ts,
		},
		{
			ID:          RoleAdmin,
			Name:        "Admin",
			Description: "Server administration, channel ACLs, and user management.",
			Rank:        RankAdmin,
			IsSystem:    true,
			Allow:       acl.AllPermissions(),
			Deny:        []acl.Permission{},
			Version:     1,
			CreatedAt:   ts,
			UpdatedAt:   ts,
		},
		{
			ID:          RoleModerator,
			Name:        "Moderator",
			Description: "Room moderation and full participation permissions.",
			Rank:        RankModerator,
			IsSystem:    true,
			Allow: []acl.Permission{
				acl.PermTraverse,
				acl.PermEnter,
				acl.PermSpeak,
				acl.PermTextMessage,
				acl.PermScreenShare,
				acl.PermScreenShareAudio,
				acl.PermCamera,
				acl.PermMove,
				acl.PermManageMessages,
				acl.PermCreateInvite,
			},
			Deny:      []acl.Permission{},
			Version:   1,
			CreatedAt: ts,
			UpdatedAt: ts,
		},
		{
			ID:          RoleMember,
			Name:        "Member",
			Description: "Standard registered server member.",
			Rank:        RankMember,
			IsSystem:    true,
			Allow: []acl.Permission{
				acl.PermTraverse,
				acl.PermEnter,
				acl.PermSpeak,
				acl.PermTextMessage,
				acl.PermCreateInvite,
			},
			Deny:      []acl.Permission{},
			Version:   1,
			CreatedAt: ts,
			UpdatedAt: ts,
		},
		{
			ID:          RoleGuest,
			Name:        "Guest",
			Description: "Default low-privilege guest role.",
			Rank:        RankGuest,
			IsSystem:    true,
			Allow: []acl.Permission{
				acl.PermTraverse,
				acl.PermEnter,
				acl.PermSpeak,
				acl.PermTextMessage,
			},
			Deny:      []acl.Permission{},
			Version:   1,
			CreatedAt: ts,
			UpdatedAt: ts,
		},
	}
}

// DefaultChannelRoleOverrides returns the default empty inherited override config for a channel.
func DefaultChannelRoleOverrides(channelID string) ChannelRoleOverrides {
	return ChannelRoleOverrides{
		ChannelID:     strings.TrimSpace(channelID),
		InheritParent: true,
		Overrides:     []ChannelRoleOverride{},
		Version:       0,
	}
}

// NormalizePermissions validates, deduplicates, and canonically orders a permission slice.
func NormalizePermissions(perms []acl.Permission) ([]acl.Permission, error) {
	if len(perms) == 0 {
		return []acl.Permission{}, nil
	}
	seen := make(map[acl.Permission]struct{}, len(perms))
	for _, raw := range perms {
		p := acl.Permission(strings.ToLower(strings.TrimSpace(string(raw))))
		if !p.Valid() {
			return nil, fmt.Errorf("%w: unknown permission %q", ErrInvalidInput, raw)
		}
		seen[p] = struct{}{}
	}
	out := make([]acl.Permission, 0, len(seen))
	for _, p := range acl.AllPermissions() {
		if _, ok := seen[p]; ok {
			out = append(out, p)
		}
	}
	return out, nil
}

// NormalizeAndValidateOverrides validates and canonicalizes per-channel role overrides.
func NormalizeAndValidateOverrides(overrides []ChannelRoleOverride) ([]ChannelRoleOverride, error) {
	if len(overrides) > MaxOverridesPerChannel {
		return nil, fmt.Errorf("%w: at most %d overrides allowed per channel", ErrInvalidInput, MaxOverridesPerChannel)
	}
	out := make([]ChannelRoleOverride, 0, len(overrides))
	seenRoles := make(map[string]struct{}, len(overrides))
	for i, ov := range overrides {
		roleID, err := ValidateRoleID(ov.RoleID)
		if err != nil {
			return nil, fmt.Errorf("%w: override[%d]: %v", ErrInvalidInput, i, err)
		}
		if _, dup := seenRoles[roleID]; dup {
			return nil, fmt.Errorf("%w: duplicate override for role_id %q", ErrInvalidInput, roleID)
		}
		seenRoles[roleID] = struct{}{}

		allow, err := NormalizePermissions(ov.Allow)
		if err != nil {
			return nil, fmt.Errorf("%w: override[%d].allow: %v", ErrInvalidInput, i, err)
		}
		deny, err := NormalizePermissions(ov.Deny)
		if err != nil {
			return nil, fmt.Errorf("%w: override[%d].deny: %v", ErrInvalidInput, i, err)
		}
		if len(allow) == 0 && len(deny) == 0 {
			return nil, fmt.Errorf("%w: override[%d] for role %q must specify at least one allow or deny permission", ErrInvalidInput, i, roleID)
		}
		out = append(out, ChannelRoleOverride{
			RoleID:            roleID,
			InheritToChildren: ov.InheritToChildren,
			Allow:             allow,
			Deny:              deny,
		})
	}
	sort.Slice(out, func(i, j int) bool {
		return out[i].RoleID < out[j].RoleID
	})
	return out, nil
}

// CollectInheritedOverrides returns ancestor role overrides inherited by the target channel.
func CollectInheritedOverrides(path []channel.Channel, overridesByChannel map[string]ChannelRoleOverrides) []InheritedChannelRoleOverride {
	out := []InheritedChannelRoleOverride{}
	if len(path) <= 1 || len(overridesByChannel) == 0 {
		return out
	}

	startIdx := 0
	for i := len(path) - 1; i >= 0; i-- {
		if cfg, ok := overridesByChannel[path[i].ID]; ok && !cfg.InheritParent {
			startIdx = i
			break
		}
	}
	if startIdx == len(path)-1 {
		return out
	}

	for i := startIdx; i < len(path)-1; i++ {
		cfg, ok := overridesByChannel[path[i].ID]
		if !ok {
			continue
		}
		for _, ov := range cfg.Overrides {
			if !ov.InheritToChildren {
				continue
			}
			out = append(out, InheritedChannelRoleOverride{
				SourceChannelID: path[i].ID,
				Override:        cloneOverride(ov),
			})
		}
	}
	return out
}

// Evaluate deterministically computes effective permissions for subject along
// root -> ... -> target channel path, layering:
//  1. Channel defaults (backward-compatible allow_screen_share / allow_video).
//  2. Subject's assigned server-level roles in ascending (rank, id) order
//     (higher-rank role overrides lower-rank role; deny wins over allow within same rank).
//  3. Per-channel role overrides from inheritance boundary -> target, applying
//     matching role overrides in ascending (rank, id) order at each channel level.
//  4. Channel ACL rules (from acl.ChannelACL) layered on top with existing semantics.
//  5. Anti-lockout guarantee: owner and admin always hold write_acl=true.
func Evaluate(
	path []channel.Channel,
	rolesByID map[string]Role,
	overridesByChannel map[string]ChannelRoleOverrides,
	aclByChannel map[string]acl.ChannelACL,
	subject Subject,
) acl.EffectivePermissions {
	if len(path) == 0 {
		perms := acl.EffectivePermissions{
			Traverse:    true,
			Enter:       true,
			Speak:       true,
			TextMessage: true,
		}
		if subject.hasAdminLockoutProtection() {
			perms.WriteACL = true
		}
		return perms
	}

	target := path[len(path)-1]
	perms := acl.DefaultEffectivePermissions(target)

	// Normalize and deduplicate subject's role IDs.
	roleSet := make(map[string]struct{}, len(subject.RoleIDs)+1)
	matchedRoles := make([]Role, 0, len(subject.RoleIDs))
	for _, rawID := range subject.RoleIDs {
		id := NormalizeRoleID(rawID)
		if id == "" {
			continue
		}
		if _, dup := roleSet[id]; dup {
			continue
		}
		roleSet[id] = struct{}{}
		if role, ok := rolesByID[id]; ok {
			matchedRoles = append(matchedRoles, role)
		}
	}
	if subject.IsAdmin {
		if _, ok := roleSet[RoleAdmin]; !ok {
			roleSet[RoleAdmin] = struct{}{}
			if role, exists := rolesByID[RoleAdmin]; exists {
				matchedRoles = append(matchedRoles, role)
			}
		}
	}

	// Step 2: Apply server-level roles ordered by (rank ASC, id ASC).
	// Within the same rank tier, deny strictly beats allow.
	sort.Slice(matchedRoles, func(i, j int) bool {
		if matchedRoles[i].Rank != matchedRoles[j].Rank {
			return matchedRoles[i].Rank < matchedRoles[j].Rank
		}
		return matchedRoles[i].ID < matchedRoles[j].ID
	})
	applyRolesByRank(&perms, matchedRoles)

	// Step 3: Apply per-channel role overrides along inheritance boundary -> target.
	if len(overridesByChannel) > 0 && len(roleSet) > 0 {
		startIdx := 0
		for i := len(path) - 1; i >= 0; i-- {
			if cfg, ok := overridesByChannel[path[i].ID]; ok && !cfg.InheritParent {
				startIdx = i
				break
			}
		}
		for i := startIdx; i < len(path); i++ {
			cfg, ok := overridesByChannel[path[i].ID]
			if !ok || len(cfg.Overrides) == 0 {
				continue
			}
			isTarget := i == len(path)-1
			type rankedOverride struct {
				rank int
				ov   ChannelRoleOverride
			}
			var matched []rankedOverride
			for _, ov := range cfg.Overrides {
				if !isTarget && !ov.InheritToChildren {
					continue
				}
				normRole := NormalizeRoleID(ov.RoleID)
				if _, has := roleSet[normRole]; !has {
					continue
				}
				rank := 0
				if r, exists := rolesByID[normRole]; exists {
					rank = r.Rank
				}
				matched = append(matched, rankedOverride{rank: rank, ov: ov})
			}
			sort.Slice(matched, func(a, b int) bool {
				if matched[a].rank != matched[b].rank {
					return matched[a].rank < matched[b].rank
				}
				return matched[a].ov.RoleID < matched[b].ov.RoleID
			})
			for idx := 0; idx < len(matched); {
				rank := matched[idx].rank
				var tierAllow, tierDeny []acl.Permission
				for idx < len(matched) && matched[idx].rank == rank {
					tierAllow = append(tierAllow, matched[idx].ov.Allow...)
					tierDeny = append(tierDeny, matched[idx].ov.Deny...)
					idx++
				}
				for _, p := range tierAllow {
					if p.Valid() {
						perms.Set(p, true)
					}
				}
				for _, p := range tierDeny {
					if p.Valid() {
						perms.Set(p, false)
					}
				}
			}
		}
	}

	// Step 4: Layer existing channel ACL rules on top so explicit identity/everyone/role
	// ACL entries remain honored.
	if len(aclByChannel) > 0 {
		aclSubject := acl.Subject{
			Identity: subject.Identity,
			Roles:    slices.Clone(subject.RoleIDs),
			IsAdmin:  subject.hasAdminLockoutProtection(),
		}
		applyChannelACLRules(&perms, path, aclByChannel, aclSubject)
	}

	// Step 5: Anti-lockout guarantee for owner/admin.
	if subject.hasAdminLockoutProtection() {
		perms.WriteACL = true
	}

	return perms
}

func applyRolesByRank(perms *acl.EffectivePermissions, sortedRoles []Role) {
	for idx := 0; idx < len(sortedRoles); {
		rank := sortedRoles[idx].Rank
		var tierAllow, tierDeny []acl.Permission
		for idx < len(sortedRoles) && sortedRoles[idx].Rank == rank {
			tierAllow = append(tierAllow, sortedRoles[idx].Allow...)
			tierDeny = append(tierDeny, sortedRoles[idx].Deny...)
			idx++
		}
		for _, p := range tierAllow {
			if p.Valid() {
				perms.Set(p, true)
			}
		}
		for _, p := range tierDeny {
			if p.Valid() {
				perms.Set(p, false)
			}
		}
	}
}

func applyChannelACLRules(
	perms *acl.EffectivePermissions,
	path []channel.Channel,
	aclByChannel map[string]acl.ChannelACL,
	subject acl.Subject,
) {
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
		var levelAllow, levelDeny []acl.Permission
		for _, rule := range cfg.Rules {
			if !isTarget && !rule.InheritToChildren {
				continue
			}
			if !aclRuleMatches(rule, subject) {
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
		for _, p := range levelDeny {
			if p.Valid() {
				perms.Set(p, false)
			}
		}
	}
}

func aclRuleMatches(rule acl.Rule, subject acl.Subject) bool {
	switch rule.TargetType {
	case acl.TargetEveryone:
		return true
	case acl.TargetRole:
		target := strings.TrimSpace(rule.Target)
		if target == "" {
			return false
		}
		for _, r := range subject.Roles {
			if strings.EqualFold(strings.TrimSpace(r), target) {
				return true
			}
		}
		if subject.IsAdmin && strings.EqualFold(RoleAdmin, target) {
			return true
		}
		return false
	case acl.TargetIdentity:
		target := strings.TrimSpace(rule.Target)
		return target != "" && strings.EqualFold(strings.TrimSpace(subject.Identity), target)
	default:
		return false
	}
}

func cloneRole(r Role) Role {
	r.Allow = slices.Clone(r.Allow)
	if r.Allow == nil {
		r.Allow = []acl.Permission{}
	}
	r.Deny = slices.Clone(r.Deny)
	if r.Deny == nil {
		r.Deny = []acl.Permission{}
	}
	return r
}

func cloneOverride(ov ChannelRoleOverride) ChannelRoleOverride {
	ov.Allow = slices.Clone(ov.Allow)
	if ov.Allow == nil {
		ov.Allow = []acl.Permission{}
	}
	ov.Deny = slices.Clone(ov.Deny)
	if ov.Deny == nil {
		ov.Deny = []acl.Permission{}
	}
	return ov
}

func cloneChannelOverrides(cfg ChannelRoleOverrides) ChannelRoleOverrides {
	out := ChannelRoleOverrides{
		ChannelID:     cfg.ChannelID,
		InheritParent: cfg.InheritParent,
		Overrides:     make([]ChannelRoleOverride, len(cfg.Overrides)),
		Version:       cfg.Version,
		UpdatedAt:     cfg.UpdatedAt,
	}
	for i, ov := range cfg.Overrides {
		out.Overrides[i] = cloneOverride(ov)
	}
	return out
}
