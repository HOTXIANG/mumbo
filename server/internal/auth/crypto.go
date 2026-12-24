package auth

import (
	"crypto/pbkdf2"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"strconv"
	"strings"
	"unicode/utf8"
)

const (
	passwordHashScheme     = "pbkdf2-sha256"
	passwordHashIterations = 100_000
	passwordHashMinIter    = 10_000
	passwordHashMaxIter    = 10_000_000
	passwordHashSaltLen    = 16
	passwordHashKeyLen     = 32

	opaqueSecretBytes = 32
	opaqueIDBytes     = 12
)

// HashPassword derives a salted PBKDF2-SHA256 hash encoded as
// "pbkdf2-sha256$<iterations>$<salt_b64>$<dk_b64>".
func HashPassword(plaintext string) (string, error) {
	if plaintext == "" {
		return "", fmt.Errorf("%w: secret must not be empty", ErrInvalidInput)
	}
	if utf8.RuneCountInString(plaintext) > MaxPasswordLength {
		return "", fmt.Errorf("%w: secret exceeds %d characters", ErrInvalidInput, MaxPasswordLength)
	}
	salt := make([]byte, passwordHashSaltLen)
	if _, err := rand.Read(salt); err != nil {
		return "", fmt.Errorf("generate salt: %w", err)
	}
	dk, err := pbkdf2.Key(sha256.New, plaintext, salt, passwordHashIterations, passwordHashKeyLen)
	if err != nil {
		return "", fmt.Errorf("derive pbkdf2-sha256 hash: %w", err)
	}
	return fmt.Sprintf("%s$%d$%s$%s",
		passwordHashScheme,
		passwordHashIterations,
		base64.RawStdEncoding.EncodeToString(salt),
		base64.RawStdEncoding.EncodeToString(dk),
	), nil
}

// ValidatePasswordHash validates the format of an encoded PBKDF2-SHA256 hash
// without echoing the hash value in any returned error.
func ValidatePasswordHash(encoded string) error {
	parts := strings.Split(strings.TrimSpace(encoded), "$")
	if len(parts) != 4 || parts[0] != passwordHashScheme {
		return fmt.Errorf("%w: expected pbkdf2-sha256$<iter>$<salt>$<key> format", ErrInvalidInput)
	}
	iter, err := strconv.Atoi(parts[1])
	if err != nil || iter < passwordHashMinIter || iter > passwordHashMaxIter {
		return fmt.Errorf("%w: pbkdf2 iteration count out of allowed range", ErrInvalidInput)
	}
	salt, err := base64.RawStdEncoding.DecodeString(parts[2])
	if err != nil || len(salt) < 8 {
		return fmt.Errorf("%w: pbkdf2 salt is invalid", ErrInvalidInput)
	}
	expected, err := base64.RawStdEncoding.DecodeString(parts[3])
	if err != nil || len(expected) != passwordHashKeyLen {
		return fmt.Errorf("%w: pbkdf2 derived key is invalid", ErrInvalidInput)
	}
	return nil
}

// VerifyPasswordHash checks candidate against an encoded PBKDF2-SHA256 hash
// using constant-time byte comparison.
func VerifyPasswordHash(encoded, candidate string) bool {
	if encoded == "" || candidate == "" {
		return false
	}
	parts := strings.Split(strings.TrimSpace(encoded), "$")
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

// HashOpaqueToken returns the SHA-256 hex digest of a high-entropy opaque token or invite code.
func HashOpaqueToken(raw string) string {
	sum := sha256.Sum256([]byte(strings.TrimSpace(raw)))
	return hex.EncodeToString(sum[:])
}

// GenerateOpaqueSecret generates a cryptographically random URL-safe secret with prefix.
func GenerateOpaqueSecret(prefix string) (string, error) {
	buf := make([]byte, opaqueSecretBytes)
	if _, err := rand.Read(buf); err != nil {
		return "", fmt.Errorf("generate random secret: %w", err)
	}
	return prefix + base64.RawURLEncoding.EncodeToString(buf), nil
}

// GenerateID generates a cryptographically random hex identifier with prefix.
func GenerateID(prefix string) (string, error) {
	buf := make([]byte, opaqueIDBytes)
	if _, err := rand.Read(buf); err != nil {
		return "", fmt.Errorf("generate random id: %w", err)
	}
	return prefix + hex.EncodeToString(buf), nil
}
