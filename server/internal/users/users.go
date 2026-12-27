// Package users implements pluggable registered user management storage and
// session revocation interfaces decoupled from authentication providers.
package users

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/mumbo-org/mumbo/server/internal/rbac"
)

const (
	// MaxUserIDLength is the maximum rune length for a user ID.
	MaxUserIDLength = 64
	// MaxIdentityLength is the maximum rune length for a user's LiveKit identity.
	MaxIdentityLength = 128
	// MaxDisplayNameLength is the maximum rune length for a user's display name.
	MaxDisplayNameLength = 128
	// MaxRolesPerUser bounds the number of roles assigned to one user.
	MaxRolesPerUser = 32
	// DefaultListLimit is the default page size for listing users.
	DefaultListLimit = 50
	// MaxListLimit is the maximum page size for listing users.
	MaxListLimit = 200
)

// Status represents the lifecycle state of a registered user.
type Status string

const (
	StatusActive      Status = "active"
	StatusDeactivated Status = "deactivated"
)

// Valid reports whether s is a supported user status.
func (s Status) Valid() bool {
	return s == StatusActive || s == StatusDeactivated
}

// Sentinel errors returned by user validation and storage operations.
var (
	ErrInvalidInput  = errors.New("invalid user input")
	ErrNotFound      = errors.New("user not found")
	ErrAlreadyExists = errors.New("user already exists")
	ErrConflict      = errors.New("user version conflict")
)

// User represents a server-side registered user record.
type User struct {
	ID          string    `json:"id"`
	Identity    string    `json:"identity"`
	DisplayName string    `json:"display_name"`
	Roles       []string  `json:"roles"`
	Status      Status    `json:"status"`
	Version     int64     `json:"version"`
	CreatedAt   time.Time `json:"created_at"`
	UpdatedAt   time.Time `json:"updated_at"`
}

// ListQuery filters and paginates registered users.
type ListQuery struct {
	Search string
	Role   string
	Status Status
	Limit  int
	Offset int
}

// ListResult holds a page of matching users and total matched count.
type ListResult struct {
	Users []User `json:"users"`
	Total int    `json:"total"`
}

// CreateInput creates a new registered user.
type CreateInput struct {
	ID          string
	Identity    string
	DisplayName string
	Roles       []string
}

// UpdateInput modifies an existing registered user.
// ExpectedVersion > 0 enforces optimistic concurrency control.
type UpdateInput struct {
	DisplayName     *string
	Roles           *[]string
	Status          *Status
	ExpectedVersion int64
}

// SessionRevoker revokes active refresh tokens and auth sessions for a user
// when the user is deactivated or deleted. External auth services (such as #293)
// can implement this interface without package coupling.
type SessionRevoker interface {
	RevokeUserSessions(ctx context.Context, userID string, identity string) (int, error)
}

// SessionRevokerFunc adapts a function to the SessionRevoker interface.
type SessionRevokerFunc func(ctx context.Context, userID string, identity string) (int, error)

// RevokeUserSessions calls f.
func (f SessionRevokerFunc) RevokeUserSessions(ctx context.Context, userID string, identity string) (int, error) {
	return f(ctx, userID, identity)
}

// Store defines the pluggable persistence contract for registered users.
type Store interface {
	Get(ctx context.Context, userID string) (User, error)
	GetByIdentity(ctx context.Context, identity string) (User, error)
	List(ctx context.Context, q ListQuery) (ListResult, error)
	Create(ctx context.Context, input CreateInput) (User, error)
	Update(ctx context.Context, userID string, input UpdateInput) (User, error)
	Delete(ctx context.Context, userID string, expectedVersion int64) (User, error)
}

// NormalizeRoles validates, deduplicates, and sorts a list of role IDs.
func NormalizeRoles(roles []string) ([]string, error) {
	if len(roles) > MaxRolesPerUser {
		return nil, fmt.Errorf("%w: at most %d roles allowed per user", ErrInvalidInput, MaxRolesPerUser)
	}
	seen := make(map[string]struct{}, len(roles))
	out := make([]string, 0, len(roles))
	for _, raw := range roles {
		id, err := rbac.ValidateRoleID(raw)
		if err != nil {
			return nil, fmt.Errorf("%w: invalid role %q", ErrInvalidInput, raw)
		}
		if _, dup := seen[id]; dup {
			continue
		}
		seen[id] = struct{}{}
		out = append(out, id)
	}
	slices.Sort(out)
	return out, nil
}

func validateUserID(raw string) (string, error) {
	id := strings.TrimSpace(raw)
	if id == "" {
		return "", fmt.Errorf("%w: user id is required", ErrInvalidInput)
	}
	if utf8.RuneCountInString(id) > MaxUserIDLength {
		return "", fmt.Errorf("%w: user id exceeds %d characters", ErrInvalidInput, MaxUserIDLength)
	}
	for i := 0; i < len(id); i++ {
		c := id[i]
		isAlpha := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
		isDigit := c >= '0' && c <= '9'
		isSep := c == '-' || c == '_' || c == '.'
		if !isAlpha && !isDigit && !isSep {
			return "", fmt.Errorf("%w: user id %q contains invalid characters", ErrInvalidInput, raw)
		}
	}
	return id, nil
}

func cloneUser(u User) User {
	u.Roles = slices.Clone(u.Roles)
	if u.Roles == nil {
		u.Roles = []string{}
	}
	return u
}
