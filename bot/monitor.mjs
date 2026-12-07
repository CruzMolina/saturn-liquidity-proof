// Read-only permissionless liquidation opportunity scanner for Saturn sUSDat Morpho markets.
// Zero private keys, zero broadcasts. Uses each market's exact on-chain oracle.price() + live Curve quotes.

import { collectSnapshot } from "../collector/collect.mjs";

const WATCH_HF_THRESHOLD = Number(process.env.WATCH_HF || "1.15");

async function runOnce() {
  const snap = await collectSnapshot({ write: false });
  const ts = new Date().toISOString();
  console.log(`\n[${ts}] Block #${snap.meta.blockNumber} | Oracle: ${snap.oracle.statusText} (${snap.oracle.deviationBps}/${snap.oracle.deviationLimitBps} bps)`);
  console.log(
    `Curve sUSDat/USDC: $${snap.pools.curveSusdatUsdc.usdcBalance.toLocaleString()} USDC (${snap.pools.curveSusdatUsdc.usdcSharePct}% share) | Max 1-tx clear (live market oracle): $${(snap.summary.maxCurveClearUsdcMarketUsd ?? 0).toLocaleString()} (sUSDat/USDC) / $${(snap.summary.maxCurveClearUsdtMarketUsd ?? 0).toLocaleString()} (sUSDat/USDT)`
  );

  for (const m of snap.morphoMarkets) {
    if (m.collateralKind !== "sUSDat" && m.collateralKind !== "PT-sUSDat") continue;
    const hfStr = m.minHealthFactor !== null ? m.minHealthFactor.toFixed(4) : "n/a";
    const status = m.liquidationCheck?.status || "N/A";
    const margin =
      m.liquidationCheck?.netLiquidatorMarginBps !== null && m.liquidationCheck?.netLiquidatorMarginBps !== undefined
        ? `${m.liquidationCheck.netLiquidatorMarginBps > 0 ? "+" : ""}${m.liquidationCheck.netLiquidatorMarginBps} bps`
        : "n/a";
    const oracleNote =
      m.oracleVsNavPct !== null ? `oracle $${m.oraclePriceUsd?.toFixed(4)} (${m.oracleVsNavPct}%)` : `oracle $${m.oraclePriceUsd?.toFixed(4)}`;
    const flag =
      m.minHealthFactor !== null && m.minHealthFactor <= 1.0
        ? "🚨 LIQUIDATABLE"
        : m.minHealthFactor !== null && m.minHealthFactor <= WATCH_HF_THRESHOLD
        ? "⚠️  WATCH"
        : "✅ HEALTHY";

    console.log(
      `  ${flag} | ${m.label.padEnd(25)} | Borrow: $${m.borrowUsd.toLocaleString().padStart(10)} | Min HF: ${hfStr.padStart(6)} | ${oracleNote.padEnd(24)} | Largest: $${m.largestBorrowerUsd.toLocaleString().padStart(10)} | Margin: ${margin.padStart(10)} (${status})`
    );
  }
}

const intervalSec = Number(process.env.POLL_SEC || "0");
await runOnce();
if (intervalSec > 0) {
  console.log(`\nPolling every ${intervalSec}s (read-only)...`);
  setInterval(() => {
    runOnce().catch((e) => console.error("Monitor poll error:", e.message));
  }, intervalSec * 1000);
}
