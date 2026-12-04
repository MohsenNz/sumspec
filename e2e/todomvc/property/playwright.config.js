import { fileURLToPath } from "node:url";
import { defineConfig } from "@playwright/test";
import todoConfig from "../playwright.config.js";

export default defineConfig({
  ...todoConfig,
  testDir: ".",
  outputDir: "./test-results",
  webServer: {
    ...todoConfig.webServer,
    cwd: fileURLToPath(new URL("../", import.meta.url)),
  },
});
