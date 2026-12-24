.PHONY: dev-livekit dev-server dev-mcp-stdio dev-desktop-mcp dev-apple-mcp test-server test-apple test-core test-all lint

LIVEKIT_SRC_DIR ?= /Users/hotxiang/Coding/livekit
MUMBO_LISTEN_ADDR ?= :8080
LIVEKIT_URL ?= ws://127.0.0.1:7880
LIVEKIT_API_KEY ?= devkey
LIVEKIT_API_SECRET ?= secret

dev-livekit:
	LIVEKIT_SRC_DIR="$(LIVEKIT_SRC_DIR)" ./scripts/dev-livekit.sh

dev-server:
	cd server && \
		MUMBO_LISTEN_ADDR="$(MUMBO_LISTEN_ADDR)" \
		LIVEKIT_URL="$(LIVEKIT_URL)" \
		LIVEKIT_API_KEY="$(LIVEKIT_API_KEY)" \
		LIVEKIT_API_SECRET="$(LIVEKIT_API_SECRET)" \
		go run ./cmd/mumbo-server

dev-mcp-stdio:
	cd server && \
		LIVEKIT_URL="$(LIVEKIT_URL)" \
		LIVEKIT_API_KEY="$(LIVEKIT_API_KEY)" \
		LIVEKIT_API_SECRET="$(LIVEKIT_API_SECRET)" \
		go run ./cmd/mumbo-server --mcp-stdio

dev-desktop-mcp:
	cargo run --manifest-path core/Cargo.toml --bin mumbo-client-mcp -- --stdio

dev-apple-mcp:
	swift run --package-path clients/apple MumboAppleMCP --stdio

test-server:
	cd server && go vet ./... && go test -race ./... && go build -o mumbo-server ./cmd/mumbo-server && go build -o mumbo-mcp ./cmd/mumbo-mcp && rm -f mumbo-server mumbo-mcp

test-apple:
	cd clients/apple && swift test

test-core:
	cd core && cargo fmt --check && cargo clippy -- -D warnings && cargo test

test-all: test-server test-apple test-core

lint:
	cd server && golangci-lint run
	cd core && cargo fmt --check && cargo clippy -- -D warnings
	bash -n scripts/dev-livekit.sh
	ruby -ryaml -e 'Dir[".github/**/*.yml","deploy/*.yml","protocol/*.yaml"].each { |f| YAML.load_file(f) }; puts "YAML validation OK"'
