const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { spawnSync } = require("node:child_process");
const test = require("node:test");

const root = path.join(__dirname, "..");
const installer = fs.readFileSync(path.join(root, "install-monitor.ps1"), "utf8");
const shared = fs.readFileSync(path.join(root, "scripts", "windows-bridge.ps1"), "utf8");
const launcherPath = path.join(root, "scripts", "hidden-bridge-launcher.vbs");

test("scheduled bridge uses a GUI-subsystem launcher that cannot summon Windows Terminal", () => {
  const launcher = fs.readFileSync(launcherPath, "utf8");

  assert.match(installer, /New-ScheduledTaskAction\s+-Execute\s+\$wscript/);
  assert.match(installer, /-Argument \(Format-LauncherArguments \$launcher \$bridgeProgram/);
  assert.match(shared, /\/\/B\s+\/\/NoLogo/);
  // Deployed with every installation: an older launcher passes on one argument only.
  assert.match(installer, /'hidden-bridge-launcher\.vbs'\s*=\s*Join-Path/);
  assert.doesNotMatch(installer, /New-ScheduledTaskAction\s+-Execute\s+\$pwsh/);
  assert.doesNotMatch(installer, /New-ScheduledTaskAction\s+-Execute\s+\$(?:node|bridgeProgram)/);
  assert.match(launcher, /shell\.Run\(command,\s*0,\s*True\)/i);
  assert.doesNotMatch(launcher, /powershell\.exe|pwsh\.exe|cmd\.exe/i);
});

test(
  "hidden bridge launcher runs a program with its arguments and returns its exit code",
  { skip: process.platform !== "win32" },
  () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "hidden-bridge-launcher-test-"));
    const childScript = path.join(dir, "child.js");
    const marker = path.join(dir, "completed.txt");
    fs.writeFileSync(
      childScript,
      `require("node:fs").writeFileSync(${JSON.stringify(marker)}, process.argv.slice(2).join("|")); process.exitCode = 37;`,
    );

    try {
      const result = spawnSync(
        path.join(process.env.SystemRoot, "System32", "wscript.exe"),
        ["//B", "//NoLogo", launcherPath, process.execPath, childScript, "--data", "a folder"],
        { windowsHide: true, timeout: 10_000 },
      );

      assert.equal(result.status, 37);
      assert.equal(fs.readFileSync(marker, "utf8"), "--data|a folder");
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  },
);

test("bridge and monitor tasks both have a one-minute watchdog after logon recovery is exhausted", () => {
  assert.match(installer, /\$trigger\s*=\s*New-ScheduledTaskTrigger\s+-AtLogOn/);
  assert.match(installer, /\$watchdog\s*=\s*New-ScheduledTaskTrigger\s+-Once[^\n]+-RepetitionInterval\s+\(New-TimeSpan\s+-Minutes\s+1\)/);
  assert.match(installer, /-TaskName\s+\$bridgeTaskName[^\n]+-Trigger\s+@\(\$trigger,\s*\$watchdog\)/);
  assert.match(installer, /\$monitorWatchdog\s*=\s*New-ScheduledTaskTrigger\s+-Once[^\n]+-RepetitionInterval\s+\(New-TimeSpan\s+-Minutes\s+1\)/);
  assert.match(installer, /-TaskName\s+\$taskName[^\n]+-Trigger\s+@\(\$trigger,\s*\$monitorWatchdog\)/);
});
