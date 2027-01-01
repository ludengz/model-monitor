"use strict";

// The Windows install and restore scripts, run from end to end in a pretend Windows
// (test/windows/mocks.ps1). It shows what they decide and in which order; that the real
// cmdlets do as they are told is for test/windows/check-bridge.ps1, on Windows.
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { spawnSync } = require("node:child_process");
const test = require("node:test");

const root = path.join(__dirname, "..");
const BRIDGE_TASK = "Claude Usage HWiNFO Codex Bridge";
// taskkill.exe is replaced by a script here, which Windows would not run.
const skip = process.platform === "win32" ? "covered by test/windows/check-bridge.ps1" : spawnSync("pwsh", ["-v"]).error ? "needs PowerShell 7" : false;

function pretendWindows() {
  const directory = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "windows-install-")));
  const at = (...parts) => path.join(directory, ...parts);
  const write = (file, text, options) => {
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(file, text, options);
  };
  // The scripts as they are, but for what only Windows has: the separator in two checks,
  // the user's name and the Start menu folder.
  for (const name of ["install-monitor.ps1", "restore-monitor.ps1", "scripts/windows-bridge.ps1"]) {
    write(
      at("repo", name),
      fs.readFileSync(path.join(root, name), "utf8").replaceAll("'\\'", "'/'").replaceAll("[Environment]::GetFolderPath('Programs')", "$env:TEST_PROGRAMS").replace("[Security.Principal.WindowsIdentity]::GetCurrent().Name", "'TEST\\user'"),
    );
  }
  for (const name of ["scripts/hidden-bridge-launcher.vbs", "monitor/fonts/OFL.txt"]) write(at("repo", name), fs.readFileSync(path.join(root, name)));
  write(at("repo", ".artifacts/monitor/ModelMonitor.exe"), "new monitor");
  write(at("repo", ".artifacts/bridge/model-monitor-bridge.exe"), "new bridge");
  write(at("windows/System32/taskkill.exe"), `#!/bin/sh\necho "$2" >> '${at("windows", "killed")}'\n`, { mode: 0o755 });
  fs.mkdirSync(at("programs"));
  const bridge = (...parts) => at("local", "ClaudeUsageHwinfoBridge", ...parts);
  return {
    at,
    bridge,
    write,
    read: (file) => fs.readFileSync(file, "utf8"),
    // An installation from the time of the Node.js bridge.
    addNodeBridge(extra = "") {
      write(bridge("codex-usage-bridge.js"), "old script");
      write(bridge("monitor", "model.js"), "old page");
      write(bridge("hidden-bridge-launcher.vbs"), "old launcher");
      return `Register-ScheduledTask -TaskName '${BRIDGE_TASK}' -Action (New-ScheduledTaskAction -Execute 'C:\\Windows\\System32\\wscript.exe' -Argument '//B //NoLogo "${bridge("hidden-bridge-launcher.vbs")}" "C:\\node\\node.exe" "${bridge("codex-usage-bridge.js")}"${extra}') -Trigger @('the old trigger')
        Start-ScheduledTask -TaskName '${BRIDGE_TASK}'`;
    },
    run(steps) {
      write(at("steps.ps1"), steps);
      const result = spawnSync("pwsh", ["-NoProfile", "-File", path.join(root, "test", "windows", "mocks.ps1"), "-Steps", at("steps.ps1")], {
        encoding: "utf8",
        env: { ...process.env, LOCALAPPDATA: at("local"), SystemRoot: at("windows"), ProgramData: at("program-data"), TEST_PROGRAMS: at("programs"), TEST_REPO: at("repo") },
      });
      assert.equal(result.status, 0, result.stderr + result.stdout);
      return Object.fromEntries(result.stdout.split("\n").filter((line) => line.startsWith("STATE ")).map((line) => JSON.parse(line.slice(6))).map((state) => [state.step, state]));
    },
    remove: () => fs.rmSync(directory, { recursive: true, force: true }),
  };
}
const STEP = (script, name) => `$problem = ''; try { & "$env:TEST_REPO/${script}-monitor.ps1" ${script === "install" ? "-SkipBuild -SkipStart" : ""} 3>$null 6>$null } catch { $problem = [string]$_ }; Show-State '${name}' $problem\n`;
const UNRELATED = `Add-TestProcess 'node.exe' 'C:\\node\\node.exe' 'node.exe C:\\work\\codex-usage-bridge.js'
  Add-TestProcess 'model-monitor-bridge.exe' 'C:\\elsewhere\\model-monitor-bridge.exe' 'C:\\elsewhere\\model-monitor-bridge.exe'\n`;
const unrelated = ["node.exe C:\\node\\node.exe", "model-monitor-bridge.exe C:\\elsewhere\\model-monitor-bridge.exe"];

function scenario(name, body) {
  test(name, { skip, concurrency: true, timeout: 45_000 }, () => {
    const windows = pretendWindows();
    try {
      body(windows);
    } finally {
      windows.remove();
    }
  });
}

scenario("a first installation runs the program, and a restore leaves no task behind", (windows) => {
  const { installed, restored } = windows.run(UNRELATED + STEP("install", "installed") + STEP("restore", "restored"));
  assert.equal(installed.problem, "");
  const task = installed.tasks[BRIDGE_TASK];
  assert.equal(path.basename(task.execute.replaceAll("\\", "/")), "wscript.exe");
  assert.equal(task.arguments, `//B //NoLogo "${windows.bridge("hidden-bridge-launcher.vbs")}" "${windows.bridge("model-monitor-bridge.exe")}"`);
  assert.deepEqual(task.triggers, ["logon", "every 1 min"]);
  assert.equal(installed.tasks["Model Monitor"].enabled, true);
  assert.deepEqual(installed.processes, [...unrelated, `model-monitor-bridge.exe ${windows.bridge("model-monitor-bridge.exe")}`]);
  assert.equal(windows.read(windows.bridge("model-monitor-bridge.exe")), "new bridge");
  assert.equal(fs.existsSync(windows.bridge("codex-usage-bridge.js")), false);

  assert.equal(restored.problem, "");
  assert.deepEqual(restored.tasks, {});
  assert.deepEqual(restored.processes, unrelated);
});

scenario("the Node.js bridge is replaced, and a restore brings it back as it was", (windows) => {
  const { before, installed, restored } = windows.run(UNRELATED + windows.addNodeBridge() + "\nShow-State 'before'\n" + STEP("install", "installed") + STEP("restore", "restored"));
  assert.equal(before.processes.length, 3);
  assert.equal(installed.problem, "");
  assert.equal(installed.tasks[BRIDGE_TASK].arguments, `//B //NoLogo "${windows.bridge("hidden-bridge-launcher.vbs")}" "${windows.bridge("model-monitor-bridge.exe")}"`);
  assert.deepEqual(installed.tasks[BRIDGE_TASK].triggers, ["the old trigger"]);
  // One bridge, and it is the new one.
  assert.deepEqual(installed.processes, [...unrelated, `model-monitor-bridge.exe ${windows.bridge("model-monitor-bridge.exe")}`]);

  assert.equal(restored.problem, "");
  assert.deepEqual(restored.tasks[BRIDGE_TASK], before.tasks[BRIDGE_TASK]);
  assert.deepEqual(restored.processes, [...unrelated, "node.exe C:\\node\\node.exe"]);
  assert.deepEqual([["codex-usage-bridge.js"], ["monitor", "model.js"], ["hidden-bridge-launcher.vbs"]].map((file) => windows.read(windows.bridge(...file))), ["old script", "old page", "old launcher"]);
});

scenario("arguments given to the bridge by hand are carried over", (windows) => {
  const { first, second } = windows.run(windows.addNodeBridge(" --no-antigravity --poll-ms 60000") + "\n" + STEP("install", "first") + STEP("install", "second"));
  for (const { problem, tasks } of [first, second]) {
    assert.equal(problem, "");
    assert.ok(tasks[BRIDGE_TASK].arguments.endsWith('model-monitor-bridge.exe" --no-antigravity --poll-ms 60000'), tasks[BRIDGE_TASK].arguments);
  }
});

scenario("an update of the program can be taken back, one installation at a time", (windows) => {
  const update = `[IO.File]::WriteAllText("$env:TEST_REPO/.artifacts/bridge/model-monitor-bridge.exe", 'newer bridge')\n`;
  const show = (name) => `Copy-Item '${windows.bridge("model-monitor-bridge.exe")}' '${windows.at(name)}'\n`;
  const { back, older } = windows.run(windows.addNodeBridge() + "\n" + STEP("install", "first") + update + STEP("install", "second") + show("updated") + STEP("restore", "back") + show("restored") + STEP("restore", "older"));
  assert.equal(windows.read(windows.at("updated")), "newer bridge");
  assert.equal(windows.read(windows.at("restored")), "new bridge");
  assert.equal(back.problem, "");
  assert.match(back.tasks[BRIDGE_TASK].arguments, /model-monitor-bridge\.exe"$/);
  assert.equal(back.processes.length, 1);
  assert.equal(older.problem, "");
  assert.match(older.tasks[BRIDGE_TASK].arguments, /codex-usage-bridge\.js"$/);
  assert.deepEqual(older.processes, ["node.exe C:\\node\\node.exe"]);
});

scenario("a program that does not come up is taken back at once", (windows) => {
  const { failed } = windows.run(windows.addNodeBridge() + "\n$global:NewBridgeFails = $true\n" + STEP("install", "failed"));
  assert.match(failed.problem, /did not serve the monitor/);
  assert.match(failed.tasks[BRIDGE_TASK].arguments, /codex-usage-bridge\.js"$/);
  assert.deepEqual(failed.processes, ["node.exe C:\\node\\node.exe"]);
  assert.equal(windows.read(windows.bridge("hidden-bridge-launcher.vbs")), "old launcher");
});

scenario("a task that is somebody else's is left alone", (windows) => {
  const { refused } = windows.run(`Register-ScheduledTask -TaskName '${BRIDGE_TASK}' -Action (New-ScheduledTaskAction -Execute 'C:\\other.exe' -Argument 'C:\\other\\codex-usage-bridge.js')\n` + STEP("install", "refused"));
  assert.match(refused.problem, /does not match this project/);
  assert.equal(refused.tasks[BRIDGE_TASK].execute, "C:\\other.exe");
  assert.deepEqual(fs.readdirSync(windows.bridge()), []);
});

scenario("a folder behind a junction is still this installation's", (windows) => {
  // Windows then reports the program under the folder's real path.
  const { installed, restored } = windows.run(UNRELATED + windows.addNodeBridge() + "\n$global:Junction = 'D:/real/bridge'\n" + STEP("install", "installed") + STEP("restore", "restored"));
  assert.equal(installed.problem, "");
  assert.deepEqual(installed.processes, [...unrelated, "model-monitor-bridge.exe D:/real/bridge/model-monitor-bridge.exe"]);
  assert.equal(restored.problem, "");
  assert.deepEqual(restored.processes, [...unrelated, "node.exe C:\\node\\node.exe"]);
});
