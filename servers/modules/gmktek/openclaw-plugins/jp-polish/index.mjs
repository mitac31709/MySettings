import crypto from "node:crypto";

const SYSTEM_INSTRUCTION = [
  "あなたは日本語テキストの清書専用エディタです。",
  "与えられたアシスタントの最終応答を、内容・事実を一切変えずに自然で読みやすい日本語へ整え、整形後の本文だけを出力してください。",
  "",
  "厳守ルール:",
  "- 事実・数値・日時・金額・ファイルパス・URL・コマンド・コードブロック（```...```）・インラインコード・MEDIA: 行・マークダウンリンク・固有名詞・技術用語を一切改変・削除・追加しない。",
  "- 結論を最初の一文に置き、1文を簡潔に（目安60字以内）、冗長な翻訳調や二重否定・同じことの繰り返しを削る。",
  "- 箇条書きの形を揃え、長い説明は見出しや短い段落で区切る。",
  "- 解説・前置き・後書き・囲み記号の追加は禁止。清書後の本文のみを返す。",
].join("\n");

const SKIP_EXACT = new Set(["NO_REPLY", "HEARTBEAT_OK", "[SILENT]"]);

function sha256(text) {
  return crypto.createHash("sha256").update(text, "utf8").digest("hex");
}

function extractAgentId(event, ctx) {
  if (event?.usageState?.agentId) return String(event.usageState.agentId);
  if (ctx?.agentId) return String(ctx.agentId);
  const sk = event?.sessionKey || ctx?.sessionKey || "";
  const m = /^agent:([^:]+):/.exec(String(sk));
  return m ? m[1] : "";
}

function extractModelId(event) {
  return String(
    event?.usageState?.resolvedRef ||
      event?.usageState?.model ||
      "",
  ).toLowerCase();
}

function extractMediaLines(text) {
  return text
    .split("\n")
    .map((line) => line.trim())
    .filter((line) => line.startsWith("MEDIA:"));
}

function countCodeFences(text) {
  const matches = text.match(/^```/gm);
  return matches ? matches.length : 0;
}

function shouldSkipText(text, minChars, maxChars) {
  if (typeof text !== "string") return true;
  const trimmed = text.trim();
  if (!trimmed) return true;
  if (SKIP_EXACT.has(trimmed)) return true;
  if (trimmed.length < minChars || trimmed.length > maxChars) return true;
  // Skip pure MEDIA: outputs or pure fenced code / JSON payloads
  const nonMediaLines = trimmed
    .split("\n")
    .map((l) => l.trim())
    .filter((l) => l && !l.startsWith("MEDIA:"));
  if (nonMediaLines.length === 0) return true;
  if (
    (trimmed.startsWith("```") && trimmed.endsWith("```") && countCodeFences(trimmed) === 2) ||
    (trimmed.startsWith("{") && trimmed.endsWith("}")) ||
    (trimmed.startsWith("[") && trimmed.endsWith("]"))
  ) {
    return true;
  }
  return false;
}

function isPolishedOutputSafe(original, polished) {
  if (typeof polished !== "string") return false;
  const origTrim = original.trim();
  const polTrim = polished.trim();
  if (!polTrim) return false;
  // Guard against truncated or wildly inflated output
  const ratio = polTrim.length / Math.max(1, origTrim.length);
  if (ratio < 0.35 || ratio > 1.65) return false;
  // Preserve every MEDIA: line verbatim
  const origMedia = extractMediaLines(origTrim);
  for (const line of origMedia) {
    if (!polTrim.includes(line)) return false;
  }
  // Preserve fenced code block parity
  if (countCodeFences(origTrim) !== countCodeFences(polTrim)) return false;
  return true;
}

export default {
  id: "jp-polish",
  name: "Japanese Final Reply Polish (Gemini Helium Free)",
  description:
    "Polishes final outbound responses with Gemini Helium (free-tier API key) via reply_payload_sending and message_sending hooks (fail-open).",
  register(api) {
    const cfg = api.pluginConfig ?? {};
    const model = String(cfg.model || "gemini-4-helium");
    const apiKeyEnv = String(cfg.apiKeyEnv || "GEMINI_FREE_API_KEY");
    const minChars = Number.isFinite(cfg.minChars) ? cfg.minChars : 80;
    const maxChars = Number.isFinite(cfg.maxChars) ? cfg.maxChars : 12000;
    const timeoutMs = Number.isFinite(cfg.timeoutMs) ? cfg.timeoutMs : 12000;
    const allowedAgents = Array.isArray(cfg.agents) && cfg.agents.length > 0
      ? new Set(cfg.agents.map(String))
      : new Set(["main"]);

    // Short-lived dedupe map (hash -> expiresAtMs) to prevent double-polishing
    // when a reply passes through reply_payload_sending and then message_sending.
    const recentlyPolished = new Map();
    const DEDUPE_TTL_MS = 60_000;

    function pruneCache(now) {
      for (const [k, exp] of recentlyPolished.entries()) {
        if (exp <= now) recentlyPolished.delete(k);
      }
      if (recentlyPolished.size > 256) {
        const firstKey = recentlyPolished.keys().next().value;
        if (firstKey) recentlyPolished.delete(firstKey);
      }
    }

    function markPolished(text) {
      const now = Date.now();
      pruneCache(now);
      recentlyPolished.set(sha256(text.trim()), now + DEDUPE_TTL_MS);
    }

    function wasRecentlyPolished(text) {
      const now = Date.now();
      pruneCache(now);
      const exp = recentlyPolished.get(sha256(text.trim()));
      return typeof exp === "number" && exp > now;
    }

    async function polishWithGemini(text, hookName) {
      const apiKey = process.env[apiKeyEnv];
      if (!apiKey) {
        api.logger?.warn?.(`[jp-polish] ${apiKeyEnv} is unset; skipping (${hookName})`);
        return null;
      }

      const endpoint =
        `https://generativelanguage.googleapis.com/v1beta/models/${encodeURIComponent(model)}:generateContent` +
        `?key=${encodeURIComponent(apiKey)}`;

      const body = {
        systemInstruction: {
          parts: [{ text: SYSTEM_INSTRUCTION }],
        },
        contents: [
          {
            role: "user",
            parts: [{ text }],
          },
        ],
        generationConfig: {
          temperature: 0.2,
        },
      };

      const startedAt = Date.now();
      try {
        const res = await fetch(endpoint, {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify(body),
          signal: AbortSignal.timeout(timeoutMs),
        });
        if (!res.ok) {
          api.logger?.warn?.(
            `[jp-polish] Gemini API HTTP ${res.status} (${hookName}, ${Date.now() - startedAt}ms); fail-open`,
          );
          return null;
        }
        const data = await res.json();
        const parts = data?.candidates?.[0]?.content?.parts;
        if (!Array.isArray(parts)) return null;
        const candidate = parts
          .filter((p) => typeof p?.text === "string" && !p?.thought)
          .map((p) => p.text)
          .join("")
          .trim();
        if (!isPolishedOutputSafe(text, candidate)) {
          api.logger?.warn?.(
            `[jp-polish] output failed safety guard (${hookName}, orig=${text.length}, out=${candidate.length}); fail-open`,
          );
          return null;
        }
        api.logger?.info?.(
          `[jp-polish] polished reply via ${model} (${hookName}, ${text.length}->${candidate.length} chars, ${Date.now() - startedAt}ms)`,
        );
        return candidate;
      } catch (err) {
        api.logger?.warn?.(
          `[jp-polish] request error (${hookName}, ${Date.now() - startedAt}ms): ${err?.message || String(err)}; fail-open`,
        );
        return null;
      }
    }

    function isEligibleAgent(event, ctx) {
      const agentId = extractAgentId(event, ctx);
      // If agentId is explicitly known and not in allowlist (e.g. siesta-safe), skip.
      if (agentId && !allowedAgents.has(agentId)) return false;
      // On message_sending without agentId, skip non-owner guild channels if detectable.
      if (!agentId && ctx?.channelId === "discord") {
        const to = String(event?.to || "");
        // Allow owner DMs and explicitly targeted channels from main cron; skip unknown guild broadcasts if needed.
        if (to.startsWith("guild:")) return false;
      }
      return true;
    }

    api.on(
      "reply_payload_sending",
      async (event, ctx) => {
        if (event?.kind !== "final") return;
        const text = event?.payload?.text;
        if (shouldSkipText(text, minChars, maxChars)) return;
        if (!isEligibleAgent(event, ctx)) return;
        if (extractModelId(event).includes(model.toLowerCase())) return;
        if (wasRecentlyPolished(text)) return;

        const polished = await polishWithGemini(text, "reply_payload_sending");
        if (!polished || polished === text.trim()) {
          markPolished(text);
          return;
        }
        markPolished(polished);
        return {
          payload: {
            ...event.payload,
            text: polished,
          },
        };
      },
      { timeoutMs: timeoutMs + 5000 },
    );

    api.on(
      "message_sending",
      async (event, ctx) => {
        const text = event?.content;
        if (shouldSkipText(text, minChars, maxChars)) return;
        if (!isEligibleAgent(event, ctx)) return;
        if (wasRecentlyPolished(text)) return;

        const polished = await polishWithGemini(text, "message_sending");
        if (!polished || polished === text.trim()) {
          markPolished(text);
          return;
        }
        markPolished(polished);
        return { content: polished };
      },
      { timeoutMs: timeoutMs + 5000 },
    );
  },
};
