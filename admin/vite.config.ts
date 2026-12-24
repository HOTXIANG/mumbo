import { defineConfig } from "vite";

const base = process.env.MUMBO_ADMIN_BASE || "./";
const apiTarget = process.env.MUMBO_ADMIN_API_TARGET || "http://127.0.0.1:8080";

export default defineConfig({
  base,
  esbuild: {
    jsx: "automatic",
    jsxImportSource: "preact",
  },
  server: {
    port: 5174,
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
