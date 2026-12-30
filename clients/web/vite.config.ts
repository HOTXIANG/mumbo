import { readFileSync } from "node:fs";
import { defineConfig } from "vite";

const pkg = JSON.parse(
  readFileSync(new URL("./package.json", import.meta.url), "utf8"),
) as { version?: unknown };
const envVersion = process.env.VITE_MUMBO_VERSION?.trim();
const pkgVersion =
  typeof pkg.version === "string" && pkg.version.trim().length > 0
    ? pkg.version.trim()
    : undefined;
const webVersion =
  envVersion && envVersion.length > 0 ? envVersion : (pkgVersion ?? "0.1.0");

const base = process.env.MUMBO_WEB_BASE || "./";
const apiTarget = process.env.MUMBO_WEB_API_TARGET || "http://127.0.0.1:8080";

export default defineConfig({
  base,
  define: {
    __MUMBO_WEB_VERSION__: JSON.stringify(webVersion),
  },
  esbuild: {
    jsx: "automatic",
    jsxImportSource: "preact",
  },
  server: {
    port: 5173,
    strictPort: false,
    proxy: {
      "/api": apiTarget,
      "/readyz": apiTarget,
      "/healthz": apiTarget,
    },
  },
  build: {
    outDir: "dist",
    emptyOutDir: true,
    assetsDir: "assets",
    target: "es2022",
  },
});
