import { cloudflareTest } from "@cloudflare/vitest-plugin";
import { defineConfig } from "vitest/config";

export default defineConfig({
  test: { include: ["test/relay.test.ts"] },
  plugins: [
    cloudflareTest({
      wrangler: { configPath: "./wrangler.jsonc" },
      miniflare: {
          bindings: {
            ENROLL_TOKEN: "test-enroll-token",
            BARK_URL: "https://bark.test",
            TURN_KEY_ID: "test-turn-key-id",
            TURN_KEY_TOKEN: "test-turn-key-token",
          },
        },
    }),
  ],
});
