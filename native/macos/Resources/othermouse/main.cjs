// Entry of the bundled `Other Mouse.app/Contents/MacOS/othermouse`, a Node single executable application.
// A SEA's main script can only require() builtins, so it loads the CLI the
// build ships in Contents/Resources/cli (packages/repl deployed with its production node_modules) through a real
// require. Everything else, including the `__kernel` child, is packages/repl/src/cli.ts.
const { createRequire } = require("node:module");
const path = require("node:path");

const cli = path.join(path.dirname(process.execPath), "..", "Resources", "cli", "dist", "cli.js");
createRequire(cli)(cli);
