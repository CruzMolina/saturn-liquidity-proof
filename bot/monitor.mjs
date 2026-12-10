// Fast read-only permissionless liquidation opportunity scanner for ALL 6 Saturn Morpho Blue markets
// (sUSDat/USDC, sUSDat/USDT, sUSDat/AUSD, PT-sUSDat/USDC, PT-USDat/USDC, PT-USDat/USDT).
// Zero private keys, zero broadcasts. Decoupled from full dashboard collectSnapshot() (no 122-NFT queue audits):
// discovers at-risk borrowers via per-market Morpho GraphQL and verifies EXACT on-chain HF directly from
// IMorpho.position(id, borrower) + IMorpho.market(id) + IMorphoOracle.price() on the latest Ethereum block.

import {
  RpcClient,
  SELECTORS,
  padUint,
  padAddress,
  padBytes32,
  decodeUint,
  toFloat,
} from "../collector/abi.mjs";
import { ADDRESSES, CURATED_MORPHO_MARKETS, collectOracle } from "../collector/collect.mjs";

const WATCH_HF_THRESHOLD = Number(process.env.WATCH_HF || "1.15");
const MORPHO_GQL = "https://api.morpho.org/graphql";

async function fetchCandidateBorrowers(marketIds) {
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
          signal: AbortSignal.timeout(10000),
        });
        if (!res.ok) return;
        const json = await res.json();
        const rows = [];
        for (const item of json?.data?.marketPositions?.items || []) {
          const hf = Number(item.healthFactor);
          const borrowUsd = Number(item.state?.borrowAssetsUsd || 0);
          if (!Number.isFinite(hf) || hf > WATCH_HF_THRESHOLD + 0.05 || borrowUsd < 100) continue;
          if (!item.user?.address) continue;
          rows.push({
            borrower: item.user.address,
            gqlHealthFactor: hf,
            gqlBorrowUsd: borrowUsd,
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

function calcOnchainHf({ collateralRaw, borrowSharesRaw, totalBorrowAssetsRaw, totalBorrowSharesRaw, oraclePriceRaw, lltv }) {
  if (borrowSharesRaw === 0n || totalBorrowSharesRaw === 0n || oraclePriceRaw === 0n) {
    return { debtRaw: 0n, hf: Infinity };
  }
  const debtRaw = (borrowSharesRaw * totalBorrowAssetsRaw + totalBorrowSharesRaw - 1n) / totalBorrowSharesRaw;
  if (debtRaw === 0n) return { debtRaw: 0n, hf: Infinity };
  // Morpho Blue: maxBorrow = (collateral * oraclePrice / 1e36) * lltv
  const collatInLoanRaw = (collateralRaw * oraclePriceRaw) / 10n ** 36n;
  const maxBorrowScaled = Number(collatInLoanRaw) * lltv;
  const hf = maxBorrowScaled / Number(debtRaw);
  return { debtRaw, hf };
}

async function runOnce(rpc) {
  const tStart = Date.now();
  const block = await rpc.callRpc("eth_getBlockByNumber", ["latest", false]);
  const blockNumber = Number(BigInt(block.number));
  const blockTimestamp = Number(BigInt(block.timestamp));
  const blockTag = block.number;

  const marketIds = CURATED_MORPHO_MARKETS.map((m) => m.id);
  const [oracle, susCurveUsdcHex, usdCurveUsdcHex, marketStates, candidatesByMarket] = await Promise.all([
    collectOracle(rpc, blockTag, blockTimestamp),
    rpc.ethCall(ADDRESSES.CURVE_SUSDAT_USDC, SELECTORS.balances + padUint(0), blockTag),
    rpc.ethCall(ADDRESSES.CURVE_USDAT_USDC, SELECTORS.balances + padUint(0), blockTag),
    Promise.all(
      CURATED_MORPHO_MARKETS.map(async (cfg) => {
        const [mktHex, oracleRes] = await Promise.all([
          rpc.ethCall(ADDRESSES.MORPHO, SELECTORS.market + padBytes32(cfg.id), blockTag),
          rpc.tryEthCall(cfg.oracleAddress, SELECTORS.price, blockTag),
        ]);
        const totalSupplyAssets = decodeUint(mktHex, 0);
        const totalBorrowAssets = decodeUint(mktHex, 2);
        const totalBorrowShares = decodeUint(mktHex, 3);
        const oraclePriceRaw = oracleRes.ok ? decodeUint(oracleRes.result) : 0n;
        const priceScale = 36 + cfg.loanDecimals - cfg.collateralDecimals;
        const oraclePriceUsd = oracleRes.ok ? toFloat(oraclePriceRaw, priceScale) : null;
        return {
          cfg,
          supplyUsd: toFloat(totalSupplyAssets, cfg.loanDecimals),
          borrowUsd: toFloat(totalBorrowAssets, cfg.loanDecimals),
          totalBorrowAssets,
          totalBorrowShares,
          oracleLive: oracleRes.ok,
          oraclePriceRaw,
          oraclePriceUsd,
        };
      })
    ),
    fetchCandidateBorrowers(marketIds),
  ]);

  const susUsdcBal = toFloat(decodeUint(susCurveUsdcHex), 6);
  const usdUsdcBal = toFloat(decodeUint(usdCurveUsdcHex), 6);

  // Verify EVERY candidate borrower's exact on-chain position(id, borrower) at blockTag
  const verifiedByMarket = new Map();
  await Promise.all(
    marketStates.map(async (st) => {
      const cands = (candidatesByMarket.get(st.cfg.id.toLowerCase()) || []).slice(0, 10);
      if (cands.length === 0 || !st.oracleLive) return;
      const verified = await Promise.all(
        cands.map(async (c) => {
          const posHex = await rpc.ethCall(
            ADDRESSES.MORPHO,
            SELECTORS.position + padBytes32(st.cfg.id) + padAddress(c.borrower),
            blockTag
          );
          const borrowSharesRaw = decodeUint(posHex, 1);
          const collateralRaw = decodeUint(posHex, 2);
          const { debtRaw, hf } = calcOnchainHf({
            collateralRaw,
            borrowSharesRaw,
            totalBorrowAssetsRaw: st.totalBorrowAssets,
            totalBorrowSharesRaw: st.totalBorrowShares,
            oraclePriceRaw: st.oraclePriceRaw,
            lltv: st.cfg.lltv,
          });
          return {
            borrower: c.borrower,
            onchainHf: hf,
            gqlHf: c.gqlHealthFactor,
            debtUsd: toFloat(debtRaw, st.cfg.loanDecimals),
            borrowShares: borrowSharesRaw.toString(),
          };
        })
      );
      const active = verified
        .filter((v) => v.debtUsd >= 100 && v.onchainHf <= WATCH_HF_THRESHOLD)
        .sort((a, b) => a.onchainHf - b.onchainHf);
      if (active.length > 0) verifiedByMarket.set(st.cfg.id.toLowerCase(), active);
    })
  );

  const elapsedMs = Date.now() - tStart;
  const ts = new Date().toISOString();
  console.log(
    `\n[${ts}] Block #${blockNumber} (${elapsedMs}ms direct RPC) | Oracle: ${oracle.statusText} (${oracle.deviationBps}/${oracle.deviationLimitBps} bps)`
  );
  console.log(
    `Curve sUSDat/USDC: $${Math.round(susUsdcBal).toLocaleString()} USDC | Curve USDat/USDC: $${Math.round(usdUsdcBal).toLocaleString()} USDC`
  );

  for (const st of marketStates) {
    if (st.borrowUsd < 100) continue;
    const targets = verifiedByMarket.get(st.cfg.id.toLowerCase()) || [];
    const minHf = targets.length > 0 ? targets[0].onchainHf : null;
    const hfStr = minHf !== null ? minHf.toFixed(4) : `>${WATCH_HF_THRESHOLD.toFixed(2)}`;
    const oracleNote = st.oracleLive ? `oracle $${st.oraclePriceUsd.toFixed(4)}` : "ORACLE FROZEN";
    const flag = !st.oracleLive
      ? "🧊 FROZEN    "
      : minHf !== null && minHf <= 1.0
      ? "🚨 LIQUIDATE "
      : minHf !== null && minHf <= WATCH_HF_THRESHOLD
      ? "⚠️  WATCH     "
      : "✅ HEALTHY   ";

    console.log(
      `  ${flag} | ${st.cfg.label.padEnd(25)} | Borrow: $${Math.round(st.borrowUsd).toLocaleString().padStart(10)} | On-chain Min HF: ${hfStr.padStart(7)} | ${oracleNote}`
    );

    for (const t of targets.slice(0, 3)) {
      const drift = Math.abs(t.onchainHf - t.gqlHf) >= 0.002 ? ` (gql ${t.gqlHf.toFixed(4)})` : "";
      console.log(
        `      ↳ borrower=${t.borrower} | onchainHF=${t.onchainHf.toFixed(4)}${drift} | debt=$${Math.round(t.debtUsd).toLocaleString()} | borrowShares=${t.borrowShares}`
      );
    }
  }
}

const rpc = new RpcClient();
const intervalSec = Number(process.env.POLL_SEC || "0");
await runOnce(rpc);
if (intervalSec > 0) {
  console.log(`\nPolling every ${intervalSec}s (read-only direct RPC)...`);
  setInterval(() => {
    runOnce(rpc).catch((e) => console.error("Monitor poll error:", e.message));
  }, intervalSec * 1000);
}
