// Pack the plugin modules a node needs into one Luau chunk. A headless Studio loads no user plugins, so the
// daemon runs this chunk there itself (src/broker/studiomcp). Each module becomes a function that sees the same
// `script` paths and `require` as in Studio; nothing is added to the place.
import { readdirSync, readFileSync } from "node:fs";
import path from "node:path";

/** Entry script, widgets, and the transports that do not exist in a headless Studio. */
const LEFT_OUT = /^(init\.server|Launcher|UI\/.*|Transport\/(Native|Link|Peer|PluginChannel|Remote))\.luau$/;

export function bundlePlugin(src) {
  const files = readdirSync(src, { recursive: true, encoding: "utf8" })
    .map((f) => f.split(path.sep).join("/"))
    .filter((f) => f.endsWith(".luau") && !LEFT_OUT.test(f))
    .sort();
  const modules = files.map((f) => {
    const at = f.replace(/\.luau$/, "").replace(/\/init$/, "");
    // `export type` is only allowed at the top level of a file.
    const body = readFileSync(path.join(src, f), "utf8").replace(/\r\n/g, "\n").replace(/^export type /gm, "type ");
    return `__define(${JSON.stringify(at)}, function(script)\nlocal require = __require\n${body}\nend)\n`;
  });
  return `${PRELUDE}\n${modules.join("\n")}\n`;
}

const PRELUDE = `local __studioRequire = require
local __root = { Name = "Stagehand" }
local __defs, __loaded = {}, {}
local function __define(at, run)
	local node = __root
	for name in string.gmatch(at, "[^/]+") do
		node[name] = node[name] or { Name = name, Parent = node }
		node = node[name]
	end
	__defs[node] = run
end
local function __require(module)
	if __defs[module] == nil then
		return __studioRequire(module)
	end
	if __loaded[module] == nil then
		__loaded[module] = __defs[module](module)
	end
	return __loaded[module]
end
`;
