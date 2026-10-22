import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";
import tailwindcss from "@tailwindcss/vite";

export default defineConfig({
  plugins: [react(), tailwindcss()],
  build: {
    rollupOptions: {
      output: {
        // Recharts is ~2/3 of the bundle and only three of six pages use
        // it. Splitting it means Rankings and Explorer do not pay for the
        // charting library, and the vendor chunks cache across deploys
        // since they change far less often than app code.
        manualChunks: {
          charts: ["recharts"],
          vendor: ["react", "react-dom", "react-router-dom", "@tanstack/react-query"],
        },
      },
    },
  },
  server: {
    port: 5173,
    // Proxy /api -> FastAPI. This means the browser only ever talks to
    // one origin in dev, so CORS never enters the picture locally, and
    // VITE_API_BASE can point at a real deployment later without any
    // code change.
    proxy: { "/api": { target: "http://127.0.0.1:8000", changeOrigin: true,
                       rewrite: (p) => p.replace(/^\/api/, "") } },
  },
});
