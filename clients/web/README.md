# Mumbo Web Client (Optional)

Optional browser client built with **TypeScript** and the **LiveKit JS SDK** (`livekit-client`) for zero-install joining and quick diagnostics.

## Status

Zero-dependency TypeScript package (M0) containing DTOs and control-plane client aligned with `protocol/openapi.yaml`, `MumboServerMCPClient` and `MumboWebClientMCPBridge` (`globalThis.__MUMBO_MCP__`) aligned with `protocol/mcp.yaml`, plus `src/session.ts` with SDK-decoupled voice session primitives (`WebVoiceTransport`, `MumboWebSessionController`, `computeReconnectDelayMs`, `DEFAULT_RECONNECT_POLICY`, `parseMumboInviteUrl`, and `buildMumboInviteUrl`). UI framework and `livekit-client` dependency are intentionally deferred until the Web milestone begins.

## Development

Run the zero-dependency test suites with Node 22+/24+:

```bash
node --test clients/web/test/session.test.ts
node --test clients/web/test/mcp.test.ts
```

Once dependencies are installed (or with a globally installed `tsc`):

```bash
cd clients/web
npm run check
```
