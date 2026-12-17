// Node CLI & filesystem wrapper around the shared Web-compatible collector core (`public/lib/collector-core.js`).
import fs from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import {
  ADDRESSES,
  CURATED_MORPHO_MARKETS,
  collectOracle,
  collectSnapshotCore,
  buildHistoryEntry,
  evaluateRiskAlerts,
} from "../public/lib/collector-core.js";

export {
  ADDRESSES,
  CURATED_MORPHO_MARKETS,
  collectOracle,
  collectSnapshotCore,
  buildHistoryEntry,
  evaluateRiskAlerts,
};

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const OUT_PATH = path.resolve(__dirname, "../public/snapshot.json");
const HISTORY_PATH = path.resolve(__dirname, "../public/history.jsonl");
const MAX_HISTORY_ENTRIES = 720; // ~180 days at 6h UTC buckets

async function readLastKnownNav() {
  try {
    const raw = await fs.readFile(OUT_PATH, "utf8");
    const prev = JSON.parse(raw);
    const nav = prev?.vault?.sharePriceUsd ?? prev?.pools?.curveSusdatUsdc?.navUsedUsd;
    return typeof nav === "number" && nav > 0 ? nav : null;
  } catch {
    return null;
  }
}

async function appendHistory(snapshot) {
  const BUCKET_MS = 6 * 3600 * 1000; // Fixed 6-hour UTC buckets (prevents manual dev bursts from skewing uptime)
  const byBucket = new Map();
  const upsert = (obj) => {
    if (!obj?.block || !obj?.ts) return;
    const ms = Date.parse(obj.ts);
    if (!Number.isFinite(ms)) return;
    const bucket = Math.floor(ms / BUCKET_MS);
    const prev = byBucket.get(bucket);
    // Always preserve any real oracle freeze (!oracleHealthy) inside its 6h bucket; otherwise keep latest checkpoint
    if (!prev) {
      byBucket.set(bucket, obj);
    } else if (!prev.oracleHealthy && obj.oracleHealthy) {
      return;
    } else if (!obj.oracleHealthy || (obj.block || 0) >= (prev.block || 0)) {
      byBucket.set(bucket, obj);
    }
  };
  try {
    const existing = await fs.readFile(HISTORY_PATH, "utf8");
    for (const line of existing.split("\n")) {
      const trimmed = line.trim();
      if (!trimmed) continue;
      try {
        upsert(JSON.parse(trimmed));
      } catch {
        // ignore malformed line
      }
    }
  } catch {
    // first run
  }
  upsert(buildHistoryEntry(snapshot));
  const sorted = Array.from(byBucket.values())
    .sort((a, b) => (a.block || 0) - (b.block || 0))
    .slice(-MAX_HISTORY_ENTRIES);
  const content = sorted.map((r) => JSON.stringify(r)).join("\n") + "\n";
  await fs.writeFile(HISTORY_PATH, content, "utf8");
}

async function maybeSendAlerts(snapshot) {
  const webhookUrl = process.env.ALERT_WEBHOOK_URL;
  const tgToken = process.env.TELEGRAM_BOT_TOKEN;
  const tgChatId = process.env.TELEGRAM_CHAT_ID;
  if (!webhookUrl && !(tgToken && tgChatId)) return;

  const alerts = evaluateRiskAlerts(snapshot);
  if (alerts.length === 0) return;

  const header = `[Saturn Monitor] ETH #${snapshot.meta.blockNumber} (${alerts.length} alert${alerts.length > 1 ? "s" : ""})`;
  const text = `${header}\n${alerts.map((a) => `- [${a.severity}] ${a.message}`).join("\n")}`;

  if (webhookUrl) {
    try {
      await fetch(webhookUrl, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ text, content: text, blockNumber: snapshot.meta.blockNumber, alerts }),
        signal: AbortSignal.timeout(10000),
      });
    } catch (e) {
      console.error("Alert webhook failed:", e.message);
    }
  }

  if (tgToken && tgChatId) {
    try {
      await fetch(`https://api.telegram.org/bot${tgToken}/sendMessage`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ chat_id: tgChatId, text, disable_web_page_preview: true }),
        signal: AbortSignal.timeout(10000),
      });
    } catch (e) {
      console.error("Telegram alert failed:", e.message);
    }
  }
}

export async function collectSnapshot({ write = true, sendAlerts = false } = {}) {
  const fallbackNavUsd = await readLastKnownNav();
  const snapshot = await collectSnapshotCore({ fallbackNavUsd });

  if (write) {
    await fs.mkdir(path.dirname(OUT_PATH), { recursive: true });
    await fs.writeFile(OUT_PATH, JSON.stringify(snapshot, null, 2) + "\n", "utf8");
    await appendHistory(snapshot);
  }

  if (sendAlerts) {
    await maybeSendAlerts(snapshot);
  }

  return snapshot;
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const snap = await collectSnapshot({ write: true, sendAlerts: process.env.ENABLE_ALERTS === "1" });
  console.log(
    JSON.stringify(
      {
        block: snap.meta.blockNumber,
        oracle: `${snap.oracle.statusText} (${snap.oracle.deviationBps}/${snap.oracle.deviationLimitBps} bps)`,
        vault: {
          tvlUsd: snap.vault.totalAssetsUsd,
          grossUsdatUsd: snap.vault.grossUsdatBalanceUsd,
          pendingQueueEstUsd: snap.vault.pendingQueueEstUsdatUsd,
          netUnencumberedUsd: snap.vault.netUnencumberedUsdatUsd,
          processedUnclaimedUsd: snap.vault.processedUnclaimedUsdatUsd,
        },
        markets: snap.morphoMarkets.map((m) => ({
          label: m.label,
          borrowUsd: m.borrowUsd,
          largestUsd: m.largestBorrowerUsd,
          max1TxUsd: m.maxSingleTxClearUsd,
          clearablePct: m.liquidationCheck?.clearablePctOfLargest ?? null,
          chunks: m.liquidationCheck?.estimatedChunks ?? null,
          status: m.liquidationCheck?.status ?? "N/A",
        })),
        alerts: evaluateRiskAlerts(snap),
      },
      null,
      2
    )
  );
}
