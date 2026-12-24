## Summary

<!-- Describe what this PR changes and why. -->

## Linked Issue

<!-- e.g. Closes #12 or Part of #3 -->
- Closes #

## Affected Areas

- [ ] `server/` (Go control plane)
- [ ] `protocol/` (`openapi.yaml` contract)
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

<!-- Paste commands run and summarized results. -->

```text
# e.g.
# make test-server -> PASS
# make test-apple  -> PASS
# make test-core   -> PASS
```

## Checklist

- [ ] An Issue was created before development and linked above; this PR will not be merged directly without review/approval.
- [ ] Changes stay focused on the linked Issue; no unrelated edits or stray binaries.
- [ ] API changes are reflected in `protocol/openapi.yaml` and aligned client/core models.
- [ ] No real secrets, tokens, or private keys committed.
- [ ] Native-first SDK boundaries are respected (no WebView wrappers for native clients).
- [ ] Docs / ADRs updated where architecture or configuration changed.
