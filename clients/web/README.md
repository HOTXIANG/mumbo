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

## Voice on constrained networks

The Web client reads the join token response on every room change. A
`low_bandwidth` room caps the microphone at 12 kbps. As in the
[Apple profile mapper](../apple/Sources/MumboCore/AudioProfile.swift), the
standard voice and music presets leave room for user adjustments. Lower
custom presets, SDK limits and user preferences still apply. Leaving the room
discards its cap without changing saved preferences.

The app's existing 3 s QoS poll checks [RTCP receiver reports](https://www.w3.org/TR/webrtc-stats/#dom-rtcremoteinboundrtpstreamstats)
linked to the local microphone. These measure the path to the SFU. The
aggregate receive loss in the stats panel measures a different direction.
The following thresholds are initial tuning choices for speech.

| Fresh feedback | Action |
| --- | --- |
| Two consecutive reports with ≥5% loss and RTT ≥60 ms above the last minute's minimum | Halve the cap down to 16 kbps or an already lower limit. |
| Four consecutive reports with ≤2% loss and RTT ≤30 ms above that minimum | Increase the reduced cap by 50%, up to the effective ceiling. |
| Repeated reports, an isolated spike or stable high RTT | Hold the cap. A gap over 15 s or fewer than 20 new packets starts a fresh baseline. |

The design draws on [WebRTC speech bitrate switching](https://doi.org/10.1145/3458751)
and the distinction between random loss and congestion in
[SIGCOMM 2025](https://doi.org/10.1145/3718958.3750535) and
[WebRTC's loss-based estimator](https://webrtc.googlesource.com/src/+/refs/heads/main/modules/congestion_controller/goog_cc/loss_based_bwe_v2.cc).
It changes only the sender's [encoding limit](https://www.w3.org/TR/webrtc/#dom-rtcrtpencodingparameters-maxbitrate)
without toggling capture. WebRTC controls the actual rate. This limit excludes
transport overhead. Hi-Res, music rooms and screen-share audio skip automatic
adjustments. If the [LiveKit track](https://github.com/livekit/client-sdk-js/blob/v2.26.3/src/room/track/LocalTrack.ts)
does not expose a usable sender or feedback, the initial publish settings still work.

Run `node --test clients/web/test/livekit-transport.test.ts` from the repo root
to replay feedback and lifecycle cases. For a browser check, start with a
stable call, introduce loss and delay together on an isolated test link,
then remove both. Compare microphone `getParameters().encodings[0].maxBitrate`
with `8 × ΔbytesSent / Δseconds` on the same outbound RTP stream. These
measure rate changes. Listening quality needs a separate end-to-end test.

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
