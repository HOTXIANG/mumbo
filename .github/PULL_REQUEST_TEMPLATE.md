## Summary

<!-- Describe what this PR changes and why. Title must follow Conventional Commits: `<type>(<scope>): <summary>`. -->

## Linked Issue

<!-- Required by pr-governance. Use Closes #<id>, Fixes #<id>, Resolves #<id>, or Part of #<id> pointing to a real Issue. -->
- Closes #

## Affected Areas

- [ ] `server/` (Go control plane)
- [ ] `protocol/` (`openapi.yaml` / `mcp.yaml` contracts)
- [ ] `core/` (shared Rust workspace / FFI)
- [ ] `clients/apple/` (SwiftUI + LiveKit Swift SDK)
- [ ] `clients/android/` (Kotlin + Jetpack Compose)
- [ ] `clients/windows/` (C# WinUI 3)
- [ ] `clients/linux/` (Rust + GTK4/libadwaita)
- [ ] `clients/web/` (TypeScript)
- [ ] `deploy/` / `scripts/` / `Makefile`
- [ ] `.github/` (CI / templates / release)
- [ ] `docs/`

## Verification & Test Evidence

<!-- Required by pr-governance. Replace with actual commands run and summarized outputs (comment-only placeholders fail CI). -->

```text
# e.g.
# make test-server -> PASS
```

## Checklist

- [ ] A zero-context executable Issue was created before development and linked above.
- [ ] PR title follows Conventional Commits (`<type>(<scope>): <summary>`).
- [ ] Changes stay focused on the linked Issue; no unrelated edits, stray binaries, or `*.local.md` files.
- [ ] API/MCP changes are reflected in `protocol/openapi.yaml` / `protocol/mcp.yaml` and aligned client/core models.
- [ ] No real secrets, tokens, or private keys committed.
- [ ] Native-first SDK boundaries are respected (no WebView wrappers for native clients).
- [ ] For UI changes, followed `docs/UI_DESIGN_RULES.md` (Apple-first design/implementation, archived `docs/ui-reference/` screenshots & layout/logic spec — with canonical macOS Liquid Glass baselines captured from real `MumboApp` production scenes [`WindowGroup("Mumbo")` / `MumboWorkspaceView`, `Settings { PreferencesView }`, `Window("Audio Plugin Mixer")`, real `.sheet`/`.popover`/`QLPreviewPanel`] seeded with synthetic `MockVoiceTransport` + in-memory `MumboSessionStore` in a focused active-key window `NSApp.isActive && window.isKeyWindow` via `screencapture -x -o -l <windowID>` or `SCScreenshotManager`; no dummy showcase apps, hand-assembled fake `VStack`/`HStack` chrome, detached `.borderless` subviews, or silent offscreen `cacheDisplay`/`ImageRenderer` fallbacks except explicit `*-unfocused-*` or unmodified-component `*-component-matrix-*` sheets; exact scene name + `scripts/capture-macos-ui-reference.sh --scenario <id>` recorded in `docs/ui-reference/<slug>/README.md` — and faithful cross-platform replication on native SDKs).
- [ ] Docs / ADRs updated where architecture or configuration changed.
- [ ] CI-gated squash auto-merge is expected once `Repo Hygiene & YAML Validation` and `CI Gate` pass (add `do-not-merge` or `status:blocked` to opt out).
