package auth

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func TestPasswordHashAndValidate(t *testing.T) {
	hash, err := HashPassword("correct-horse-battery-staple")
	if err != nil {
		t.Fatalf("HashPassword: %v", err)
	}
	if !strings.HasPrefix(hash, "pbkdf2-sha256$") {
		t.Fatalf("unexpected hash prefix: %q", hash)
	}
	if err := ValidatePasswordHash(hash); err != nil {
		t.Fatalf("ValidatePasswordHash: %v", err)
	}
	if !VerifyPasswordHash(hash, "correct-horse-battery-staple") {
		t.Fatal("expected passphrase verification to succeed")
	}
	if VerifyPasswordHash(hash, "wrong-passphrase") {
		t.Fatal("expected wrong passphrase verification to fail")
	}
	if err := ValidatePasswordHash("plaintext-not-a-hash"); err == nil {
		t.Fatal("expected invalid hash format error")
	} else if strings.Contains(err.Error(), "plaintext-not-a-hash") {
		t.Fatalf("ValidatePasswordHash leaked input: %v", err)
	}
}

func TestRefreshTokenRotationAndReuseRevokesFamily(t *testing.T) {
	now := time.Unix(1_700_000_000, 0).UTC()
	clock := func() time.Time { return now }

	store := NewMemoryStore(WithStoreClock(clock))
	svc, err := NewService(Options{
		Store:              store,
		Mode:               AuthModeOptional,
		AccessTokenTTL:     15 * time.Minute,
		RefreshTokenTTL:    24 * time.Hour,
		AllowLocalAccounts: true,
		Clock:              clock,
	})
	if err != nil {
		t.Fatalf("NewService: %v", err)
	}

	ctx := context.Background()
	sess, err := svc.CreateSession(ctx, SessionRequest{
		Mode:        SessionModeGuest,
		DisplayName: "Alice",
	})
	if err != nil {
		t.Fatalf("CreateSession: %v", err)
	}
	if !strings.HasPrefix(sess.User.ID, "usr_") {
		t.Fatalf("expected opaque usr_ id, got %q", sess.User.ID)
	}
	if !strings.HasPrefix(sess.AccessToken, AccessTokenPrefix) || !strings.HasPrefix(sess.RefreshToken, RefreshTokenPrefix) {
		t.Fatal("expected prefixed opaque access and refresh tokens")
	}

	me, err := svc.AuthenticateAccessToken(ctx, sess.AccessToken)
	if err != nil {
		t.Fatalf("AuthenticateAccessToken: %v", err)
	}
	if me.User.ID != sess.User.ID || me.FamilyID != sess.FamilyID {
		t.Fatalf("unexpected me result: %+v", me)
	}

	// Normal single-use rotation.
	now = now.Add(5 * time.Minute)
	rotated, err := svc.RefreshSession(ctx, sess.RefreshToken)
	if err != nil {
		t.Fatalf("RefreshSession: %v", err)
	}
	if rotated.User.ID != sess.User.ID {
		t.Fatalf("expected stable user_id across refresh, got %q vs %q", rotated.User.ID, sess.User.ID)
	}
	if rotated.FamilyID != sess.FamilyID {
		t.Fatalf("expected same family_id across refresh")
	}
	if rotated.RefreshToken == sess.RefreshToken || rotated.AccessToken == sess.AccessToken {
		t.Fatal("expected new access and refresh tokens after rotation")
	}

	// Reusing the already-consumed refresh token MUST revoke the entire family!
	if _, err := svc.RefreshSession(ctx, sess.RefreshToken); !errors.Is(err, ErrRefreshTokenReused) {
		t.Fatalf("expected ErrRefreshTokenReused, got %v", err)
	}
	// Newly issued refresh token AND access token in the same family are now revoked.
	if _, err := svc.RefreshSession(ctx, rotated.RefreshToken); !errors.Is(err, ErrSessionRevoked) {
		t.Fatalf("expected ErrSessionRevoked for rotated refresh token, got %v", err)
	}
	if _, err := svc.AuthenticateAccessToken(ctx, rotated.AccessToken); !errors.Is(err, ErrSessionRevoked) {
		t.Fatalf("expected ErrSessionRevoked for rotated access token, got %v", err)
	}
}

func TestConcurrentRefreshOnlyOneSucceeds(t *testing.T) {
	store := NewMemoryStore()
	svc, err := NewService(Options{
		Store:              store,
		Mode:               AuthModeOptional,
		AccessTokenTTL:     15 * time.Minute,
		RefreshTokenTTL:    24 * time.Hour,
		AllowLocalAccounts: true,
	})
	if err != nil {
		t.Fatalf("NewService: %v", err)
	}
	ctx := context.Background()
	sess, err := svc.CreateSession(ctx, SessionRequest{DisplayName: "Racer"})
	if err != nil {
		t.Fatalf("CreateSession: %v", err)
	}

	const racers = 10
	var okCount, reusedOrRevoked int32
	var wg sync.WaitGroup
	start := make(chan struct{})
	for range racers {
		wg.Add(1)
		go func() {
			defer wg.Done()
			<-start
			_, err := svc.RefreshSession(ctx, sess.RefreshToken)
			if err == nil {
				atomic.AddInt32(&okCount, 1)
			} else if errors.Is(err, ErrRefreshTokenReused) || errors.Is(err, ErrSessionRevoked) {
				atomic.AddInt32(&reusedOrRevoked, 1)
			}
		}()
	}
	close(start)
	wg.Wait()

	if okCount != 1 {
		t.Fatalf("expected exactly 1 concurrent refresh success, got %d", okCount)
	}
	if reusedOrRevoked != racers-1 {
		t.Fatalf("expected %d reuse/revoked errors, got %d", racers-1, reusedOrRevoked)
	}
}

func TestPassphraseInviteAndLocalAccountsPolicy(t *testing.T) {
	now := time.Unix(1_700_000_000, 0).UTC()
	clock := func() time.Time { return now }

	passHash, err := HashPassword("shared-secret-passphrase")
	if err != nil {
		t.Fatalf("HashPassword: %v", err)
	}

	// Passphrase mode.
	svcPass, err := NewService(Options{
		Store:                  NewMemoryStore(WithStoreClock(clock)),
		Mode:                   AuthModePassphrase,
		InstancePassphraseHash: passHash,
		AllowLocalAccounts:     true,
		Clock:                  clock,
	})
	if err != nil {
		t.Fatalf("NewService passphrase: %v", err)
	}
	ctx := context.Background()

	if _, err := svcPass.CreateSession(ctx, SessionRequest{Mode: SessionModeGuest}); !errors.Is(err, ErrPassphraseRequired) {
		t.Fatalf("expected ErrPassphraseRequired, got %v", err)
	}
	if _, err := svcPass.CreateSession(ctx, SessionRequest{Mode: SessionModePassphrase, Passphrase: "wrong"}); !errors.Is(err, ErrInvalidPassphrase) {
		t.Fatalf("expected ErrInvalidPassphrase, got %v", err)
	}
	if _, err := svcPass.CreateSession(ctx, SessionRequest{Mode: SessionModePassphrase, Passphrase: "shared-secret-passphrase"}); err != nil {
		t.Fatalf("valid passphrase failed: %v", err)
	}

	// Reserved Phase 2 federation modes must fail cleanly.
	if _, err := svcPass.CreateSession(ctx, SessionRequest{Mode: SessionModeOIDC}); !errors.Is(err, ErrFederationNotImplemented) {
		t.Fatalf("expected ErrFederationNotImplemented for oidc, got %v", err)
	}
	if _, err := svcPass.CreateSession(ctx, SessionRequest{Mode: SessionModePasskey}); !errors.Is(err, ErrFederationNotImplemented) {
		t.Fatalf("expected ErrFederationNotImplemented for passkey, got %v", err)
	}

	// Invite-only mode with one-time, expiring, and revoked codes + local accounts.
	dir := t.TempDir()
	authFile := filepath.Join(dir, "auth.json")
	fileStore, err := NewFileStore(authFile, WithStoreClock(clock))
	if err != nil {
		t.Fatalf("NewFileStore: %v", err)
	}
	svcInv, err := NewService(Options{
		Store:              fileStore,
		Mode:               AuthModeInviteOnly,
		AllowLocalAccounts: true,
		Clock:              clock,
	})
	if err != nil {
		t.Fatalf("NewService invite_only: %v", err)
	}

	if _, err := svcInv.CreateSession(ctx, SessionRequest{Mode: SessionModeGuest}); !errors.Is(err, ErrInviteRequired) {
		t.Fatalf("expected ErrInviteRequired, got %v", err)
	}

	exp := now.Add(10 * time.Minute)
	inv1, err := svcInv.CreateInvite(ctx, CreateInviteInput{Label: "one-time", MaxUses: 1, ExpiresAt: &exp, CreatedBy: "admin"})
	if err != nil {
		t.Fatalf("CreateInvite 1: %v", err)
	}
	if !strings.HasPrefix(inv1.Code, InviteCodePrefix) {
		t.Fatalf("unexpected invite code prefix: %q", inv1.Code)
	}

	// Register local account using one-time invite code.
	regRes, err := svcInv.CreateSession(ctx, SessionRequest{
		Mode:        SessionModeLocalRegister,
		Username:    "Alice_01",
		Password:    "strong-password-123",
		DisplayName: "Alice One",
		InviteCode:  inv1.Code,
	})
	if err != nil {
		t.Fatalf("local_register with invite: %v", err)
	}

	// Second use of one-time invite must fail as exhausted.
	if _, err := svcInv.CreateSession(ctx, SessionRequest{Mode: SessionModeInvite, InviteCode: inv1.Code}); !errors.Is(err, ErrInviteExhausted) {
		t.Fatalf("expected ErrInviteExhausted, got %v", err)
	}

	// Existing local account can still log in without another invite and keeps same user_id.
	loginRes, err := svcInv.CreateSession(ctx, SessionRequest{
		Mode:     SessionModeLocalLogin,
		Username: "alice_01",
		Password: "strong-password-123",
	})
	if err != nil {
		t.Fatalf("local_login: %v", err)
	}
	if loginRes.User.ID != regRes.User.ID {
		t.Fatalf("expected stable user_id on local login, got %q vs %q", loginRes.User.ID, regRes.User.ID)
	}

	// Revoked invite fails.
	inv2, err := svcInv.CreateInvite(ctx, CreateInviteInput{Label: "revoke-me", MaxUses: 5})
	if err != nil {
		t.Fatalf("CreateInvite 2: %v", err)
	}
	if _, err := svcInv.RevokeInvite(ctx, inv2.Invite.ID, "admin", 1); err != nil {
		t.Fatalf("RevokeInvite: %v", err)
	}
	if _, err := svcInv.CreateSession(ctx, SessionRequest{Mode: SessionModeInvite, InviteCode: inv2.Code}); !errors.Is(err, ErrInviteRevoked) {
		t.Fatalf("expected ErrInviteRevoked, got %v", err)
	}

	// Expired invite fails.
	inv3Exp := now.Add(2 * time.Minute)
	inv3, err := svcInv.CreateInvite(ctx, CreateInviteInput{Label: "expire-me", MaxUses: 5, ExpiresAt: &inv3Exp})
	if err != nil {
		t.Fatalf("CreateInvite 3: %v", err)
	}
	now = now.Add(3 * time.Minute)
	if _, err := svcInv.CreateSession(ctx, SessionRequest{Mode: SessionModeInvite, InviteCode: inv3.Code}); !errors.Is(err, ErrInviteExpired) {
		t.Fatalf("expected ErrInviteExpired, got %v", err)
	}

	// Check file mode (0600) and zero plaintext secrets on disk.
	info, err := os.Stat(authFile)
	if err != nil {
		t.Fatalf("stat auth file: %v", err)
	}
	if perm := info.Mode().Perm(); perm != 0o600 {
		t.Fatalf("expected auth file perm 0600, got %o", perm)
	}
	rawBytes, err := os.ReadFile(authFile)
	if err != nil {
		t.Fatalf("read auth file: %v", err)
	}
	disk := string(rawBytes)
	for _, secret := range []string{
		inv1.Code,
		inv2.Code,
		inv3.Code,
		regRes.AccessToken,
		regRes.RefreshToken,
		loginRes.AccessToken,
		loginRes.RefreshToken,
		"strong-password-123",
		"shared-secret-passphrase",
	} {
		if strings.Contains(disk, secret) {
			t.Fatalf("auth persistence file leaked secret")
		}
	}

	// Reload from disk and verify user identity persists.
	reloaded, err := NewFileStore(authFile, WithStoreClock(clock))
	if err != nil {
		t.Fatalf("reload NewFileStore: %v", err)
	}
	u, ok, err := reloaded.GetUserByUsername(ctx, "alice_01")
	if err != nil || !ok || u.ID != regRes.User.ID {
		t.Fatalf("expected persisted user alice_01 after reload, got ok=%v err=%v u=%+v", ok, err, u)
	}
}

func TestLocalRegisterDuplicateUsernameDoesNotConsumeInvite(t *testing.T) {
	store := NewMemoryStore()
	svc, err := NewService(Options{
		Store:              store,
		Mode:               AuthModeInviteOnly,
		AllowLocalAccounts: true,
	})
	if err != nil {
		t.Fatalf("NewService: %v", err)
	}
	ctx := context.Background()

	inv1, err := svc.CreateInvite(ctx, CreateInviteInput{Label: "first", MaxUses: 1})
	if err != nil {
		t.Fatalf("CreateInvite 1: %v", err)
	}
	if _, err := svc.CreateSession(ctx, SessionRequest{
		Mode:       SessionModeLocalRegister,
		Username:   "bob_01",
		Password:   "strong-password-123",
		InviteCode: inv1.Code,
	}); err != nil {
		t.Fatalf("register bob_01: %v", err)
	}

	inv2, err := svc.CreateInvite(ctx, CreateInviteInput{Label: "second", MaxUses: 1})
	if err != nil {
		t.Fatalf("CreateInvite 2: %v", err)
	}
	// Duplicate username must fail WITHOUT consuming inv2.
	if _, err := svc.CreateSession(ctx, SessionRequest{
		Mode:       SessionModeLocalRegister,
		Username:   "bob_01",
		Password:   "strong-password-123",
		InviteCode: inv2.Code,
	}); !errors.Is(err, ErrUsernameTaken) {
		t.Fatalf("expected ErrUsernameTaken, got %v", err)
	}
	gotInv, err := svc.GetInvite(ctx, inv2.Invite.ID)
	if err != nil {
		t.Fatalf("GetInvite: %v", err)
	}
	if gotInv.Uses != 0 || !gotInv.Active {
		t.Fatalf("expected inv2 untouched (uses=0, active=true), got %+v", gotInv)
	}

	// Same one-time invite can still be redeemed by a new user.
	regCaro, err := svc.CreateSession(ctx, SessionRequest{
		Mode:       SessionModeLocalRegister,
		Username:   "carol_01",
		Password:   "strong-password-123",
		InviteCode: inv2.Code,
	})
	if err != nil {
		t.Fatalf("expected inv2 to still work for carol_01, got %v", err)
	}

	// Login and refresh must preserve TokenFamily.AuthMethod ("local_login").
	loginRes, err := svc.CreateSession(ctx, SessionRequest{
		Mode:     SessionModeLocalLogin,
		Username: "carol_01",
		Password: "strong-password-123",
	})
	if err != nil {
		t.Fatalf("local_login: %v", err)
	}
	if loginRes.User.ID != regCaro.User.ID || loginRes.AuthMethod != string(SessionModeLocalLogin) {
		t.Fatalf("unexpected login result: %+v", loginRes)
	}
	rotRes, err := svc.RefreshSession(ctx, loginRes.RefreshToken)
	if err != nil {
		t.Fatalf("RefreshSession: %v", err)
	}
	if rotRes.AuthMethod != string(SessionModeLocalLogin) {
		t.Fatalf("expected preserved auth_method=local_login, got %q", rotRes.AuthMethod)
	}
}

func TestLocalStoreRollbackOnPersistFailure(t *testing.T) {
	dir := t.TempDir()
	authFile := filepath.Join(dir, "auth.json")
	store, err := NewFileStore(authFile)
	if err != nil {
		t.Fatalf("NewFileStore: %v", err)
	}
	ctx := context.Background()
	now := time.Now().UTC()

	// Seed one user and one invite while writable.
	user := UserRecord{
		ID:          "usr_seed",
		DisplayName: "Seed",
		Username:    "seed_user",
		Provider:    ProviderLocal,
		CreatedAt:   now,
		UpdatedAt:   now,
		LastSeenAt:  now,
	}
	if err := store.CreateUser(ctx, user); err != nil {
		t.Fatalf("seed CreateUser: %v", err)
	}
	inv := InviteRecord{
		ID:        "inv_seed",
		CodeHash:  HashOpaqueToken("mbi_seed_code_0123456789"),
		MaxUses:   1,
		Uses:      0,
		CreatedAt: now,
		UpdatedAt: now,
		Version:   1,
	}
	if err := store.CreateInvite(ctx, inv); err != nil {
		t.Fatalf("seed CreateInvite: %v", err)
	}

	// Replace auth.json with a non-empty directory so os.Rename fails deterministically.
	if err := os.Remove(authFile); err != nil {
		t.Fatalf("remove authFile: %v", err)
	}
	if err := os.Mkdir(authFile, 0o700); err != nil {
		t.Fatalf("mkdir authFile: %v", err)
	}

	// 1. Failed CreateUser must not linger in memory.
	badUser := UserRecord{ID: "usr_fail", Username: "fail_user", Provider: ProviderGuest, CreatedAt: now, UpdatedAt: now, LastSeenAt: now}
	if err := store.CreateUser(ctx, badUser); err == nil {
		t.Fatal("expected persist error on CreateUser")
	}
	if _, ok, _ := store.GetUser(ctx, "usr_fail"); ok {
		t.Fatal("failed CreateUser was not rolled back from memory")
	}
	if _, ok, _ := store.GetUserByUsername(ctx, "fail_user"); ok {
		t.Fatal("failed CreateUser username index was not rolled back from memory")
	}

	// 2. Failed CreateInvite must not linger in memory.
	badInv := InviteRecord{ID: "inv_fail", CodeHash: HashOpaqueToken("mbi_fail_0123456789"), MaxUses: 1, CreatedAt: now, UpdatedAt: now, Version: 1}
	if err := store.CreateInvite(ctx, badInv); err == nil {
		t.Fatal("expected persist error on CreateInvite")
	}
	if _, ok, _ := store.GetInvite(ctx, "inv_fail"); ok {
		t.Fatal("failed CreateInvite was not rolled back from memory")
	}

	// 3. Failed ConsumeInviteByCodeHash must keep uses=0.
	if _, err := store.ConsumeInviteByCodeHash(ctx, inv.CodeHash, now); err == nil {
		t.Fatal("expected persist error on ConsumeInviteByCodeHash")
	}
	gotInv, ok, _ := store.GetInvite(ctx, inv.ID)
	if !ok || gotInv.Uses != 0 || gotInv.Version != 1 {
		t.Fatalf("failed ConsumeInviteByCodeHash was not rolled back: ok=%v inv=%+v", ok, gotInv)
	}

	// 4. Failed DeleteInvite must restore invite in memory.
	if _, err := store.DeleteInvite(ctx, inv.ID, 0); err == nil {
		t.Fatal("expected persist error on DeleteInvite")
	}
	if _, ok, _ := store.GetInvite(ctx, inv.ID); !ok {
		t.Fatal("failed DeleteInvite was not rolled back from memory")
	}
}
