// Fast read-only permissionless liquidation opportunity scanner for ALL 6 Saturn Morpho Blue markets
// (sUSDat/USDC, sUSDat/USDT, sUSDat/AUSD, PT-sUSDat/USDC, PT-USDat/USDC, PT-USDat/USDT).
// Zero private keys, zero broadcasts. Decoupled from full dashboard collectSnapshot() (no 120-NFT queue audits):
// discovers active borrowers via per-market Morpho GraphQL (without HF pre-filtering so gap-open liquidations
// aren't dropped), accrues Morpho AdaptiveCurveIRM interest locally over (blockTimestamp - lastUpdate), and
// verifies EXACT on-chain HF directly from IMorpho.position(id, borrower) + IMorphoOracle.price().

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
const MAX_VERIFY_PER_MARKET = Number(process.env.MAX_VERIFY_PER_MARKET || "35");
const MORPHO_GQL = "https://api.morpho.org/graphql";
const ADAPTIVE_CURVE_IRM = "0x870aC11D48B15DB9a138Cf899d20F13F79Ba00BC";

// Filter sub-$50 dust inside Morpho GraphQL (`5e13` shares on 6-dec loan tokens w/ 1e6 virtual share offset)
// so 35 dust wallets can never push real whales out of `first: MAX_VERIFY_PER_MARKET`.
const MIN_BORROW_SHARES_GQL = "50000000000000";

async function fetchCandidateBorrowers(marketIds) {
  const query = `
    query ($key: String!, $first: Int!, $minShares: BigInt!) {
      marketPositions(
        first: $first
        where: { chainId_in: [1], marketUniqueKey_in: [$key], borrowShares_gte: $minShares }
        orderBy: HealthFactor
        orderDirection: Asc
      ) {
        items {
          healthFactor
          user { address }
          state { borrowAssetsUsd }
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
          body: JSON.stringify({
            query,
            variables: { key: marketId, first: MAX_VERIFY_PER_MARKET, minShares: MIN_BORROW_SHARES_GQL },
          }),
          signal: AbortSignal.timeout(10000),
        });
        if (!res.ok) return;
        const json = await res.json();
        const rows = [];
        for (const item of json?.data?.marketPositions?.items || []) {
          const borrowUsd = Number(item.state?.borrowAssetsUsd || 0);
          if (!item.user?.address || borrowUsd < 100) continue;
          rows.push({
            borrower: item.user.address,
            gqlHealthFactor: Number(item.healthFactor),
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

function accrueBorrowAssets({ totalSupplyAssets, totalBorrowAssets, lastUpdate, blockTimestamp, rateAtTargetRaw }) {
  const elapsed = blockTimestamp > lastUpdate ? blockTimestamp - lastUpdate : 0;
  if (elapsed === 0 || totalBorrowAssets === 0n || totalSupplyAssets === 0n || rateAtTargetRaw === 0n) {
    return totalBorrowAssets;
  }
  const u = Math.min(1.0, Number(totalBorrowAssets) / Number(totalSupplyAssets));
  const err = u > 0.9 ? (u - 0.9) / 0.1 : (u - 0.9) / 0.9;
  const coeff = u > 0.9 ? 3.0 : 0.75;
  const rPerSec = (Number(rateAtTargetRaw) / 1e18) * (1 + coeff * err);
  if (!Number.isFinite(rPerSec) || rPerSec <= 0) return totalBorrowAssets;
  const growthFactor = Math.exp(rPerSec * elapsed);
  const accrued = BigInt(Math.ceil(Number(totalBorrowAssets) * growthFactor));
  return accrued > totalBorrowAssets ? accrued : totalBorrowAssets;
}

function calcOnchainHf({ collateralRaw, borrowSharesRaw, totalBorrowAssetsRaw, totalBorrowSharesRaw, oraclePriceRaw, lltv }) {
  if (borrowSharesRaw === 0n || totalBorrowSharesRaw === 0n || oraclePriceRaw === 0n) {
    return { debtRaw: 0n, hf: Infinity };
  }
  const debtRaw = (borrowSharesRaw * totalBorrowAssetsRaw + totalBorrowSharesRaw - 1n) / totalBorrowSharesRaw;
  if (debtRaw === 0n) return { debtRaw: 0n, hf: Infinity };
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
        const [mktHex, oracleRes, rateRes] = await Promise.all([
          rpc.ethCall(ADDRESSES.MORPHO, SELECTORS.market + padBytes32(cfg.id), blockTag),
          rpc.tryEthCall(cfg.oracleAddress, SELECTORS.price, blockTag),
          rpc.tryEthCall(ADAPTIVE_CURVE_IRM, SELECTORS.rateAtTarget + padBytes32(cfg.id), blockTag),
        ]);
        const totalSupplyAssets = decodeUint(mktHex, 0);
        const totalBorrowAssetsRaw = decodeUint(mktHex, 2);
        const totalBorrowShares = decodeUint(mktHex, 3);
        const lastUpdate = Number(decodeUint(mktHex, 4));
        const rateAtTargetRaw = rateRes.ok ? decodeUint(rateRes.result) : 0n;
        const accruedBorrowAssets = accrueBorrowAssets({
          totalSupplyAssets,
          totalBorrowAssets: totalBorrowAssetsRaw,
          lastUpdate,
          blockTimestamp,
          rateAtTargetRaw,
        });
        const oraclePriceRaw = oracleRes.ok ? decodeUint(oracleRes.result) : 0n;
        const priceScale = 36 + cfg.loanDecimals - cfg.collateralDecimals;
        const oraclePriceUsd = oracleRes.ok ? toFloat(oraclePriceRaw, priceScale) : null;
        return {
          cfg,
          supplyUsd: toFloat(totalSupplyAssets, cfg.loanDecimals),
          borrowUsd: toFloat(accruedBorrowAssets, cfg.loanDecimals),
          totalBorrowAssets: accruedBorrowAssets,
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

  // Verify ALL discovered candidate borrowers' exact on-chain position(id, borrower) at blockTag
  // Even when !st.oracleLive (weekend FeedDeviation() freeze), keep scanning borrowers & surfacing live debt/GQL HF
  // so searchers aren't blinded right before the Monday-open unfreeze race!
  const verifiedByMarket = new Map();
  await Promise.all(
    marketStates.map(async (st) => {
      const cands = candidatesByMarket.get(st.cfg.id.toLowerCase()) || [];
      if (cands.length === 0) return;
      const verified = await Promise.all(
        cands.map(async (c) => {
          const posHex = await rpc.ethCall(
            ADDRESSES.MORPHO,
            SELECTORS.position + padBytes32(st.cfg.id) + padAddress(c.borrower),
            blockTag
          );
          const borrowSharesRaw = decodeUint(posHex, 1);
          const collateralRaw = decodeUint(posHex, 2);
          let debtRaw = 0n;
          let hf = c.gqlHealthFactor;
          if (st.oracleLive) {
            const res = calcOnchainHf({
              collateralRaw,
              borrowSharesRaw,
              totalBorrowAssetsRaw: st.totalBorrowAssets,
              totalBorrowSharesRaw: st.totalBorrowShares,
              oraclePriceRaw: st.oraclePriceRaw,
              lltv: st.cfg.lltv,
            });
            debtRaw = res.debtRaw;
            hf = res.hf;
          } else if (borrowSharesRaw > 0n && st.totalBorrowShares > 0n) {
            debtRaw = (borrowSharesRaw * st.totalBorrowAssets + st.totalBorrowShares - 1n) / st.totalBorrowShares;
          }
          return {
            borrower: c.borrower,
            onchainHf: hf,
            gqlHf: c.gqlHealthFactor,
            frozenEst: !st.oracleLive,
            debtUsd: toFloat(debtRaw, st.cfg.loanDecimals),
            borrowShares: borrowSharesRaw.toString(),
          };
        })
      );
      const active = verified
        .filter((v) => v.debtUsd >= 100 && Number.isFinite(v.onchainHf) && v.onchainHf <= WATCH_HF_THRESHOLD)
        .sort((a, b) => a.onchainHf - b.onchainHf);
      if (active.length > 0) verifiedByMarket.set(st.cfg.id.toLowerCase(), active);
    })
  );

  const elapsedMs = Date.now() - tStart;
  const ts = new Date().toISOString();
  console.log(
    `\n[${ts}] Block #${blockNumber} (${elapsedMs}ms direct RPC + IRM accrual) | Oracle: ${oracle.statusText} (${oracle.deviationBps}/${oracle.deviationLimitBps} bps)`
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

    const minHfLbl = st.oracleLive ? "On-chain Min HF" : "GQL Min HF(frz)";
    console.log(
      `  ${flag} | ${st.cfg.label.padEnd(25)} | Borrow: $${Math.round(st.borrowUsd).toLocaleString().padStart(10)} | ${minHfLbl}: ${hfStr.padStart(7)} | ${oracleNote}`
    );

    for (const t of targets.slice(0, 3)) {
      const hfLbl = t.frozenEst ? "gqlHF(frozen)" : "onchainHF";
      const drift = !t.frozenEst && Number.isFinite(t.gqlHf) && Math.abs(t.onchainHf - t.gqlHf) >= 0.002 ? ` (gql ${t.gqlHf.toFixed(4)})` : "";
      console.log(
        `      ↳ borrower=${t.borrower} | ${hfLbl}=${t.onchainHf.toFixed(4)}${drift} | debt=$${Math.round(t.debtUsd).toLocaleString()} | borrowShares=${t.borrowShares}`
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
