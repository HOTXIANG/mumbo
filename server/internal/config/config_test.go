package config

import "testing"

func TestLoadFromEnvDataPath(t *testing.T) {
	t.Setenv("LIVEKIT_URL", "ws://127.0.0.1:7880")
	t.Setenv("LIVEKIT_API_KEY", "devkey")
	t.Setenv("LIVEKIT_API_SECRET", "secret")

	cfg, err := LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv default: %v", err)
	}
	if cfg.DataPath != DefaultDataPath {
		t.Fatalf("expected default DataPath %q, got %q", DefaultDataPath, cfg.DataPath)
	}

	t.Setenv("MUMBO_DATA_PATH", "")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv empty data path: %v", err)
	}
	if cfg.DataPath != "" {
		t.Fatalf("expected empty DataPath for in-memory mode, got %q", cfg.DataPath)
	}

	t.Setenv("MUMBO_DATA_PATH", "/tmp/custom-channels.json")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv custom data path: %v", err)
	}
	if cfg.DataPath != "/tmp/custom-channels.json" {
		t.Fatalf("expected custom DataPath, got %q", cfg.DataPath)
	}
}
