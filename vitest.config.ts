import { defineConfig } from "vitest/config";
import { fileURLToPath } from "node:url";

const src = (p: string) => fileURLToPath(new URL(`./packages/${p}/src/index.ts`, import.meta.url));

// Tests import sibling packages from source, so no build is needed before `pnpm test`.
export default defineConfig({
  resolve: {
    alias: {
      "@tcu/cua": src("cua"),
      "@tcu/browser": src("browser"),
      "@tcu/repl": src("repl"),
    },
  },
  test: { passWithNoTests: true, include: ["packages/*/src/**/*.test.ts", "packages/*/test/**/*.test.ts"] },
});
