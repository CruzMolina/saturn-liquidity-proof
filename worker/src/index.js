// Optional $0 Cloudflare Worker:
// 1. Reliable Cron Trigger (never drops schedules like GitHub free-tier crons)
// 2. Caches latest snapshot.json in Cloudflare KV with CORS (`GET /snapshot.json`)
// 3. Deduplicated risk alerts to Slack/Discord (`ALERT_WEBHOOK_URL`) and/or Telegram (`TELEGRAM_BOT_TOKEN` + `TELEGRAM_CHAT_ID`)
// 4. Optional hourly `workflow_dispatch` pinger for GitHub Actions `snapshot.yml` (`GITHUB_TOKEN` + `GITHUB_REPO`)
import { DEFAULT_RPCS } from "../../public/lib/abi.js";
import { collectSnapshotCore, evaluateRiskAlerts } from "../../public/lib/collector-core.js";

const CORS_HEADERS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Methods": "GET, OPTIONS",
  "Access-Control-Allow-Headers": "Content-Type",
};

const ALERT_COOLDOWN_MS = 6 * 3600 * 1000;

async function sendAlerts(env, snapshot, alerts) {
  if (!alerts.length) return;
  const hasWebhook = Boolean(env.ALERT_WEBHOOK_URL);
  const hasTelegram = Boolean(env.TELEGRAM_BOT_TOKEN && env.TELEGRAM_CHAT_ID);
  if (!hasWebhook && !hasTelegram) return;

  const sig = alerts.map((a) => `${a.severity}:${a.code}`).sort().join("|");
  const now = Date.now();

  if (env.SATURN_KV) {
    try {
      const prevRaw = await env.SATURN_KV.get("last_alert_state");
      if (prevRaw) {
        const prev = JSON.parse(prevRaw);
        if (prev.sig === sig && now - (prev.ts || 0) < ALERT_COOLDOWN_MS) {
          return; // already alerted with identical signature within cooldown window
        }
      }
      await env.SATURN_KV.put("last_alert_state", JSON.stringify({ sig, ts: now }));
    } catch {
      // continue even if KV state read fails
    }
  }

  const header = `[Saturn Monitor] ETH #${snapshot.meta.blockNumber} (${alerts.length} alert${alerts.length > 1 ? "s" : ""})`;
  const text = `${header}\n${alerts.map((a) => `- [${a.severity}] ${a.message}`).join("\n")}`;

  const tasks = [];
  if (env.ALERT_WEBHOOK_URL) {
    tasks.push(
      fetch(env.ALERT_WEBHOOK_URL, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ text, content: text, blockNumber: snapshot.meta.blockNumber, alerts }),
      })
    );
  }
  if (env.TELEGRAM_BOT_TOKEN && env.TELEGRAM_CHAT_ID) {
    tasks.push(
      fetch(`https://api.telegram.org/bot${env.TELEGRAM_BOT_TOKEN}/sendMessage`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          chat_id: env.TELEGRAM_CHAT_ID,
          text,
          disable_web_page_preview: true,
        }),
      })
    );
  }
  await Promise.allSettled(tasks);
}

async function maybeDispatchGithubLedger(env) {
  if (!env.GITHUB_TOKEN || !env.GITHUB_REPO) return;
  const now = Date.now();
  const minIntervalMs = Number(env.GITHUB_DISPATCH_INTERVAL_MS || 3600 * 1000);
  if (env.SATURN_KV) {
    const lastTs = Number((await env.SATURN_KV.get("last_gh_dispatch_ts")) || 0);
    if (now - lastTs < minIntervalMs) return;
  }
  const workflow = env.GITHUB_WORKFLOW_FILE || "snapshot.yml";
  const ref = env.GITHUB_REF || "main";
  const res = await fetch(
    `https://api.github.com/repos/${env.GITHUB_REPO}/actions/workflows/${workflow}/dispatches`,
    {
      method: "POST",
      headers: {
        Authorization: `Bearer ${env.GITHUB_TOKEN}`,
        Accept: "application/vnd.github+json",
        "User-Agent": "saturn-liquidity-proof-worker/1.0",
        "Content-Type": "application/json",
      },
      body: JSON.stringify({ ref }),
    }
  );
  if (res.ok && env.SATURN_KV) {
    await env.SATURN_KV.put("last_gh_dispatch_ts", String(now));
  }
}

export default {
  async scheduled(_event, env) {
    // Free Cloudflare Workers cap at 50 fetch() subrequests/invocation (Paid = 1,000).
    // Default "dispatch" mode uses 1 subrequest to reliably trigger GitHub Actions snapshot.yml;
    // set WORKER_MODE = "full" on Paid Workers for in-Worker KV snapshot caching + deduped alerts.
    if ((env.WORKER_MODE || "dispatch") !== "full") {
      await maybeDispatchGithubLedger(env);
      return;
    }

    let fallbackNavUsd = null;
    if (env.SATURN_KV) {
      try {
        const cached = await env.SATURN_KV.get("latest_snapshot", "json");
        fallbackNavUsd = cached?.vault?.sharePriceUsd ?? cached?.pools?.curveSusdatUsdc?.navUsedUsd ?? null;
      } catch {
        // ignore
      }
    }
    const rpcs = env.ETH_RPC_URL ? [env.ETH_RPC_URL, ...DEFAULT_RPCS] : DEFAULT_RPCS;
    const snapshot = await collectSnapshotCore({ rpcs, fallbackNavUsd });

    if (env.SATURN_KV) {
      await env.SATURN_KV.put("latest_snapshot", JSON.stringify(snapshot));
    }

    const alerts = evaluateRiskAlerts(snapshot);
    await Promise.allSettled([
      sendAlerts(env, snapshot, alerts),
      maybeDispatchGithubLedger(env),
    ]);
  },

  async fetch(request, env) {
    if (request.method === "OPTIONS") {
      return new Response(null, { status: 204, headers: CORS_HEADERS });
    }
    const url = new URL(request.url);
    if (url.pathname === "/snapshot.json" || url.pathname === "/") {
      if (env.SATURN_KV) {
        const cached = await env.SATURN_KV.get("latest_snapshot");
        if (cached) {
          return new Response(cached, {
            headers: {
              ...CORS_HEADERS,
              "Content-Type": "application/json; charset=utf-8",
              "Cache-Control": "public, max-age=30",
            },
          });
        }
      }
      if ((env.WORKER_MODE || "dispatch") !== "full") {
        // Free-tier safe fallback (1 subrequest): proxy the latest GitHub Pages snapshot instead of running 100+ RPC calls
        const fallbackUrl =
          env.FALLBACK_SNAPSHOT_URL || "https://cruzmolina.github.io/saturn-liquidity-proof/snapshot.json";
        const upstream = await fetch(fallbackUrl);
        return new Response(upstream.body, {
          status: upstream.status,
          headers: {
            ...CORS_HEADERS,
            "Content-Type": "application/json; charset=utf-8",
            "Cache-Control": "public, max-age=30",
          },
        });
      }
      const rpcs = env.ETH_RPC_URL ? [env.ETH_RPC_URL, ...DEFAULT_RPCS] : DEFAULT_RPCS;
      const snap = await collectSnapshotCore({ rpcs });
      return new Response(JSON.stringify(snap), {
        headers: {
          ...CORS_HEADERS,
          "Content-Type": "application/json; charset=utf-8",
          "Cache-Control": "public, max-age=30",
        },
      });
    }
    if (url.pathname === "/health") {
      return new Response(JSON.stringify({ ok: true }), {
        headers: { ...CORS_HEADERS, "Content-Type": "application/json" },
      });
    }
    return new Response("Not Found", { status: 404, headers: CORS_HEADERS });
  },
};
