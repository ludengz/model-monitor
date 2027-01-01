#!/usr/bin/env node
"use strict";

const fs = require("node:fs");
const path = require("node:path");

const ROOT = path.join(__dirname, "..");
const EXCLUDED_DIRECTORIES = new Set([
  ".git",
  ".tools",
  ".artifacts",
  ".build",
  "bin",
  "build",
  "obj",
  "coverage",
  "node_modules",
  "target",
]);
const TEXT_EXTENSIONS = new Set([
  ".cs",
  ".csproj",
  ".html",
  ".css",
  ".gitignore",
  ".js",
  ".json",
  ".md",
  ".plist",
  ".ps1",
  ".rs",
  ".sh",
  ".swift",
  ".toml",
  ".vbs",
  ".yaml",
  ".yml",
]);

const RULES = [
  {
    name: "personal-windows-path",
    pattern: /C:[\\/]Users[\\/](?!test(?:[\\/]|$)|example(?:[\\/]|$)|<username>(?:[\\/]|$))[^\\/\s"'`]+/i,
  },
  {
    name: "personal-mac-path",
    pattern: /\/Users\/(?!(?:test|example|Shared|<username>)(?:[\/\s"'`]|$))[^\/\s"'`]+/,
  },
  {
    name: "credential-literal",
    pattern: /(?:AKIA|ghp_|github_pat_|sk-ant-|sk-proj-|xox[baprs]-)[A-Za-z0-9_-]{12,}/,
  },
  {
    name: "device-serial",
    pattern: /serial(?:\s+number)?\s*[:=]\s*[A-Z0-9][A-Z0-9-]{7,}/i,
  },
];

function findPublicSafetyIssues(filePath, source) {
  const issues = [];
  for (const [index, line] of source.split(/\r?\n/).entries()) {
    for (const rule of RULES) {
      if (rule.pattern.test(line)) {
        issues.push({ filePath, line: index + 1, rule: rule.name });
      }
    }
  }
  return issues;
}

function collectTextFiles(directory, files = []) {
  for (const entry of fs.readdirSync(directory, { withFileTypes: true })) {
    if (entry.isDirectory() && EXCLUDED_DIRECTORIES.has(entry.name)) continue;
    const entryPath = path.join(directory, entry.name);
    if (entry.isDirectory()) collectTextFiles(entryPath, files);
    else if (entry.isFile()) {
      const extension = entry.name === ".gitignore" ? ".gitignore" : path.extname(entry.name).toLowerCase();
      if (TEXT_EXTENSIONS.has(extension)) files.push(entryPath);
    }
  }
  return files;
}

function main() {
  const issues = collectTextFiles(ROOT).flatMap((filePath) =>
    findPublicSafetyIssues(path.relative(ROOT, filePath), fs.readFileSync(filePath, "utf8")),
  );
  if (issues.length) {
    for (const issue of issues) {
      process.stderr.write(`${issue.filePath}:${issue.line} [${issue.rule}]\n`);
    }
    process.exitCode = 1;
    return;
  }
  process.stdout.write("Public-safety scan passed\n");
}

module.exports = { findPublicSafetyIssues };

if (require.main === module) main();
