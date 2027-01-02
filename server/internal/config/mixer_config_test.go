package config

import (
	"strings"
	"testing"
	"time"
)

func TestLoadFromEnvMixerDefaultsAndOverrides(t *testing.T) {
	t.Setenv("MUMBO_MIXER_ENABLED", "")
	t.Setenv("MUMBO_MIXER_SHARED_SECRET", "")
	t.Setenv("MUMBO_MIXER_HEARTBEAT_TTL", "")
	t.Setenv("MUMBO_MIXER_TOKEN_TTL", "")
	cfg, err := LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv: %v", err)
	}
	if !cfg.MixerEnabled || cfg.MixerSharedSecretConfigured() || cfg.MixerHeartbeatTTL != 15*time.Second || cfg.MixerTokenTTL != 2*time.Hour {
		t.Fatalf("defaults = enabled:%v secret:%v ttl:%v token:%v", cfg.MixerEnabled, cfg.MixerSharedSecretConfigured(), cfg.MixerHeartbeatTTL, cfg.MixerTokenTTL)
	}
	if cfg.FieldSource("MUMBO_MIXER_SHARED_SECRET") != "default" || cfg.FieldSource("MUMBO_MIXER_ENABLED") != "default" {
		t.Fatal("expected default sources")
	}

	t.Setenv("MUMBO_MIXER_ENABLED", "false")
	t.Setenv("MUMBO_MIXER_SHARED_SECRET", "  test-mixer-secret-value  ")
	t.Setenv("MUMBO_MIXER_HEARTBEAT_TTL", "30s")
	t.Setenv("MUMBO_MIXER_TOKEN_TTL", "45m")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv overrides: %v", err)
	}
	if cfg.MixerEnabled || cfg.MixerSharedSecret != "test-mixer-secret-value" || cfg.MixerHeartbeatTTL != 30*time.Second || cfg.MixerTokenTTL != 45*time.Minute {
		t.Fatalf("overrides not applied")
	}
	for _, key := range []string{"MUMBO_MIXER_ENABLED", "MUMBO_MIXER_SHARED_SECRET", "MUMBO_MIXER_HEARTBEAT_TTL", "MUMBO_MIXER_TOKEN_TTL"} {
		if cfg.FieldSource(key) != "env" {
			t.Fatalf("FieldSource(%s) = %q", key, cfg.FieldSource(key))
		}
	}
}

func TestLoadFromEnvMixerValidation(t *testing.T) {
	cases := map[string]map[string]string{
		"enabled_bad":   {"MUMBO_MIXER_ENABLED": "maybe"},
		"ttl_low":       {"MUMBO_MIXER_HEARTBEAT_TTL": "4s"},
		"ttl_high":      {"MUMBO_MIXER_HEARTBEAT_TTL": "121s"},
		"ttl_garbage":   {"MUMBO_MIXER_HEARTBEAT_TTL": "soon"},
		"token_zero":    {"MUMBO_MIXER_TOKEN_TTL": "0s"},
		"token_neg":     {"MUMBO_MIXER_TOKEN_TTL": "-1m"},
		"token_garbage": {"MUMBO_MIXER_TOKEN_TTL": "forever"},
	}
	for name, env := range cases {
		t.Run(name, func(t *testing.T) {
			for k, v := range env {
				t.Setenv(k, v)
			}
			_, err := LoadFromEnv()
			if err == nil || !strings.Contains(err.Error(), "MUMBO_MIXER_") {
				t.Fatalf("expected MUMBO_MIXER_ error, got %v", err)
			}
		})
	}
	for _, boundary := range []string{"5s", "120s"} {
		t.Setenv("MUMBO_MIXER_HEARTBEAT_TTL", boundary)
		if _, err := LoadFromEnv(); err != nil {
			t.Fatalf("boundary %s rejected: %v", boundary, err)
		}
	}
}

func TestMixerEffectiveDefaultsForZeroConfig(t *testing.T) {
	var zero Config
	if zero.EffectiveMixerHeartbeatTTL() != DefaultMixerHeartbeatTTL || zero.EffectiveMixerTokenTTL() != DefaultMixerTokenTTL || zero.MixerSharedSecretConfigured() {
		t.Fatal("zero config must use defaults")
	}
	base, err := LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv: %v", err)
	}
	bad := base
	bad.MixerHeartbeatTTL = time.Second
	if err := bad.Validate(); err == nil || !strings.Contains(err.Error(), "MUMBO_MIXER_HEARTBEAT_TTL") {
		t.Fatalf("Validate heartbeat ttl err = %v", err)
	}
	bad = base
	bad.MixerTokenTTL = -time.Second
	if err := bad.Validate(); err == nil || !strings.Contains(err.Error(), "MUMBO_MIXER_TOKEN_TTL") {
		t.Fatalf("Validate token ttl err = %v", err)
	}
	ok := base
	ok.MixerHeartbeatTTL = 0
	ok.MixerTokenTTL = 0
	if err := ok.Validate(); err != nil {
		t.Fatalf("zero mixer durations must fall back to defaults: %v", err)
	}
}
