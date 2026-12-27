// Bundle the daemon into a few files. Started from a checkout on a slow disk (/mnt/c under WSL), the hundreds of
// small files of its dependencies take longer to load than MCP clients wait for a server.
import { build } from "esbuild";
import { chmodSync, copyFileSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { bundlePlugin } from "./plugin-bundle.mjs";

const pkg = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
// Built aside and swapped in at the end: MCP clients start dist/index.js, and a failed build must not take it away.
const dist = path.join(pkg, "dist.new");
rmSync(dist, { recursive: true, force: true });
// esbuild obeys a Yarn manifest (.pnp.cjs) in any parent of its working directory, even a stray one in the home
// folder, and then rejects our dependencies. So it works from the drive's root.
const root = path.parse(pkg).root;

await build({
  absWorkingDir: root,
  entryPoints: { index: path.join(pkg, "src/index.ts") },
  outdir: dist,
  bundle: true,
  platform: "node",
  format: "esm",
  target: "node20",
  legalComments: "none",
  logLevel: "warning",
  // CommonJS dependencies call require() for node's own modules.
  banner: { js: 'import { createRequire as __createRequire } from "node:module";\nconst require = __createRequire(import.meta.url);' },
});
// Runs under the Windows Node.js when the daemon is in WSL (src/broker/native/helper.ts).
await build({
  absWorkingDir: root,
  entryPoints: { "native-helper": path.join(pkg, "src/broker/native/helper.ts") },
  outdir: dist,
  outExtension: { ".js": ".mjs" },
  bundle: true,
  platform: "node",
  format: "esm",
  target: "node20",
  logLevel: "warning",
});
// It names modules by their path from there; keep where this checkout lies out of the output.
const checkout = `${path.relative(root, path.resolve(pkg, "../..")).replaceAll("\\", "/")}/`;
for (const f of ["index.js", "native-helper.mjs"]) {
  const file = path.join(dist, f);
  writeFileSync(file, readFileSync(file, "utf8").replaceAll(checkout, ""));
}

// The node a headless Studio runs (src/broker/studiomcp).
writeFileSync(path.join(dist, "headless.luau"), bundlePlugin(path.resolve(pkg, "../../plugin/src")));

// The published package has no repository next to it.
const schema = path.join(dist, "schema");
mkdirSync(schema, { recursive: true });
for (const f of ["catalog.json", "playtest.schema.json"]) copyFileSync(path.resolve(pkg, "../../schema", f), path.join(schema, f));
chmodSync(path.join(dist, "index.js"), 0o755);
rmSync(path.join(pkg, "dist"), { recursive: true, force: true });
renameSync(dist, path.join(pkg, "dist"));
console.log("built dist");
