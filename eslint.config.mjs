import { defineConfig, globalIgnores } from "eslint/config";
import nextCoreWebVitals from "eslint-config-next/core-web-vitals";
import nextTypescript from "eslint-config-next/typescript";

export default defineConfig([
  globalIgnores([
    "**/node_modules/",
    "**/.next/",
    "**/out/",
    "supabase/sql/",
    "**/android/",
    "public/sw.js",
    "app/sw.js/sw.js",
    "lib/database.types.ts",
    "next-env.d.ts",
  ]),
  {
    extends: [...nextCoreWebVitals, ...nextTypescript],
    rules: {
      "react/no-unescaped-entities": "off",
      "@next/next/no-img-element": "warn",
      "@typescript-eslint/no-explicit-any": "error",
      "@typescript-eslint/no-unused-vars": [
        "error",
        { argsIgnorePattern: "^_", varsIgnorePattern: "^_" },
      ],
      "no-console": ["warn", { allow: ["error", "warn"] }],
    },
  },
  {
    /* CLI scripts report to the terminal by design. */
    files: ["scripts/**"],
    rules: { "no-console": "off" },
  },
]);
