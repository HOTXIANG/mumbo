# Mumbo Deployment Configurations

Configuration files for running the LiveKit SFU and Mumbo Go control plane.

## Files

- `livekit.dev.yaml` — Local development configuration (`devkey`/`secret` only, never for production). Includes `rtc.tcp_port: 7881` fallback and `room.departure_timeout: 20` for brief reconnect testing.
- `docker-compose.dev.yml` — Local dev stack (`Redis 7`, `livekit-server`, optional `mumbo-server` profile).
- `livekit.prod.example.yaml` — Production template tuned for weak and restrictive networks.

## Weak-Network Tuning (Production)

| Knob | Value | Purpose |
| --- | --- | --- |
| `turn.enabled` / `tls_port: 443` / `udp_port: 3478` | Enabled | Relay media through symmetric NATs, captive portals, and corporate firewalls |
| `rtc.tcp_port: 7881` + `allow_tcp_fallback: true` | Enabled | Fall back to TCP when UDP packets are blocked or severely dropped |
| `rtc.congestion_control.enabled` | `true` | Adapt bitrate smoothly under fluctuating bandwidth |
| `room.departure_timeout` | `20` s | Preserve participant slot during brief Wi-Fi ↔ cellular handoffs |
| `room.enabled_codecs` | `audio/opus`, `audio/red` | Enable Opus voice resilience paired with client-side FEC/RED/DTX |

## Pre-Deployment Checklist

1. Copy `livekit.prod.example.yaml` to a secret-managed path outside the repo (never commit live credentials).
2. Replace `turn.example.com`, `mumbo.example.com`, `REPLACE_WITH_API_KEY`, and `REPLACE_WITH_STRONG_SECRET`.
3. Provision valid TLS certificates for `cert_file` / `key_file` (or terminate TURN/TLS at your ingress).
4. Expose UDP `3478`, UDP `50000-60000`, TCP `443`, and TCP `7881` on the firewall.
5. Configure matching `LIVEKIT_API_KEY`, `LIVEKIT_API_SECRET`, and `LIVEKIT_URL` (`wss://...`) on `mumbo-server`.
