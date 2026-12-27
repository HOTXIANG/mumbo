package auth

import (
	"context"
	"fmt"
	"strings"
	"time"
	"unicode/utf8"
)

// Options configures an auth Service instance.
type Options struct {
	Store                  Store
	Mode                   AuthMode
	InstancePassphraseHash string
	AccessTokenTTL         time.Duration
	RefreshTokenTTL        time.Duration
	AllowLocalAccounts     bool
	Clock                  func() time.Time
}

// Service implements hybrid user identity creation, instance access enforcement,
// short-lived opaque access sessions, single-use rotating refresh tokens with
// family revocation on reuse, and admin invite-code lifecycle management.
type Service struct {
	store                  Store
	mode                   AuthMode
	instancePassphraseHash string
	accessTokenTTL         time.Duration
	refreshTokenTTL        time.Duration
	allowLocalAccounts     bool
	now                    func() time.Time
}

// UserIDPrefix starts every server-issued user ID.
const UserIDPrefix = "usr_"

// NewService constructs a validated auth Service.
func NewService(opts Options) (*Service, error) {
	mode := NormalizeAuthMode(string(opts.Mode))
	if !mode.Valid() {
		return nil, fmt.Errorf("%w: unsupported auth mode %q", ErrInvalidInput, opts.Mode)
	}
	passHash := strings.TrimSpace(opts.InstancePassphraseHash)
	if passHash != "" {
		if err := ValidatePasswordHash(passHash); err != nil {
			return nil, fmt.Errorf("invalid instance passphrase hash: %w", err)
		}
	}
	if mode == AuthModePassphrase && passHash == "" {
		return nil, fmt.Errorf("%w: instance passphrase hash is required when auth mode is passphrase", ErrInvalidInput)
	}

	accessTTL := opts.AccessTokenTTL
	if accessTTL <= 0 {
		accessTTL = DefaultAccessTokenTTL
	}
	refreshTTL := opts.RefreshTokenTTL
	if refreshTTL <= 0 {
		refreshTTL = DefaultRefreshTokenTTL
	}
	if refreshTTL < accessTTL {
		return nil, fmt.Errorf("%w: refresh token TTL must be >= access token TTL", ErrInvalidInput)
	}

	now := opts.Clock
	if now == nil {
		now = time.Now
	}

	store := opts.Store
	if store == nil {
		store = NewMemoryStore(WithStoreClock(now))
	}

	return &Service{
		store:                  store,
		mode:                   mode,
		instancePassphraseHash: passHash,
		accessTokenTTL:         accessTTL,
		refreshTokenTTL:        refreshTTL,
		allowLocalAccounts:     opts.AllowLocalAccounts,
		now:                    func() time.Time { return now().UTC() },
	}, nil
}

// Mode returns the effective instance authentication mode.
func (s *Service) Mode() AuthMode {
	return s.mode
}

// HasInstancePassphrase reports whether an instance passphrase hash is configured.
func (s *Service) HasInstancePassphrase() bool {
	return s.instancePassphraseHash != ""
}

// RequiresSessionForToken reports whether unauthenticated callers are disallowed
// from calling channel token mint/refresh endpoints.
func (s *Service) RequiresSessionForToken() bool {
	return s.mode != AuthModeOptional
}

// VerifyInstancePassphrase validates a candidate passphrase against the configured
// PBKDF2-SHA256 hash using constant-time comparison.
func (s *Service) VerifyInstancePassphrase(passphrase string) error {
	if s.instancePassphraseHash == "" {
		return nil
	}
	if passphrase == "" {
		return ErrPassphraseRequired
	}
	if !VerifyPasswordHash(s.instancePassphraseHash, passphrase) {
		return ErrInvalidPassphrase
	}
	return nil
}

// CreateSession validates the hybrid auth policy and issues a stable user_id,
// short-lived access session token, and single-use rotating opaque refresh token.
func (s *Service) CreateSession(ctx context.Context, req SessionRequest) (SessionResult, error) {
	now := s.now()
	mode := SessionMode(strings.ToLower(strings.TrimSpace(string(req.Mode))))
	if mode == "" {
		switch {
		case strings.TrimSpace(req.InviteCode) != "":
			mode = SessionModeInvite
		case strings.TrimSpace(req.Username) != "" && req.Password != "":
			mode = SessionModeLocalLogin
		case req.Passphrase != "":
			mode = SessionModePassphrase
		default:
			mode = SessionModeGuest
		}
	}

	if mode == SessionModeOIDC || mode == SessionModePasskey {
		return SessionResult{}, ErrFederationNotImplemented
	}

	displayName := strings.TrimSpace(req.DisplayName)
	if utf8.RuneCountInString(displayName) > MaxDisplayNameLength {
		return SessionResult{}, fmt.Errorf("%w: display_name exceeds %d characters", ErrInvalidInput, MaxDisplayNameLength)
	}

	var (
		user     UserRecord
		inviteID string
	)

	switch mode {
	case SessionModeLocalLogin:
		if !s.allowLocalAccounts {
			return SessionResult{}, ErrLocalAccountsDisabled
		}
		uname := strings.ToLower(strings.TrimSpace(req.Username))
		if uname == "" || req.Password == "" {
			return SessionResult{}, ErrInvalidCredentials
		}
		existing, ok, err := s.store.GetUserByUsername(ctx, uname)
		if err != nil {
			return SessionResult{}, err
		}
		if !ok || !VerifyPasswordHash(existing.PasswordHash, req.Password) {
			return SessionResult{}, ErrInvalidCredentials
		}
		existing.LastSeenAt = now
		existing.UpdatedAt = now
		if displayName != "" {
			existing.DisplayName = displayName
		}
		if err := s.store.UpdateUser(ctx, existing); err != nil {
			return SessionResult{}, err
		}
		user = existing

	case SessionModeLocalRegister:
		if !s.allowLocalAccounts {
			return SessionResult{}, ErrLocalAccountsDisabled
		}
		uname, err := validateUsername(req.Username)
		if err != nil {
			return SessionResult{}, err
		}
		if len(req.Password) < 8 {
			return SessionResult{}, fmt.Errorf("%w: password must be at least 8 characters", ErrInvalidInput)
		}
		if utf8.RuneCountInString(req.Password) > MaxPasswordLength {
			return SessionResult{}, fmt.Errorf("%w: password exceeds %d characters", ErrInvalidInput, MaxPasswordLength)
		}
		// Reject duplicate usernames before consuming any one-time invite code.
		if _, exists, err := s.store.GetUserByUsername(ctx, uname); err != nil {
			return SessionResult{}, err
		} else if exists {
			return SessionResult{}, ErrUsernameTaken
		}
		// Enforce instance access gate before creating a new local account.
		usedInvite, err := s.enforceOnboardingGate(ctx, req.InviteCode, req.Passphrase, now)
		if err != nil {
			return SessionResult{}, err
		}
		inviteID = usedInvite
		passHash, err := HashPassword(req.Password)
		if err != nil {
			s.rollbackInviteUse(ctx, inviteID)
			return SessionResult{}, err
		}
		uid, err := GenerateID(UserIDPrefix)
		if err != nil {
			s.rollbackInviteUse(ctx, inviteID)
			return SessionResult{}, err
		}
		if displayName == "" {
			displayName = uname
		}
		user = UserRecord{
			ID:           uid,
			DisplayName:  displayName,
			Username:     uname,
			Provider:     ProviderLocal,
			PasswordHash: passHash,
			CreatedAt:    now,
			UpdatedAt:    now,
			LastSeenAt:   now,
		}
		if err := s.store.CreateUser(ctx, user); err != nil {
			s.rollbackInviteUse(ctx, inviteID)
			return SessionResult{}, err
		}

	case SessionModeInvite:
		code := strings.TrimSpace(req.InviteCode)
		if code == "" {
			return SessionResult{}, ErrInviteRequired
		}
		inv, err := s.store.ConsumeInviteByCodeHash(ctx, HashOpaqueToken(code), now)
		if err != nil {
			return SessionResult{}, err
		}
		inviteID = inv.ID
		uid, err := GenerateID(UserIDPrefix)
		if err != nil {
			return SessionResult{}, err
		}
		if displayName == "" {
			displayName = "guest-" + uid[len(uid)-6:]
		}
		user = UserRecord{
			ID:          uid,
			DisplayName: displayName,
			Provider:    ProviderInvite,
			CreatedAt:   now,
			UpdatedAt:   now,
			LastSeenAt:  now,
		}
		if err := s.store.CreateUser(ctx, user); err != nil {
			return SessionResult{}, err
		}

	case SessionModePassphrase:
		if s.mode == AuthModeInviteOnly {
			return SessionResult{}, ErrInviteRequired
		}
		if s.instancePassphraseHash == "" {
			return SessionResult{}, fmt.Errorf("%w: instance passphrase is not configured", ErrInvalidInput)
		}
		if err := s.VerifyInstancePassphrase(req.Passphrase); err != nil {
			return SessionResult{}, err
		}
		uid, err := GenerateID(UserIDPrefix)
		if err != nil {
			return SessionResult{}, err
		}
		if displayName == "" {
			displayName = "guest-" + uid[len(uid)-6:]
		}
		user = UserRecord{
			ID:          uid,
			DisplayName: displayName,
			Provider:    ProviderPassphrase,
			CreatedAt:   now,
			UpdatedAt:   now,
			LastSeenAt:  now,
		}
		if err := s.store.CreateUser(ctx, user); err != nil {
			return SessionResult{}, err
		}

	case SessionModeGuest:
		if s.mode == AuthModeInviteOnly {
			return SessionResult{}, ErrInviteRequired
		}
		if s.mode == AuthModePassphrase || s.instancePassphraseHash != "" {
			return SessionResult{}, ErrPassphraseRequired
		}
		uid, err := GenerateID(UserIDPrefix)
		if err != nil {
			return SessionResult{}, err
		}
		if displayName == "" {
			displayName = "guest-" + uid[len(uid)-6:]
		}
		user = UserRecord{
			ID:          uid,
			DisplayName: displayName,
			Provider:    ProviderGuest,
			CreatedAt:   now,
			UpdatedAt:   now,
			LastSeenAt:  now,
		}
		if err := s.store.CreateUser(ctx, user); err != nil {
			return SessionResult{}, err
		}

	default:
		return SessionResult{}, fmt.Errorf("%w: unsupported session mode %q", ErrInvalidInput, mode)
	}

	res, err := s.issueSessionBundle(ctx, user, string(mode), now)
	if err != nil {
		return SessionResult{}, err
	}
	res.InviteID = inviteID
	return res, nil
}

func (s *Service) enforceOnboardingGate(ctx context.Context, rawInvite, rawPassphrase string, now time.Time) (string, error) {
	inviteCode := strings.TrimSpace(rawInvite)
	if inviteCode != "" {
		inv, err := s.store.ConsumeInviteByCodeHash(ctx, HashOpaqueToken(inviteCode), now)
		if err != nil {
			return "", err
		}
		return inv.ID, nil
	}
	if s.mode == AuthModeInviteOnly {
		return "", ErrInviteRequired
	}
	if s.mode == AuthModePassphrase || s.instancePassphraseHash != "" {
		if err := s.VerifyInstancePassphrase(rawPassphrase); err != nil {
			return "", err
		}
	}
	return "", nil
}

func (s *Service) rollbackInviteUse(ctx context.Context, inviteID string) {
	if inviteID == "" {
		return
	}
	_, _ = s.store.UpdateInvite(ctx, inviteID, 0, func(inv *InviteRecord) error {
		if inv.Uses > 0 {
			inv.Uses--
		}
		return nil
	})
}

func (s *Service) issueSessionBundle(ctx context.Context, user UserRecord, authMethod string, now time.Time) (SessionResult, error) {
	familyID, err := GenerateID("fam_")
	if err != nil {
		return SessionResult{}, err
	}
	accessID, err := GenerateID("as_")
	if err != nil {
		return SessionResult{}, err
	}
	refreshID, err := GenerateID("rt_")
	if err != nil {
		return SessionResult{}, err
	}
	rawAccess, err := GenerateOpaqueSecret(AccessTokenPrefix)
	if err != nil {
		return SessionResult{}, err
	}
	rawRefresh, err := GenerateOpaqueSecret(RefreshTokenPrefix)
	if err != nil {
		return SessionResult{}, err
	}

	accessExp := now.Add(s.accessTokenTTL)
	refreshExp := now.Add(s.refreshTokenTTL)

	fam := TokenFamily{
		ID:         familyID,
		UserID:     user.ID,
		AuthMethod: authMethod,
		CreatedAt:  now,
		UpdatedAt:  now,
	}
	accessRec := AccessSessionRecord{
		ID:        accessID,
		FamilyID:  familyID,
		UserID:    user.ID,
		TokenHash: HashOpaqueToken(rawAccess),
		CreatedAt: now,
		ExpiresAt: accessExp,
	}
	refreshRec := RefreshTokenRecord{
		ID:        refreshID,
		FamilyID:  familyID,
		UserID:    user.ID,
		TokenHash: HashOpaqueToken(rawRefresh),
		CreatedAt: now,
		ExpiresAt: refreshExp,
	}
	if err := s.store.CreateSessionBundle(ctx, fam, accessRec, refreshRec); err != nil {
		return SessionResult{}, err
	}

	return SessionResult{
		User:             user.Public(),
		AccessToken:      rawAccess,
		AccessExpiresAt:  accessExp,
		RefreshToken:     rawRefresh,
		RefreshExpiresAt: refreshExp,
		FamilyID:         familyID,
		AuthMethod:       authMethod,
	}, nil
}

// RefreshSession rotates a single-use opaque refresh token and mints a fresh
// access/refresh pair. Reusing an already-consumed token revokes the entire family.
func (s *Service) RefreshSession(ctx context.Context, rawRefreshToken string) (SessionResult, error) {
	raw := strings.TrimSpace(rawRefreshToken)
	if raw == "" {
		return SessionResult{}, ErrRefreshTokenInvalid
	}
	now := s.now()

	accessID, err := GenerateID("as_")
	if err != nil {
		return SessionResult{}, err
	}
	refreshID, err := GenerateID("rt_")
	if err != nil {
		return SessionResult{}, err
	}
	newAccessRaw, err := GenerateOpaqueSecret(AccessTokenPrefix)
	if err != nil {
		return SessionResult{}, err
	}
	newRefreshRaw, err := GenerateOpaqueSecret(RefreshTokenPrefix)
	if err != nil {
		return SessionResult{}, err
	}

	accessExp := now.Add(s.accessTokenTTL)
	refreshExp := now.Add(s.refreshTokenTTL)

	newAccess := AccessSessionRecord{
		ID:        accessID,
		TokenHash: HashOpaqueToken(newAccessRaw),
		CreatedAt: now,
		ExpiresAt: accessExp,
	}
	newRefresh := RefreshTokenRecord{
		ID:        refreshID,
		TokenHash: HashOpaqueToken(newRefreshRaw),
		CreatedAt: now,
		ExpiresAt: refreshExp,
	}

	rot, err := s.store.RotateRefreshToken(ctx, HashOpaqueToken(raw), now, newAccess, newRefresh)
	if err != nil {
		return SessionResult{}, err
	}
	switch {
	case rot.Reused:
		return SessionResult{}, ErrRefreshTokenReused
	case rot.Revoked:
		return SessionResult{}, ErrSessionRevoked
	case rot.Expired:
		return SessionResult{}, ErrRefreshTokenExpired
	case rot.NotFound:
		return SessionResult{}, ErrRefreshTokenInvalid
	}

	user, ok, err := s.store.GetUser(ctx, rot.UserID)
	if err != nil {
		return SessionResult{}, err
	}
	if !ok {
		return SessionResult{}, ErrUserNotFound
	}

	authMethod := rot.AuthMethod
	if authMethod == "" {
		authMethod = string(user.Provider)
	}
	return SessionResult{
		User:             user.Public(),
		AccessToken:      newAccessRaw,
		AccessExpiresAt:  accessExp,
		RefreshToken:     newRefreshRaw,
		RefreshExpiresAt: refreshExp,
		FamilyID:         rot.FamilyID,
		AuthMethod:       authMethod,
	}, nil
}

// Logout revokes the token family associated with the supplied access and/or refresh token.
func (s *Service) Logout(ctx context.Context, rawAccessToken, rawRefreshToken string) (string, error) {
	now := s.now()
	var revokedFamily string
	if access := strings.TrimSpace(rawAccessToken); access != "" {
		famID, ok, err := s.store.RevokeFamilyByAccessHash(ctx, HashOpaqueToken(access), "logout", now)
		if err != nil {
			return "", err
		}
		if ok {
			revokedFamily = famID
		}
	}
	if refresh := strings.TrimSpace(rawRefreshToken); refresh != "" {
		famID, ok, err := s.store.RevokeFamilyByRefreshHash(ctx, HashOpaqueToken(refresh), "logout", now)
		if err != nil {
			return "", err
		}
		if ok && revokedFamily == "" {
			revokedFamily = famID
		}
	}
	return revokedFamily, nil
}

// AuthenticateAccessToken verifies a short-lived opaque access session token and
// returns the authenticated user identity.
func (s *Service) AuthenticateAccessToken(ctx context.Context, rawAccessToken string) (MeResult, error) {
	raw := strings.TrimSpace(rawAccessToken)
	if raw == "" {
		return MeResult{}, ErrUnauthorized
	}
	now := s.now()
	acc, fam, ok, err := s.store.GetAccessSessionByHash(ctx, HashOpaqueToken(raw))
	if err != nil {
		return MeResult{}, err
	}
	if !ok {
		return MeResult{}, ErrUnauthorized
	}
	if fam.RevokedAt != nil || acc.RevokedAt != nil {
		return MeResult{}, ErrSessionRevoked
	}
	if !now.Before(acc.ExpiresAt) {
		return MeResult{}, ErrUnauthorized
	}
	user, ok, err := s.store.GetUser(ctx, acc.UserID)
	if err != nil {
		return MeResult{}, err
	}
	if !ok {
		return MeResult{}, ErrUnauthorized
	}
	return MeResult{
		User:            user.Public(),
		FamilyID:        fam.ID,
		AccessExpiresAt: acc.ExpiresAt,
		AuthMethod:      fam.AuthMethod,
	}, nil
}

// HasUser reports whether userID is an account issued by this server.
func (s *Service) HasUser(ctx context.Context, userID string) (bool, error) {
	_, ok, err := s.store.GetUser(ctx, userID)
	return ok, err
}

// CreateInvite creates a new invite code, persisting only its SHA-256 hash.
// The plaintext code is returned exactly once in CreateInviteResult.Code.
func (s *Service) CreateInvite(ctx context.Context, input CreateInviteInput) (CreateInviteResult, error) {
	label := strings.TrimSpace(input.Label)
	note := strings.TrimSpace(input.Note)
	if utf8.RuneCountInString(label) > MaxInviteLabelLength {
		return CreateInviteResult{}, fmt.Errorf("%w: label exceeds %d characters", ErrInvalidInput, MaxInviteLabelLength)
	}
	if utf8.RuneCountInString(note) > MaxInviteNoteLength {
		return CreateInviteResult{}, fmt.Errorf("%w: note exceeds %d characters", ErrInvalidInput, MaxInviteNoteLength)
	}
	if input.MaxUses < 0 {
		return CreateInviteResult{}, fmt.Errorf("%w: max_uses must be non-negative", ErrInvalidInput)
	}
	now := s.now()
	var exp *time.Time
	if input.ExpiresAt != nil {
		t := input.ExpiresAt.UTC()
		if !t.After(now) {
			return CreateInviteResult{}, fmt.Errorf("%w: expires_at must be in the future", ErrInvalidInput)
		}
		exp = &t
	}
	id, err := GenerateID("inv_")
	if err != nil {
		return CreateInviteResult{}, err
	}
	code, err := GenerateOpaqueSecret(InviteCodePrefix)
	if err != nil {
		return CreateInviteResult{}, err
	}
	rec := InviteRecord{
		ID:        id,
		CodeHash:  HashOpaqueToken(code),
		Label:     label,
		Note:      note,
		MaxUses:   input.MaxUses,
		Uses:      0,
		CreatedBy: strings.TrimSpace(input.CreatedBy),
		ChannelID: strings.TrimSpace(input.ChannelID),
		CreatedAt: now,
		ExpiresAt: exp,
		UpdatedAt: now,
		Version:   1,
	}
	if err := s.store.CreateInvite(ctx, rec); err != nil {
		return CreateInviteResult{}, err
	}
	return CreateInviteResult{
		Invite: rec.Public(now),
		Code:   code,
	}, nil
}

// GetInvite returns secret-free metadata for a single invite code.
func (s *Service) GetInvite(ctx context.Context, inviteID string) (PublicInvite, error) {
	rec, ok, err := s.store.GetInvite(ctx, inviteID)
	if err != nil {
		return PublicInvite{}, err
	}
	if !ok {
		return PublicInvite{}, ErrInviteNotFound
	}
	return rec.Public(s.now()), nil
}

// ListInvites returns secret-free metadata for all invite codes.
func (s *Service) ListInvites(ctx context.Context, includeRevoked bool) ([]PublicInvite, error) {
	recs, err := s.store.ListInvites(ctx, includeRevoked)
	if err != nil {
		return nil, err
	}
	now := s.now()
	out := make([]PublicInvite, len(recs))
	for i, r := range recs {
		out[i] = r.Public(now)
	}
	return out, nil
}

// UpdateInvite partially updates invite metadata with optional optimistic locking.
func (s *Service) UpdateInvite(ctx context.Context, inviteID string, input UpdateInviteInput) (PublicInvite, error) {
	now := s.now()
	updated, err := s.store.UpdateInvite(ctx, inviteID, input.ExpectedVersion, func(inv *InviteRecord) error {
		if input.Label != nil {
			lbl := strings.TrimSpace(*input.Label)
			if utf8.RuneCountInString(lbl) > MaxInviteLabelLength {
				return fmt.Errorf("%w: label exceeds %d characters", ErrInvalidInput, MaxInviteLabelLength)
			}
			inv.Label = lbl
		}
		if input.Note != nil {
			n := strings.TrimSpace(*input.Note)
			if utf8.RuneCountInString(n) > MaxInviteNoteLength {
				return fmt.Errorf("%w: note exceeds %d characters", ErrInvalidInput, MaxInviteNoteLength)
			}
			inv.Note = n
		}
		if input.MaxUses != nil {
			if *input.MaxUses < 0 {
				return fmt.Errorf("%w: max_uses must be non-negative", ErrInvalidInput)
			}
			inv.MaxUses = *input.MaxUses
		}
		if input.ClearExpiresAt {
			inv.ExpiresAt = nil
		} else if input.ExpiresAt != nil {
			t := input.ExpiresAt.UTC()
			if !t.After(now) {
				return fmt.Errorf("%w: expires_at must be in the future", ErrInvalidInput)
			}
			inv.ExpiresAt = &t
		}
		return nil
	})
	if err != nil {
		return PublicInvite{}, err
	}
	return updated.Public(now), nil
}

// RevokeInvite marks an invite code revoked so it can no longer be consumed.
func (s *Service) RevokeInvite(ctx context.Context, inviteID, revokedBy string, expectedVersion int64) (PublicInvite, error) {
	now := s.now()
	updated, err := s.store.UpdateInvite(ctx, inviteID, expectedVersion, func(inv *InviteRecord) error {
		if inv.RevokedAt == nil {
			ts := now
			inv.RevokedAt = &ts
			inv.RevokedBy = strings.TrimSpace(revokedBy)
		}
		return nil
	})
	if err != nil {
		return PublicInvite{}, err
	}
	return updated.Public(now), nil
}

// ListChannelInvites returns the unrevoked invites that creator made for a channel.
func (s *Service) ListChannelInvites(ctx context.Context, channelID, creator string) ([]PublicInvite, error) {
	all, err := s.ListInvites(ctx, false)
	if err != nil {
		return nil, err
	}
	out := []PublicInvite{}
	for _, inv := range all {
		if inv.ChannelID == channelID && inv.CreatedBy == creator {
			out = append(out, inv)
		}
	}
	return out, nil
}

// RevokeOwnInvite revokes a channel invite that creator made. Any other invite
// is reported as not found, so that callers cannot probe for invite IDs.
func (s *Service) RevokeOwnInvite(ctx context.Context, inviteID, creator string) (PublicInvite, error) {
	inv, err := s.GetInvite(ctx, inviteID)
	if err != nil {
		return PublicInvite{}, err
	}
	// The channel and creator of an invite never change.
	if inv.ChannelID == "" || inv.CreatedBy != creator {
		return PublicInvite{}, ErrInviteNotFound
	}
	return s.RevokeInvite(ctx, inviteID, creator, 0)
}

// RevokeChannelInvites revokes every invite for a channel and returns their IDs.
func (s *Service) RevokeChannelInvites(ctx context.Context, channelID, revokedBy string) ([]string, error) {
	return s.store.RevokeChannelInvites(ctx, channelID, revokedBy, s.now())
}

// DeleteInvite permanently removes an invite code record.
func (s *Service) DeleteInvite(ctx context.Context, inviteID string, expectedVersion int64) (PublicInvite, error) {
	deleted, err := s.store.DeleteInvite(ctx, inviteID, expectedVersion)
	if err != nil {
		return PublicInvite{}, err
	}
	return deleted.Public(s.now()), nil
}

func validateUsername(raw string) (string, error) {
	uname := strings.ToLower(strings.TrimSpace(raw))
	if len(uname) < 3 {
		return "", fmt.Errorf("%w: username must be at least 3 characters", ErrInvalidInput)
	}
	if utf8.RuneCountInString(uname) > MaxUsernameLength {
		return "", fmt.Errorf("%w: username exceeds %d characters", ErrInvalidInput, MaxUsernameLength)
	}
	for _, r := range uname {
		isValid := (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r == '_' || r == '-' || r == '.'
		if !isValid {
			return "", fmt.Errorf("%w: username contains invalid characters", ErrInvalidInput)
		}
	}
	return uname, nil
}
