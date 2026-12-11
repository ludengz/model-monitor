"use strict";

// Loaded with --require ahead of the bridge. The menu bar app holds the other end
// of this process's stdin and never writes to it. When the app goes away, however
// it ends, the pipe closes and the bridge stops through its normal SIGTERM path
// instead of polling on without an owner. The stream is unreferenced so that it
// does not keep a stopping bridge alive.
const stop = () => process.kill(process.pid, "SIGTERM");
process.stdin.on("end", stop);
process.stdin.on("error", stop);
process.stdin.resume();
process.stdin.unref?.();
