// NDL login relay for ndl-mcp (Cloudflare Workers).
//
// Why: NDL Digital Collections' AWS WAF sends a browser challenge to sign-in requests that come from
// data-center IPs (Cloudflare Workers), but not to requests from this home line. So only the two sign-in
// requests are sent from here; everything else (tokens, page images, search) stays on Workers.
//
// What it does (and nothing more):
//   POST /v1/login   -> POST https://dl.ndl.go.jp/api/auth/sso/login  {cardId, password, enableRm}
//   POST /v1/verify  -> POST https://dl.ndl.go.jp/api/mfa/verify      {cardId, verifyCode, enableRm}
// The NDL user ID and password are read from systemd credentials (agenix) and never leave this process.
// The answer holds only NDL's Set-Cookie headers, the HTTP status, the e-mail-code state and the few
// account fields ndl-mcp needs to decide 個人送信 eligibility. No name, e-mail address or password.
//
// Requests must be signed by ndl-mcp: HMAC-SHA256 over "v1\n<ts>\n<METHOD>\n<path>\n<sha256(body)>"
// with a shared key, in headers X-Relay-Timestamp (ms since epoch) and X-Relay-Signature (hex).
// Timestamps older/newer than 60 s and reused signatures are refused. Daily caps (JST) limit sign-ins.
// Logs (journald) record time, path, result and NDL status only, never bodies, cookies or codes.
import { createHash, createHmac, timingSafeEqual } from "node:crypto";
import { readFileSync, writeFileSync, renameSync } from "node:fs";
import http from "node:http";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

const NDL = "https://dl.ndl.go.jp";
const UA = "Mozilla/5.0 (compatible; ndl-mcp-login-relay/0.1; personal use by the account holder)";
const MAX_BODY = 8 * 1024;
const SKEW_MS = 60_000;
const COOKIE_NAME = /^[A-Za-z0-9!#$%&'*+.^_|~-]{1,64}$/;
const COOKIE_VALUE = /^[\x21\x23-\x2B\x2D-\x3A\x3C-\x5B\x5D-\x7E]{0,4096}$/;

export function sign(key, ts, method, path, body) {
  const bodyHash = createHash("sha256").update(body).digest("hex");
  return createHmac("sha256", key).update("v1\n" + ts + "\n" + method + "\n" + path + "\n" + bodyHash).digest("hex");
}

/** YYYY-MM-DD in Japan time. */
export function jstDate(now) {
  return new Date(now + 9 * 3600 * 1000).toISOString().slice(0, 10);
}

class HttpError extends Error {
  constructor(status, code) {
    super(code);
    this.status = status;
    this.code = code;
  }
}

/** File-backed daily counters, so a restart does not reset them. */
export class Usage {
  constructor(file, limits) {
    this.file = file;
    this.limits = limits;
    this.state = { date: "", counts: {} };
    if (file) {
      try {
        this.state = JSON.parse(readFileSync(file, "utf8"));
      } catch {
        /* first run */
      }
    }
  }
  consume(kind, now) {
    const today = jstDate(now);
    if (this.state.date !== today) this.state = { date: today, counts: {} };
    const n = this.state.counts[kind] ?? 0;
    if (n >= (this.limits[kind] ?? 0)) return false;
    this.state.counts[kind] = n + 1;
    if (this.file) {
      writeFileSync(this.file + ".tmp", JSON.stringify(this.state));
      renameSync(this.file + ".tmp", this.file);
    }
    return true;
  }
}

function minimalPatron(p) {
  if (!p || typeof p !== "object") return null;
  return {
    type: p.type ?? null,
    registrationStatus: p.registrationStatus ?? null,
    country: p.country ?? null,
    attrs: (Array.isArray(p.attrs) ? p.attrs : [])
      .filter((a) => a?.key === "PERSEND")
      .map((a) => ({ key: a.key, value: a.value })),
    restrictions: (Array.isArray(p.restrictions) ? p.restrictions : []).map((r) => ({ type: r?.type ?? null })),
  };
}

function parseCookies(list) {
  if (list === undefined) return [];
  if (!Array.isArray(list) || list.length > 20) throw new HttpError(400, "bad_cookies");
  return list.map((c) => {
    if (!c || !COOKIE_NAME.test(String(c.name)) || !COOKIE_VALUE.test(String(c.value))) throw new HttpError(400, "bad_cookies");
    return { name: String(c.name), value: String(c.value) };
  });
}

/**
 * The relay as a plain function (testable without sockets):
 *   handle({ method, path, headers, body }) -> { status, json }
 */
export function createRelay(opts) {
  const { key, userId, password, usage } = opts;
  const fetchFn = opts.fetch ?? fetch;
  const now = opts.now ?? (() => Date.now());
  const log = opts.log ?? ((o) => console.log(JSON.stringify(o)));
  const ndl = opts.ndlBase ?? NDL;
  if (!key || key.length < 32) throw new Error("HMAC key is missing or shorter than 32 characters");
  if (!userId || !password) throw new Error("NDL user ID or password is missing");
  const seen = new Map();

  function authenticate(method, path, headers, body) {
    const ts = String(headers["x-relay-timestamp"] ?? "");
    const sig = String(headers["x-relay-signature"] ?? "");
    const t = Number(ts);
    if (!/^\d{10,16}$/.test(ts) || !Number.isFinite(t) || Math.abs(now() - t) > SKEW_MS) throw new HttpError(401, "bad_timestamp");
    if (!/^[0-9a-f]{64}$/.test(sig)) throw new HttpError(401, "bad_signature");
    const want = Buffer.from(sign(key, ts, method, path, body), "hex");
    if (!timingSafeEqual(want, Buffer.from(sig, "hex"))) throw new HttpError(401, "bad_signature");
    for (const [s, exp] of seen) if (exp < now()) seen.delete(s);
    if (seen.has(sig)) throw new HttpError(401, "replayed");
    seen.set(sig, now() + 2 * SKEW_MS);
  }

  async function callNdl(path, payload, cookies) {
    const headers = {
      "User-Agent": UA,
      Accept: "application/json, text/plain, */*",
      "Content-Type": "application/json",
      Origin: ndl,
      Referer: ndl + "/",
    };
    if (cookies.length) headers.Cookie = cookies.map((c) => c.name + "=" + c.value).join("; ");
    let res;
    try {
      res = await fetchFn(ndl + path, {
        method: "POST",
        headers,
        body: JSON.stringify(payload),
        redirect: "manual",
        signal: AbortSignal.timeout(20_000),
      });
    } catch {
      throw new HttpError(502, "ndl_unreachable");
    }
    const ct = res.headers.get("content-type") ?? "";
    if (res.headers.get("x-amzn-waf-action") || (res.status === 202 && !ct.includes("json"))) {
      throw new HttpError(502, "waf_challenge");
    }
    let data = null;
    try {
      data = ct.includes("json") ? await res.json() : null;
    } catch {
      data = null;
    }
    const setCookies = typeof res.headers.getSetCookie === "function" ? res.headers.getSetCookie() : [];
    return {
      ndlStatus: res.status,
      multiFactorAuthCheckCode: typeof data?.multiFactorAuthCheckCode === "string" ? data.multiFactorAuthCheckCode : null,
      patron: minimalPatron(data?.patron),
      setCookies,
    };
  }

  return async function handle(req) {
    const started = now();
    const entry = { t: new Date(started).toISOString(), method: req.method, path: req.path };
    try {
      if (req.method === "GET" && req.path === "/healthz") return { status: 200, json: { ok: true } };
      if (req.method !== "POST" || (req.path !== "/v1/login" && req.path !== "/v1/verify")) throw new HttpError(404, "not_found");
      if (req.body.length > MAX_BODY) throw new HttpError(413, "too_large");
      authenticate(req.method, req.path, req.headers, req.body);
      let input;
      try {
        input = JSON.parse(req.body || "{}");
      } catch {
        throw new HttpError(400, "bad_json");
      }
      const cookies = parseCookies(input.cookies);
      const enableRm = input.enableRm !== false;
      let out;
      if (req.path === "/v1/login") {
        if (!usage.consume("login", now())) throw new HttpError(429, "daily_limit");
        out = await callNdl("/api/auth/sso/login", { cardId: userId, password, enableRm }, cookies);
      } else {
        const code = String(input.code ?? "");
        if (!/^\d{6}$/.test(code)) throw new HttpError(400, "bad_code");
        if (!usage.consume("verify", now())) throw new HttpError(429, "daily_limit");
        out = await callNdl("/api/mfa/verify", { cardId: userId, verifyCode: code, enableRm }, cookies);
      }
      log({ ...entry, result: "ok", ndlStatus: out.ndlStatus, mfa: out.multiFactorAuthCheckCode, cookies: out.setCookies.length });
      return { status: 200, json: out };
    } catch (e) {
      const status = e instanceof HttpError ? e.status : 500;
      const code = e instanceof HttpError ? e.code : "internal";
      log({ ...entry, result: code, status });
      return { status, json: { error: code } };
    }
  };
}

function readCredential(dir, name) {
  return readFileSync(join(dir, name), "utf8").trim();
}

export function main() {
  const dir = process.env.CREDENTIALS_DIRECTORY;
  if (!dir) throw new Error("CREDENTIALS_DIRECTORY is not set (run under systemd with LoadCredential)");
  const stateDir = process.env.STATE_DIRECTORY ?? "/var/lib/ndl-login-relay";
  const handle = createRelay({
    key: readCredential(dir, "hmac-key"),
    userId: readCredential(dir, "ndl-user-id"),
    password: readFileSync(join(dir, "ndl-password"), "utf8").replace(/\r?\n$/, ""),
    usage: new Usage(join(stateDir, "usage.json"), {
      login: Number(process.env.RELAY_LOGIN_LIMIT ?? 5),
      verify: Number(process.env.RELAY_VERIFY_LIMIT ?? 10),
    }),
  });
  const host = process.env.RELAY_HOST ?? "127.0.0.1";
  const port = Number(process.env.RELAY_PORT ?? 9130);
  const server = http.createServer((req, res) => {
    const chunks = [];
    let size = 0;
    req.on("data", (c) => {
      size += c.length;
      if (size <= MAX_BODY) chunks.push(c);
    });
    req.on("end", async () => {
      const url = new URL(req.url ?? "/", "http://relay");
      const r = await handle({
        method: req.method ?? "GET",
        path: url.pathname,
        headers: req.headers,
        body: size > MAX_BODY ? "x".repeat(MAX_BODY + 1) : Buffer.concat(chunks).toString("utf8"),
      });
      res.writeHead(r.status, { "content-type": "application/json", "cache-control": "no-store" });
      res.end(JSON.stringify(r.json));
    });
  });
  server.requestTimeout = 30_000;
  server.listen(port, host, () => console.log(JSON.stringify({ t: new Date().toISOString(), result: "listening", host, port })));
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) main();
