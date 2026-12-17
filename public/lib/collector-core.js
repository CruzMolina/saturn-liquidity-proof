// Pure standard Web JS telemetry collector for Saturn (USDat / sUSDat).
// Runs identically in Node 20+, modern browsers (GitHub Pages live refresh), and Cloudflare Workers.
import {
  RpcClient,
  SELECTORS,
  MULTICALL3,
  computeAdaptiveCurveIrm,
  encodeMulticall3Aggregate3,
  decodeMulticall3Aggregate3,
  calcOnchainHf,
  padUint,
  padInt,
  padAddress,
  padBytes32,
  decodeUint,
  decodeInt,
  decodeBool,
  decodeAddress,
  toFloat,
} from "./abi.js";

export const ADDRESSES = {
  MORPHO: "0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb",
  USDC: "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48",
  USDT: "0xdAC17F958D2ee523a2206206994597C13D831ec7",
  AUSD: "0x00000000eFE302BEAA2b3e6e1b18d08D69a9012a",
  USDAT: "0x23238f20b894f29041f48D88eE91131C395Aaa71",
  SUSDAT: "0xD166337499E176bbC38a1FBd113Ab144e5bd2Df7",
  PT_SUSDAT_14JAN2027: "0x0b985C624Bb2949432cce77cfD246F01390A0517",
  PENDLE_SUSDAT_MARKET: "0xb6fe0f0811931a38aa97534bac3c147437223e38",
  PT_USDAT_14JAN2027: "0xba96292eE7673E3b546cC90dB6d97111Cd9A314F",
  PENDLE_USDAT_MARKET: "0x4ccf6deb3d1895373f604b418ff55d8adae8b846",
  WITHDRAWAL_QUEUE: "0x4Bc9FEC04F0F95e9b42a3EF18F3C96fB57923D2e",
  STRCON_ORACLE: "0x8201ff053Bb7C96c10Fb9611934C14142B2702dE",
  CURVE_SUSDAT_USDC: "0x04710a7B238386Da58EfAd8b65E150e5E17AA522",
  CURVE_USDAT_USDC: "0xF4d0CF32908b2C7f1021339c43Df0F77f06896d7",
  CURVE_3POOL: "0xbEbc44782C7dB0a1A60Cb6fe97d0b483032FF1C7",
  UNISWAP_QUOTER_V2: "0x61fFE014bA17989E743c5F6cB21bF9697530B21e",
  FLUID_DEX_49: "0xD16E6359A0CA951907E378a9eD88B08B0BC9034a",
  FLUID_SL_49: "0xdCffb1b3a1841678F1c9DE81C4C298B238bDDCeD",
  FLUID_SL_RESOLVER: "0x3E69A3Af4305b65598b228d3da70786Bd9cfeB0e",
  PYUSDX: "0xeBDB0942cE16386Ab90718C7BD10C91CDb66b14d",
  USDAT_FACILITY: "0x0bC305e7e13113cAEd3f5486849e9518a1cC4173",
  STRCON_MODULE: "0x3C0f0b502aa7C2ed85620f7f52B8eFb8049b1ECf",
  STRC_MIRROR: "0xa2Cf4B9410cEbcDCeb3cFf772aC0219F6D1105C9",
  PT_SUSDAT_YT: "0xC38901aA77112EFC519A1F8BD501eB2F68055689",
  PT_SUSDAT_PENDLE_FEED: "0x4B5cDfA62998d3347FEBA8374A24D6eaf99BB61E",
  PENDLE_ROUTER_STATIC: "0x263833d47eA3fA4a30f269323aba6a107f9eB14C",
};

export const CURATED_MORPHO_MARKETS = [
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
    primary: true,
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
    primary: true,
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
    primary: false,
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
    pendleMarket: ADDRESSES.PENDLE_SUSDAT_MARKET,
    ptAddress: ADDRESSES.PT_SUSDAT_14JAN2027,
    ptExpiry: "2027-01-14T00:00:00.000Z",
    primary: true,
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
    pendleMarket: ADDRESSES.PENDLE_USDAT_MARKET,
    ptAddress: ADDRESSES.PT_USDAT_14JAN2027,
    ptExpiry: "2027-01-14T00:00:00.000Z",
    primary: true,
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
    pendleMarket: ADDRESSES.PENDLE_USDAT_MARKET,
    ptAddress: ADDRESSES.PT_USDAT_14JAN2027,
    ptExpiry: "2027-01-14T00:00:00.000Z",
    primary: true,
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

const IS_BROWSER = typeof window !== "undefined" && typeof document !== "undefined";

async function fetchJson(url, options = {}) {
  const method = (options.method || "GET").toUpperCase();
  const headers = { ...(options.headers || {}) };
  if (method !== "GET" && method !== "HEAD" && !headers["Content-Type"]) {
    headers["Content-Type"] = "application/json";
  }
  if (!IS_BROWSER && !headers["User-Agent"]) {
    headers["User-Agent"] = "saturn-liquidity-proof/0.4";
  }
  const fetchOpts = {
    ...options,
    signal: AbortSignal.timeout(15000),
  };
  if (Object.keys(headers).length > 0) {
    fetchOpts.headers = headers;
  }
  const res = await fetch(url, fetchOpts);
  if (!res.ok) throw new Error(`HTTP ${res.status} from ${url}`);
  return res.json();
}

export async function collectOracle(rpc, blockTag, blockTimestamp) {
  const o = ADDRESSES.STRCON_ORACLE;
  const [devRes, staleRes, minRes, maxRes, primAddrRes, refAddrRes, priceRes] =
    await rpc.multicall(
      [
        { target: o, callData: SELECTORS.deviationBps },
        { target: o, callData: SELECTORS.maxApiStaleness },
        { target: o, callData: SELECTORS.minPrice },
        { target: o, callData: SELECTORS.maxPrice },
        { target: o, callData: SELECTORS.primaryFeed },
        { target: o, callData: SELECTORS.referenceFeed },
        { target: o, callData: SELECTORS.getPrice },
      ],
      blockTag
    );

  if (!devRes.ok || !staleRes.ok || !minRes.ok || !maxRes.ok || !primAddrRes.ok || !refAddrRes.ok) {
    throw new Error("STRConPriceOracle metadata multicall failed");
  }

  const primaryFeed = decodeAddress(primAddrRes.result);
  const referenceFeed = decodeAddress(refAddrRes.result);

  const [primRoundRes, refRoundRes] = await rpc.multicall(
    [
      { target: primaryFeed, callData: SELECTORS.latestRoundData },
      { target: referenceFeed, callData: SELECTORS.latestRoundData },
    ],
    blockTag
  );
  if (!primRoundRes.ok || !refRoundRes.ok) {
    throw new Error("STRConPriceOracle feed latestRoundData failed");
  }
  const primRoundHex = primRoundRes.result;
  const refRoundHex = refRoundRes.result;

  const primaryPrice = toFloat(decodeInt(primRoundHex, 1), 8);
  const primaryUpdatedAt = Number(decodeUint(primRoundHex, 3));
  const referencePrice = toFloat(decodeInt(refRoundHex, 1), 8);
  const referenceUpdatedAt = Number(decodeUint(refRoundHex, 3));

  const deviationLimitBps = Number(decodeUint(devRes.result));
  const maxApiStalenessSec = Number(decodeUint(staleRes.result));
  const minPrice = toFloat(decodeUint(minRes.result), 8);
  const maxPrice = toFloat(decodeUint(maxRes.result), 8);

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

async function collectVault(rpc, blockTag, blockTimestamp, fallbackNavUsd = null) {
  const v = ADDRESSES.SUSDAT;
  const q = ADDRESSES.WITHDRAWAL_QUEUE;

  const [
    totalAssetsRes,
    totalSupplyRes,
    sharePriceRes,
    previewRedeemRes,
    usdatBalRes,
    modeRes,
    vaultPausedRes,
    depFeeRes,
    redFeeRes,
    baseRedFeeRes,
    elevDepFeeRes,
    elevRedFeeRes,
    queuePausedRes,
    queueUnclaimedUsdatRes,
    queuePendingSharesRes,
    queueNftCountHex,
    strconRecognizedRes,
    mirrorRetiredRes,
    usdatSupplyRes,
    pyusdxInUsdatRes,
    usdatWhitelistRes,
  ] = await rpc.multicall(
    [
      { target: v, callData: SELECTORS.totalAssets },
      { target: v, callData: SELECTORS.totalSupply },
      { target: v, callData: SELECTORS.convertToAssets + padUint(10n ** 18n) },
      { target: v, callData: SELECTORS.previewRedeem + padUint(10n ** 18n) },
      { target: v, callData: SELECTORS.usdatBalance },
      { target: v, callData: SELECTORS.marketMode },
      { target: v, callData: SELECTORS.paused },
      { target: v, callData: SELECTORS.depositFeeBps },
      { target: v, callData: SELECTORS.redemptionFeeBps },
      { target: v, callData: SELECTORS.baseRedemptionFeeBps },
      { target: v, callData: SELECTORS.elevatedDepositFeeBps },
      { target: v, callData: SELECTORS.elevatedRedemptionFeeBps },
      { target: q, callData: SELECTORS.paused },
      { target: ADDRESSES.USDAT, callData: SELECTORS.balanceOf + padAddress(q) },
      { target: v, callData: SELECTORS.balanceOf + padAddress(q) },
      { target: q, callData: SELECTORS.totalSupply },
      { target: ADDRESSES.STRCON_MODULE, callData: SELECTORS.recognizedValue },
      { target: ADDRESSES.STRC_MIRROR, callData: SELECTORS.retired },
      { target: ADDRESSES.USDAT, callData: SELECTORS.totalSupply },
      { target: ADDRESSES.PYUSDX, callData: SELECTORS.balanceOf + padAddress(ADDRESSES.USDAT) },
      { target: ADDRESSES.USDAT, callData: SELECTORS.isWhitelistEnabled },
    ],
    blockTag
  );

  if (
    !totalSupplyRes.ok ||
    !usdatBalRes.ok ||
    !modeRes.ok ||
    !vaultPausedRes.ok ||
    !depFeeRes.ok ||
    !redFeeRes.ok ||
    !queuePausedRes.ok ||
    !queueUnclaimedUsdatRes.ok ||
    !queuePendingSharesRes.ok ||
    !usdatSupplyRes.ok ||
    !pyusdxInUsdatRes.ok ||
    !usdatWhitelistRes.ok
  ) {
    throw new Error("StakedUSDat vault state multicall failed");
  }

  const totalSupplyHex = totalSupplyRes.result;
  const usdatBalHex = usdatBalRes.result;
  const modeHex = modeRes.result;
  const vaultPausedHex = vaultPausedRes.result;
  const depFeeHex = depFeeRes.result;
  const redFeeHex = redFeeRes.result;
  const queuePausedHex = queuePausedRes.result;
  const queueUnclaimedUsdatHex = queueUnclaimedUsdatRes.result;
  const queuePendingSharesHex = queuePendingSharesRes.result;
  const usdatSupplyHex = usdatSupplyRes.result;
  const pyusdxInUsdatHex = pyusdxInUsdatRes.result;
  const usdatWhitelistHex = usdatWhitelistRes.result;

  const totalAssetsUsd = totalAssetsRes.ok ? toFloat(decodeUint(totalAssetsRes.result), 6) : null;
  const totalSupplyShares = toFloat(decodeUint(totalSupplyHex), 18);
  const sharePriceUsd = sharePriceRes.ok ? toFloat(decodeUint(sharePriceRes.result), 6) : null;
  const previewRedeemRaw = previewRedeemRes.ok ? decodeUint(previewRedeemRes.result) : null;
  const grossUsdatBalanceUsd = toFloat(decodeUint(usdatBalHex), 6);
  const marketModeNum = Number(decodeUint(modeHex));
  const redemptionFeeBps = Number(decodeUint(redFeeHex));
  const baseRedemptionFeeBps = baseRedFeeRes.ok ? Number(decodeUint(baseRedFeeRes.result)) : 10;
  const elevatedDepositFeeBps = elevDepFeeRes.ok ? Number(decodeUint(elevDepFeeRes.result)) : null;
  const elevatedRedemptionFeeBps = elevRedFeeRes.ok ? Number(decodeUint(elevRedFeeRes.result)) : null;

  const processedUnclaimedUsdatUsd = toFloat(decodeUint(queueUnclaimedUsdatHex), 6);
  const pendingQueueShares = toFloat(decodeUint(queuePendingSharesHex), 18);

  // Per StakedUSDat.redeemQueuedShares(): processed claims are already deducted from usdatBalance
  // and transferred to WithdrawalQueueERC721. Pending unprocessed shares settle during US regular hours
  // at baseRedemptionFeeBps (not off-hours elevatedRedemptionFeeBps), so size vault cash encumbrance at base fee.
  const navForQueue = sharePriceUsd ?? (typeof fallbackNavUsd === "number" && fallbackNavUsd > 0 ? fallbackNavUsd : null) ?? 1.0;
  const pendingQueueNetUsdatUsd = pendingQueueShares * navForQueue * (1 - baseRedemptionFeeBps / 10000);
  const netUnencumberedUsdatUsd = Math.max(0, grossUsdatBalanceUsd - pendingQueueNetUsdatUsd);

  // Classify active WithdrawalQueueERC721 NFTs into executable-now vs user minSharePrice limit-blocked (via Multicall3)
  let queueAudit = null;
  if (queueNftCountHex.ok && previewRedeemRaw !== null) {
    try {
      const nftCount = Number(decodeUint(queueNftCountHex.result));
      if (nftCount > 0 && nftCount <= 400) {
        const idxCalls = [];
        for (let i = 0; i < nftCount; i++) {
          idxCalls.push({ target: q, callData: SELECTORS.tokenByIndex + padUint(i) });
        }
        const tidRes = await rpc.multicall(idxCalls, blockTag);
        const tokenIds = tidRes.filter((r) => r.ok).map((r) => decodeUint(r.result));

        let execCount = 0;
        let execShares = 0;
        let execOver24hCount = 0;
        let oldestExecAgeHrs = null;
        let limitBlockedCount = 0;
        let limitBlockedShares = 0;
        let inProgressCount = 0;
        let inProgressUsdat = 0;
        let processedCount = 0;

        const reqRes = await rpc.multicall(
          tokenIds.map((tid) => ({ target: q, callData: SELECTORS.requests + padUint(tid) })),
          blockTag
        );
        for (const r of reqRes) {
          if (!r.ok) continue;
          const hex = r.result;
          const shares = toFloat(decodeUint(hex, 0), 18);
          const usdatOwed = toFloat(decodeUint(hex, 1), 6);
          const reqTimestamp = Number(decodeUint(hex, 2));
          const minSharePrice = decodeUint(hex, 3);
          const status = Number(decodeUint(hex, 4));
          if (status === 1) {
            if (minSharePrice > previewRedeemRaw) {
              limitBlockedCount++;
              limitBlockedShares += shares;
            } else {
              execCount++;
              execShares += shares;
              if (reqTimestamp > 0 && blockTimestamp >= reqTimestamp) {
                const ageHrs = (blockTimestamp - reqTimestamp) / 3600;
                if (oldestExecAgeHrs === null || ageHrs > oldestExecAgeHrs) oldestExecAgeHrs = ageHrs;
                if (ageHrs >= 24) execOver24hCount++;
              }
            }
          } else if (status === 2) {
            inProgressCount++;
            inProgressUsdat += usdatOwed > 0 ? usdatOwed : shares * toFloat(previewRedeemRaw, 6);
          } else if (status === 3) {
            processedCount++;
          }
        }
        const netShareUsd = toFloat(previewRedeemRaw, 6);
        queueAudit = {
          activeNfts: nftCount,
          executablePendingCount: execCount,
          executablePendingUsdatUsd: Number((execShares * netShareUsd).toFixed(2)),
          oldestExecutableAgeHours: oldestExecAgeHrs !== null ? Number(oldestExecAgeHrs.toFixed(1)) : null,
          executableOver24hCount: execOver24hCount,
          limitBlockedPendingCount: limitBlockedCount,
          limitBlockedPendingUsdatUsd: Number((limitBlockedShares * netShareUsd).toFixed(2)),
          inProgressCount,
          inProgressUsdatUsd: Number(inProgressUsdat.toFixed(2)),
          processedUnclaimedCount: processedCount,
          liveNetRedeemSharePriceUsd: Number(netShareUsd.toFixed(6)),
        };
      }
    } catch {
      queueAudit = null;
    }
  }

  const strconRecognizedUsd = strconRecognizedRes.ok
    ? Number(toFloat(decodeUint(strconRecognizedRes.result), 6).toFixed(2))
    : null;
  const mirrorRetired = mirrorRetiredRes.ok ? decodeBool(mirrorRetiredRes.result) : null;
  const usdatSupplyUsd = Number(toFloat(decodeUint(usdatSupplyHex), 6).toFixed(2));
  const pyusdxBackingUsd = Number(toFloat(decodeUint(pyusdxInUsdatHex), 6).toFixed(2));

  return {
    address: v,
    withdrawalQueue: q,
    totalAssetsUsd,
    totalSupplyShares,
    sharePriceUsd,
    strconRecognizedUsd,
    strconPct:
      strconRecognizedUsd !== null && totalAssetsUsd && totalAssetsUsd > 0
        ? Number(((strconRecognizedUsd / totalAssetsUsd) * 100).toFixed(2))
        : null,
    strcMirrorRetired: mirrorRetired,
    grossUsdatBalanceUsd: Number(grossUsdatBalanceUsd.toFixed(2)),
    grossUsdatPct:
      totalAssetsUsd && totalAssetsUsd > 0
        ? Number(((grossUsdatBalanceUsd / totalAssetsUsd) * 100).toFixed(2))
        : null,
    pendingQueueShares: Number(pendingQueueShares.toFixed(2)),
    pendingQueueEstUsdatUsd: Number(pendingQueueNetUsdatUsd.toFixed(2)),
    processedUnclaimedUsdatUsd: Number(processedUnclaimedUsdatUsd.toFixed(2)),
    netUnencumberedUsdatUsd: Number(netUnencumberedUsdatUsd.toFixed(2)),
    netUnencumberedPct:
      totalAssetsUsd && totalAssetsUsd > 0
        ? Number(((netUnencumberedUsdatUsd / totalAssetsUsd) * 100).toFixed(2))
        : null,
    queueAudit,
    usdatBacking: {
      address: ADDRESSES.USDAT,
      pyusdxAddress: ADDRESSES.PYUSDX,
      facilityAddress: ADDRESSES.USDAT_FACILITY,
      usdatSupplyUsd,
      pyusdxBalanceUsd: pyusdxBackingUsd,
      backingRatioPct:
        usdatSupplyUsd > 0 ? Number(((pyusdxBackingUsd / usdatSupplyUsd) * 100).toFixed(4)) : null,
      whitelistEnabled: decodeBool(usdatWhitelistHex),
    },
    marketMode: MARKET_MODE_NAMES[marketModeNum] || `Mode(${marketModeNum})`,
    marketModeCode: marketModeNum,
    vaultPaused: decodeBool(vaultPausedHex),
    queuePaused: decodeBool(queuePausedHex),
    depositFeeBps: Number(decodeUint(depFeeHex)),
    redemptionFeeBps,
    baseRedemptionFeeBps,
    elevatedDepositFeeBps,
    elevatedRedemptionFeeBps,
  };
}

// Quote exact sUSDat shares -> USDC via Curve CryptoPool, optionally hopping to USDT (3pool) or AUSD (UniV3 QuoterV2).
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

// Quote exact USDat (6 dec) -> USDC via Curve StableSwapNG, optionally hopping to USDT via Curve 3pool.
async function quoteUsdatRawOut(rpc, usdatRaw, loanSymbol, blockTag) {
  if (usdatRaw <= 0n) return { ok: true, usdcOut: 0, loanOut: 0 };
  const curveRes = await rpc.tryEthCall(
    ADDRESSES.CURVE_USDAT_USDC,
    SELECTORS.getDyInt + padInt(1) + padInt(0) + padUint(usdatRaw),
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
  return { ok: true, usdcOut, loanOut: usdcOut };
}

function calcSeizedBaseUnits(debtUsd, oraclePriceRaw, lltvFloat) {
  const debtRaw = BigInt(Math.round(debtUsd * 1e6));
  const lifWad = BigInt(Math.round(morphoLif(lltvFloat) * 1e18));
  const num = debtRaw * lifWad * 10n ** 18n;
  return (num + oraclePriceRaw - 1n) / oraclePriceRaw;
}

async function findMaxSusdatCurveLiquidationUsd(rpc, oraclePriceRaw, lltvFloat, loanSymbol, blockTag) {
  let lo = 1000;
  let hi = 1_500_000;
  let best = 0;
  for (let i = 0; i < 12; i++) {
    const mid = Math.floor((lo + hi) / 2);
    const seized = calcSeizedBaseUnits(mid, oraclePriceRaw, lltvFloat);
    const q = await quoteSusdatSharesOut(rpc, seized, loanSymbol, blockTag);
    if (q.ok && q.loanOut >= mid * 1.0025) {
      best = mid;
      lo = mid + 1;
    } else {
      hi = mid - 1;
    }
  }
  return best;
}

async function findOptimalSusdatProfitChunkUsd(rpc, oraclePriceRaw, lltvFloat, loanSymbol, maxClearUsd, blockTag) {
  if (!maxClearUsd || maxClearUsd < 2000) return { optimalChunkUsd: maxClearUsd || 0, maxProfitUsd: 0 };
  let a = 1000;
  let b = maxClearUsd;
  const evalProfit = async (usd) => {
    const seized = calcSeizedBaseUnits(usd, oraclePriceRaw, lltvFloat);
    const q = await quoteSusdatSharesOut(rpc, seized, loanSymbol, blockTag);
    return q.ok ? q.loanOut - usd : -1e9;
  };
  let bestUsd = Math.round(maxClearUsd * 0.5);
  let bestProfit = await evalProfit(bestUsd);
  for (let i = 0; i < 6; i++) {
    const m1 = Math.round(a + (b - a) / 3);
    const m2 = Math.round(b - (b - a) / 3);
    const [p1, p2] = await Promise.all([evalProfit(m1), evalProfit(m2)]);
    if (p1 > bestProfit) { bestProfit = p1; bestUsd = m1; }
    if (p2 > bestProfit) { bestProfit = p2; bestUsd = m2; }
    if (p1 < p2) a = m1;
    else b = m2;
  }
  return {
    optimalChunkUsd: bestUsd,
    maxProfitUsd: Number(Math.max(0, bestProfit).toFixed(2)),
  };
}

// Pure on-chain Pendle AMM quote via PendleRouterStatic (100% AMM-only — exact match with SaturnMorphoLiquidator emptyLimit!)
async function quotePendleAmmExitRaw(rpc, cfg, ptRawBigInt, blockTag) {
  const tokenOut = cfg.collateralKind === "PT-sUSDat" ? ADDRESSES.SUSDAT : ADDRESSES.USDAT;
  const calldata =
    SELECTORS.swapExactPtForTokenStatic +
    padAddress(cfg.pendleMarket) +
    padUint(ptRawBigInt) +
    padAddress(tokenOut);
  const res = await rpc.tryEthCall(ADDRESSES.PENDLE_ROUTER_STATIC, calldata, blockTag);
  if (!res.ok) return { ok: false, underOutRaw: 0n, error: res.error };
  return { ok: true, underOutRaw: decodeUint(res.result, 0), error: null };
}

async function quotePendleAmmEntryRaw(rpc, cfg, tokenInRawBigInt, blockTag) {
  const tokenIn = cfg.collateralKind === "PT-sUSDat" ? ADDRESSES.SUSDAT : ADDRESSES.USDAT;
  const calldata =
    SELECTORS.swapExactTokenForPtStatic +
    padAddress(cfg.pendleMarket) +
    padAddress(tokenIn) +
    padUint(tokenInRawBigInt);
  const res = await rpc.tryEthCall(ADDRESSES.PENDLE_ROUTER_STATIC, calldata, blockTag);
  if (!res.ok) return { ok: false, ptOutRaw: 0n, error: res.error };
  return { ok: true, ptOutRaw: decodeUint(res.result, 0), error: null };
}

// End-to-end pure on-chain AMM Pendle PT -> underlying (sUSDat or USDat) -> Curve -> loanToken quote
async function quotePtEndToEnd(rpc, cfg, ptRawBigInt, blockTag, spotRefOutPerPt = null) {
  const amm = await quotePendleAmmExitRaw(rpc, cfg, ptRawBigInt, blockTag);
  if (!amm.ok || amm.underOutRaw === 0n) {
    return { ok: false, pendleImpactBps: null, loanOutUsd: 0, error: amm.error || "Pendle AMM revert" };
  }
  const underDec = cfg.collateralKind === "PT-sUSDat" ? 18 : 6;
  const ptFloat = toFloat(ptRawBigInt, 6);
  const underFloat = toFloat(amm.underOutRaw, underDec);
  const actualRate = ptFloat > 0 ? underFloat / ptFloat : 0;
  let pendleImpactBps = 0;
  if (spotRefOutPerPt && spotRefOutPerPt > 0 && actualRate > 0) {
    pendleImpactBps = Math.max(0, ((spotRefOutPerPt - actualRate) / spotRefOutPerPt) * 10000);
  }

  const curveLeg =
    cfg.collateralKind === "PT-sUSDat"
      ? await quoteSusdatSharesOut(rpc, amm.underOutRaw, cfg.loanSymbol, blockTag)
      : await quoteUsdatRawOut(rpc, amm.underOutRaw, cfg.loanSymbol, blockTag);

  return {
    ok: curveLeg.ok,
    pendleImpactBps: Number(pendleImpactBps.toFixed(1)),
    loanOutUsd: Number((curveLeg.loanOut || 0).toFixed(2)),
    error: curveLeg.ok ? null : curveLeg.error,
  };
}

async function getPendleSpotExitRate(rpc, cfg, blockTag) {
  const refPt = 1_000n * 10n ** 6n;
  const q = await quotePendleAmmExitRaw(rpc, cfg, refPt, blockTag);
  if (!q.ok || q.underOutRaw === 0n) return null;
  const underDec = cfg.collateralKind === "PT-sUSDat" ? 18 : 6;
  return toFloat(q.underOutRaw, underDec) / 1000;
}

async function collectPendleEntryQuotes(rpc, cfg, sharePriceUsd, blockTag) {
  const underDec = cfg.collateralKind === "PT-sUSDat" ? 18 : 6;
  const unitUsd = cfg.collateralKind === "PT-sUSDat" ? (sharePriceUsd || 1.0) : 1.0;
  const refRaw = BigInt(Math.round((1_000 / unitUsd) * 10 ** (underDec === 18 ? 6 : 6))) * (underDec === 18 ? 10n ** 12n : 1n);
  const refQ = await quotePendleAmmEntryRaw(rpc, cfg, refRaw, blockTag);
  if (!refQ.ok || refQ.ptOutRaw === 0n) return [];
  const refPtPerUsd = toFloat(refQ.ptOutRaw, 6) / 1000;

  const sizes = [25_000, 50_000, 75_000, 100_000, 150_000, 200_000, 250_000];
  const quotes = (
    await Promise.all(
      sizes.map(async (sz) => {
        const inRaw = BigInt(Math.round((sz / unitUsd) * 1e6)) * (underDec === 18 ? 10n ** 12n : 1n);
        const q = await quotePendleAmmEntryRaw(rpc, cfg, inRaw, blockTag);
        if (!q.ok || q.ptOutRaw === 0n) return null;
        const ptPerUsd = toFloat(q.ptOutRaw, 6) / sz;
        const impactBps = Math.max(0, ((refPtPerUsd - ptPerUsd) / refPtPerUsd) * 10000);
        return { notionalUsd: sz, slippageBps: Number(impactBps.toFixed(1)) };
      })
    )
  ).filter(Boolean);

  // If the highest probed grid point failed (e.g. $50k passed, $75k/$100k hit MarketProportionTooHigh),
  // binary-search the exact max executable Pendle AMM entry clip between lastPass and firstFail!
  if (quotes.length > 0 && quotes.length < sizes.length) {
    const lastPass = quotes[quotes.length - 1].notionalUsd;
    const firstFail = sizes.find((s) => s > lastPass);
    if (firstFail) {
      let lo = lastPass + 1_000;
      let hi = firstFail - 1_000;
      let bestPoint = null;
      for (let i = 0; i < 6 && lo <= hi; i++) {
        const mid = Math.round((lo + hi) / 2 / 1000) * 1000;
        const inRaw = BigInt(Math.round((mid / unitUsd) * 1e6)) * (underDec === 18 ? 10n ** 12n : 1n);
        const q = await quotePendleAmmEntryRaw(rpc, cfg, inRaw, blockTag);
        if (q.ok && q.ptOutRaw > 0n) {
          const ptPerUsd = toFloat(q.ptOutRaw, 6) / mid;
          const impactBps = Math.max(0, ((refPtPerUsd - ptPerUsd) / refPtPerUsd) * 10000);
          bestPoint = { notionalUsd: mid, slippageBps: Number(impactBps.toFixed(1)) };
          lo = mid + 1_000;
        } else {
          hi = mid - 1_000;
        }
      }
      if (bestPoint && bestPoint.notionalUsd > lastPass) quotes.push(bestPoint);
    }
  }
  return quotes;
}

// 11-step binary search (~$976 precision) for max profitable 1-tx pure-AMM PT liquidation across [$1k, $2M]
async function findMaxPtLiquidationUsd(rpc, cfg, oraclePriceRaw, blockTag, spotRefOutPerPt) {
  let lo = 1_000;
  let hi = 2_000_000;
  let best = 0;
  for (let i = 0; i < 11; i++) {
    const mid = Math.floor((lo + hi) / 2);
    try {
      const seizedPt = calcSeizedBaseUnits(mid, oraclePriceRaw, cfg.lltv);
      const q = await quotePtEndToEnd(rpc, cfg, seizedPt, blockTag, spotRefOutPerPt);
      if (q.ok && q.loanOutUsd >= mid * 1.0025) {
        best = mid;
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    } catch {
      hi = mid - 1;
    }
  }
  return best;
}

async function findOptimalPtLiquidationChunk(rpc, cfg, oraclePriceRaw, maxClearUsd, blockTag, spotRefOutPerPt, spotPtUsd = null) {
  if (!maxClearUsd || maxClearUsd < 10_000) {
    return { optimalChunkUsd: null, maxProfitUsd: null, pendleImpactQuotes: [] };
  }
  const sizes = [0.2, 0.4, 0.6, 0.8, 1.0].map((f) => Math.max(10_000, Math.round(maxClearUsd * f)));
  const results = await Promise.all(
    sizes.map(async (sz) => {
      try {
        const seizedPt = calcSeizedBaseUnits(sz, oraclePriceRaw, cfg.lltv);
        const q = await quotePtEndToEnd(rpc, cfg, seizedPt, blockTag, spotRefOutPerPt);
        const unitPtUsd = spotPtUsd && spotPtUsd > 0 ? spotPtUsd : toFloat(oraclePriceRaw, 36);
        const collatNotionalUsd = Math.round(toFloat(seizedPt, 6) * unitPtUsd);
        return {
          sz,
          collatNotionalUsd: collatNotionalUsd > 0 ? collatNotionalUsd : sz,
          profit: q.ok ? q.loanOutUsd - sz : -Infinity,
          pendleImpactBps: q.pendleImpactBps,
        };
      } catch {
        return { sz, collatNotionalUsd: sz, profit: -Infinity, pendleImpactBps: null };
      }
    })
  );
  let best = { sz: null, profit: -Infinity };
  const pendleImpactQuotes = [];
  for (const r of results) {
    if (r.pendleImpactBps !== null && Number.isFinite(r.pendleImpactBps)) {
      pendleImpactQuotes.push({
        notionalUsd: r.collatNotionalUsd,
        debtNotionalUsd: r.sz,
        slippageBps: r.pendleImpactBps,
      });
    }
    if (r.profit > best.profit) best = r;
  }
  return {
    optimalChunkUsd: best.profit > 0 ? best.sz : null,
    maxProfitUsd: best.profit > 0 ? Number(best.profit.toFixed(2)) : null,
    pendleImpactQuotes,
  };
}

async function collectFluidDex49(rpc, blockTag) {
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

async function resolveNavFallback(rpc, blockTag, fallbackNavUsd = null) {
  if (typeof fallbackNavUsd === "number" && fallbackNavUsd > 0) {
    return { nav: fallbackNavUsd, source: "last-snapshot" };
  }
  const spot = await quoteSusdatSharesOut(rpc, 10n ** 18n, "USDC", blockTag);
  if (spot.ok && spot.usdcOut > 0) return { nav: spot.usdcOut, source: "curve-spot" };
  return { nav: 1.0, source: "fallback" };
}

async function collectPools(rpc, sharePriceUsd, blockTag, fallbackNavUsd = null) {
  const [
    [susBal0Res, susBal1Res, usdBal0Res, usdBal1Res, susUsdcOrcRes, usdt3PoolRes, usdtRev3PoolRes],
    fluidDex49,
  ] = await Promise.all([
    rpc.multicall(
      [
        { target: ADDRESSES.CURVE_SUSDAT_USDC, callData: SELECTORS.balances + padUint(0) },
        { target: ADDRESSES.CURVE_SUSDAT_USDC, callData: SELECTORS.balances + padUint(1) },
        { target: ADDRESSES.CURVE_USDAT_USDC, callData: SELECTORS.balances + padUint(0) },
        { target: ADDRESSES.CURVE_USDAT_USDC, callData: SELECTORS.balances + padUint(1) },
        { target: "0x5228F1C53475EC7a7Be9099B5bC549268016461d", callData: SELECTORS.price },
        { target: ADDRESSES.CURVE_3POOL, callData: SELECTORS.getDyInt + padInt(1) + padInt(2) + padUint(100_000n * 10n ** 6n) },
        { target: ADDRESSES.CURVE_3POOL, callData: SELECTORS.getDyInt + padInt(2) + padInt(1) + padUint(100_000n * 10n ** 6n) },
      ],
      blockTag
    ),
    collectFluidDex49(rpc, blockTag),
  ]);
  if (!susBal0Res.ok || !susBal1Res.ok || !usdBal0Res.ok || !usdBal1Res.ok) {
    throw new Error("Curve pool balances multicall failed");
  }
  const susBal0 = susBal0Res.result;
  const susBal1 = susBal1Res.result;
  const usdBal0 = usdBal0Res.result;
  const usdBal1 = usdBal1Res.result;

  const resolvedNav = sharePriceUsd
    ? { nav: sharePriceUsd, source: "vault-onchain" }
    : await resolveNavFallback(rpc, blockTag, fallbackNavUsd);
  const nav = resolvedNav.nav;
  const liveHaircutRatio =
    susUsdcOrcRes.ok && nav > 0
      ? Math.min(1.0, toFloat(decodeUint(susUsdcOrcRes.result), 24) / nav)
      : 0.945;
  const liveUsdtHopBps = usdt3PoolRes.ok
    ? Math.max(0, ((100_000 - toFloat(decodeUint(usdt3PoolRes.result), 6)) / 100_000) * 10000)
    : 1;
  const liveUsdtToUsdcHopBps = usdtRev3PoolRes.ok
    ? Math.max(0, ((100_000 - toFloat(decodeUint(usdtRev3PoolRes.result), 6)) / 100_000) * 10000)
    : 1;

  const susCurveUsdc = toFloat(decodeUint(susBal0), 6);
  const susCurveShares = toFloat(decodeUint(susBal1), 18);
  const susCurveSusdatUsd = susCurveShares * nav;
  const susCurveTotal = susCurveUsdc + susCurveSusdatUsd;

  const usdatCurveUsdc = toFloat(decodeUint(usdBal0), 6);
  const usdatCurveUsdat = toFloat(decodeUint(usdBal1), 6);

  const susSizes = [10_000, 25_000, 50_000, 100_000, 200_000, 350_000, 500_000, 750_000, 1_000_000];
  const susBuySizes = [10_000, 25_000, 50_000, 100_000, 250_000, 500_000];
  const usdatSizes = [10_000, 25_000, 50_000, 100_000, 200_000, 300_000, 350_000, 500_000];

  // Batch all 32 Curve spot/sell/buy quotes in ONE Multicall3 eth_call (fast & rate-limit safe in browsers)
  const formatSusSell = (usdNotional, res) => {
    if (!res.ok) {
      return {
        notionalUsd: usdNotional,
        sharesIn: Number((usdNotional / nav).toFixed(2)),
        usdcOut: 0,
        slippageBps: 10000,
        clears86LltvAtNav: false,
        clears915LltvAtNav: false,
        error: res.error,
      };
    }
    const usdcOut = toFloat(decodeUint(res.result), 6);
    const slippageBps = ((usdNotional - usdcOut) / usdNotional) * 10000;
    const maxSlip86Bps = (1 - 1 / morphoLif(0.86)) * 10000 - 25 - liveUsdtHopBps;
    const maxSlip915OracleAdjBps = (1 - liveHaircutRatio / morphoLif(0.915)) * 10000 - 25;
    return {
      notionalUsd: usdNotional,
      sharesIn: Number((usdNotional / nav).toFixed(2)),
      usdcOut: Number(usdcOut.toFixed(2)),
      effectivePricePerShare: Number((usdcOut / (usdNotional / nav)).toFixed(6)),
      slippageBps: Number(slippageBps.toFixed(1)),
      clears86LltvAtNav: slippageBps <= maxSlip86Bps,
      clears915LltvAtNav: slippageBps <= maxSlip915OracleAdjBps,
    };
  };

  const quoteCalls = [];
  const susSellAll = [100, ...susSizes];
  for (const sz of susSellAll) {
    const shares = BigInt(Math.round((sz / nav) * 1e6)) * 10n ** 12n;
    quoteCalls.push({
      target: ADDRESSES.CURVE_SUSDAT_USDC,
      callData: SELECTORS.getDyUint + padUint(1) + padUint(0) + padUint(shares),
    });
  }
  for (const sz of susBuySizes) {
    const dx = BigInt(sz) * 10n ** 6n;
    quoteCalls.push({
      target: ADDRESSES.CURVE_SUSDAT_USDC,
      callData: SELECTORS.getDyUint + padUint(0) + padUint(1) + padUint(dx),
    });
  }
  for (const sz of usdatSizes) {
    const dx = BigInt(sz) * 10n ** 6n;
    quoteCalls.push({
      target: ADDRESSES.CURVE_USDAT_USDC,
      callData: SELECTORS.getDyInt + padInt(1) + padInt(0) + padUint(dx),
    });
  }
  for (const sz of usdatSizes) {
    const dx = BigInt(sz) * 10n ** 6n;
    quoteCalls.push({
      target: ADDRESSES.CURVE_USDAT_USDC,
      callData: SELECTORS.getDyInt + padInt(0) + padInt(1) + padUint(dx),
    });
  }

  const quoteResults = await rpc.multicall(quoteCalls, blockTag);
  let qi = 0;
  const susSpotQuote = formatSusSell(susSellAll[0], quoteResults[qi++]);
  const susCurveQuotesRaw = susSizes.map((sz) => formatSusSell(sz, quoteResults[qi++]));
  const susBuyQuotes = susBuySizes.map((sz) => {
    const res = quoteResults[qi++];
    if (!res.ok) return null;
    const sharesOut = toFloat(decodeUint(res.result), 18);
    const navValueUsd = sharesOut * nav;
    const slippageBps = ((sz - navValueUsd) / sz) * 10000;
    return {
      notionalUsd: sz,
      sharesOut: Number(sharesOut.toFixed(2)),
      navValueUsd: Number(navValueUsd.toFixed(2)),
      slippageBps: Number(slippageBps.toFixed(1)),
    };
  });
  const susSpotDiscountBps =
    susSpotQuote && susSpotQuote.usdcOut > 0 ? Number(susSpotQuote.slippageBps.toFixed(1)) : null;
  const susCurveQuotes = susCurveQuotesRaw.map((q) => ({
    ...q,
    marginalImpactBps:
      susSpotDiscountBps !== null && q.usdcOut > 0
        ? Number(Math.max(0, q.slippageBps - susSpotDiscountBps).toFixed(1))
        : null,
  }));

  const usdatCurveQuotes = usdatSizes.map((sz) => {
    const res = quoteResults[qi++];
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
  });
  const usdatBuyQuotes = usdatSizes.map((sz) => {
    const res = quoteResults[qi++];
    if (!res.ok) return null;
    const usdatOut = toFloat(decodeUint(res.result), 6);
    const slippageBps = ((sz - usdatOut) / sz) * 10000;
    return {
      notionalUsd: sz,
      usdatOut: Number(usdatOut.toFixed(2)),
      slippageBps: Number(slippageBps.toFixed(2)),
    };
  });

  return {
    curveSusdatUsdc: {
      address: ADDRESSES.CURVE_SUSDAT_USDC,
      navUsedUsd: Number(nav.toFixed(6)),
      navSource: resolvedNav.source,
      spotDiscountBps: susSpotDiscountBps,
      usdt3PoolHopBps: Number(liveUsdtHopBps.toFixed(2)),
      usdtToUsdc3PoolHopBps: Number(liveUsdtToUsdcHopBps.toFixed(2)),
      usdcBalance: Number(susCurveUsdc.toFixed(2)),
      susdatBalanceShares: Number(susCurveShares.toFixed(2)),
      susdatBalanceUsd: Number(susCurveSusdatUsd.toFixed(2)),
      totalTvlUsd: Number(susCurveTotal.toFixed(2)),
      usdcSharePct: susCurveTotal > 0 ? Number(((susCurveUsdc / susCurveTotal) * 100).toFixed(1)) : 0,
      quotes: susCurveQuotes,
      buyQuotes: susBuyQuotes.filter(Boolean),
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
      buyQuotes: usdatBuyQuotes.filter(Boolean),
    },
    fluidDex49,
  };
}

async function collectMorpho(rpc, sharePriceUsd, blockTag, blockTimestamp, oracle = null) {
  const ids = CURATED_MORPHO_MARKETS.map((m) => m.id);

  // 1. Authoritative on-chain reads via single Multicall3: IMorpho.market(id) + IMorphoOracle.price() + AdaptiveCurveIRM.rateAtTarget(id)
  const ADAPTIVE_CURVE_IRM = "0x870aC11D48B15DB9a138Cf899d20F13F79Ba00BC";
  const SUSDAT_USDC_CONSTANT_ORACLE = "0x5228f1c53475ec7a7be9099b5bc549268016461d";
  const morphoStateCalls = [];
  for (const cfg of CURATED_MORPHO_MARKETS) {
    morphoStateCalls.push(
      { target: ADDRESSES.MORPHO, callData: SELECTORS.market + padBytes32(cfg.id) },
      { target: cfg.oracleAddress, callData: SELECTORS.price },
      { target: ADAPTIVE_CURVE_IRM, callData: SELECTORS.rateAtTarget + padBytes32(cfg.id) }
    );
  }
  const morphoStateRes = await rpc.multicall(morphoStateCalls, blockTag);
  const onchainStates = CURATED_MORPHO_MARKETS.map((cfg, i) => {
    const mktRes = morphoStateRes[i * 3];
    const oracleRes = morphoStateRes[i * 3 + 1];
    const rateRes = morphoStateRes[i * 3 + 2];
    if (!mktRes.ok) throw new Error(`IMorpho.market failed for ${cfg.label}`);
    const mktHex = mktRes.result;
    const supplyRaw = decodeUint(mktHex, 0);
    const borrowRaw = decodeUint(mktHex, 2);
    const borrowSharesRaw = decodeUint(mktHex, 3);
    const lastUpdate = Number(decodeUint(mktHex, 4));
    const feeWad = Number(decodeUint(mktHex, 5)) / 1e18;
    const onchainRateAtTarget = rateRes.ok ? Number(decodeUint(rateRes.result)) / 1e18 : null;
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
      borrowRaw,
      borrowSharesRaw,
      priceDecimals,
      idleUsd,
      utilPct,
      lastUpdate,
      feeWad,
      onchainRateAtTarget,
      oracleLive: oracleRes.ok,
      oracleError: oracleRes.ok ? null : oracleRes.error,
      oraclePriceRaw,
      oraclePriceUsd,
    };
  });

  // 2. Authoritative on-chain AdaptiveCurveIRM accrual & APYs (fallback to Morpho REST /state only if rateAtTarget missing)
  let restRates = {};
  let usedRestFallback = false;
  let apiSource = "onchain";
  await Promise.all(
    CURATED_MORPHO_MARKETS.map(async (cfg, idx) => {
      try {
        const st = onchainStates[idx];
        let rateAtTarget = st.onchainRateAtTarget;
        let fee = st.feeWad || 0;
        if (!rateAtTarget) {
          const r = await fetchJson(`https://api.morpho.org/v0/blue/markets/1:${cfg.id}/state`);
          const d = r?.data;
          if (!d?.rate_at_target_per_second_wad) return;
          rateAtTarget = Number(d.rate_at_target_per_second_wad) / 1e18;
          fee = Number(d.fee_wad || "0") / 1e18;
          usedRestFallback = true;
        }
        const uRaw = st.utilPct / 100;
        const elapsed = blockTimestamp > st.lastUpdate ? blockTimestamp - st.lastUpdate : 0;
        const irm = computeAdaptiveCurveIrm({ util: uRaw, elapsed, rateAtTargetPerSec: rateAtTarget });
        if (elapsed > 0 && st.borrowUsd > 0 && Number.isFinite(irm.avgBorrowRatePerSec) && irm.avgBorrowRatePerSec > 0) {
          const growthFactor = Math.exp(irm.avgBorrowRatePerSec * elapsed);
          const interestUsd = st.borrowUsd * (growthFactor - 1);
          if (Number.isFinite(interestUsd) && interestUsd > 0) {
            st.borrowUsd += interestUsd;
            st.supplyUsd += interestUsd;
            st.idleUsd = Math.max(0, st.supplyUsd - st.borrowUsd);
            st.utilPct = st.supplyUsd > 0 ? (st.borrowUsd / st.supplyUsd) * 100 : 0;
            const gScale = 1_000_000_000_000n;
            const gScaled = BigInt(Math.ceil(growthFactor * 1e12));
            const accruedRaw = (st.borrowRaw * gScaled + gScale - 1n) / gScale;
            if (accruedRaw > st.borrowRaw) st.borrowRaw = accruedRaw;
          }
        }
        const u = st.utilPct / 100;
        const effectiveRateAtTarget = irm.endRateAtTargetPerSec || rateAtTarget;
        const postIrm = computeAdaptiveCurveIrm({ util: u, elapsed: 0, rateAtTargetPerSec: effectiveRateAtTarget });
        const borrowApyPct = (Math.exp(postIrm.endBorrowRatePerSec * 31536000) - 1) * 100;
        const supplyApyPct = borrowApyPct * u * (1 - fee);
        restRates[cfg.id.toLowerCase()] = {
          rateAtTargetPerSec: effectiveRateAtTarget,
          feePct: Number((fee * 100).toFixed(2)),
          borrowApyPct: Number(borrowApyPct.toFixed(2)),
          supplyApyPct: Number(supplyApyPct.toFixed(2)),
        };
      } catch {
        // Degrade gracefully
      }
    })
  );
  if (usedRestFallback) {
    apiSource = "onchain + morpho-rest";
  } else if (Object.keys(restRates).length > 0) {
    apiSource = "onchain-irm";
  }

  // 3. Morpho GraphQL enrichment for borrower positions & warnings
  let gqlMarkets = {};
  let positionsByMarket = {};
  const verifiedPositions = new Set();
  try {
    const qMarkets = `
      query($ids: [String!]) {
        markets(first: 20, where: { chainId_in: [1], uniqueKey_in: $ids }) {
          items { marketId state { supplyApy borrowApy } warnings { type level } }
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
    // Core state & REST APYs remain intact
  }

  try {
    const qPositions = `
      query($key: String!, $skip: Int!) {
        marketPositions(
          first: 200,
          skip: $skip,
          where: { chainId_in: [1], marketUniqueKey_in: [$key], borrowShares_gte: 1 }
          orderBy: BorrowShares
          orderDirection: Desc
        ) {
          items {
            market { marketId }
            user { address }
            healthFactor
            state { borrowAssetsUsd collateralUsd }
          }
        }
      }
    `;
    await Promise.all(
      ids.map(async (id) => {
        try {
          const mid = id.toLowerCase();
          const list = [];
          let okAll = true;
          for (let page = 0; page < 5; page++) {
            const pRes = await fetchJson("https://api.morpho.org/graphql", {
              method: "POST",
              body: JSON.stringify({ query: qPositions, variables: { key: id, skip: page * 200 } }),
            });
            if (pRes?.errors?.length || !pRes?.data?.marketPositions) {
              okAll = false;
              break;
            }
            const items = pRes?.data?.marketPositions?.items || [];
            for (const pos of items) {
              const borrowUsd = Number((pos?.state?.borrowAssetsUsd || 0).toFixed(2));
              if (borrowUsd < 1) continue;
              list.push({
                // Wallet address is used transiently in memory for Multicall3 IMorpho.position() verification only; never persisted.
                _addr: pos?.user?.address || null,
                borrowUsd,
                collateralUsd: Number((pos?.state?.collateralUsd || 0).toFixed(2)),
                healthFactor: pos?.healthFactor ? Number(Number(pos.healthFactor).toFixed(4)) : null,
              });
            }
            if (items.length < 200) break;
          }
          if (!okAll) return;
          list.sort((a, b) => b.borrowUsd - a.borrowUsd);
          positionsByMarket[mid] = list;
          verifiedPositions.add(mid);
        } catch {
          // ignore per-market error
        }
      })
    );
  } catch {
    positionsByMarket = {};
  }

  // Also read PT-sUSDat Pendle TWAP feed + YT pyIndexStored so PT-sUSDat's exact -5.5% ConstantOracle 0.945 haircut is transparent!
  const [ptSusPendleRoundRes, ptSusPyIdxRes] = await Promise.all([
    rpc.tryEthCall(ADDRESSES.PT_SUSDAT_PENDLE_FEED, SELECTORS.latestRoundData, blockTag),
    rpc.tryEthCall(ADDRESSES.PT_SUSDAT_YT, SELECTORS.pyIndexStored, blockTag),
  ]);
  const ptSusPendleTwapUsd = ptSusPendleRoundRes.ok
    ? Number(toFloat(decodeInt(ptSusPendleRoundRes.result, 1), 18).toFixed(6))
    : null;
  const ptSusPyIndex = ptSusPyIdxRes.ok
    ? Number(toFloat(decodeUint(ptSusPyIdxRes.result), 6).toFixed(6))
    : null;

  // 4. Verify all discovered borrower positions directly on-chain via ONE Multicall3.aggregate3 eth_call
  //    (and reconstruct live shadow HFs from STRCon/USDat balances + min(primary, reference) during FeedDeviation() freezes).
  const hfSourceByMarket = new Map();
  try {
    let shadowCtx = null;
    if (onchainStates.some((oc) => !oc.oracleLive) && oracle) {
      const p1 = oracle.primaryPriceUsd || 0;
      const p2 = oracle.referencePriceUsd || 0;
      const shadowStrcUsd = Math.min(p1 || Infinity, p2 || Infinity);
      const refHighStrcUsd = Math.max(p1, p2);
      if (Number.isFinite(shadowStrcUsd) && shadowStrcUsd > 0) {
        const [assetHex, usdatHex, supHex] = await Promise.all([
          rpc.ethCall(ADDRESSES.STRCON_MODULE, SELECTORS.asset, blockTag),
          rpc.ethCall(ADDRESSES.SUSDAT, SELECTORS.usdatBalance, blockTag),
          rpc.ethCall(ADDRESSES.SUSDAT, SELECTORS.totalSupply, blockTag),
        ]);
        const strconBalHex = await rpc.ethCall(
          decodeAddress(assetHex),
          SELECTORS.balanceOf + padAddress(ADDRESSES.SUSDAT),
          blockTag
        );
        const strconBal = toFloat(decodeUint(strconBalHex), 18);
        const usdatBal = toFloat(decodeUint(usdatHex), 6);
        const susSupply = toFloat(decodeUint(supHex), 18);
        if (susSupply > 0) {
          const shadowSusNav = (strconBal * shadowStrcUsd + usdatBal) / susSupply;
          const refHighSusNav = refHighStrcUsd > 0 ? (strconBal * refHighStrcUsd + usdatBal) / susSupply : shadowSusNav;
          shadowCtx = { shadowSusNav, refHighSusNav };
        }
      }
    }

    const mcCalls = [];
    const mcMeta = [];
    for (let idx = 0; idx < CURATED_MORPHO_MARKETS.length; idx++) {
      const cfg = CURATED_MORPHO_MARKETS[idx];
      const oc = onchainStates[idx];
      const mid = cfg.id.toLowerCase();
      const list = positionsByMarket[mid] || [];
      for (const p of list) {
        if (!p._addr) continue;
        mcCalls.push({
          target: ADDRESSES.MORPHO,
          allowFailure: true,
          callData: SELECTORS.position + padBytes32(cfg.id) + padAddress(p._addr),
        });
        mcMeta.push({ cfg, oc, mid, pos: p });
      }
    }

    if (mcCalls.length > 0) {
      const mcHex = await rpc.ethCall(MULTICALL3, encodeMulticall3Aggregate3(mcCalls), blockTag);
      const mcRes = decodeMulticall3Aggregate3(mcHex);
      for (let i = 0; i < mcMeta.length; i++) {
        const { cfg, oc, mid, pos } = mcMeta[i];
        const r = mcRes[i];
        if (!r || !r.success || r.data.length < 194) continue;
        const borrowSharesRaw = decodeUint(r.data, 1);
        const collateralRaw = decodeUint(r.data, 2);
        let oraclePxRaw = oc.oracleLive && oc.oraclePriceRaw ? oc.oraclePriceRaw : 0n;
        let kind = "onchain-multicall3";
        if (!oc.oracleLive && shadowCtx) {
          let shadowPriceUsd = null;
          if (cfg.collateralKind === "sUSDat") {
            const factor = cfg.oracleAddress.toLowerCase() === SUSDAT_USDC_CONSTANT_ORACLE ? 0.945 : 1.0;
            shadowPriceUsd = shadowCtx.shadowSusNav * factor;
          } else if (cfg.collateralKind === "PT-sUSDat") {
            const pyIdx = ptSusPyIndex && ptSusPyIndex > 0 ? ptSusPyIndex : 1.06;
            const pyCapUsd = shadowCtx.shadowSusNav / pyIdx;
            const navRatio =
              shadowCtx.refHighSusNav > 0 ? Math.min(1.0, shadowCtx.shadowSusNav / shadowCtx.refHighSusNav) : 1.0;
            const ptBaseUsd = ptSusPendleTwapUsd ? Math.min(ptSusPendleTwapUsd * navRatio, pyCapUsd) : pyCapUsd;
            shadowPriceUsd = ptBaseUsd * 0.945;
          }
          if (shadowPriceUsd && shadowPriceUsd > 0) {
            oraclePxRaw = BigInt(Math.round(shadowPriceUsd * 1e12)) * 10n ** BigInt(oc.priceDecimals - 12);
            kind = "shadow-freeze";
          }
        }
        if (borrowSharesRaw === 0n) {
          pos.borrowUsd = 0;
          pos.healthFactor = null;
          hfSourceByMarket.set(mid, kind);
        } else if (oraclePxRaw > 0n && oc.borrowSharesRaw > 0n) {
          const { debtRaw, hf } = calcOnchainHf({
            collateralRaw,
            borrowSharesRaw,
            totalBorrowAssetsRaw: oc.borrowRaw,
            totalBorrowSharesRaw: oc.borrowSharesRaw,
            oraclePriceRaw: oraclePxRaw,
            lltv: cfg.lltv,
          });
          pos.borrowUsd = Number(toFloat(debtRaw, cfg.loanDecimals).toFixed(2));
          pos.healthFactor = Number.isFinite(hf) ? Number(hf.toFixed(4)) : null;
          hfSourceByMarket.set(mid, kind);
        }
      }
      for (const mid of Object.keys(positionsByMarket)) {
        positionsByMarket[mid] = positionsByMarket[mid]
          .filter((p) => p.borrowUsd >= 1)
          .sort((a, b) => b.borrowUsd - a.borrowUsd);
      }
    }
  } catch {
    // Fall back gracefully to GraphQL positions if Multicall3 fails
  }

  const markets = [];

  for (let i = 0; i < CURATED_MORPHO_MARKETS.length; i++) {
    const cfg = CURATED_MORPHO_MARKETS[i];
    const oc = onchainStates[i];
    const rr = restRates[cfg.id.toLowerCase()];
    const gm = gqlMarkets[cfg.id.toLowerCase()];
    const posList = positionsByMarket[cfg.id.toLowerCase()] || [];
    const positionsVerified = verifiedPositions.has(cfg.id.toLowerCase());

    const bonusBps = Number(morphoLiquidationBonusBps(cfg.lltv).toFixed(1));
    const largestBorrowUsd = posList.length > 0 ? posList[0].borrowUsd : oc.borrowUsd;
    const largestBorrowerHf = posList.length > 0 ? posList[0].healthFactor : null;
    const hfBuckets = { lt105Usd: 0, b105to110Usd: 0, b110to120Usd: 0, gt120Usd: 0 };
    for (const p of posList) {
      if (p.healthFactor === null) continue;
      if (p.healthFactor < 1.05) hfBuckets.lt105Usd += p.borrowUsd;
      else if (p.healthFactor < 1.1) hfBuckets.b105to110Usd += p.borrowUsd;
      else if (p.healthFactor < 1.2) hfBuckets.b110to120Usd += p.borrowUsd;
      else hfBuckets.gt120Usd += p.borrowUsd;
    }
    hfBuckets.lt105Usd = Number(hfBuckets.lt105Usd.toFixed(2));
    hfBuckets.b105to110Usd = Number(hfBuckets.b105to110Usd.toFixed(2));
    hfBuckets.b110to120Usd = Number(hfBuckets.b110to120Usd.toFixed(2));
    hfBuckets.gt120Usd = Number(hfBuckets.gt120Usd.toFixed(2));
    const minHealthFactor = posList.reduce((acc, p) => {
      if (p.healthFactor === null) return acc;
      return acc === null ? p.healthFactor : Math.min(acc, p.healthFactor);
    }, null);

    const oracleVsNavPct =
      cfg.collateralKind === "sUSDat" && oc.oraclePriceUsd && sharePriceUsd
        ? Number((((oc.oraclePriceUsd - sharePriceUsd) / sharePriceUsd) * 100).toFixed(2))
        : cfg.collateralKind === "PT-sUSDat" && oc.oraclePriceUsd && ptSusPendleTwapUsd
          ? Number((((oc.oraclePriceUsd - ptSusPendleTwapUsd) / ptSusPendleTwapUsd) * 100).toFixed(2))
          : cfg.collateralKind === "PT-USDat" && oc.oraclePriceUsd
            ? Number(((oc.oraclePriceUsd - 1.0) * 100).toFixed(2))
            : null;
    const oracleBasisNote =
      cfg.collateralKind === "sUSDat"
        ? "vs sUSDat NAV"
        : cfg.collateralKind === "PT-sUSDat"
          ? "vs Pendle 900s TWAP (-5.5% ConstantOracle)"
          : "vs $1.00 par (Pendle 900s PT-to-USDat TWAP; assumes 1 USDat = $1)";

    const daysToExpiry = cfg.ptExpiry
      ? Math.max(0, Math.round((new Date(cfg.ptExpiry).getTime() - blockTimestamp * 1000) / 86400000))
      : null;

    let liquidationCheck = null;
    let maxSingleTxClearUsd = null;
    let optimalProfitChunkUsd = null;
    let optimalChunkProfitUsd = null;

    let pendleImpactQuotes = null;
    let pendleEntryQuotes = null;
    if (cfg.collateralKind === "sUSDat") {
      if (!oc.oracleLive || !oc.oraclePriceRaw) {
        liquidationCheck = {
          route: `Morpho Callback -> Curve sUSDat/USDC${cfg.loanSymbol !== "USDC" ? ` -> ${cfg.loanSymbol}` : ""}`,
          largestBorrowerDebtUsd: Number(largestBorrowUsd.toFixed(2)),
          seizedShares: null,
          expectedLoanOutUsd: null,
          netLiquidatorProfitUsd: null,
          netLiquidatorMarginBps: null,
          clearablePctOfLargest: 0,
          estimatedChunks: null,
          status: "ORACLE_FROZEN",
        };
      } else {
        maxSingleTxClearUsd = await findMaxSusdatCurveLiquidationUsd(
          rpc,
          oc.oraclePriceRaw,
          cfg.lltv,
          cfg.loanSymbol,
          blockTag
        );
        const opt = await findOptimalSusdatProfitChunkUsd(
          rpc,
          oc.oraclePriceRaw,
          cfg.lltv,
          cfg.loanSymbol,
          maxSingleTxClearUsd,
          blockTag
        );
        optimalProfitChunkUsd = opt.optimalChunkUsd;
        optimalChunkProfitUsd = opt.maxProfitUsd;
        const seizedBigInt = calcSeizedBaseUnits(largestBorrowUsd, oc.oraclePriceRaw, cfg.lltv);
        const q = await quoteSusdatSharesOut(rpc, seizedBigInt, cfg.loanSymbol, blockTag);
        const profitUsd = q.loanOut - largestBorrowUsd;
        const netMarginBps = largestBorrowUsd > 0 ? (profitUsd / largestBorrowUsd) * 10000 : bonusBps;
        const clearablePct = largestBorrowUsd > 0 ? Math.min(100, (maxSingleTxClearUsd / largestBorrowUsd) * 100) : 100;
        const chunks = maxSingleTxClearUsd > 0 ? Math.max(1, Math.ceil(largestBorrowUsd / maxSingleTxClearUsd)) : null;

        liquidationCheck = {
          route: `Morpho Callback -> Curve sUSDat/USDC${cfg.loanSymbol === "USDT" ? " -> 3pool USDT" : cfg.loanSymbol === "AUSD" ? " -> UniV3 AUSD" : ""}`,
          largestBorrowerDebtUsd: Number(largestBorrowUsd.toFixed(2)),
          seizedShares: Number(toFloat(seizedBigInt, 18).toFixed(2)),
          expectedLoanOutUsd: Number(q.loanOut.toFixed(2)),
          netLiquidatorProfitUsd: Number(profitUsd.toFixed(2)),
          netLiquidatorMarginBps: Number(netMarginBps.toFixed(1)),
          clearablePctOfLargest: Number(clearablePct.toFixed(1)),
          estimatedChunks: chunks,
          status: netMarginBps >= 25 ? "CLEARS_PROFITABLY" : "PARTIAL_OR_BACKSTOP",
        };
      }
    } else if (cfg.pendleMarket) {
      // Always collect Pendle AMM entry quotes (PendleRouterStatic stays live even during STRCon FeedDeviation freezes)
      const ptEntryPromise = collectPendleEntryQuotes(rpc, cfg, sharePriceUsd, blockTag).catch(() => []);
      if (oc.oracleLive && oc.oraclePriceRaw && largestBorrowUsd > 100) {
        // Pure on-chain PendleRouterStatic AMM liquidation proof + entry/exit impact curves (zero hidden limit orders!)
        try {
          const spotExitRate = await getPendleSpotExitRate(rpc, cfg, blockTag);
          maxSingleTxClearUsd = await findMaxPtLiquidationUsd(rpc, cfg, oc.oraclePriceRaw, blockTag, spotExitRate);
          const spotPtUsd = cfg.collateralKind === "PT-sUSDat" ? ptSusPendleTwapUsd : null;
          const [ptOpt, ptEntry, ptQuote] = await Promise.all([
            findOptimalPtLiquidationChunk(rpc, cfg, oc.oraclePriceRaw, maxSingleTxClearUsd, blockTag, spotExitRate, spotPtUsd),
            ptEntryPromise,
            quotePtEndToEnd(rpc, cfg, calcSeizedBaseUnits(largestBorrowUsd, oc.oraclePriceRaw, cfg.lltv), blockTag, spotExitRate),
          ]);
          optimalProfitChunkUsd = ptOpt.optimalChunkUsd;
          optimalChunkProfitUsd = ptOpt.maxProfitUsd;
          pendleImpactQuotes = ptOpt.pendleImpactQuotes.length > 0 ? ptOpt.pendleImpactQuotes : null;
          pendleEntryQuotes = ptEntry.length > 0 ? ptEntry : null;
          const seizedPt = calcSeizedBaseUnits(largestBorrowUsd, oc.oraclePriceRaw, cfg.lltv);
          const profitUsd = ptQuote.ok ? ptQuote.loanOutUsd - largestBorrowUsd : -largestBorrowUsd;
          const netMarginBps = ptQuote.ok ? (profitUsd / largestBorrowUsd) * 10000 : -10000;
          const clearablePct = Math.min(100, (maxSingleTxClearUsd / largestBorrowUsd) * 100);
          const chunks = maxSingleTxClearUsd > 0 ? Math.max(1, Math.ceil(largestBorrowUsd / maxSingleTxClearUsd)) : null;

          liquidationCheck = {
            route:
              cfg.collateralKind === "PT-sUSDat"
                ? "Pendle AMM (RouterStatic) -> sUSDat -> Curve USDC"
                : `Pendle AMM (RouterStatic) -> USDat -> Curve USDC${cfg.loanSymbol === "USDT" ? " -> 3pool USDT" : ""}`,
            largestBorrowerDebtUsd: Number(largestBorrowUsd.toFixed(2)),
            seizedShares: Number(toFloat(seizedPt, 6).toFixed(2)),
            pendleImpactBps: ptQuote.pendleImpactBps,
            ammCapHitOnFullWhale: !ptQuote.ok,
            ammError: ptQuote.error,
            expectedLoanOutUsd: ptQuote.ok ? ptQuote.loanOutUsd : null,
            netLiquidatorProfitUsd: ptQuote.ok ? Number(profitUsd.toFixed(2)) : null,
            netLiquidatorMarginBps: ptQuote.ok ? Number(netMarginBps.toFixed(1)) : null,
            clearablePctOfLargest: Number(clearablePct.toFixed(1)),
            estimatedChunks: chunks,
            status: ptQuote.ok && netMarginBps >= 25 ? "CLEARS_PROFITABLY" : "PARTIAL_OR_BACKSTOP",
          };
        } catch {
          const ptEntry = await ptEntryPromise;
          pendleEntryQuotes = ptEntry.length > 0 ? ptEntry : null;
          liquidationCheck = null;
        }
      } else {
        const ptEntry = await ptEntryPromise;
        pendleEntryQuotes = ptEntry.length > 0 ? ptEntry : null;
        if (!oc.oracleLive) {
          liquidationCheck = {
            route: "ORACLE_FROZEN",
            status: "ORACLE_FROZEN",
          };
        }
      }
    }

    markets.push({
      marketId: cfg.id,
      label: cfg.label,
      primary: cfg.primary,
      collateralKind: cfg.collateralKind,
      loanSymbol: cfg.loanSymbol,
      collateralSymbol: cfg.collateralSymbol,
      oracleAddress: cfg.oracleAddress,
      oracleLive: oc.oracleLive,
      oracleError: oc.oracleError,
      oraclePriceUsd: oc.oraclePriceUsd !== null ? Number(oc.oraclePriceUsd.toFixed(6)) : null,
      oracleVsNavPct,
      oracleBasisNote,
      pendleTwapUsd: cfg.collateralKind === "PT-sUSDat" ? ptSusPendleTwapUsd : null,
      pendlePyIndex: cfg.collateralKind === "PT-sUSDat" ? ptSusPyIndex : null,
      lltvPct: Number((cfg.lltv * 100).toFixed(1)),
      liquidationBonusBps: bonusBps,
      ptExpiry: cfg.ptExpiry ?? null,
      daysToExpiry,
      supplyUsd: Number(oc.supplyUsd.toFixed(2)),
      borrowUsd: Number(oc.borrowUsd.toFixed(2)),
      idleLiquidityUsd: Number(oc.idleUsd.toFixed(2)),
      utilizationPct: Number(oc.utilPct.toFixed(2)),
      rateAtTargetPerSec: rr?.rateAtTargetPerSec ?? null,
      feePct: rr?.feePct ?? 0,
      supplyApyPct:
        rr?.supplyApyPct ??
        (gm?.state?.supplyApy !== undefined ? Number((gm.state.supplyApy * 100).toFixed(2)) : null),
      borrowApyPct:
        rr?.borrowApyPct ??
        (gm?.state?.borrowApy !== undefined ? Number((gm.state.borrowApy * 100).toFixed(2)) : null),
      positionsVerified,
      borrowerCount: positionsVerified ? posList.length : null,
      largestBorrowerUsd: Number(largestBorrowUsd.toFixed(2)),
      largestBorrowerHf,
      hfBuckets,
      hfSource: hfSourceByMarket.get(cfg.id.toLowerCase()) || (positionsVerified ? "graphql-fallback" : "unverified"),
      minHealthFactor,
      warnings: gm?.warnings || [],
      maxSingleTxClearUsd,
      optimalProfitChunkUsd,
      optimalChunkProfitUsd,
      pendleImpactQuotes,
      pendleEntryQuotes,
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
    if (name !== "sUSDat" && name !== "USDat") continue;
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

export async function collectSnapshotCore({ rpc = null, rpcs = null, fallbackNavUsd = null } = {}) {
  const client = rpc || new RpcClient(rpcs || undefined);
  const block = await client.callRpc("eth_getBlockByNumber", ["latest", false]);
  const blockNumber = Number(BigInt(block.number));
  const blockTimestamp = Number(BigInt(block.timestamp));
  const blockTag = block.number;

  const [oracle, vault, pendle] = await Promise.all([
    collectOracle(client, blockTag, blockTimestamp),
    collectVault(client, blockTag, blockTimestamp, fallbackNavUsd),
    collectPendle().catch(() => []),
  ]);

  const [pools, morphoResult] = await Promise.all([
    collectPools(client, vault.sharePriceUsd, blockTag, fallbackNavUsd),
    collectMorpho(client, vault.sharePriceUsd, blockTag, blockTimestamp, oracle),
  ]);

  const morphoMarkets = morphoResult.markets;
  const susdatMorpho = morphoMarkets.filter((m) => m.collateralKind === "sUSDat");
  const ptSusdatMorpho = morphoMarkets.filter((m) => m.collateralKind === "PT-sUSDat");
  const ptUsdatMorpho = morphoMarkets.filter((m) => m.collateralKind === "PT-USDat");

  const usdcMkt = susdatMorpho.find((m) => m.loanSymbol === "USDC");
  const usdtMkt = susdatMorpho.find((m) => m.loanSymbol === "USDT");
  const ptUsdatUsdcMkt = ptUsdatMorpho.find((m) => m.loanSymbol === "USDC");

  const pendleSusdat = pendle.find((p) => p.name === "sUSDat");
  const ptSusdatMarket = ptSusdatMorpho[0];

  return {
    meta: {
      generatedAt: new Date().toISOString(),
      chain: "ethereum",
      chainId: 1,
      blockNumber,
      blockTimestamp,
      rpcUsed: client.activeRpc,
      morphoDataSource: morphoResult.apiSource,
      disclaimer:
        "Read-only on-chain snapshot for technical & risk transparency. Executable quotes apply to the sampled block only and are not guaranteed execution commitments.",
    },
    summary: {
      vaultTvlUsd: vault.totalAssetsUsd,
      grossUsdatBalanceUsd: vault.grossUsdatBalanceUsd,
      netUnencumberedUsdatUsd: vault.netUnencumberedUsdatUsd,
      netUnencumberedPct: vault.netUnencumberedPct,
      pendingQueueEstUsdatUsd: vault.pendingQueueEstUsdatUsd,
      processedUnclaimedUsdatUsd: vault.processedUnclaimedUsdatUsd,
      totalMorphoSupplyUsd: Number(morphoMarkets.reduce((s, m) => s + m.supplyUsd, 0).toFixed(2)),
      totalMorphoBorrowUsd: Number(morphoMarkets.reduce((s, m) => s + m.borrowUsd, 0).toFixed(2)),
      susdatMorphoBorrowUsd: Number(susdatMorpho.reduce((s, m) => s + m.borrowUsd, 0).toFixed(2)),
      ptSusdatMorphoBorrowUsd: Number(ptSusdatMorpho.reduce((s, m) => s + m.borrowUsd, 0).toFixed(2)),
      ptUsdatMorphoBorrowUsd: Number(ptUsdatMorpho.reduce((s, m) => s + m.borrowUsd, 0).toFixed(2)),
      maxCurveClearUsdcMarketUsd: usdcMkt?.maxSingleTxClearUsd ?? null,
      maxCurveClearUsdtMarketUsd: usdtMkt?.maxSingleTxClearUsd ?? null,
      maxCurveClearPtSusdatUsdcUsd: ptSusdatMarket?.maxSingleTxClearUsd ?? null,
      maxCurveClearPtUsdatUsdcUsd: ptUsdatUsdcMkt?.maxSingleTxClearUsd ?? null,
      pendleSusdatImpliedApyPct: pendleSusdat?.impliedApyPct ?? null,
    },
    oracle,
    vault,
    pools,
    morphoMarkets,
    pendleMarkets: pendle,
  };
}

export function buildHistoryEntry(snapshot) {
  return {
    ts: snapshot?.meta?.generatedAt ?? new Date().toISOString(),
    block: snapshot?.meta?.blockNumber ?? null,
    oracleHealthy: Boolean(snapshot?.oracle?.healthy),
    deviationBps: snapshot?.oracle?.deviationBps ?? null,
    revertError: snapshot?.oracle?.revertError ?? null,
    navUsd: snapshot?.vault?.sharePriceUsd ?? snapshot?.pools?.curveSusdatUsdc?.navUsedUsd ?? null,
    netCashUsd: snapshot?.vault?.netUnencumberedUsdatUsd ?? snapshot?.vault?.usdatBalanceUsd ?? null,
    execQueueUsd: snapshot?.vault?.queueAudit?.executablePendingUsdatUsd ?? null,
    oldestExecAgeHrs: snapshot?.vault?.queueAudit?.oldestExecutableAgeHours ?? null,
    curveSusUsdc: snapshot?.pools?.curveSusdatUsdc?.usdcBalance ?? null,
    curveUsdUsdc: snapshot?.pools?.curveUsdatUsdc?.usdcBalance ?? null,
    totalBorrowUsd: snapshot?.summary?.totalMorphoBorrowUsd ?? null,
  };
}

// Evaluate high-signal market-structure alerts (shared by Cloudflare Worker / GitHub Actions webhooks).
export function evaluateRiskAlerts(snapshot) {
  const alerts = [];
  const o = snapshot?.oracle;
  if (o && !o.healthy) {
    alerts.push({
      severity: "CRITICAL",
      code: "ORACLE_FROZEN",
      message: `STRConPriceOracle REVERTING (${o.revertError || o.statusText}) | primary $${o.primaryPriceUsd?.toFixed?.(2) ?? "?"} vs ref $${o.referencePriceUsd?.toFixed?.(2) ?? "?"} (${o.deviationBps ?? "?"}/${o.deviationLimitBps ?? "?"} bps)`,
    });
  } else if (o && o.deviationBps != null && o.deviationLimitBps && o.deviationBps >= o.deviationLimitBps * 0.7) {
    alerts.push({
      severity: "WARN",
      code: "ORACLE_NEAR_TRIPWIRE",
      message: `STRCon spread ${o.deviationBps}/${o.deviationLimitBps} bps (>= 70% tripwire; headroom ${o.headroomBps} bps)`,
    });
  }

  const spotDisc = snapshot?.pools?.curveSusdatUsdc?.spotDiscountBps;
  if (typeof spotDisc === "number" && spotDisc > 150) {
    alerts.push({
      severity: "WARN",
      code: "CURVE_SPOT_DISCOUNT_WIDE",
      message: `Curve sUSDat/USDC spot discount at ${spotDisc.toFixed(1)} bps (> 150 bps; pool USDC $${Math.round(snapshot?.pools?.curveSusdatUsdc?.usdcBalance || 0).toLocaleString()})`,
    });
  }

  for (const m of snapshot?.morphoMarkets || []) {
    const lt105 = m?.hfBuckets?.lt105Usd || 0;
    const lt110 = lt105 + (m?.hfBuckets?.b105to110Usd || 0);
    const isPtUsdat = m.collateralKind === "PT-USDat";
    if (isPtUsdat) {
      // 1:1 PYUSDx-backed PT-USDat loopers routinely operate at 1.015-1.04 HF; only page below 1.015 HF
      if (lt105 > 1000 && m.minHealthFactor != null && m.minHealthFactor < 1.015) {
        alerts.push({
          severity: "CRITICAL",
          code: "PT_USDAT_BORROWER_LT_1015_HF",
          message: `${m.label}: min HF ${m.minHealthFactor} (< 1.015; $${Math.round(lt105).toLocaleString()} < 1.05 HF vs $${Math.round(m.maxSingleTxClearUsd || 0).toLocaleString()} 1-tx clear)`,
        });
      }
    } else if (lt105 > 1000) {
      alerts.push({
        severity: "CRITICAL",
        code: "BORROWER_LT_105_HF",
        message: `${m.label}: $${Math.round(lt105).toLocaleString()} debt < 1.05 HF (min HF ${m.minHealthFactor ?? "?"}, 1-tx clear $${Math.round(m.maxSingleTxClearUsd || 0).toLocaleString()})`,
      });
    } else if (lt110 > 0 && m.maxSingleTxClearUsd != null && lt110 > m.maxSingleTxClearUsd) {
      alerts.push({
        severity: "WARN",
        code: "LT_110_EXCEEDS_1TX_CLEAR",
        message: `${m.label}: $${Math.round(lt110).toLocaleString()} < 1.10 HF debt exceeds 1-tx clear ($${Math.round(m.maxSingleTxClearUsd).toLocaleString()})`,
      });
    }
  }

  return alerts;
}
