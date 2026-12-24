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

func TestLoadFromEnvLiveKitRPCResilience(t *testing.T) {
	t.Setenv("LIVEKIT_URL", "ws://127.0.0.1:7880")
	t.Setenv("LIVEKIT_API_KEY", "devkey")
	t.Setenv("LIVEKIT_API_SECRET", "secret")

	cfg, err := LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv defaults: %v", err)
	}
	if cfg.LiveKitRPCTimeout != DefaultLiveKitRPCTimeout {
		t.Fatalf("unexpected default RPC timeout: %v", cfg.LiveKitRPCTimeout)
	}
	if cfg.LiveKitRPCMaxAttempts != DefaultLiveKitRPCMaxAttempts {
		t.Fatalf("unexpected default RPC max attempts: %d", cfg.LiveKitRPCMaxAttempts)
	}
	if cfg.LiveKitRPCRetryBaseDelay != DefaultLiveKitRPCRetryBaseDelay {
		t.Fatalf("unexpected default retry base delay: %v", cfg.LiveKitRPCRetryBaseDelay)
	}
	if cfg.LiveKitRPCRetryMaxDelay != DefaultLiveKitRPCRetryMaxDelay {
		t.Fatalf("unexpected default retry max delay: %v", cfg.LiveKitRPCRetryMaxDelay)
	}

	t.Setenv("LIVEKIT_RPC_TIMEOUT", "8s")
	t.Setenv("LIVEKIT_RPC_MAX_ATTEMPTS", "5")
	t.Setenv("LIVEKIT_RPC_RETRY_BASE_DELAY", "200ms")
	t.Setenv("LIVEKIT_RPC_RETRY_MAX_DELAY", "3s")
	cfg, err = LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv custom RPC settings: %v", err)
	}
	if cfg.LiveKitRPCTimeout.Seconds() != 8 || cfg.LiveKitRPCMaxAttempts != 5 {
		t.Fatalf("unexpected custom RPC config: %+v", cfg)
	}

	t.Setenv("LIVEKIT_RPC_RETRY_BASE_DELAY", "5s")
	t.Setenv("LIVEKIT_RPC_RETRY_MAX_DELAY", "1s")
	if _, err := LoadFromEnv(); err == nil {
		t.Fatal("expected error when retry base delay exceeds max delay")
	}
}
