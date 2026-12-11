// Fast read-only permissionless liquidation opportunity scanner for ALL 6 Saturn Morpho Blue markets
// (sUSDat/USDC, sUSDat/USDT, sUSDat/AUSD, PT-sUSDat/USDC, PT-USDat/USDC, PT-USDat/USDT).
// Zero private keys, zero broadcasts. Decoupled from full dashboard collectSnapshot() (no 120-NFT queue audits):
// - Discovers non-dust active borrowers (borrowShares_gte: 5e13) via per-market Morpho GraphQL without HF pre-filtering
//   and surfaces explicit GQL_ERROR if GraphQL fails (never prints false-green HEALTHY on API errors).
// - Accrues Morpho AdaptiveCurveIRM interest locally over (blockTimestamp - lastUpdate).
// - Batches ALL borrower IMorpho.position(id, borrower) reads in ONE Multicall3.aggregate3 eth_call.
// - Verifies exact on-chain HF (including Morpho VIRTUAL_ASSETS=1 / VIRTUAL_SHARES=1e6), and computes live
//   shadow HFs from primaryFeed/referenceFeed + on-chain STRCon/USDat vault balances during FeedDeviation() freezes.

import {
  RpcClient,
  SELECTORS,
  computeAdaptiveCurveIrm,
  padUint,
  padAddress,
  padBytes32,
  decodeUint,
  decodeInt,
  decodeAddress,
  toFloat,
} from "../collector/abi.mjs";
import { ADDRESSES, CURATED_MORPHO_MARKETS, collectOracle } from "../collector/collect.mjs";

const WATCH_HF_THRESHOLD = Number(process.env.WATCH_HF || "1.15");
const MAX_VERIFY_PER_MARKET = Number(process.env.MAX_VERIFY_PER_MARKET || "35");
const MORPHO_GQL = "https://api.morpho.org/graphql";
const ADAPTIVE_CURVE_IRM = "0x870aC11D48B15DB9a138Cf899d20F13F79Ba00BC";
const MULTICALL3 = "0xcA11bde05977b3631167028862bE2a173976CA11";
const MULTICALL3_AGGREGATE3_SEL = "0x82ad56cb";
const MORPHO_VIRTUAL_ASSETS = 1n;
const MORPHO_VIRTUAL_SHARES = 1_000_000n;
const SUSDAT_USDC_CONSTANT_ORACLE = "0x5228f1c53475ec7a7be9099b5bc549268016461d";

// Filter sub-$50 dust inside Morpho GraphQL (`5e13` shares on 6-dec loan tokens w/ 1e6 virtual share offset)
// so 35 dust wallets can never push real whales out of `first: MAX_VERIFY_PER_MARKET`.
const MIN_BORROW_SHARES_GQL = "50000000000000";

function encodeMulticall3Aggregate3(calls) {
  // aggregate3((address target, bool allowFailure, bytes callData)[])
  const count = calls.length;
  const encodedTuples = calls.map((c) => {
    const rawHex = c.callData.replace(/^0x/, "");
    const byteLen = rawHex.length / 2;
    const paddedData = rawHex.padEnd(Math.ceil(rawHex.length / 64) * 64, "0");
    return padAddress(c.target) + padUint(c.allowFailure ? 1 : 0) + padUint(96) + padUint(byteLen) + paddedData;
  });
  let offsetBytes = count * 32;
  const offsets = [];
  for (const tup of encodedTuples) {
    offsets.push(padUint(offsetBytes));
    offsetBytes += tup.length / 2;
  }
  return MULTICALL3_AGGREGATE3_SEL + padUint(32) + padUint(count) + offsets.join("") + encodedTuples.join("");
}

function decodeMulticall3Aggregate3(hexResult) {
  const clean = hexResult.replace(/^0x/, "");
  const arrOffsetBytes = Number(BigInt("0x" + clean.slice(0, 64)));
  const lenStart = arrOffsetBytes * 2;
  const count = Number(BigInt("0x" + clean.slice(lenStart, lenStart + 64)));
  const elemBase = lenStart + 64;
  const results = [];
  for (let i = 0; i < count; i++) {
    const relBytes = Number(BigInt("0x" + clean.slice(elemBase + i * 64, elemBase + (i + 1) * 64)));
    const tupStart = elemBase + relBytes * 2;
    const success = BigInt("0x" + clean.slice(tupStart, tupStart + 64)) !== 0n;
    const dataRelBytes = Number(BigInt("0x" + clean.slice(tupStart + 64, tupStart + 128)));
    const dataLenStart = tupStart + dataRelBytes * 2;
    const byteLen = Number(BigInt("0x" + clean.slice(dataLenStart, dataLenStart + 64)));
    const data = "0x" + clean.slice(dataLenStart + 64, dataLenStart + 64 + byteLen * 2);
    results.push({ success, data });
  }
  return results;
}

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
  const errors = new Map();
  await Promise.all(
    marketIds.map(async (marketId) => {
      const mid = marketId.toLowerCase();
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
        if (!res.ok) {
          errors.set(mid, `HTTP ${res.status}`);
          return;
        }
        const json = await res.json();
        if (json?.errors?.length) {
          errors.set(mid, json.errors[0].message || "GraphQL error");
          return;
        }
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
        if (rows.length > 0) byMarket.set(mid, rows);
      } catch (e) {
        errors.set(mid, e?.message || "fetch failed");
      }
    })
  );
  return { byMarket, errors };
}

function accrueBorrowAssets({ totalSupplyAssets, totalBorrowAssets, lastUpdate, blockTimestamp, rateAtTargetRaw }) {
  const elapsed = blockTimestamp > lastUpdate ? blockTimestamp - lastUpdate : 0;
  if (elapsed === 0 || totalBorrowAssets === 0n || totalSupplyAssets === 0n || rateAtTargetRaw === 0n) {
    return totalBorrowAssets;
  }
  const u = Math.min(1.0, Number(totalBorrowAssets) / Number(totalSupplyAssets));
  const { avgBorrowRatePerSec } = computeAdaptiveCurveIrm({
    util: u,
    elapsed,
    rateAtTargetPerSec: Number(rateAtTargetRaw) / 1e18,
  });
  if (!Number.isFinite(avgBorrowRatePerSec) || avgBorrowRatePerSec <= 0) return totalBorrowAssets;
  const growthFactor = Math.exp(avgBorrowRatePerSec * elapsed);
  const growthScale = 1_000_000_000_000n;
  const growthScaled = BigInt(Math.ceil(growthFactor * 1e12));
  const accrued = (totalBorrowAssets * growthScaled + growthScale - 1n) / growthScale;
  return accrued > totalBorrowAssets ? accrued : totalBorrowAssets;
}

function calcOnchainHf({ collateralRaw, borrowSharesRaw, totalBorrowAssetsRaw, totalBorrowSharesRaw, oraclePriceRaw, lltv }) {
  if (borrowSharesRaw === 0n || totalBorrowSharesRaw === 0n || oraclePriceRaw === 0n) {
    return { debtRaw: 0n, hf: Infinity };
  }
  const shareDenom = totalBorrowSharesRaw + MORPHO_VIRTUAL_SHARES;
  const debtRaw = (borrowSharesRaw * (totalBorrowAssetsRaw + MORPHO_VIRTUAL_ASSETS) + shareDenom - 1n) / shareDenom;
  if (debtRaw === 0n) return { debtRaw: 0n, hf: Infinity };
  const collatInLoanRaw = (collateralRaw * oraclePriceRaw) / 10n ** 36n;
  const maxBorrowScaled = Number(collatInLoanRaw) * lltv;
  const hf = maxBorrowScaled / Number(debtRaw);
  return { debtRaw, hf };
}

async function computeShadowPricesForFreeze(rpc, oracle, blockTag) {
  // Reconstruct live shadow sUSDat share price directly from STRCon balance + USDat cash + min(primary, reference) feed
  // and scale Pendle PT-sUSDat using live pyIndexStored() + proportional STRC drawdown so weekend gaps (-2% to -6%+)
  // propagate accurately even while STRConPriceOracle reverts FeedDeviation().
  try {
    const p1 = oracle.primaryPriceUsd || 0;
    const p2 = oracle.referencePriceUsd || 0;
    const shadowStrcUsd = Math.min(p1 || Infinity, p2 || Infinity);
    const refHighStrcUsd = Math.max(p1, p2);
    if (!Number.isFinite(shadowStrcUsd) || shadowStrcUsd <= 0) return null;
    const [assetHex, usdatHex, supHex, ptTwapRes, ptPyRes] = await Promise.all([
      rpc.ethCall(ADDRESSES.STRCON_MODULE, SELECTORS.asset, blockTag),
      rpc.ethCall(ADDRESSES.SUSDAT, SELECTORS.usdatBalance, blockTag),
      rpc.ethCall(ADDRESSES.SUSDAT, SELECTORS.totalSupply, blockTag),
      rpc.tryEthCall(ADDRESSES.PT_SUSDAT_PENDLE_FEED, SELECTORS.latestRoundData, blockTag),
      rpc.tryEthCall(ADDRESSES.PT_SUSDAT_YT, SELECTORS.pyIndexStored, blockTag),
    ]);
    const strconToken = decodeAddress(assetHex);
    const strconBalHex = await rpc.ethCall(
      strconToken,
      SELECTORS.balanceOf + padAddress(ADDRESSES.SUSDAT),
      blockTag
    );
    const strconBal = toFloat(decodeUint(strconBalHex), 18);
    const usdatBal = toFloat(decodeUint(usdatHex), 6);
    const susSupply = toFloat(decodeUint(supHex), 18);
    if (susSupply <= 0) return null;
    const shadowSusNav = (strconBal * shadowStrcUsd + usdatBal) / susSupply;
    const refHighSusNav = refHighStrcUsd > 0 ? (strconBal * refHighStrcUsd + usdatBal) / susSupply : shadowSusNav;
    const ptTwapUsd = ptTwapRes.ok ? toFloat(decodeInt(ptTwapRes.result, 1), 18) : null;
    const ptPyIndex = ptPyRes.ok ? toFloat(decodeUint(ptPyRes.result), 6) : null;
    return { shadowStrcUsd, shadowSusNav, refHighSusNav, ptTwapUsd, ptPyIndex };
  } catch {
    return null;
  }
}

async function runOnce(rpc) {
  const tStart = Date.now();
  const block = await rpc.callRpc("eth_getBlockByNumber", ["latest", false]);
  const blockNumber = Number(BigInt(block.number));
  const blockTimestamp = Number(BigInt(block.timestamp));
  const blockTag = block.number;

  const marketIds = CURATED_MORPHO_MARKETS.map((m) => m.id);
  const [oracle, susCurveUsdcHex, usdCurveUsdcHex, marketStates, gqlResult] = await Promise.all([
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
          priceScale,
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

  const { byMarket: candidatesByMarket, errors: gqlErrors } = gqlResult;
  const susUsdcBal = toFloat(decodeUint(susCurveUsdcHex), 6);
  const usdUsdcBal = toFloat(decodeUint(usdCurveUsdcHex), 6);

  const anyFrozen = marketStates.some((st) => !st.oracleLive);
  const shadowCtx = anyFrozen ? await computeShadowPricesForFreeze(rpc, oracle, blockTag) : null;

  // Batch ALL candidate IMorpho.position(id, borrower) calls across all 6 markets into ONE Multicall3.aggregate3 call!
  const flatCalls = [];
  const callMeta = [];
  for (const st of marketStates) {
    const cands = candidatesByMarket.get(st.cfg.id.toLowerCase()) || [];
    for (const c of cands) {
      flatCalls.push({
        target: ADDRESSES.MORPHO,
        allowFailure: true,
        callData: SELECTORS.position + padBytes32(st.cfg.id) + padAddress(c.borrower),
      });
      callMeta.push({ st, cand: c });
    }
  }

  let mcResults = [];
  if (flatCalls.length > 0) {
    const mcHex = await rpc.ethCall(MULTICALL3, encodeMulticall3Aggregate3(flatCalls), blockTag);
    mcResults = decodeMulticall3Aggregate3(mcHex);
  }

  const verifiedByMarket = new Map();
  for (let i = 0; i < callMeta.length; i++) {
    const { st, cand } = callMeta[i];
    const r = mcResults[i];
    if (!r || !r.success || r.data.length < 194) continue;
    const borrowSharesRaw = decodeUint(r.data, 1);
    const collateralRaw = decodeUint(r.data, 2);
    let debtRaw = 0n;
    let hf = cand.gqlHealthFactor;
    let hfKind = st.oracleLive ? "onchain" : "gql_frozen";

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
      let shadowPriceUsd = null;
      if (shadowCtx) {
        if (st.cfg.collateralKind === "sUSDat") {
          const factor = st.cfg.oracleAddress.toLowerCase() === SUSDAT_USDC_CONSTANT_ORACLE ? 0.945 : 1.0;
          shadowPriceUsd = shadowCtx.shadowSusNav * factor;
        } else if (st.cfg.collateralKind === "PT-sUSDat") {
          // Propagate STRC gap into PT-sUSDat using BOTH Pendle pyIndex high-watermark redemption cap
          // (shadowSusNav / pyIndex) and proportional TWAP scaling (ptTwapUsd * shadowSusNav / refHighSusNav).
          const pyIndex = shadowCtx.ptPyIndex && shadowCtx.ptPyIndex > 0 ? shadowCtx.ptPyIndex : 1.06;
          const pyCapUsd = shadowCtx.shadowSusNav / pyIndex;
          const navRatio =
            shadowCtx.refHighSusNav > 0 ? Math.min(1.0, shadowCtx.shadowSusNav / shadowCtx.refHighSusNav) : 1.0;
          const ptBaseUsd = shadowCtx.ptTwapUsd
            ? Math.min(shadowCtx.ptTwapUsd * navRatio, pyCapUsd)
            : pyCapUsd;
          shadowPriceUsd = ptBaseUsd * 0.945;
        }
      }
      if (shadowPriceUsd && shadowPriceUsd > 0) {
        const shadowRaw = BigInt(Math.round(shadowPriceUsd * 1e12)) * 10n ** BigInt(st.priceScale - 12);
        const res = calcOnchainHf({
          collateralRaw,
          borrowSharesRaw,
          totalBorrowAssetsRaw: st.totalBorrowAssets,
          totalBorrowSharesRaw: st.totalBorrowShares,
          oraclePriceRaw: shadowRaw,
          lltv: st.cfg.lltv,
        });
        debtRaw = res.debtRaw;
        hf = res.hf;
        hfKind = "shadow";
      } else {
        const shareDenom = st.totalBorrowShares + MORPHO_VIRTUAL_SHARES;
        debtRaw = (borrowSharesRaw * (st.totalBorrowAssets + MORPHO_VIRTUAL_ASSETS) + shareDenom - 1n) / shareDenom;
      }
    }

    const debtUsd = toFloat(debtRaw, st.cfg.loanDecimals);
    if (debtUsd >= 100 && Number.isFinite(hf) && hf <= WATCH_HF_THRESHOLD) {
      const mid = st.cfg.id.toLowerCase();
      if (!verifiedByMarket.has(mid)) verifiedByMarket.set(mid, []);
      verifiedByMarket.get(mid).push({
        borrower: cand.borrower,
        onchainHf: hf,
        gqlHf: cand.gqlHealthFactor,
        hfKind,
        debtUsd,
        borrowShares: borrowSharesRaw.toString(),
      });
    }
  }
  for (const list of verifiedByMarket.values()) {
    list.sort((a, b) => a.onchainHf - b.onchainHf);
  }

  const elapsedMs = Date.now() - tStart;
  const ts = new Date().toISOString();
  console.log(
    `\n[${ts}] Block #${blockNumber} (${elapsedMs}ms Multicall3(${flatCalls.length} pos) + IRM accrual) | Oracle: ${oracle.statusText} (${oracle.deviationBps}/${oracle.deviationLimitBps} bps)`
  );
  console.log(
    `Curve sUSDat/USDC: $${Math.round(susUsdcBal).toLocaleString()} USDC | Curve USDat/USDC: $${Math.round(usdUsdcBal).toLocaleString()} USDC`
  );
  if (anyFrozen && shadowCtx) {
    console.log(
      `Shadow Freeze Model: min(primary,ref) STRC $${shadowCtx.shadowStrcUsd.toFixed(4)} -> shadow sUSDat NAV $${shadowCtx.shadowSusNav.toFixed(4)}`
    );
  }

  for (const st of marketStates) {
    if (st.borrowUsd < 100) continue;
    const mid = st.cfg.id.toLowerCase();
    const gqlErr = gqlErrors.get(mid);
    const targets = verifiedByMarket.get(mid) || [];
    const minHf = targets.length > 0 ? targets[0].onchainHf : null;
    const hfStr = gqlErr ? "GQL_ERR" : minHf !== null ? minHf.toFixed(4) : `>${WATCH_HF_THRESHOLD.toFixed(2)}`;
    const oracleNote = st.oracleLive ? `oracle $${st.oraclePriceUsd.toFixed(4)}` : "ORACLE FROZEN";
    const flag = gqlErr
      ? "❌ GQL_ERROR "
      : !st.oracleLive
      ? "🧊 FROZEN    "
      : minHf !== null && minHf <= 1.0
      ? "🚨 LIQUIDATE "
      : minHf !== null && minHf <= WATCH_HF_THRESHOLD
      ? "⚠️  WATCH     "
      : "✅ HEALTHY   ";

    const minHfLbl = st.oracleLive ? "On-chain Min HF" : shadowCtx ? "Shadow Min HF  " : "GQL Min HF(frz)";
    console.log(
      `  ${flag} | ${st.cfg.label.padEnd(25)} | Borrow: $${Math.round(st.borrowUsd).toLocaleString().padStart(10)} | ${minHfLbl}: ${hfStr.padStart(7)} | ${oracleNote}${gqlErr ? ` [${gqlErr}]` : ""}`
    );

    for (const t of targets.slice(0, 3)) {
      const hfLbl = t.hfKind === "shadow" ? "shadowHF(frozen)" : t.hfKind === "gql_frozen" ? "gqlHF(frozen)" : "onchainHF";
      const drift =
        t.hfKind === "onchain" && Number.isFinite(t.gqlHf) && Math.abs(t.onchainHf - t.gqlHf) >= 0.002
          ? ` (gql ${t.gqlHf.toFixed(4)})`
          : "";
      console.log(
        `      ↳ borrower=${t.borrower} | ${hfLbl}=${t.onchainHf.toFixed(4)}${drift} | debt=$${Math.round(t.debtUsd).toLocaleString()} | borrowShares=${t.borrowShares}`
      );
    }
  }

  return { gqlFailureCount: gqlErrors.size, marketCount: marketIds.length };
}

const rpc = new RpcClient();
const intervalSec = Number(process.env.POLL_SEC || "0");
const first = await runOnce(rpc);
if (intervalSec > 0) {
  console.log(`\nPolling every ${intervalSec}s (read-only Multicall3 direct RPC)...`);
  let inFlight = false;
  setInterval(async () => {
    if (inFlight) return;
    inFlight = true;
    try {
      await runOnce(rpc);
    } catch (e) {
      console.error("Monitor poll error:", e.message);
    } finally {
      inFlight = false;
    }
  }, intervalSec * 1000);
} else if (first.gqlFailureCount === first.marketCount) {
  process.exitCode = 1;
}
