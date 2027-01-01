"use strict";

// A loopback stand-in for every provider the bridge talks to. Responses are scripted
// per route; requests are recorded, so that two bridges can be compared by what they
// asked as well as by what they made of the answers.
const fs = require("node:fs");
const http = require("node:http");
const path = require("node:path");
const { spawnSync } = require("node:child_process");

// The public hosts, as path prefixes of the stand-in.
const HOSTS = {
  "https://api.anthropic.com": "/anthropic",
  "https://api.kimi.com": "/kimi-api",
  "https://auth.kimi.com": "/kimi-auth",
};

const ROUTES = {
  "POST /anthropic/v1/messages": "claude",
  "GET /anthropic/api/oauth/usage": "fable",
  "GET /kimi-api/coding/v1/usages": "kimi",
  "POST /kimi-auth/api/oauth/token": "kimiToken",
  "POST /exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary": "antigravity",
};

function routeOf(method, url) {
  if (method === "GET" && /^\/anthropic\/api\/oauth\/organizations\/[^/]+\/prepaid\/credits$/.test(url)) return "credits";
  return ROUTES[`${method} ${url}`] ?? null;
}

// Headers that carry meaning. The rest (user-agent, accept-encoding, connection and
// the like) belong to the HTTP library.
const COMPARED_HEADERS = ["authorization", "content-type", "anthropic-version", "connect-protocol-version", "x-codeium-csrf-token"];

function rewrite(url, base) {
  for (const [host, prefix] of Object.entries(HOSTS)) {
    if (url.startsWith(`${host}/`)) return `${base}${prefix}${url.slice(host.length)}`;
  }
  return null;
}

class MockProviders {
  constructor() {
    this.script = {};
    this.requests = [];
    this.server = http.createServer((request, response) => this.handle(request, response));
  }

  // tls: { key, cert } serves the same routes over HTTPS.
  async start({ tls } = {}) {
    if (tls) {
      this.server = require("node:https").createServer(tls, (request, response) => this.handle(request, response));
    }
    await new Promise((resolve) => this.server.listen(0, "127.0.0.1", resolve));
    this.port = this.server.address().port;
    this.base = `${tls ? "https" : "http"}://127.0.0.1:${this.port}`;
    return this;
  }

  // One response, or a list of them: each request takes the next, and the last one
  // repeats. A response is { status, headers, body } or one of the failures in reply().
  set(script) {
    for (const [route, responses] of Object.entries(script)) {
      this.script[route] = Array.isArray(responses) ? [...responses] : [responses];
    }
  }

  handle(request, response) {
    const chunks = [];
    request.on("data", (chunk) => chunks.push(chunk));
    request.on("end", () => {
      const route = routeOf(request.method, request.url);
      this.requests.push({
        route,
        url: request.url,
        headers: Object.fromEntries(COMPARED_HEADERS.filter((name) => request.headers[name]).map((name) => [name, request.headers[name]])),
        body: Buffer.concat(chunks).toString("utf8"),
      });
      const queue = this.script[route];
      const next = !queue?.length ? { status: 404, body: "{}" } : queue.length > 1 ? queue.shift() : queue[0];
      next.before?.();
      if (next.delayMs) setTimeout(() => this.reply(response, next), next.delayMs).unref();
      else this.reply(response, next);
    });
  }

  reply(response, { status = 200, headers = {}, body = "", hang, reset, truncated, garbage }) {
    if (hang) return;
    if (reset) return response.destroy();
    if (garbage) return response.socket.end("this is not HTTP\r\n\r\n");
    const text = typeof body === "string" ? body : JSON.stringify(body);
    if (truncated) {
      response.writeHead(status, { ...headers, "Content-Length": Buffer.byteLength(text) + 100 });
      response.write(text);
      setTimeout(() => response.destroy(), 20);
      return;
    }
    response.writeHead(status, { "Content-Type": "application/json", ...headers });
    response.end(text);
  }

  async stop() {
    this.server.closeAllConnections();
    await new Promise((resolve) => this.server.close(resolve));
  }
}

// A certificate authority of the test's own and a certificate for 127.0.0.1 signed by it.
function makeCertificates(directory) {
  const openssl = (...args) => {
    const result = spawnSync("openssl", args, { cwd: directory, encoding: "utf8" });
    if (result.status !== 0) throw new Error(result.error?.message ?? result.stderr);
  };
  const key = ["-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes"];
  fs.writeFileSync(path.join(directory, "leaf.cnf"), "basicConstraints=CA:FALSE\nsubjectAltName=IP:127.0.0.1\n");
  openssl("req", "-x509", ...key, "-days", "2", "-subj", "/CN=Bridge test authority", "-keyout", "ca.key", "-out", "ca.pem");
  openssl("req", ...key, "-subj", "/CN=127.0.0.1", "-keyout", "leaf.key", "-out", "leaf.csr");
  openssl("x509", "-req", "-in", "leaf.csr", "-CA", "ca.pem", "-CAkey", "ca.key", "-CAcreateserial", "-days", "2", "-extfile", "leaf.cnf", "-out", "leaf.pem");
  const read = (name) => fs.readFileSync(path.join(directory, name));
  return { authority: path.join(directory, "ca.pem"), tls: { key: read("leaf.key"), cert: read("leaf.pem") } };
}

module.exports = { MockProviders, makeCertificates, rewrite };
