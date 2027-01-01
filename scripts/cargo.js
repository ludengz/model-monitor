"use strict";

// Runs cargo for the bridge through the script of this system, for the npm commands.
// Building an installation does not go through here, so it needs no Node.js.
const path = require("node:path");
const { spawnSync } = require("node:child_process");

const [command, script] = process.platform === "win32" ? ["pwsh", ["-NoProfile", "-File", path.join(__dirname, "cargo.ps1")]] : ["bash", [path.join(__dirname, "cargo.sh")]];
const result = spawnSync(command, [...script, ...process.argv.slice(2)], { stdio: "inherit" });
if (result.error) process.stderr.write(`${result.error.message}\n`);
process.exitCode = result.status ?? 1;
