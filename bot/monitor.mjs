// Read-only permissionless liquidation opportunity scanner for ALL 6 Saturn Morpho Blue markets
// (sUSDat/USDC, sUSDat/USDT, sUSDat/AUSD, PT-sUSDat/USDC, PT-USDat/USDC, PT-USDat/USDT).
// Zero private keys, zero broadcasts. Queries Morpho GraphQL locally for at-risk borrower addresses
// without persisting private wallet addresses into public snapshot files.

import { collectSnapshot } from "../collector/collect.mjs";

const WATCH_HF_THRESHOLD = Number(process.env.WATCH_HF || "1.15");
const MORPHO_GQL = "https://api.morpho.org/graphql";

async function fetchAtRiskBorrowers(marketIds) {
  const query = `
    query ($key: String!) {
      marketPositions(
        first: 50
        where: { chainId_in: [1], marketUniqueKey_in: [$key], borrowShares_gte: 1 }
        orderBy: HealthFactor
        orderDirection: Asc
      ) {
        items {
          healthFactor
          market { marketId }
          user { address }
          state { borrowAssetsUsd borrowShares collateral }
        }
      }
    }
  `;
  const byMarket = new Map();
  await Promise.all(
    marketIds.map(async (marketId) => {
      try {
        const res = await fetch(MORPHO_GQL, {
          method: "POST",
          headers: { "content-type": "application/json" },
          body: JSON.stringify({ query, variables: { key: marketId } }),
        });
        if (!res.ok) return;
        const json = await res.json();
        const rows = [];
        for (const item of json?.data?.marketPositions?.items || []) {
          const hf = Number(item.healthFactor);
          const borrowUsd = Number(item.state?.borrowAssetsUsd || 0);
          if (!Number.isFinite(hf) || hf > WATCH_HF_THRESHOLD || borrowUsd < 100) continue;
          rows.push({
            borrower: item.user?.address,
            healthFactor: hf,
            borrowUsd,
            borrowShares: String(item.state?.borrowShares || "0"),
            collateral: String(item.state?.collateral || "0"),
          });
        }
        if (rows.length > 0) byMarket.set(marketId.toLowerCase(), rows);
      } catch {
        // ignore per-market API error
      }
    })
  );
  return byMarket;
}

async function runOnce() {
  const snap = await collectSnapshot({ write: false });
  const marketIds = snap.morphoMarkets.map((m) => m.marketId);
  const atRiskByMarket = await fetchAtRiskBorrowers(marketIds);

  const ts = new Date().toISOString();
  console.log(
    `\n[${ts}] Block #${snap.meta.blockNumber} | Oracle: ${snap.oracle.statusText} (${snap.oracle.deviationBps}/${snap.oracle.deviationLimitBps} bps)`
  );
  console.log(
    `Curve sUSDat/USDC: $${snap.pools.curveSusdatUsdc.usdcBalance.toLocaleString()} USDC (${snap.pools.curveSusdatUsdc.usdcSharePct}%) | Curve USDat/USDC: $${snap.pools.curveUsdatUsdc.usdcBalance.toLocaleString()} USDC (${snap.pools.curveUsdatUsdc.usdcSharePct}%)`
  );

  for (const m of snap.morphoMarkets) {
    if (m.borrowUsd < 100) continue;
    const hfStr = m.minHealthFactor !== null ? m.minHealthFactor.toFixed(4) : "n/a";
    const status = m.liquidationCheck?.status || "N/A";
    const clearStr = m.maxSingleTxClearUsd ? `$${Math.round(m.maxSingleTxClearUsd).toLocaleString()}` : "n/a";
    const oracleNote =
      m.oracleVsNavPct !== null
        ? `oracle $${m.oraclePriceUsd?.toFixed(4)} (${m.oracleVsNavPct}%)`
        : `oracle $${m.oraclePriceUsd?.toFixed(4)}`;
    const flag =
      m.minHealthFactor !== null && m.minHealthFactor <= 1.0
        ? "🚨 LIQUIDATABLE"
        : m.minHealthFactor !== null && m.minHealthFactor <= WATCH_HF_THRESHOLD
        ? "⚠️  WATCH"
        : "✅ HEALTHY";

    console.log(
      `  ${flag} | ${m.label.padEnd(25)} | Borrow: $${Math.round(m.borrowUsd).toLocaleString().padStart(10)} | Min HF: ${hfStr.padStart(6)} | ${oracleNote.padEnd(24)} | Max 1-tx: ${clearStr.padStart(10)} (${status})`
    );

    const targets = atRiskByMarket.get(m.marketId.toLowerCase()) || [];
    for (const t of targets.slice(0, 3)) {
      const capUsd = m.optimalProfitChunkUsd || m.maxSingleTxClearUsd;
      const recChunkUsd = capUsd ? Math.min(t.borrowUsd, capUsd) : t.borrowUsd;
      const chunkKind = m.optimalProfitChunkUsd
        ? `optProfitChunk${m.optimalChunkProfitUsd ? ` (+$${Math.round(m.optimalChunkProfitUsd).toLocaleString()})` : ""}`
        : "max1TxChunk";
      console.log(
        `      ↳ borrower=${t.borrower} | HF=${t.healthFactor.toFixed(4)} | debt=$${Math.round(t.borrowUsd).toLocaleString()} | borrowShares=${t.borrowShares} | ${chunkKind}≈$${Math.round(recChunkUsd).toLocaleString()}`
      );
    }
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
