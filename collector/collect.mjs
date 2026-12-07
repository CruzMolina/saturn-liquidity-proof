import fs from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import {
  RpcClient,
  SELECTORS,
  padUint,
  padInt,
  padAddress,
  padBytes32,
  decodeUint,
  decodeInt,
  decodeBool,
  decodeAddress,
  toFloat,
} from "./abi.mjs";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const OUT_PATH = path.resolve(__dirname, "../public/snapshot.json");

export const ADDRESSES = {
  MORPHO: "0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb",
  USDC: "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48",
  USDT: "0xdAC17F958D2ee523a2206206994597C13D831ec7",
  AUSD: "0x00000000eFE302BEAA2b3e6e1b18d08D69a9012a",
  USDAT: "0x23238f20b894f29041f48D88eE91131C395Aaa71",
  SUSDAT: "0xD166337499E176bbC38a1FBd113Ab144e5bd2Df7",
  PT_SUSDAT_14JAN2027: "0x0b985C624Bb2949432cce77cfD246F01390A0517",
  PENDLE_SUSDAT_MARKET: "0xb6fe0f0811931a38aa97534bac3c147437223e38",
  WITHDRAWAL_QUEUE: "0x4Bc9FEC04F0F95e9b42a3EF18F3C96fB57923D2e",
  STRCON_ORACLE: "0x8201ff053Bb7C96c10Fb9611934C14142B2702dE",
  CURVE_SUSDAT_USDC: "0x04710a7B238386Da58EfAd8b65E150e5E17AA522",
  CURVE_USDAT_USDC: "0xF4d0CF32908b2C7f1021339c43Df0F77f06896d7",
  CURVE_3POOL: "0xbEbc44782C7dB0a1A60Cb6fe97d0b483032FF1C7",
  UNISWAP_QUOTER_V2: "0x61fFE014bA17989E743c5F6cB21bF9697530B21e",
  FLUID_DEX_49: "0xD16E6359A0CA951907E378a9eD88B08B0BC9034a",
  FLUID_SL_49: "0xdCffb1b3a1841678F1c9DE81C4C298B238bDDCeD",
  FLUID_SL_RESOLVER: "0x3E69A3Af4305b65598b228d3da70786Bd9cfeB0e",
};

const CURATED_MORPHO_MARKETS = [
  {
    id: "0x9c714afc680250b6f9ecf759bf1c66ae36830a883194017453c9cb9c123d901f",
    label: "sUSDat / USDT",
    collateralKind: "sUSDat",
    loanSymbol: "USDT",
    loanDecimals: 6,
    collateralSymbol: "sUSDat",
    collateralDecimals: 18,
    lltv: 0.86,
    oracleAddress: "0x8fFd2A88193849e3c88e10fF9274d881d89432D7",
  },
  {
    id: "0x3c4a46caa1a56d375228b3bac4c744ff858e387c78e59c54ccfb32e251d00320",
    label: "sUSDat / USDC",
    collateralKind: "sUSDat",
    loanSymbol: "USDC",
    loanDecimals: 6,
    collateralSymbol: "sUSDat",
    collateralDecimals: 18,
    lltv: 0.915,
    oracleAddress: "0x5228F1C53475EC7a7Be9099B5bC549268016461d",
  },
  {
    id: "0x582fdc4176da0ab5c65e086603ab9ecd9188e889e16efef6e35854cf14e15065",
    label: "sUSDat / AUSD",
    collateralKind: "sUSDat",
    loanSymbol: "AUSD",
    loanDecimals: 6,
    collateralSymbol: "sUSDat",
    collateralDecimals: 18,
    lltv: 0.86,
    oracleAddress: "0x78e16Ed8a8ebC86B707316dC84BA7e3E74A3b23A",
  },
  {
    id: "0x7fb1a1db36cc77c1488cd79915ce05ee56c8d256515c20caae926ba74edc4687",
    label: "PT-sUSDat-14JAN2027 / USDC",
    collateralKind: "PT-sUSDat",
    loanSymbol: "USDC",
    loanDecimals: 6,
    collateralSymbol: "PT-sUSDat-14JAN2027",
    collateralDecimals: 6,
    lltv: 0.915,
    oracleAddress: "0xf8D5E47A54DA277F3D6b8946D8D87969469CDC4D",
  },
  {
    id: "0xc7e49dd404825da16988955201ed22ecf8a7b25f0337db8a698d70d7a9f343ea",
    label: "PT-USDat-14JAN2027 / USDC",
    collateralKind: "PT-USDat",
    loanSymbol: "USDC",
    loanDecimals: 6,
    collateralSymbol: "PT-USDat-14JAN2027",
    collateralDecimals: 6,
    lltv: 0.915,
    oracleAddress: "0x034f45AcCB8949e55366BEc6d4023d1C1E372Dad",
  },
  {
    id: "0xd8dd3e1d051eee97d1353a113982afac90612c775f393edea45ef7f20caec489",
    label: "PT-USDat-14JAN2027 / USDT",
    collateralKind: "PT-USDat",
    loanSymbol: "USDT",
    loanDecimals: 6,
    collateralSymbol: "PT-USDat-14JAN2027",
    collateralDecimals: 6,
    lltv: 0.915,
    oracleAddress: "0x1f741cB8E43e82C0abD66bb2A724b013ee2fc26c",
  },
];

const MARKET_MODE_NAMES = {
  0: "Normal",
  1: "Elevated",
  2: "Restricted",
  3: "Emergency",
};

function morphoLif(lltvFloat) {
  const cursor = 0.3;
  return Math.min(1.15, 1 / (1 - cursor * (1 - lltvFloat)));
}

function morphoLiquidationBonusBps(lltvFloat) {
  return (morphoLif(lltvFloat) - 1) * 10000;
}

async function fetchJson(url, options = {}) {
  const res = await fetch(url, {
    ...options,
    headers: {
      "Content-Type": "application/json",
      "User-Agent": "saturn-liquidity-proof/0.2",
      ...(options.headers || {}),
    },
    signal: AbortSignal.timeout(15000),
  });
  if (!res.ok) throw new Error(`HTTP ${res.status} from ${url}`);
  return res.json();
}

async function collectOracle(rpc, blockTag, blockTimestamp) {
  const o = ADDRESSES.STRCON_ORACLE;
  const [devHex, staleHex, minHex, maxHex, primAddrHex, refAddrHex, priceRes] =
    await Promise.all([
      rpc.ethCall(o, SELECTORS.deviationBps, blockTag),
      rpc.ethCall(o, SELECTORS.maxApiStaleness, blockTag),
      rpc.ethCall(o, SELECTORS.minPrice, blockTag),
      rpc.ethCall(o, SELECTORS.maxPrice, blockTag),
      rpc.ethCall(o, SELECTORS.primaryFeed, blockTag),
      rpc.ethCall(o, SELECTORS.referenceFeed, blockTag),
      rpc.tryEthCall(o, SELECTORS.getPrice, blockTag),
    ]);

  const primaryFeed = decodeAddress(primAddrHex);
  const referenceFeed = decodeAddress(refAddrHex);

  const [primRoundHex, refRoundHex] = await Promise.all([
    rpc.ethCall(primaryFeed, SELECTORS.latestRoundData, blockTag),
    rpc.ethCall(referenceFeed, SELECTORS.latestRoundData, blockTag),
  ]);

  const primaryPrice = toFloat(decodeInt(primRoundHex, 1), 8);
  const primaryUpdatedAt = Number(decodeUint(primRoundHex, 3));
  const referencePrice = toFloat(decodeInt(refRoundHex, 1), 8);
  const referenceUpdatedAt = Number(decodeUint(refRoundHex, 3));

  const deviationLimitBps = Number(decodeUint(devHex));
  const maxApiStalenessSec = Number(decodeUint(staleHex));
  const minPrice = toFloat(decodeUint(minHex), 8);
  const maxPrice = toFloat(decodeUint(maxHex), 8);

  const liveSpreadBps =
    primaryPrice > 0
      ? (Math.abs(primaryPrice - referencePrice) / primaryPrice) * 10000
      : null;

  const headroomBps =
    liveSpreadBps !== null ? deviationLimitBps - liveSpreadBps : null;

  return {
    address: o,
    healthy: priceRes.ok,
    statusText: priceRes.ok ? "HEALTHY" : `REVERTING (${priceRes.error})`,
    revertError: priceRes.ok ? null : priceRes.error,
    livePriceUsd: priceRes.ok ? toFloat(decodeUint(priceRes.result), 8) : null,
    primaryFeed,
    referenceFeed,
    primaryPriceUsd: primaryPrice,
    referencePriceUsd: referencePrice,
    primaryAgeSec: Math.max(0, blockTimestamp - primaryUpdatedAt),
    referenceAgeSec: Math.max(0, blockTimestamp - referenceUpdatedAt),
    deviationBps: liveSpreadBps !== null ? Number(liveSpreadBps.toFixed(2)) : null,
    deviationLimitBps,
    headroomBps: headroomBps !== null ? Number(headroomBps.toFixed(2)) : null,
    maxApiStalenessSec,
    boundsUsd: { min: minPrice, max: maxPrice },
  };
}

async function collectVault(rpc, blockTag) {
  const v = ADDRESSES.SUSDAT;
  const q = ADDRESSES.WITHDRAWAL_QUEUE;

  const [
    totalAssetsRes,
    totalSupplyHex,
    sharePriceRes,
    usdatBalHex,
    modeHex,
    vaultPausedHex,
    depFeeHex,
    redFeeHex,
    queuePausedHex,
  ] = await Promise.all([
    rpc.tryEthCall(v, SELECTORS.totalAssets, blockTag),
    rpc.ethCall(v, SELECTORS.totalSupply, blockTag),
    rpc.tryEthCall(
      v,
      SELECTORS.convertToAssets + padUint(10n ** 18n),
      blockTag
    ),
    rpc.ethCall(v, SELECTORS.usdatBalance, blockTag),
    rpc.ethCall(v, SELECTORS.marketMode, blockTag),
    rpc.ethCall(v, SELECTORS.paused, blockTag),
    rpc.ethCall(v, SELECTORS.depositFeeBps, blockTag),
    rpc.ethCall(v, SELECTORS.redemptionFeeBps, blockTag),
    rpc.ethCall(q, SELECTORS.paused, blockTag),
  ]);

  const totalAssetsUsd = totalAssetsRes.ok
    ? toFloat(decodeUint(totalAssetsRes.result), 6)
    : null;
  const totalSupplyShares = toFloat(decodeUint(totalSupplyHex), 18);
  const sharePriceUsd = sharePriceRes.ok
    ? toFloat(decodeUint(sharePriceRes.result), 6)
    : null;
  const grossUsdatBalanceUsd = toFloat(decodeUint(usdatBalHex), 6);
  const marketModeNum = Number(decodeUint(modeHex));

  return {
    address: v,
    withdrawalQueue: q,
    totalAssetsUsd,
    totalSupplyShares,
    sharePriceUsd,
    grossUsdatBalanceUsd,
    grossUsdatPct:
      totalAssetsUsd && totalAssetsUsd > 0
        ? Number(((grossUsdatBalanceUsd / totalAssetsUsd) * 100).toFixed(2))
        : null,
    grossUsdatNote:
      "Gross shared vault USDat balance (usdatBalance()); does not subtract pending or processed withdrawal queue claims.",
    marketMode: MARKET_MODE_NAMES[marketModeNum] || `Mode(${marketModeNum})`,
    marketModeCode: marketModeNum,
    vaultPaused: decodeBool(vaultPausedHex),
    queuePaused: decodeBool(queuePausedHex),
    depositFeeBps: Number(decodeUint(depFeeHex)),
    redemptionFeeBps: Number(decodeUint(redFeeHex)),
  };
}

// Quote exact sUSDat shares -> USDC via Curve CryptoPool, optionally hopping USDC -> USDT via 3pool.
async function quoteSusdatSharesOut(rpc, sharesBigInt, loanSymbol, blockTag) {
  if (sharesBigInt <= 0n) return { ok: true, usdcOut: 0, loanOut: 0 };
  const curveRes = await rpc.tryEthCall(
    ADDRESSES.CURVE_SUSDAT_USDC,
    SELECTORS.getDyUint + padUint(1) + padUint(0) + padUint(sharesBigInt),
    blockTag
  );
  if (!curveRes.ok) return { ok: false, error: curveRes.error, usdcOut: 0, loanOut: 0 };
  const usdcRaw = decodeUint(curveRes.result);
  const usdcOut = toFloat(usdcRaw, 6);

  if (loanSymbol === "USDT") {
    const hopRes = await rpc.tryEthCall(
      ADDRESSES.CURVE_3POOL,
      SELECTORS.getDyInt + padInt(1) + padInt(2) + padUint(usdcRaw),
      blockTag
    );
    if (!hopRes.ok) return { ok: false, error: hopRes.error, usdcOut, loanOut: 0 };
    return { ok: true, usdcOut, loanOut: toFloat(decodeUint(hopRes.result), 6) };
  }
  if (loanSymbol === "AUSD") {
    // Uniswap v3 QuoterV2 quoteExactInputSingle((USDC, AUSD, usdcRaw, 100, 0))
    const callData =
      SELECTORS.quoteExactInputSingle +
      padAddress(ADDRESSES.USDC) +
      padAddress(ADDRESSES.AUSD) +
      padUint(usdcRaw) +
      padUint(100) +
      padUint(0);
    const hopRes = await rpc.tryEthCall(ADDRESSES.UNISWAP_QUOTER_V2, callData, blockTag);
    if (!hopRes.ok) return { ok: false, error: hopRes.error, usdcOut, loanOut: 0 };
    return { ok: true, usdcOut, loanOut: toFloat(decodeUint(hopRes.result, 0), 6) };
  }
  return { ok: true, usdcOut, loanOut: usdcOut };
}

async function quoteCurveSusdatAtNav(rpc, usdNotional, sharePriceUsd, blockTag) {
  const nav = sharePriceUsd || 0.97;
  const shares = BigInt(Math.round((usdNotional / nav) * 1e6)) * 10n ** 12n;
  const q = await quoteSusdatSharesOut(rpc, shares, "USDC", blockTag);
  if (!q.ok) {
    return {
      notionalUsd: usdNotional,
      sharesIn: Number((usdNotional / nav).toFixed(2)),
      usdcOut: 0,
      slippageBps: 10000,
      clears86LltvAtNav: false,
      clears915LltvAtNav: false,
      error: q.error,
    };
  }
  const slippageBps = ((usdNotional - q.usdcOut) / usdNotional) * 10000;
  return {
    notionalUsd: usdNotional,
    sharesIn: Number((usdNotional / nav).toFixed(2)),
    usdcOut: Number(q.usdcOut.toFixed(2)),
    effectivePricePerShare: Number((q.usdcOut / (usdNotional / nav)).toFixed(6)),
    slippageBps: Number(slippageBps.toFixed(1)),
    clears86LltvAtNav: slippageBps <= morphoLiquidationBonusBps(0.86),
    clears915LltvAtNav: slippageBps <= morphoLiquidationBonusBps(0.915),
  };
}

// Compute exact seized sUSDat shares for a Morpho liquidation using the market's own oracle.price() + LLTV LIF.
function calcSeizedSharesBigInt(debtUsd, oraclePriceRaw, lltvFloat, collateralDecimals) {
  const debtRaw = BigInt(Math.round(debtUsd * 1e6)); // 6-dec loan token
  const lifWad = BigInt(Math.round(morphoLif(lltvFloat) * 1e18));
  // Morpho: seizedAssets = ceil(repaidAssets * LIF / 1e18 * 1e36 / oraclePrice)
  // Since oraclePrice is scaled by 10^(36 + loanDec - collatDec), this returns exact collateral base units!
  const num = debtRaw * lifWad * 10n ** 18n;
  return (num + oraclePriceRaw - 1n) / oraclePriceRaw;
}

async function findMaxMarketCurveLiquidationUsd(rpc, oraclePriceRaw, lltvFloat, loanSymbol, blockTag) {
  let lo = 1000;
  let hi = 1_500_000;
  let best = 0;
  for (let i = 0; i < 12; i++) {
    const mid = Math.floor((lo + hi) / 2);
    const seized = calcSeizedSharesBigInt(mid, oraclePriceRaw, lltvFloat, 18);
    const q = await quoteSusdatSharesOut(rpc, seized, loanSymbol, blockTag);
    // Require >= 25 bps net margin over repaid debt to cover gas/MEV
    if (q.ok && q.loanOut >= mid * 1.0025) {
      best = mid;
      lo = mid + 1;
    } else {
      hi = mid - 1;
    }
  }
  return best;
}

async function quotePendlePtSusdatToUsdc(rpc, ptAmountFloat, blockTag) {
  const ptRaw = BigInt(Math.round(ptAmountFloat * 1e6)).toString();
  const dead = "0x000000000000000000000000000000000000dEaD";
  const url =
    `https://api-v2.pendle.finance/core/v2/sdk/1/markets/${ADDRESSES.PENDLE_SUSDAT_MARKET}/swap` +
    `?receiver=${dead}&slippage=0.05&enableAggregator=false` +
    `&tokenIn=${ADDRESSES.PT_SUSDAT_14JAN2027}&tokenOut=${ADDRESSES.SUSDAT}&amountIn=${ptRaw}`;
  const res = await fetchJson(url);
  const susdatOutRaw = BigInt(res?.data?.amountOut || "0");
  const pendleImpactBps = Math.abs(Number(res?.data?.priceImpact || 0)) * 10000;
  const curveLeg = await quoteSusdatSharesOut(rpc, susdatOutRaw, "USDC", blockTag);
  return {
    ptIn: Number(ptAmountFloat.toFixed(2)),
    susdatOut: Number(toFloat(susdatOutRaw, 18).toFixed(2)),
    pendleImpactBps: Number(pendleImpactBps.toFixed(1)),
    usdcOut: Number((curveLeg.usdcOut || 0).toFixed(2)),
    ok: curveLeg.ok,
  };
}

async function collectFluidDex49(rpc, blockTag) {
  // Query Fluid Smart Lending Resolver (tokens live in Fluid Liquidity Layer, NOT DEX contract address)
  const res = await rpc.tryEthCall(
    ADDRESSES.FLUID_SL_RESOLVER,
    SELECTORS.getSmartLendingEntireData + padAddress(ADDRESSES.FLUID_SL_49),
    blockTag
  );
  if (!res.ok) {
    return {
      dexAddress: ADDRESSES.FLUID_DEX_49,
      fslAddress: ADDRESSES.FLUID_SL_49,
      resolverAddress: ADDRESSES.FLUID_SL_RESOLVER,
      totalSupplyShares: null,
      usdatReserve: null,
      usdcReserve: null,
      totalTvlUsd: null,
      status: `QUERY_ERROR (${res.error})`,
    };
  }
  // ABI tuple offset at word 0 -> struct starts at word 1:
  // word 5: totalSupply (18 dec), word 7: token0Reserve (USDat, 6 dec), word 8: token1Reserve (USDC, 6 dec)
  const totalSupplyShares = toFloat(decodeUint(res.result, 5), 18);
  const usdatReserve = toFloat(decodeUint(res.result, 7), 6);
  const usdcReserve = toFloat(decodeUint(res.result, 8), 6);
  const totalTvlUsd = usdatReserve + usdcReserve;

  return {
    dexAddress: ADDRESSES.FLUID_DEX_49,
    fslAddress: ADDRESSES.FLUID_SL_49,
    resolverAddress: ADDRESSES.FLUID_SL_RESOLVER,
    totalSupplyShares: Number(totalSupplyShares.toFixed(4)),
    usdatReserve: Number(usdatReserve.toFixed(2)),
    usdcReserve: Number(usdcReserve.toFixed(2)),
    totalTvlUsd: Number(totalTvlUsd.toFixed(2)),
    status: totalTvlUsd >= 50_000 ? "SEEDED" : "DEPLOYED / UNSEEDED",
  };
}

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

async function resolveNavFallback(rpc, blockTag) {
  const lastNav = await readLastKnownNav();
  if (lastNav) return { nav: lastNav, source: "last-snapshot" };
  const spot = await quoteSusdatSharesOut(rpc, 10n ** 18n, "USDC", blockTag);
  if (spot.ok && spot.usdcOut > 0) return { nav: spot.usdcOut, source: "curve-spot" };
  return { nav: 1.0, source: "fallback" };
}

async function collectPools(rpc, sharePriceUsd, blockTag) {
  const [susBal0, susBal1, usdBal0, usdBal1, fluidDex49] = await Promise.all([
    rpc.ethCall(ADDRESSES.CURVE_SUSDAT_USDC, SELECTORS.balances + padUint(0), blockTag),
    rpc.ethCall(ADDRESSES.CURVE_SUSDAT_USDC, SELECTORS.balances + padUint(1), blockTag),
    rpc.ethCall(ADDRESSES.CURVE_USDAT_USDC, SELECTORS.balances + padUint(0), blockTag),
    rpc.ethCall(ADDRESSES.CURVE_USDAT_USDC, SELECTORS.balances + padUint(1), blockTag),
    collectFluidDex49(rpc, blockTag),
  ]);

  const resolvedNav = sharePriceUsd
    ? { nav: sharePriceUsd, source: "vault-onchain" }
    : await resolveNavFallback(rpc, blockTag);
  const nav = resolvedNav.nav;
  const susCurveUsdc = toFloat(decodeUint(susBal0), 6);
  const susCurveShares = toFloat(decodeUint(susBal1), 18);
  const susCurveSusdatUsd = susCurveShares * nav;
  const susCurveTotal = susCurveUsdc + susCurveSusdatUsd;

  const usdatCurveUsdc = toFloat(decodeUint(usdBal0), 6);
  const usdatCurveUsdat = toFloat(decodeUint(usdBal1), 6);

  const susSizes = [10_000, 25_000, 50_000, 100_000, 200_000, 350_000, 500_000, 750_000, 1_000_000];
  const susCurveQuotes = await Promise.all(
    susSizes.map((sz) => quoteCurveSusdatAtNav(rpc, sz, nav, blockTag))
  );

  // Use clean steps inside pool USDC depth + one stress step above depth
  const usdatSizes = [25_000, 100_000, 200_000, 300_000, 350_000, 500_000];
  const usdatCurveQuotes = await Promise.all(
    usdatSizes.map(async (sz) => {
      const dx = BigInt(sz) * 10n ** 6n;
      const res = await rpc.tryEthCall(
        ADDRESSES.CURVE_USDAT_USDC,
        SELECTORS.getDyInt + padInt(1) + padInt(0) + padUint(dx),
        blockTag
      );
      if (!res.ok) {
        return { notionalUsd: sz, usdcOut: 0, slippageBps: 10000, exceedsUsdcReserves: true, error: res.error };
      }
      const usdcOut = toFloat(decodeUint(res.result), 6);
      const slippageBps = ((sz - usdcOut) / sz) * 10000;
      return {
        notionalUsd: sz,
        usdcOut: Number(usdcOut.toFixed(2)),
        slippageBps: Number(slippageBps.toFixed(2)),
        exceedsUsdcReserves: sz > usdatCurveUsdc,
      };
    })
  );

  return {
    curveSusdatUsdc: {
      address: ADDRESSES.CURVE_SUSDAT_USDC,
      navUsedUsd: Number(nav.toFixed(6)),
      navSource: resolvedNav.source,
      usdcBalance: Number(susCurveUsdc.toFixed(2)),
      susdatBalanceShares: Number(susCurveShares.toFixed(2)),
      susdatBalanceUsd: Number(susCurveSusdatUsd.toFixed(2)),
      totalTvlUsd: Number(susCurveTotal.toFixed(2)),
      usdcSharePct: susCurveTotal > 0 ? Number(((susCurveUsdc / susCurveTotal) * 100).toFixed(1)) : 0,
      quotes: susCurveQuotes,
    },
    curveUsdatUsdc: {
      address: ADDRESSES.CURVE_USDAT_USDC,
      usdcBalance: Number(usdatCurveUsdc.toFixed(2)),
      usdatBalance: Number(usdatCurveUsdat.toFixed(2)),
      totalTvlUsd: Number((usdatCurveUsdc + usdatCurveUsdat).toFixed(2)),
      usdcSharePct:
        usdatCurveUsdc + usdatCurveUsdat > 0
          ? Number(((usdatCurveUsdc / (usdatCurveUsdc + usdatCurveUsdat)) * 100).toFixed(1))
          : 0,
      quotes: usdatCurveQuotes,
    },
    fluidDex49,
  };
}

async function collectMorpho(rpc, sharePriceUsd, blockTag) {
  const ids = CURATED_MORPHO_MARKETS.map((m) => m.id);

  // 1. Authoritative on-chain reads: IMorpho.market(id) + IMorphoOracle.price()
  //    (Never breaks when Morpho GraphQL retires on 2027-01-31!)
  const onchainStates = await Promise.all(
    CURATED_MORPHO_MARKETS.map(async (cfg) => {
      const [mktHex, oracleRes] = await Promise.all([
        rpc.ethCall(ADDRESSES.MORPHO, SELECTORS.market + padBytes32(cfg.id), blockTag),
        rpc.tryEthCall(cfg.oracleAddress, SELECTORS.price, blockTag),
      ]);
      const supplyRaw = decodeUint(mktHex, 0);
      const borrowRaw = decodeUint(mktHex, 2);
      const supplyUsd = toFloat(supplyRaw, cfg.loanDecimals);
      const borrowUsd = toFloat(borrowRaw, cfg.loanDecimals);
      const idleUsd = Math.max(0, supplyUsd - borrowUsd);
      const utilPct = supplyUsd > 0 ? (borrowUsd / supplyUsd) * 100 : 0;

      const priceDecimals = 36 + cfg.loanDecimals - cfg.collateralDecimals;
      const oraclePriceRaw = oracleRes.ok ? decodeUint(oracleRes.result) : null;
      const oraclePriceUsd = oraclePriceRaw !== null ? toFloat(oraclePriceRaw, priceDecimals) : null;

      return {
        id: cfg.id,
        supplyUsd,
        borrowUsd,
        idleUsd,
        utilPct,
        oracleLive: oracleRes.ok,
        oracleError: oracleRes.ok ? null : oracleRes.error,
        oraclePriceRaw,
        oraclePriceUsd,
      };
    })
  );

  // 2. Fetch APY rates from Morpho REST API (/v0/blue/markets/1:<id>/state — survives 2027-01-31 GraphQL retirement!)
  let restRates = {};
  let apiSource = "onchain";
  await Promise.all(
    CURATED_MORPHO_MARKETS.map(async (cfg, idx) => {
      try {
        const r = await fetchJson(`https://api.morpho.org/v0/blue/markets/1:${cfg.id}/state`);
        const d = r?.data;
        if (!d?.rate_at_target_per_second_wad) return;
        const rateAtTarget = Number(d.rate_at_target_per_second_wad) / 1e18;
        const u = onchainStates[idx].utilPct / 100;
        const fee = Number(d.fee_wad || "0") / 1e18;
        // Morpho AdaptiveCurveIRM curve: target = 0.90, curveSteepness = 4
        const err = u > 0.9 ? (u - 0.9) / 0.1 : (u - 0.9) / 0.9;
        const coeff = u > 0.9 ? 3 : 0.75;
        const borrowRatePerSec = rateAtTarget * (1 + coeff * err);
        const borrowApyPct = (Math.exp(borrowRatePerSec * 31536000) - 1) * 100;
        const supplyApyPct = borrowApyPct * u * (1 - fee);
        restRates[cfg.id.toLowerCase()] = {
          borrowApyPct: Number(borrowApyPct.toFixed(2)),
          supplyApyPct: Number(supplyApyPct.toFixed(2)),
        };
      } catch {
        // Degrade gracefully
      }
    })
  );
  if (Object.keys(restRates).length > 0) apiSource = "onchain + morpho-rest";

  // 3. Enrichment from Morpho GraphQL (borrower positions & warnings) with graceful degradation.
  let gqlMarkets = {};
  let positionsByMarket = {};

  try {
    const qMarkets = `
      query($ids: [String!]) {
        markets(first: 20, where: { chainId_in: [1], uniqueKey_in: $ids }) {
          items {
            marketId
            state { supplyApy borrowApy }
            warnings { type level }
          }
        }
      }
    `;
    const mRes = await fetchJson("https://api.morpho.org/graphql", {
      method: "POST",
      body: JSON.stringify({ query: qMarkets, variables: { ids } }),
    });
    for (const item of mRes?.data?.markets?.items || []) {
      gqlMarkets[item.marketId.toLowerCase()] = item;
    }
    apiSource = apiSource + " + graphql";
  } catch {
    // Core state & REST APYs remain populated even if GraphQL retires
  }

  try {
    const qPositions = `
      query($ids: [String!]) {
        marketPositions(
          first: 200,
          where: { chainId_in: [1], marketUniqueKey_in: $ids, borrowShares_gte: 1 }
        ) {
          items {
            market { marketId }
            healthFactor
            state { borrowAssetsUsd collateralUsd }
          }
        }
      }
    `;
    const pRes = await fetchJson("https://api.morpho.org/graphql", {
      method: "POST",
      body: JSON.stringify({ query: qPositions, variables: { ids } }),
    });
    for (const pos of pRes?.data?.marketPositions?.items || []) {
      const mid = pos?.market?.marketId?.toLowerCase();
      if (!mid) continue;
      const borrowUsd = Number((pos?.state?.borrowAssetsUsd || 0).toFixed(2));
      if (borrowUsd < 1) continue;
      if (!positionsByMarket[mid]) positionsByMarket[mid] = [];
      positionsByMarket[mid].push({
        borrowUsd,
        collateralUsd: Number((pos?.state?.collateralUsd || 0).toFixed(2)),
        healthFactor: pos?.healthFactor ? Number(Number(pos.healthFactor).toFixed(4)) : null,
      });
    }
    for (const mid of Object.keys(positionsByMarket)) {
      positionsByMarket[mid].sort((a, b) => b.borrowUsd - a.borrowUsd);
    }
  } catch {
    positionsByMarket = {};
  }

  const markets = [];

  for (let i = 0; i < CURATED_MORPHO_MARKETS.length; i++) {
    const cfg = CURATED_MORPHO_MARKETS[i];
    const oc = onchainStates[i];
    const gm = gqlMarkets[cfg.id.toLowerCase()];
    const posList = positionsByMarket[cfg.id.toLowerCase()] || [];

    const bonusBps = Number(morphoLiquidationBonusBps(cfg.lltv).toFixed(1));
    const largestBorrowUsd = posList.length > 0 ? posList[0].borrowUsd : oc.borrowUsd;
    const minHealthFactor = posList.reduce((acc, p) => {
      if (p.healthFactor === null) return acc;
      return acc === null ? p.healthFactor : Math.min(acc, p.healthFactor);
    }, null);

    // Oracle vs vault NAV haircut (for sUSDat collateral markets)
    const oracleVsNavPct =
      cfg.collateralKind === "sUSDat" && oc.oraclePriceUsd && sharePriceUsd
        ? Number((((oc.oraclePriceUsd - sharePriceUsd) / sharePriceUsd) * 100).toFixed(2))
        : null;

    let liquidationCheck = null;
    let maxSingleTxClearUsd = null;

    if (cfg.collateralKind === "sUSDat") {
      if (!oc.oracleLive || !oc.oraclePriceRaw) {
        liquidationCheck = {
          route: `Morpho Callback -> Curve sUSDat/USDC${cfg.loanSymbol !== "USDC" ? ` -> ${cfg.loanSymbol}` : ""}`,
          largestBorrowerDebtUsd: Number(largestBorrowUsd.toFixed(2)),
          seizedShares: null,
          expectedLoanOutUsd: null,
          netLiquidatorProfitUsd: null,
          netLiquidatorMarginBps: null,
          status: "ORACLE_FROZEN",
        };
      } else {
        maxSingleTxClearUsd = await findMaxMarketCurveLiquidationUsd(
          rpc,
          oc.oraclePriceRaw,
          cfg.lltv,
          cfg.loanSymbol,
          blockTag
        );
        const seizedBigInt = calcSeizedSharesBigInt(
          largestBorrowUsd,
          oc.oraclePriceRaw,
          cfg.lltv,
          18
        );
        const q = await quoteSusdatSharesOut(rpc, seizedBigInt, cfg.loanSymbol, blockTag);
        const profitUsd = q.loanOut - largestBorrowUsd;
        const netMarginBps = largestBorrowUsd > 0 ? (profitUsd / largestBorrowUsd) * 10000 : bonusBps;

        liquidationCheck = {
          route: `Morpho Callback -> Curve sUSDat/USDC${cfg.loanSymbol === "USDT" ? " -> 3pool USDT" : cfg.loanSymbol === "AUSD" ? " -> UniV3 AUSD" : ""}`,
          largestBorrowerDebtUsd: Number(largestBorrowUsd.toFixed(2)),
          seizedShares: Number(toFloat(seizedBigInt, 18).toFixed(2)),
          expectedLoanOutUsd: Number(q.loanOut.toFixed(2)),
          netLiquidatorProfitUsd: Number(profitUsd.toFixed(2)),
          netLiquidatorMarginBps: Number(netMarginBps.toFixed(1)),
          maxSingleTxClearUsd,
          status: netMarginBps >= 25 ? "CLEARS_PROFITABLY" : "PARTIAL_OR_BACKSTOP",
        };
      }
    } else if (cfg.collateralKind === "PT-sUSDat" && oc.oracleLive && oc.oraclePriceRaw && largestBorrowUsd > 100) {
      // End-to-end PT-sUSDat -> Pendle AMM -> sUSDat -> Curve -> USDC live exit quote
      try {
        const seizedPtRaw = calcSeizedSharesBigInt(largestBorrowUsd, oc.oraclePriceRaw, cfg.lltv, 6);
        const seizedPtFloat = toFloat(seizedPtRaw, 6);
        const ptQuote = await quotePendlePtSusdatToUsdc(rpc, seizedPtFloat, blockTag);
        const profitUsd = ptQuote.usdcOut - largestBorrowUsd;
        const netMarginBps = (profitUsd / largestBorrowUsd) * 10000;
        liquidationCheck = {
          route: "Pendle AMM (PT->sUSDat) -> Curve sUSDat/USDC",
          largestBorrowerDebtUsd: Number(largestBorrowUsd.toFixed(2)),
          seizedShares: ptQuote.ptIn,
          pendleImpactBps: ptQuote.pendleImpactBps,
          expectedLoanOutUsd: ptQuote.usdcOut,
          netLiquidatorProfitUsd: Number(profitUsd.toFixed(2)),
          netLiquidatorMarginBps: Number(netMarginBps.toFixed(1)),
          status: netMarginBps >= 25 ? "CLEARS_PROFITABLY" : "PARTIAL_OR_BACKSTOP",
        };
      } catch {
        liquidationCheck = null;
      }
    }

    markets.push({
      marketId: cfg.id,
      label: cfg.label,
      collateralKind: cfg.collateralKind,
      loanSymbol: cfg.loanSymbol,
      collateralSymbol: cfg.collateralSymbol,
      oracleAddress: cfg.oracleAddress,
      oracleLive: oc.oracleLive,
      oracleError: oc.oracleError,
      oraclePriceUsd: oc.oraclePriceUsd !== null ? Number(oc.oraclePriceUsd.toFixed(6)) : null,
      oracleVsNavPct,
      lltvPct: Number((cfg.lltv * 100).toFixed(1)),
      liquidationBonusBps: bonusBps,
      supplyUsd: Number(oc.supplyUsd.toFixed(2)),
      borrowUsd: Number(oc.borrowUsd.toFixed(2)),
      idleLiquidityUsd: Number(oc.idleUsd.toFixed(2)),
      utilizationPct: Number(oc.utilPct.toFixed(2)),
      supplyApyPct:
        restRates[cfg.id.toLowerCase()]?.supplyApyPct ??
        (gm?.state?.supplyApy !== undefined ? Number((gm.state.supplyApy * 100).toFixed(2)) : null),
      borrowApyPct:
        restRates[cfg.id.toLowerCase()]?.borrowApyPct ??
        (gm?.state?.borrowApy !== undefined ? Number((gm.state.borrowApy * 100).toFixed(2)) : null),
      borrowerCount: posList.length || null,
      largestBorrowerUsd: Number(largestBorrowUsd.toFixed(2)),
      minHealthFactor,
      warnings: gm?.warnings || [],
      maxSingleTxClearUsd,
      liquidationCheck,
    });
  }

  return { markets, apiSource };
}

async function collectPendle() {
  const data = await fetchJson("https://api-v2.pendle.finance/core/v1/1/markets/active");
  const out = [];
  for (const m of data.markets || []) {
    const name = m.name || "";
    if (!/usdat/i.test(name)) continue;
    const d = m.details || {};
    out.push({
      name,
      marketAddress: m.address,
      ptAddress: (m.pt || "").split("-")[1] || m.pt,
      expiry: m.expiry,
      liquidityUsd: Number((d.liquidity || 0).toFixed(2)),
      impliedApyPct: Number(((d.impliedApy || 0) * 100).toFixed(2)),
      underlyingApyPct: d.underlyingApy !== undefined ? Number((d.underlyingApy * 100).toFixed(2)) : null,
      aggregatedApyPct: Number(((d.aggregatedApy || 0) * 100).toFixed(2)),
    });
  }
  return out;
}

export async function collectSnapshot({ write = true } = {}) {
  const rpc = new RpcClient();
  const block = await rpc.callRpc("eth_getBlockByNumber", ["latest", false]);
  const blockNumber = Number(BigInt(block.number));
  const blockTimestamp = Number(BigInt(block.timestamp));
  const blockTag = block.number;

  const [oracle, vault, pendle] = await Promise.all([
    collectOracle(rpc, blockTag, blockTimestamp),
    collectVault(rpc, blockTag),
    collectPendle().catch(() => []),
  ]);

  const [pools, morphoResult] = await Promise.all([
    collectPools(rpc, vault.sharePriceUsd, blockTag),
    collectMorpho(rpc, vault.sharePriceUsd, blockTag),
  ]);

  const morphoMarkets = morphoResult.markets;
  const susdatMorpho = morphoMarkets.filter((m) => m.collateralKind === "sUSDat");
  const ptSusdatMorpho = morphoMarkets.filter((m) => m.collateralKind === "PT-sUSDat");
  const ptUsdatMorpho = morphoMarkets.filter((m) => m.collateralKind === "PT-USDat");

  const usdcMkt = susdatMorpho.find((m) => m.loanSymbol === "USDC");
  const usdtMkt = susdatMorpho.find((m) => m.loanSymbol === "USDT");

  const pendleSusdat = pendle.find((p) => p.name === "sUSDat");
  const ptSusdatMarket = ptSusdatMorpho[0];
  const organicCarrySpreadBps =
    pendleSusdat && ptSusdatMarket && ptSusdatMarket.borrowApyPct !== null
      ? Number(((pendleSusdat.impliedApyPct - ptSusdatMarket.borrowApyPct) * 100).toFixed(0))
      : null;

  const snapshot = {
    meta: {
      generatedAt: new Date().toISOString(),
      chain: "ethereum",
      chainId: 1,
      blockNumber,
      blockTimestamp,
      rpcUsed: rpc.activeRpc,
      morphoDataSource: morphoResult.apiSource,
      disclaimer:
        "Live read-only on-chain snapshot for technical & risk transparency. Executable quotes apply to the sampled block only and are not guaranteed execution commitments.",
    },
    summary: {
      vaultTvlUsd: vault.totalAssetsUsd,
      grossUsdatBalanceUsd: vault.grossUsdatBalanceUsd,
      grossUsdatPct: vault.grossUsdatPct,
      totalMorphoSupplyUsd: Number(
        morphoMarkets.reduce((s, m) => s + m.supplyUsd, 0).toFixed(2)
      ),
      totalMorphoBorrowUsd: Number(
        morphoMarkets.reduce((s, m) => s + m.borrowUsd, 0).toFixed(2)
      ),
      susdatMorphoBorrowUsd: Number(
        susdatMorpho.reduce((s, m) => s + m.borrowUsd, 0).toFixed(2)
      ),
      ptSusdatMorphoBorrowUsd: Number(
        ptSusdatMorpho.reduce((s, m) => s + m.borrowUsd, 0).toFixed(2)
      ),
      ptUsdatMorphoBorrowUsd: Number(
        ptUsdatMorpho.reduce((s, m) => s + m.borrowUsd, 0).toFixed(2)
      ),
      maxCurveClearUsdcMarketUsd: usdcMkt?.maxSingleTxClearUsd ?? null,
      maxCurveClearUsdtMarketUsd: usdtMkt?.maxSingleTxClearUsd ?? null,
      organicCarrySpreadBps,
      pendleSusdatImpliedApyPct: pendleSusdat?.impliedApyPct ?? null,
    },
    oracle,
    vault,
    pools,
    morphoMarkets,
    pendleMarkets: pendle,
  };

  if (write) {
    await fs.mkdir(path.dirname(OUT_PATH), { recursive: true });
    await fs.writeFile(OUT_PATH, JSON.stringify(snapshot, null, 2) + "\n", "utf8");
  }

  return snapshot;
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const snap = await collectSnapshot({ write: true });
  console.log(
    JSON.stringify(
      {
        block: snap.meta.blockNumber,
        oracle: `${snap.oracle.statusText} (${snap.oracle.deviationBps}/${snap.oracle.deviationLimitBps} bps)`,
        vaultTvlUsd: snap.vault.totalAssetsUsd,
        grossUsdatBalanceUsd: snap.vault.grossUsdatBalanceUsd,
        fluidDex49: snap.pools.fluidDex49,
        markets: snap.morphoMarkets.map((m) => ({
          label: m.label,
          oraclePriceUsd: m.oraclePriceUsd,
          oracleVsNavPct: m.oracleVsNavPct,
          largestBorrowerUsd: m.largestBorrowerUsd,
          maxSingleTxClearUsd: m.maxSingleTxClearUsd,
          netMarginBps: m.liquidationCheck?.netLiquidatorMarginBps ?? null,
          status: m.liquidationCheck?.status ?? "N/A",
        })),
      },
      null,
      2
    )
  );
}
