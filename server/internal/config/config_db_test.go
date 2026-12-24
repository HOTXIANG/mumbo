package config

import (
	"strings"
	"testing"
)

func TestLoadFromEnvDBConfig(t *testing.T) {
	t.Setenv("MUMBO_DB_DRIVER", "")
	t.Setenv("MUMBO_DB_DSN", "")

	cfg, err := LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv default failed: %v", err)
	}
	if cfg.EffectiveDBDriver() != DBDriverJSON {
		t.Fatalf("expected default DB driver %q, got %q", DBDriverJSON, cfg.EffectiveDBDriver())
	}
	if cfg.FieldSource("MUMBO_DB_DRIVER") != "default" {
		t.Fatalf("expected MUMBO_DB_DRIVER source default, got %q", cfg.FieldSource("MUMBO_DB_DRIVER"))
	}

	t.Setenv("MUMBO_DB_DRIVER", "SQLITE")
	t.Setenv("MUMBO_DB_DSN", "/tmp/mumbo-test.db")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv sqlite failed: %v", err)
	}
	if cfg.EffectiveDBDriver() != DBDriverSQLite {
		t.Fatalf("expected sqlite driver, got %q", cfg.EffectiveDBDriver())
	}
	if cfg.DBDSN != "/tmp/mumbo-test.db" {
		t.Fatalf("expected sqlite DSN, got %q", cfg.DBDSN)
	}
	if cfg.FieldSource("MUMBO_DB_DRIVER") != "env" || cfg.FieldSource("MUMBO_DB_DSN") != "env" {
		t.Fatalf("expected env sources for db config")
	}

	t.Setenv("MUMBO_DB_DRIVER", "postgres")
	t.Setenv("MUMBO_DB_DSN", "postgres://user:secret@localhost:5432/mumbo?sslmode=disable")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv postgres failed: %v", err)
	}
	if cfg.EffectiveDBDriver() != DBDriverPostgres {
		t.Fatalf("expected postgres driver, got %q", cfg.EffectiveDBDriver())
	}
}

func TestLoadFromEnvDBValidationErrors(t *testing.T) {
	t.Run("invalid driver", func(t *testing.T) {
		t.Setenv("MUMBO_DB_DRIVER", "mysql")
		t.Setenv("MUMBO_DB_DSN", "mysql://localhost/mumbo")
		_, err := LoadFromEnv()
		if err == nil || !strings.Contains(err.Error(), "invalid MUMBO_DB_DRIVER") {
			t.Fatalf("expected invalid MUMBO_DB_DRIVER error, got %v", err)
		}
	})

	t.Run("sqlite missing dsn", func(t *testing.T) {
		t.Setenv("MUMBO_DB_DRIVER", "sqlite")
		t.Setenv("MUMBO_DB_DSN", "")
		_, err := LoadFromEnv()
		if err == nil || !strings.Contains(err.Error(), "MUMBO_DB_DSN must be set") {
			t.Fatalf("expected missing MUMBO_DB_DSN error, got %v", err)
		}
	})

	t.Run("postgres missing dsn", func(t *testing.T) {
		t.Setenv("MUMBO_DB_DRIVER", "postgres")
		t.Setenv("MUMBO_DB_DSN", "   ")
		_, err := LoadFromEnv()
		if err == nil || !strings.Contains(err.Error(), "MUMBO_DB_DSN must be set") {
			t.Fatalf("expected missing MUMBO_DB_DSN error, got %v", err)
		}
	})
}
