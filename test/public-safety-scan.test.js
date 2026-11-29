const assert = require("node:assert/strict");
const test = require("node:test");

const { findPublicSafetyIssues } = require("../scripts/check-public-safety");

test("flags personal paths, credential literals, and device identifiers", () => {
  const source = [
    ["C:", "\\Users\\alice\\private.json"].join(""),
    ["token = '", "ghp_", "123456789012345678901234567890123456'"].join(""),
    ["Serial", " Number: ABCD1234EFGH5678"].join(""),
  ].join("\n");

  const issues = findPublicSafetyIssues("notes.md", source);
  assert.deepEqual(
    issues.map((issue) => issue.rule),
    ["personal-windows-path", "credential-literal", "device-serial"],
  );
});

test("allows environment-variable paths and synthetic test fixtures", () => {
  const source = [
    "%USERPROFILE%\\.claude\\.credentials.json",
    ["C:", "\\Users\\test\\AppData\\Local"].join(""),
    ["C:", "\\Users\\<username>\\AppData\\Local"].join(""),
  ].join("\n");

  assert.deepEqual(findPublicSafetyIssues("README.md", source), []);
});
