import { defineConfig } from "vite";

const apiTarget = `http://127.0.0.1:${process.env.KORI_PORT || "8787"}`;

// Four server-rendered pages plus the sign-in page, no client router: every page is its own HTML
// entry and the shared module is bundled once. Inputs are relative to this folder, so no Node path
// helpers are needed.
export default defineConfig({
  base: "/",
  build: {
    outDir: "dist",
    emptyOutDir: true,
    rollupOptions: {
      input: {
        index: "index.html",
        requests: "requests.html",
        routes: "routes.html",
        config: "config.html",
        login: "login.html",
      },
    },
  },
  server: {
    proxy: {
      "/admin": apiTarget,
      "/healthz": apiTarget,
      "/session": apiTarget,
    },
  },
});
