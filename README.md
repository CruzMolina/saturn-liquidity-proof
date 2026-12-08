# Saturn Liquidity & Curator Proof

Permissionless, open-source market-structure infrastructure for **Saturn (`USDat` / `sUSDat`)** on Ethereum mainnet:

1. **Scheduled Exit Liquidity, Oracle & Curator Proof Dashboard (`public/index.html` + `collector/collect.mjs`)** — Zero-dependency Node 24 telemetry reading authoritative on-chain `IMorpho.market()` state, Morpho REST AdaptiveCurveIRM parameters, per-market `IMorphoOracle.price()` seizure math, real `eth_call` Curve CryptoPool / StableSwapNG / 3pool / Uniswap v3 QuoterV2 quotes, live Pendle `PT-sUSDat` and `PT-USDat` AMM quotes, on-chain net-of-queue vault cash (`StakedUSDat` − `WithdrawalQueueERC721` pending shares), Fluid Smart Lending Resolver (`fSL49`) Liquidity Layer reserves, and `STRConPriceOracle` tripwire headroom.
2. **Permissionless Multi-Collateral Morpho Liquidator (`contracts/src/SaturnMorphoLiquidator.sol`)** — Zero-inventory Morpho Blue `onMorphoLiquidate` callback liquidator covering **all Ethereum Saturn Morpho collateral types** (spot `sUSDat`, any Pendle `PT-sUSDat` maturity, and any Pendle `PT-USDat` maturity — validated against Pendle's mainnet market factory and automatically routing pre-maturity via `swapExactPtForToken()` and post-maturity via `redeemPyToToken()` on Pendle Router v4) across `USDC`, `USDT` (Curve 3pool), and `AUSD` (Uniswap v3 1bp) loan markets. Features on-chain chunk clamping with proportional slippage/profit floor scaling, collateral balance-delta accounting (no stray-balance sweeping), `WETH`-only `receive()`, gas-optimized approvals (zero-reset only on `USDT`), `maxBlock` deadlines, strict `minProfit`, and optional `block.coinbase` MEV builder tips (`0` = zero overhead).
3. **Live Mainnet Fork Proof Suite (`contracts/test/SaturnLiquidatorFork.t.sol`)** — 15 reproducible Foundry mainnet fork proofs covering whale-size 1-shot `sUSDat/USDC` (`$173.6k`), partial-chunk `sUSDat/USDT` (`$670k` whale), `sUSDat/AUSD` (`$25k`), `PT-sUSDat-14JAN2027/USDC` (`$100k`), `PT-USDat-14JAN2027/USDC` (`$150k`), `PT-USDat-14JAN2027/USDT` (`$150k`), post-maturity `PT-USDat` redemption after Jan 14, 2027 expiry, on-chain partial front-run chunk clamping with proportional floor scaling, optional MEV builder tips, and 6 safety reverts (including fake Pendle market and direct ETH rejection).
4. **Read-Only Liquidation Monitor (`bot/monitor.mjs`)** — Zero-key polling scanner tracking Morpho borrower health factors and per-market direct-Curve / Pendle liquidation margins.

## Quickstart

```bash
# 1. Refresh live Ethereum mainnet telemetry (zero npm install required, Node 20+)
npm run collect

# 2. Launch the interactive Curator Proof dashboard locally
npm run serve
# -> http://127.0.0.1:4173

# 3. Run the read-only Morpho liquidation monitor
npm run monitor

# 4. Run all 15 live Ethereum mainnet fork liquidation proofs (requires Foundry)
forge test --fork-url https://ethereum-rpc.publicnode.com --threads 2 -vv
```

## Notes on On-Chain Metrics

* **Net Unencumbered Vault USDat:** Verified directly on-chain as `StakedUSDat.usdatBalance()` minus estimated `USDat` needed for pending unprocessed `sUSDat` shares escrowed in `WithdrawalQueueERC721`. Per `StakedUSDat.redeemQueuedShares()`, processed unclaimed `USDat` is already deducted from `usdatBalance()` and segregated inside `WithdrawalQueueERC721` (displayed separately).
* **Per-Market Seizure Math:** Each Morpho market's liquidation ceiling uses that market's own live `IMorphoOracle.price()` and LLTV liquidation incentive factor (`LIF`), surfacing any oracle-vs-NAV haircut explicitly. Single-tx ceilings above Curve's available USDC reserves require arbitrageur / primary `USDat` (or backstop) replenishment between liquidations.
* **Fluid DEX 49:** Queried via Fluid’s Smart Lending Resolver (`getSmartLendingEntireData(fSL49)`) rather than `ERC20.balanceOf(DEX_49)`, since Fluid holds underlying reserves in its central Liquidity Layer.

## Disclaimer

This repository provides read-only on-chain telemetry and open-source smart contract/simulation tooling. Executable quotes reflect a single sampled Ethereum block and are not guaranteed execution commitments. `SaturnMorphoLiquidator.sol` is an undeployed, unaudited reference implementation — do not deploy to mainnet with production funds without independent security review.
