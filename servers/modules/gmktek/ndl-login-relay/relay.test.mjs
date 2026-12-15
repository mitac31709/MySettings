// Run: node --test servers/modules/gmktek/ndl-login-relay/
import assert from "node:assert/strict";
import { test } from "node:test";
import { createRelay, sign, Usage, jstDate } from "./relay.mjs";

const KEY = "k".repeat(40);
const ID = "E123456789";
const PW = "s3cret-Pa55word!";
const T0 = 1_800_000_000_000;

function fakeNdl(over = {}) {
  const calls = [];
  const fn = async (url, init) => {
    calls.push({ url, init });
    if (over.waf) return new Response("", { status: 202, headers: { "x-amzn-waf-action": "challenge" } });
    const u = new URL(url);
    const h = new Headers({ "content-type": "application/json" });
    if (u.pathname === "/api/auth/sso/login") {
      h.append("set-cookie", "NDLS_SESSION=pre; Path=/; Secure; HttpOnly");
      h.append("set-cookie", "mfa_token=m1; Path=/; Secure; HttpOnly");
      return new Response(JSON.stringify({ multiFactorAuthCheckCode: "CODE_ISSUE" }), { headers: h });
    }
    if (u.pathname === "/api/mfa/verify") {
      h.append("set-cookie", "NDLS_SESSION=s1; Path=/; Secure; HttpOnly");
      h.append("set-cookie", "cookieId=c1; Max-Age=5184000; Path=/; Secure; HttpOnly");
      const patron = { type: "REGISTERED", registrationStatus: "OFFICIAL", country: "JP", name: "SECRET NAME", mail: "a@example.com",
        attrs: [{ key: "PERSEND", value: "ACCEPTED" }, { key: "OTHER", value: "x" }], restrictions: [] };
      return new Response(JSON.stringify({ patron }), { headers: h });
    }
    throw new Error("unexpected " + url);
  };
  return { fn, calls };
}

function setup(over = {}) {
  const ndl = fakeNdl(over);
  let t = T0;
  const logs = [];
  const handle = createRelay({ key: KEY, userId: ID, password: PW, usage: new Usage(null, { login: 2, verify: 3 }),
    fetch: ndl.fn, now: () => t, log: (o) => logs.push(JSON.stringify(o)) });
  const req = (path, obj, o = {}) => {
    const body = JSON.stringify(obj);
    const ts = String(o.ts ?? t);
    return { method: "POST", path, body, headers: { "x-relay-timestamp": ts, "x-relay-signature": o.sig ?? sign(o.key ?? KEY, ts, "POST", path, body) } };
  };
  return { handle, ndl, logs, req, advance: (ms) => (t += ms) };
}

test("login sends the stored credentials to NDL and returns only cookies and the code state", async () => {
  const s = setup();
  const r = await s.handle(s.req("/v1/login", { enableRm: true, cookies: [{ name: "cookieId", value: "old" }] }));
  assert.equal(r.status, 200);
  assert.deepEqual(r.json.setCookies.length, 2);
  assert.equal(r.json.multiFactorAuthCheckCode, "CODE_ISSUE");
  const call = s.ndl.calls[0];
  assert.equal(call.url, "https://dl.ndl.go.jp/api/auth/sso/login");
  assert.deepEqual(JSON.parse(call.init.body), { cardId: ID, password: PW, enableRm: true });
  assert.equal(call.init.headers.Cookie, "cookieId=old");
  const out = JSON.stringify(r.json) + s.logs.join("\n");
  assert.ok(!out.includes(PW) && !out.includes(ID));
});

test("verify passes the code and strips personal fields from the account", async () => {
  const s = setup();
  const r = await s.handle(s.req("/v1/verify", { code: "123456", cookies: [{ name: "NDLS_SESSION", value: "pre" }] }));
  assert.equal(r.status, 200);
  assert.deepEqual(JSON.parse(s.ndl.calls[0].init.body), { cardId: ID, verifyCode: "123456", enableRm: true });
  assert.deepEqual(r.json.patron, { type: "REGISTERED", registrationStatus: "OFFICIAL", country: "JP",
    attrs: [{ key: "PERSEND", value: "ACCEPTED" }], restrictions: [] });
  assert.ok(!JSON.stringify(r.json).includes("SECRET NAME"));
  assert.ok(!s.logs.join("\n").includes("123456"));
  assert.equal((await s.handle(s.req("/v1/verify", { code: "12ab" }))).json.error, "bad_code");
});

test("refuses bad or old signatures, replays and other paths, without calling NDL", async () => {
  const s = setup();
  assert.equal((await s.handle(s.req("/v1/login", {}, { key: "x".repeat(40) }))).status, 401);
  assert.equal((await s.handle(s.req("/v1/login", {}, { ts: T0 - 61_000 }))).json.error, "bad_timestamp");
  assert.equal((await s.handle(s.req("/v1/login", {}, { sig: "zz" }))).json.error, "bad_signature");
  const ok = s.req("/v1/login", {});
  assert.equal((await s.handle(ok)).status, 200);
  assert.equal((await s.handle(ok)).json.error, "replayed");
  const tampered = s.req("/v1/login", {});
  tampered.body = JSON.stringify({ enableRm: false });
  assert.equal((await s.handle(tampered)).status, 401);
  assert.equal((await s.handle({ method: "POST", path: "/api/other", body: "", headers: {} })).status, 404);
  assert.equal((await s.handle({ method: "GET", path: "/v1/login", body: "", headers: {} })).status, 404);
  assert.equal(s.ndl.calls.length, 1);
});

test("limits sign-ins per JST day and resets the next day", async () => {
  const s = setup();
  for (let i = 0; i < 2; i++) {
    s.advance(1000);
    assert.equal((await s.handle(s.req("/v1/login", {}))).status, 200);
  }
  s.advance(1000);
  assert.equal((await s.handle(s.req("/v1/login", {}))).json.error, "daily_limit");
  s.advance(24 * 3600 * 1000);
  assert.equal((await s.handle(s.req("/v1/login", {}))).status, 200);
  assert.equal(jstDate(Date.parse("2026-12-14T15:30:00Z")), "2026-12-15");
});

test("reports a WAF challenge and rejects malformed cookies", async () => {
  const s = setup({ waf: true });
  assert.equal((await s.handle(s.req("/v1/login", {}))).json.error, "waf_challenge");
  const s2 = setup();
  assert.equal((await s2.handle(s2.req("/v1/login", { cookies: [{ name: "a;b", value: "x" }] }))).json.error, "bad_cookies");
  assert.equal((await s2.handle(s2.req("/v1/login", { cookies: [{ name: "a", value: "x\r\nEvil: 1" }] }))).json.error, "bad_cookies");
});

test("refuses large bodies and weak keys", async () => {
  const s = setup();
  assert.equal((await s.handle({ method: "POST", path: "/v1/login", body: "x".repeat(9000), headers: {} })).status, 413);
  assert.throws(() => createRelay({ key: "short", userId: ID, password: PW, usage: new Usage(null, {}) }));
});
