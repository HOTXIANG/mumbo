.PHONY: dev-livekit dev-server dev-admin dev-admin-mock dev-mcp-stdio dev-desktop-mcp dev-apple-mcp dev-dashboard test-server test-admin test-apple test-core test-governance test-mcp-agent test-real-user-gate test-all build-admin-embedded lint

LIVEKIT_SRC_DIR ?= /Users/hotxiang/Coding/livekit
MUMBO_LISTEN_ADDR ?= :8080
MUMBO_DASHBOARD_HOST ?= 127.0.0.1
MUMBO_DASHBOARD_PORT ?= 8788
LIVEKIT_URL ?= ws://127.0.0.1:7880
LIVEKIT_API_KEY ?= devkey
LIVEKIT_API_SECRET ?= secret
MUMBO_MCP_ADMIN_TOOLS ?= true

dev-livekit:
	LIVEKIT_SRC_DIR="$(LIVEKIT_SRC_DIR)" ./scripts/dev-livekit.sh

dev-server:
	cd server && \
		MUMBO_LISTEN_ADDR="$(MUMBO_LISTEN_ADDR)" \
		LIVEKIT_URL="$(LIVEKIT_URL)" \
		LIVEKIT_API_KEY="$(LIVEKIT_API_KEY)" \
		LIVEKIT_API_SECRET="$(LIVEKIT_API_SECRET)" \
		MUMBO_MCP_ADMIN_TOOLS="$(MUMBO_MCP_ADMIN_TOOLS)" \
		go run ./cmd/mumbo-server

dev-admin:
	cd admin && npm run dev

dev-admin-mock:
	@echo "Tip: toggle Mock Mode on the login screen (demo token: mock-admin-token)"
	cd admin && npm run dev

dev-mcp-stdio:
	cd server && \
		LIVEKIT_URL="$(LIVEKIT_URL)" \
		LIVEKIT_API_KEY="$(LIVEKIT_API_KEY)" \
		LIVEKIT_API_SECRET="$(LIVEKIT_API_SECRET)" \
		MUMBO_MCP_ADMIN_TOOLS="$(MUMBO_MCP_ADMIN_TOOLS)" \
		go run ./cmd/mumbo-server --mcp-stdio

dev-desktop-mcp:
	cargo run --manifest-path core/Cargo.toml --bin mumbo-client-mcp -- --stdio

dev-apple-mcp:
	swift run --package-path clients/apple MumboAppleMCP --stdio

dev-dashboard:
	./tools/dev-dashboard/start.sh --host "$(MUMBO_DASHBOARD_HOST)" --port "$(MUMBO_DASHBOARD_PORT)"

test-server:
	cd server && go vet ./... && go test -race ./... && go build -o mumbo-server ./cmd/mumbo-server && go build -o mumbo-mcp ./cmd/mumbo-mcp && rm -f mumbo-server mumbo-mcp

test-admin:
	cd admin && npm run check && npm run lint && npm run test && npm run build

build-admin-embedded:
	cd admin && npm run build
	rm -rf server/internal/adminui/dist
	cp -R admin/dist server/internal/adminui/dist
	cd server && CGO_ENABLED=0 go build -tags adminui -o mumbo-server ./cmd/mumbo-server

test-apple:
	cd clients/apple && swift test

test-core:
	cd core && cargo fmt --check && cargo clippy -- -D warnings && cargo test

test-governance:
	python3 -m unittest discover -s scripts -p 'test_*.py' -v
	for f in scripts/*.sh; do test -x "$$f" && bash -n "$$f"; done

test-mcp-agent:
	python3 -B scripts/mcp_agent_e2e.py

test-real-user-gate:
	python3 -B -m unittest scripts/test_qa_real_user_gate.py -v

test-all: test-server test-admin test-apple test-core test-governance test-mcp-agent

lint: test-governance
	cd server && golangci-lint run
	cd core && cargo fmt --check && cargo clippy -- -D warnings
	ruby -ryaml -e 'Dir[".github/**/*.yml",".github/**/*.yaml","deploy/*.yml","protocol/*.yaml"].each { |f| YAML.load_file(f) }; puts "YAML validation OK"'
