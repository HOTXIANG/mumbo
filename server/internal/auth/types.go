package auth

import (
	"errors"
	"strings"
	"time"
)

const (
	// MaxDisplayNameLength is the maximum rune length for user display names.
	MaxDisplayNameLength = 128
	// MaxUsernameLength is the maximum rune length for local account usernames.
	MaxUsernameLength = 64
	// MaxPasswordLength is the maximum rune length for passwords and passphrases.
	MaxPasswordLength = 128
	// MaxInviteLabelLength is the maximum rune length for invite labels.
	MaxInviteLabelLength = 128
	// MaxInviteNoteLength is the maximum rune length for invite notes.
	MaxInviteNoteLength = 512

	// DefaultAccessTokenTTL is the default lifetime for short-lived access session tokens.
	DefaultAccessTokenTTL = 15 * time.Minute
	// DefaultRefreshTokenTTL is the default lifetime for single-use rotating refresh tokens.
	DefaultRefreshTokenTTL = 30 * 24 * time.Hour

	// AccessTokenPrefix marks opaque Mumbo access session tokens for redaction and routing.
	AccessTokenPrefix = "mbs_"
	// RefreshTokenPrefix marks opaque Mumbo rotating refresh tokens for redaction and hygiene.
	RefreshTokenPrefix = "mbr_"
	// InviteCodePrefix marks opaque Mumbo invite codes for redaction and hygiene.
	InviteCodePrefix = "mbi_"
)

// AuthMode defines the instance-level authentication policy.
type AuthMode string

const (
	// AuthModeOptional preserves backward-compatible guest access unless a passphrase hash is configured.
	AuthModeOptional AuthMode = "optional"
	// AuthModeRequired requires an authenticated session token for channel join tokens.
	AuthModeRequired AuthMode = "required"
	// AuthModePassphrase requires a valid instance passphrase, invite code, or local account to create sessions.
	AuthModePassphrase AuthMode = "passphrase"
	// AuthModeInviteOnly requires a valid invite code or existing local account to create sessions.
	AuthModeInviteOnly AuthMode = "invite_only"
)

// IdentityProvider identifies how a user identity was established.
type IdentityProvider string

const (
	// ProviderGuest represents an ephemeral guest user assigned a stable opaque user_id.
	ProviderGuest IdentityProvider = "guest"
	// ProviderPassphrase represents a user verified by the instance passphrase.
	ProviderPassphrase IdentityProvider = "passphrase"
	// ProviderInvite represents a user onboarded via a short-lived or one-time invite code.
	ProviderInvite IdentityProvider = "invite"
	// ProviderLocal represents a locally registered username/password account.
	ProviderLocal IdentityProvider = "local"
	// ProviderOIDC is reserved for Phase 2 external OIDC federation.
	ProviderOIDC IdentityProvider = "oidc"
	// ProviderPasskey is reserved for Phase 2 WebAuthn/Passkey federation.
	ProviderPasskey IdentityProvider = "passkey"
)

// SessionMode specifies the authentication flow requested on POST /api/v1/auth/session.
type SessionMode string

const (
	SessionModeGuest         SessionMode = "guest"
	SessionModePassphrase    SessionMode = "passphrase"
	SessionModeInvite        SessionMode = "invite"
	SessionModeLocalRegister SessionMode = "local_register"
	SessionModeLocalLogin    SessionMode = "local_login"
	// Reserved for Phase 2 external federation.
	SessionModeOIDC    SessionMode = "oidc"
	SessionModePasskey SessionMode = "passkey"
)

// ExternalIdentity reserves schema fields for Phase 2 OIDC/Passkey federation.
type ExternalIdentity struct {
	Provider   IdentityProvider `json:"provider"`
	Issuer     string           `json:"issuer,omitempty"`
	Subject    string           `json:"subject"`
	VerifiedAt *time.Time       `json:"verified_at,omitempty"`
}

// PublicUser is the secret-free user identity representation exposed in API responses.
type PublicUser struct {
	ID                 string             `json:"user_id"`
	DisplayName        string             `json:"display_name"`
	Username           string             `json:"username,omitempty"`
	Provider           IdentityProvider   `json:"provider"`
	ExternalIdentities []ExternalIdentity `json:"external_identities,omitempty"`
	CreatedAt          time.Time          `json:"created_at"`
	UpdatedAt          time.Time          `json:"updated_at"`
	LastSeenAt         time.Time          `json:"last_seen_at"`
}

// UserRecord stores a user identity and optional PBKDF2-SHA256 local account hash.
// Never serialize UserRecord directly in HTTP responses or event logs.
type UserRecord struct {
	ID                 string             `json:"user_id"`
	DisplayName        string             `json:"display_name"`
	Username           string             `json:"username,omitempty"`
	Provider           IdentityProvider   `json:"provider"`
	PasswordHash       string             `json:"password_hash,omitempty"`
	ExternalIdentities []ExternalIdentity `json:"external_identities,omitempty"`
	CreatedAt          time.Time          `json:"created_at"`
	UpdatedAt          time.Time          `json:"updated_at"`
	LastSeenAt         time.Time          `json:"last_seen_at"`
}

// Public converts a UserRecord into a secret-free PublicUser DTO.
func (u UserRecord) Public() PublicUser {
	var ext []ExternalIdentity
	if len(u.ExternalIdentities) > 0 {
		ext = make([]ExternalIdentity, len(u.ExternalIdentities))
		copy(ext, u.ExternalIdentities)
	}
	return PublicUser{
		ID:                 u.ID,
		DisplayName:        u.DisplayName,
		Username:           u.Username,
		Provider:           u.Provider,
		ExternalIdentities: ext,
		CreatedAt:          u.CreatedAt,
		UpdatedAt:          u.UpdatedAt,
		LastSeenAt:         u.LastSeenAt,
	}
}

// TokenFamily groups an access session and its chain of single-use rotating refresh tokens.
// Reusing a consumed refresh token revokes the entire family.
type TokenFamily struct {
	ID           string     `json:"id"`
	UserID       string     `json:"user_id"`
	AuthMethod   string     `json:"auth_method"`
	RevokedAt    *time.Time `json:"revoked_at,omitempty"`
	RevokeReason string     `json:"revoke_reason,omitempty"`
	CreatedAt    time.Time  `json:"created_at"`
	UpdatedAt    time.Time  `json:"updated_at"`
}

// AccessSessionRecord stores the SHA-256 hash of a short-lived opaque access session token.
type AccessSessionRecord struct {
	ID        string     `json:"id"`
	FamilyID  string     `json:"family_id"`
	UserID    string     `json:"user_id"`
	TokenHash string     `json:"token_hash"`
	CreatedAt time.Time  `json:"created_at"`
	ExpiresAt time.Time  `json:"expires_at"`
	RevokedAt *time.Time `json:"revoked_at,omitempty"`
}

// RefreshTokenRecord stores the SHA-256 hash of a single-use rotating opaque refresh token.
type RefreshTokenRecord struct {
	ID           string     `json:"id"`
	FamilyID     string     `json:"family_id"`
	UserID       string     `json:"user_id"`
	TokenHash    string     `json:"token_hash"`
	CreatedAt    time.Time  `json:"created_at"`
	ExpiresAt    time.Time  `json:"expires_at"`
	ConsumedAt   *time.Time `json:"consumed_at,omitempty"`
	ReplacedByID string     `json:"replaced_by_id,omitempty"`
	RevokedAt    *time.Time `json:"revoked_at,omitempty"`
}

// InviteRecord stores the SHA-256 hash and lifecycle state of an invite code.
// ChannelID is set only on invites that members create for a channel.
// Plaintext invite codes are never persisted or exposed after initial creation.
type InviteRecord struct {
	ID        string     `json:"id"`
	CodeHash  string     `json:"code_hash"`
	Label     string     `json:"label,omitempty"`
	Note      string     `json:"note,omitempty"`
	MaxUses   int        `json:"max_uses"`
	Uses      int        `json:"uses"`
	CreatedBy string     `json:"created_by,omitempty"`
	ChannelID string     `json:"channel_id,omitempty"`
	CreatedAt time.Time  `json:"created_at"`
	ExpiresAt *time.Time `json:"expires_at"`
	RevokedAt *time.Time `json:"revoked_at,omitempty"`
	RevokedBy string     `json:"revoked_by,omitempty"`
	UpdatedAt time.Time  `json:"updated_at"`
	Version   int64      `json:"version"`
}

// PublicInvite is the secret-free invite metadata returned by the API.
type PublicInvite struct {
	ID        string     `json:"id"`
	Label     string     `json:"label,omitempty"`
	Note      string     `json:"note,omitempty"`
	MaxUses   int        `json:"max_uses"`
	Uses      int        `json:"uses"`
	CreatedBy string     `json:"created_by,omitempty"`
	ChannelID string     `json:"channel_id,omitempty"`
	CreatedAt time.Time  `json:"created_at"`
	ExpiresAt *time.Time `json:"expires_at"`
	RevokedAt *time.Time `json:"revoked_at,omitempty"`
	RevokedBy string     `json:"revoked_by,omitempty"`
	UpdatedAt time.Time  `json:"updated_at"`
	Version   int64      `json:"version"`
	Active    bool       `json:"active"`
}

// Public converts an InviteRecord into a secret-free PublicInvite DTO.
func (inv InviteRecord) Public(now time.Time) PublicInvite {
	active := inv.RevokedAt == nil &&
		(inv.ExpiresAt == nil || now.Before(*inv.ExpiresAt)) &&
		(inv.MaxUses == 0 || inv.Uses < inv.MaxUses)
	return PublicInvite{
		ID:        inv.ID,
		Label:     inv.Label,
		Note:      inv.Note,
		MaxUses:   inv.MaxUses,
		Uses:      inv.Uses,
		CreatedBy: inv.CreatedBy,
		ChannelID: inv.ChannelID,
		CreatedAt: inv.CreatedAt,
		ExpiresAt: inv.ExpiresAt,
		RevokedAt: inv.RevokedAt,
		RevokedBy: inv.RevokedBy,
		UpdatedAt: inv.UpdatedAt,
		Version:   inv.Version,
		Active:    active,
	}
}

// SessionRequest captures parameters for POST /api/v1/auth/session.
type SessionRequest struct {
	Mode        SessionMode `json:"mode,omitempty"`
	DisplayName string      `json:"display_name,omitempty"`
	Passphrase  string      `json:"passphrase,omitempty"`
	InviteCode  string      `json:"invite_code,omitempty"`
	Username    string      `json:"username,omitempty"`
	Password    string      `json:"password,omitempty"`
}

// SessionResult holds newly minted access/refresh tokens and user metadata.
type SessionResult struct {
	User             PublicUser `json:"user"`
	AccessToken      string     `json:"access_token"`
	AccessExpiresAt  time.Time  `json:"access_expires_at"`
	RefreshToken     string     `json:"refresh_token"`
	RefreshExpiresAt time.Time  `json:"refresh_expires_at"`
	FamilyID         string     `json:"family_id"`
	AuthMethod       string     `json:"auth_method"`
	InviteID         string     `json:"-"`
}

// MeResult describes the authenticated session returned by GET /api/v1/auth/me.
type MeResult struct {
	User            PublicUser `json:"user"`
	FamilyID        string     `json:"family_id"`
	AccessExpiresAt time.Time  `json:"access_expires_at"`
	AuthMethod      string     `json:"auth_method"`
}

// CreateInviteInput specifies parameters for creating a new invite code.
type CreateInviteInput struct {
	Label     string
	Note      string
	MaxUses   int
	ExpiresAt *time.Time
	CreatedBy string
	// ChannelID marks a member-created invite for that channel.
	ChannelID string
}

// CreateInviteResult returns public invite metadata and the one-time plaintext code.
type CreateInviteResult struct {
	Invite PublicInvite `json:"invite"`
	Code   string       `json:"code"`
}

// UpdateInviteInput specifies partial updates to an existing invite code.
type UpdateInviteInput struct {
	Label           *string
	Note            *string
	MaxUses         *int
	ExpiresAt       *time.Time
	ClearExpiresAt  bool
	ExpectedVersion int64
}

// RotationResult summarizes the atomic outcome of Store.RotateRefreshToken.
type RotationResult struct {
	UserID     string
	FamilyID   string
	AuthMethod string
	NotFound   bool
	Expired    bool
	Revoked    bool
	Reused     bool
}

// NormalizeAuthMode normalizes raw auth mode strings, defaulting to AuthModeOptional.
func NormalizeAuthMode(raw string) AuthMode {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "", string(AuthModeOptional):
		return AuthModeOptional
	case string(AuthModeRequired):
		return AuthModeRequired
	case string(AuthModePassphrase):
		return AuthModePassphrase
	case string(AuthModeInviteOnly):
		return AuthModeInviteOnly
	default:
		return AuthMode(strings.ToLower(strings.TrimSpace(raw)))
	}
}

// Valid reports whether m is a supported AuthMode.
func (m AuthMode) Valid() bool {
	switch m {
	case AuthModeOptional, AuthModeRequired, AuthModePassphrase, AuthModeInviteOnly:
		return true
	default:
		return false
	}
}

// Sentinel errors returned by auth Store and Service operations.
var (
	ErrInvalidInput             = errors.New("invalid auth input")
	ErrUnauthorized             = errors.New("authentication required")
	ErrPassphraseRequired       = errors.New("instance passphrase is required")
	ErrInvalidPassphrase        = errors.New("invalid instance passphrase")
	ErrInviteRequired           = errors.New("invite code is required")
	ErrInvalidInvite            = errors.New("invalid invite code")
	ErrInviteExpired            = errors.New("invite code has expired")
	ErrInviteRevoked            = errors.New("invite code has been revoked")
	ErrInviteExhausted          = errors.New("invite code has reached max uses")
	ErrInviteNotFound           = errors.New("invite code not found")
	ErrRefreshTokenInvalid      = errors.New("invalid refresh token")
	ErrRefreshTokenExpired      = errors.New("refresh token has expired")
	ErrRefreshTokenReused       = errors.New("refresh token reuse detected; token family revoked")
	ErrSessionRevoked           = errors.New("session has been revoked")
	ErrUserNotFound             = errors.New("user not found")
	ErrUsernameTaken            = errors.New("username is already taken")
	ErrInvalidCredentials       = errors.New("invalid username or password")
	ErrLocalAccountsDisabled    = errors.New("local account registration and login are disabled")
	ErrConflict                 = errors.New("auth resource version conflict")
	ErrFederationNotImplemented = errors.New("external federation providers are not implemented in this phase")
)
