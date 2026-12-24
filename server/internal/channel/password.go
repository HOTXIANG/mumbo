package channel

import (
	"crypto/pbkdf2"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"unicode/utf8"
)

const (
	// MaxPasswordLength is the maximum rune length of a channel password.
	MaxPasswordLength = 128

	passwordHashScheme     = "pbkdf2-sha256"
	passwordHashIterations = 100_000
	passwordHashMinIter    = 10_000
	passwordHashMaxIter    = 10_000_000
	passwordHashSaltLen    = 16
	passwordHashKeyLen     = 32
)

var (
	// ErrPasswordRequired indicates joining a password-protected channel without providing a password.
	ErrPasswordRequired = errors.New("channel password is required")
	// ErrInvalidPassword indicates the provided channel password did not match.
	ErrInvalidPassword = errors.New("invalid channel password")
)

func hashPassword(password string) (string, error) {
	if password == "" {
		return "", nil
	}
	if utf8.RuneCountInString(password) > MaxPasswordLength {
		return "", fmt.Errorf("%w: password exceeds %d characters", ErrInvalidInput, MaxPasswordLength)
	}
	salt := make([]byte, passwordHashSaltLen)
	if _, err := rand.Read(salt); err != nil {
		return "", fmt.Errorf("generate password salt: %w", err)
	}
	dk, err := pbkdf2.Key(sha256.New, password, salt, passwordHashIterations, passwordHashKeyLen)
	if err != nil {
		return "", fmt.Errorf("derive password hash: %w", err)
	}
	return fmt.Sprintf("%s$%d$%s$%s",
		passwordHashScheme,
		passwordHashIterations,
		base64.RawStdEncoding.EncodeToString(salt),
		base64.RawStdEncoding.EncodeToString(dk),
	), nil
}

// VerifyPasswordHash compares candidate against an encoded PBKDF2-SHA256 hash
// using constant-time byte comparison. Returns false on malformed hashes.
func VerifyPasswordHash(encoded, candidate string) bool {
	if encoded == "" || candidate == "" {
		return false
	}
	parts := strings.Split(encoded, "$")
	if len(parts) != 4 || parts[0] != passwordHashScheme {
		return false
	}
	iter, err := strconv.Atoi(parts[1])
	if err != nil || iter < passwordHashMinIter || iter > passwordHashMaxIter {
		return false
	}
	salt, err := base64.RawStdEncoding.DecodeString(parts[2])
	if err != nil || len(salt) < 8 {
		return false
	}
	expected, err := base64.RawStdEncoding.DecodeString(parts[3])
	if err != nil || len(expected) != passwordHashKeyLen {
		return false
	}
	dk, err := pbkdf2.Key(sha256.New, candidate, salt, iter, len(expected))
	if err != nil {
		return false
	}
	return subtle.ConstantTimeCompare(dk, expected) == 1
}

// VerifyPassword enforces the channel's password gate without exposing the
// stored hash. Channels without a password allow empty or arbitrary input.
func (c Channel) VerifyPassword(password string) error {
	if c.passwordHash == "" {
		return nil
	}
	if password == "" {
		return ErrPasswordRequired
	}
	if !VerifyPasswordHash(c.passwordHash, password) {
		return ErrInvalidPassword
	}
	return nil
}
