# Mumbo Web Client (Optional)

Optional browser client built with **TypeScript** and the **LiveKit JS SDK** (`livekit-client`) for zero-install joining and quick diagnostics.

## Status

Zero-dependency TypeScript scaffold (M0) containing the exact DTOs and control-plane client aligned with `protocol/openapi.yaml`. UI framework and `livekit-client` dependency are intentionally deferred to avoid bloating initial CI until the Web milestone begins.

## Development

Once dependencies are installed (or with a globally installed `tsc`):

```bash
cd clients/web
npm run check
```
