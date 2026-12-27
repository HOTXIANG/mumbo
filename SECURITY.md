# Security Policy

## Supported Versions

Mumbo is currently in active early development (M0–M1). Security fixes are applied to the latest `main` branch and future tagged releases (`v*.*.*`).

| Version | Supported |
| --- | --- |
| `main` (unreleased) | Yes |
| Tagged releases (`v*.*.*`) | Latest release only |

## Reporting a Vulnerability

**Please do not report security vulnerabilities through public GitHub Issues.**

Instead, please report suspected vulnerabilities privately using one of the following channels:

1. **GitHub Private Vulnerability Reporting** (preferred): open a draft security advisory in the **Security** tab of `mumbo-org/mumbo`.
2. If private advisories are unavailable for your report, contact the maintainers directly via GitHub profile contact information with minimal public context requesting a private channel.

When reporting, include:

- Affected component (`server/`, `protocol/`, `core/`, `clients/*`, `deploy/`, or `mumbo-org/livekit` fork).
- Steps to reproduce or proof of concept.
- Potential impact (e.g., auth bypass, forged LiveKit JWT, webhook spoofing, memory safety in Rust FFI).
- Any suggested mitigation or patch.

## Security Expectations for Contributors

- **Tokens & Secrets**: Never commit real `LIVEKIT_API_KEY`, `LIVEKIT_API_SECRET`, TLS private keys, signing certificates, or `.env` files. The `devkey`/`secret` pair is strictly for local development and must be rejected or overridden in production deployments.
- **Webhook Verification**: All `POST /api/v1/webhooks/livekit` requests must verify LiveKit's signed Authorization header before mutating server state.
- **Least-Privilege Grants**: Mint LiveKit JWTs scoped strictly to the target room and user permissions derived from Mumbo ACLs.
- **FFI Safety**: Keep `unsafe` blocks in `core/mumbo-core` minimal, documented, and audited for null pointers, lifetime validity, and buffer lengths.
