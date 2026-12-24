# Mumbo Web Client (Optional)

Optional zero-CDN browser client built with **TypeScript + Vite + Preact** and the **LiveKit JS SDK** (`livekit-client`), replicating the Apple-reference NeoMumble Light/Dark Liquid Glass design tokens (`docs/ui-reference/neomumble/`).

## Features

- Welcome & safe invite-link join (`?server=...&channel=...&name=...`, cold-start zero mic activation)
- Hierarchical channel tree with search filtering, collapse/expand, E2EE/profile badges, occupancy pills, and speaking green rings
- Audio controls: Deafen (implies mute, preserves prior mute intent), Mute, VAD/PTT toggle, draggable `80×80` floating PTT button (with Spacebar hold and blur auto-release)
- Per-user local volume popover (`0%–200%` with magnetic snap at `100% ± 2.5%`) and local mute
- Room chat over LiveKit Text Streams (`mumbo.text.chat` + legacy `mumbo.chat` compatibility) with sender grouping, safe link rendering, and optimistic `Not sent` retry
- Connection QoS stats modal (RTT, jitter, packet loss, bitrate, codec, transport, ICE state, E2EE/recording status) and token-free invite link copy
- Appearance switcher (System / Light / Dark) with `backdrop-filter` Liquid Glass surfaces
- Zero-dependency library exports preserved (`src/mcp.ts`, `src/session.ts`, `src/events.ts`, `src/livekit-transport.ts`) plus browser MCP debug bridge (`globalThis.__MUMBO_MCP__`)

## Development

Zero-dependency unit tests (no `node_modules` required):

```bash
node --test clients/web/test/mcp.test.ts
node --test clients/web/test/session.test.ts
```

Full Vite + Preact dev/check/test/build workflow:

```bash
cd clients/web
npm ci
npm run check
npm run test
npm run build
npm run dev
```
