"use strict";

// Loaded with --require ahead of the unchanged Node.js bridge. It points the bridge at
// the stand-in providers, moves its port and, when asked to, holds its clock. Nothing
// in codex-usage-bridge.js knows about it.
const net = require("node:net");
const childProcess = require("node:child_process");
const { rewrite } = require("./mock-providers");

const base = process.env.PARITY_BASE;
const realFetch = globalThis.fetch;
globalThis.fetch = (url, init) => {
  const target = rewrite(String(url), base);
  if (!target) throw new Error(`Refusing to leave the test: ${url}`);
  return realFetch(target, init);
};

// The Keychain holds a real login; a test never reads it.
const realExecFileSync = childProcess.execFileSync;
childProcess.execFileSync = (command, ...rest) => {
  if (command !== "/usr/bin/security") return realExecFileSync(command, ...rest);
  const stub = process.env.PARITY_SECURITY;
  if (!stub) throw new Error("The Keychain is not available in this test");
  return realExecFileSync(stub, ...rest);
};

if (process.env.PARITY_PORT) {
  const realListen = net.Server.prototype.listen;
  net.Server.prototype.listen = function listen(port, ...rest) {
    return realListen.call(this, port === 17_777 ? Number(process.env.PARITY_PORT) : port, ...rest);
  };
}

const RealDate = Date;
let held = null;
globalThis.Date = class extends RealDate {
  constructor(...args) {
    if (args.length === 0 && held !== null) super(held);
    else super(...args);
  }
  static now() {
    return held ?? RealDate.now();
  }
};
module.exports = { holdClock: (ms) => { held = ms; } };
