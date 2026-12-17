// Zero-dependency Ethereum JSON-RPC + minimal ABI encoder/decoder for Saturn Liquidity Proof.
// Pure standard Web JS: runs identically in Node 20+, modern browsers (GitHub Pages), and Cloudflare Workers.

const ENV_RPC =
  typeof process !== "undefined" && process?.env?.ETH_RPC_URL
    ? process.env.ETH_RPC_URL
    : null;

export const DEFAULT_RPCS = [
  ENV_RPC,
  "https://ethereum-rpc.publicnode.com",
  "https://mainnet.gateway.tenderly.co",
  "https://rpc.mevblocker.io",
  "https://ethereum.public.blockpi.network/v1/rpc/public",
  "https://eth.drpc.org",
].filter(Boolean);

// Exact Morpho AdaptiveCurveIRM average-rate + end-rate integration over elapsed seconds
// (matches Morpho AdaptiveCurveIrm.sol: TARGET_UTIL=0.9, ADJUSTMENT_SPEED=50/yr, Simpson's rule avg).
const MORPHO_ADJUSTMENT_SPEED = 50 / 31_536_000;
const MORPHO_MIN_RATE_AT_TARGET = 0.001 / 31_536_000;
const MORPHO_MAX_RATE_AT_TARGET = 2.0 / 31_536_000;

export function computeAdaptiveCurveIrm({ util, elapsed, rateAtTargetPerSec }) {
  const u = Math.max(0, Math.min(1, util));
  const err = u > 0.9 ? (u - 0.9) / 0.1 : (u - 0.9) / 0.9;
  const coeff = u > 0.9 ? 3.0 : 0.75;
  const curveMult = 1 + coeff * err;
  if (!Number.isFinite(rateAtTargetPerSec) || rateAtTargetPerSec <= 0) {
    return { avgBorrowRatePerSec: 0, endRateAtTargetPerSec: 0, endBorrowRatePerSec: 0 };
  }
  const startRate = Math.max(MORPHO_MIN_RATE_AT_TARGET, Math.min(MORPHO_MAX_RATE_AT_TARGET, rateAtTargetPerSec));
  const dt = Math.max(0, elapsed || 0);
  if (dt === 0 || err === 0) {
    const r = startRate * curveMult;
    return { avgBorrowRatePerSec: r, endRateAtTargetPerSec: startRate, endBorrowRatePerSec: r };
  }
  const linearAdaptation = MORPHO_ADJUSTMENT_SPEED * err * dt;
  const clampRate = (v) => Math.max(MORPHO_MIN_RATE_AT_TARGET, Math.min(MORPHO_MAX_RATE_AT_TARGET, v));
  const endRateAtTarget = clampRate(startRate * Math.exp(linearAdaptation));
  const midRateAtTarget = clampRate(startRate * Math.exp(linearAdaptation / 2));
  const avgRateAtTarget = (startRate + endRateAtTarget + 2 * midRateAtTarget) / 4;
  return {
    avgBorrowRatePerSec: avgRateAtTarget * curveMult,
    endRateAtTargetPerSec: endRateAtTarget,
    endBorrowRatePerSec: endRateAtTarget * curveMult,
  };
}

export const SELECTORS = {
  asset: "0x38d52e0f",
  totalAssets: "0x01e1d114",
  totalSupply: "0x18160ddd",
  convertToAssets: "0x07a2d13a",
  usdatBalance: "0xbfb74d71",
  marketMode: "0x67946b64",
  paused: "0x5c975abb",
  depositFeeBps: "0xab879827",
  redemptionFeeBps: "0xd68002f3",
  baseRedemptionFeeBps: "0x09596655",
  elevatedDepositFeeBps: "0xa4cfac1c",
  elevatedRedemptionFeeBps: "0x5bf3cb6c",
  getPrice: "0x98d5fdca",
  deviationBps: "0x72741e18",
  maxApiStaleness: "0xaf955c9b",
  minPrice: "0xe45be8eb",
  maxPrice: "0xe38d6b5c",
  primaryFeed: "0xb5295506",
  referenceFeed: "0xd3b42e2c",
  latestRoundData: "0xfeaf968c",
  balances: "0x4903b0d1",
  balanceOf: "0x70a08231",
  getDyUint: "0x556d6e9f", // get_dy(uint256,uint256,uint256)
  getDyInt: "0x5e0d443f",  // get_dy(int128,int128,uint256)
  price: "0xa035b1fe",
  market: "0x5c60e39a",
  position: "0x93c52062",
  rateAtTarget: "0x01977b57",
  getSmartLendingEntireData: "0xe2e6c90b",
  quoteExactInputSingle: "0xc6a5026a",
  previewRedeem: "0x4cdad506",
  recognizedValue: "0xf694f1e0",
  retired: "0x2eb38ae0",
  pyIndexStored: "0xd2a3584e",
  tokenByIndex: "0x4f6ccce7",
  requests: "0x81d12c58",
  isWhitelistEnabled: "0x184d69ab",
  swapExactPtForTokenStatic: "0x31562d05",
  swapExactTokenForPtStatic: "0x26e44ccf",
};

export const KNOWN_ERRORS = {
  "0xc7f602ab": "FeedDeviation()",
  "0x6574609c": "StalePrice()",
  "0x19abf40e": "StaleReferencePrice()",
  "0x3ee5aeb5": "AssetPaused()",
  "0x82b42900": "Unauthorized()",
  "0xfc68d09e": "MarketProportionTooHigh()",
};

export function padUint(val) {
  const n = BigInt(val);
  if (n < 0n) throw new Error("Negative uint");
  return n.toString(16).padStart(64, "0");
}

export function padInt(val) {
  const n = BigInt(val);
  if (n >= 0n) return n.toString(16).padStart(64, "0");
  const two256 = 1n << 256n;
  return (two256 + n).toString(16).padStart(64, "0");
}

export function padAddress(addr) {
  return addr.toLowerCase().replace(/^0x/, "").padStart(64, "0");
}

export function padBytes32(hex) {
  return hex.toLowerCase().replace(/^0x/, "").padStart(64, "0");
}

export function decodeUint(hex, wordIndex = 0) {
  const clean = hex.replace(/^0x/, "");
  const slice = clean.slice(wordIndex * 64, (wordIndex + 1) * 64);
  if (!slice) return 0n;
  return BigInt("0x" + slice);
}

export function decodeInt(hex, wordIndex = 0) {
  const u = decodeUint(hex, wordIndex);
  const signBit = 1n << 255n;
  return u >= signBit ? u - (1n << 256n) : u;
}

export function decodeBool(hex, wordIndex = 0) {
  return decodeUint(hex, wordIndex) !== 0n;
}

export function decodeAddress(hex, wordIndex = 0) {
  const clean = hex.replace(/^0x/, "");
  const slice = clean.slice(wordIndex * 64 + 24, (wordIndex + 1) * 64);
  return "0x" + slice;
}

export function toFloat(valBigInt, decimals) {
  const s = valBigInt.toString().padStart(decimals + 1, "0");
  const whole = s.slice(0, s.length - decimals);
  const frac = s.slice(s.length - decimals);
  return Number(`${whole}.${frac}`);
}

export const MULTICALL3 = "0xcA11bde05977b3631167028862bE2a173976CA11";
const MULTICALL3_AGGREGATE3_SEL = "0x82ad56cb";
export const MORPHO_VIRTUAL_ASSETS = 1n;
export const MORPHO_VIRTUAL_SHARES = 1_000_000n;

export function encodeMulticall3Aggregate3(calls) {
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

export function decodeMulticall3Aggregate3(hexResult) {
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

export function decodeRevertError(revertData, fallbackMsg = "Reverted") {
  const selector =
    typeof revertData === "string" && revertData.startsWith("0x") && revertData.length >= 10
      ? revertData.slice(0, 10).toLowerCase()
      : null;
  return {
    error: (selector && KNOWN_ERRORS[selector]) || fallbackMsg,
    selector,
    raw: revertData || "",
  };
}

export function calcOnchainHf({ collateralRaw, borrowSharesRaw, totalBorrowAssetsRaw, totalBorrowSharesRaw, oraclePriceRaw, lltv }) {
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

export class RpcClient {
  constructor(rpcs = DEFAULT_RPCS, { timeoutMs = 15000 } = {}) {
    this.rpcs = rpcs && rpcs.length > 0 ? rpcs : DEFAULT_RPCS;
    this.activeRpc = this.rpcs[0];
    this.timeoutMs = timeoutMs;
    this.reqId = 1;
  }

  async callRpc(method, params) {
    let lastErr;
    const order = [this.activeRpc, ...this.rpcs.filter((r) => r !== this.activeRpc)];
    for (const url of order) {
      try {
        const res = await fetch(url, {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ jsonrpc: "2.0", id: this.reqId++, method, params }),
          signal: AbortSignal.timeout(this.timeoutMs),
        });
        if (!res.ok) throw new Error(`HTTP ${res.status}`);
        const json = await res.json();
        if (json.error) {
          const err = new Error(json.error.message || "RPC error");
          err.rpcError = json.error;
          throw err;
        }
        if (method === "eth_call" && (typeof json.result !== "string" || json.result === "0x" || json.result.length < 4)) {
          throw new Error("Empty eth_call response");
        }
        this.activeRpc = url;
        return json.result;
      } catch (e) {
        if (e.rpcError && (e.rpcError.data || /revert|execution reverted/i.test(e.message))) {
          throw e;
        }
        lastErr = e;
      }
    }
    throw lastErr || new Error("All RPC endpoints failed");
  }

  async ethCall(to, data, blockTag = "latest") {
    return this.callRpc("eth_call", [{ to, data }, blockTag]);
  }

  async tryEthCall(to, data, blockTag = "latest") {
    try {
      const result = await this.ethCall(to, data, blockTag);
      return { ok: true, result };
    } catch (e) {
      const info = decodeRevertError(e?.rpcError?.data || "", e.message || "Reverted");
      return { ok: false, ...info };
    }
  }

  async multicall(calls, blockTag = "latest", chunkSize = 80) {
    if (!calls || calls.length === 0) return [];
    const out = [];
    for (let i = 0; i < calls.length; i += chunkSize) {
      const slice = calls.slice(i, i + chunkSize);
      const raw = await this.ethCall(
        MULTICALL3,
        encodeMulticall3Aggregate3(
          slice.map((c) => ({ target: c.target, allowFailure: c.allowFailure !== false, callData: c.callData }))
        ),
        blockTag
      );
      const decoded = decodeMulticall3Aggregate3(raw);
      for (const r of decoded) {
        if (r.success && r.data && r.data !== "0x") {
          out.push({ ok: true, result: r.data });
        } else if (r.success) {
          out.push({ ok: true, result: "0x" });
        } else {
          out.push({ ok: false, ...decodeRevertError(r.data, "Reverted") });
        }
      }
    }
    return out;
  }
}
