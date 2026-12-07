# Saturn Liquidity & Curator Proof

Permissionless, open-source market-structure infrastructure for **Saturn (`USDat` / `sUSDat`)** on Ethereum mainnet:

1. **Live Exit Liquidity, Oracle & Curator Proof Dashboard (`public/index.html` + `collector/collect.mjs`)** — Zero-dependency Node 24 telemetry reading authoritative on-chain `IMorpho.market()` state, per-market `IMorphoOracle.price()` seizure math, real `eth_call` Curve CryptoPool / StableSwapNG / 3pool quotes, live Pendle `PT-sUSDat` AMM quotes, Fluid Smart Lending Resolver (`fSL49`) Liquidity Layer reserves, and `STRConPriceOracle` tripwire headroom.
2. **Permissionless Curve-Routed Multi-Market Morpho Liquidator (`contracts/src/SaturnMorphoLiquidator.sol`)** — Zero-inventory Morpho Blue `onMorphoLiquidate` callback liquidator for Ethereum `sUSDat` collateral markets (`USDC`, `USDT` via Curve 3pool, `AUSD` via Uniswap v3 1bp) with full or partial chunk sizing (`seizedAssets` or `repaidShares`), optional `block.coinbase` MEV builder ETH tips (for Flashbots / MEV-Share bundles), non-standard ERC-20 (`USDT`) approval safety, `maxBlock` deadlines, and strict `minProfit` enforcement.
3. **Live Mainnet Fork Proof Suite (`contracts/test/SaturnLiquidatorFork.t.sol`)** — Reproducible Foundry fork proofs covering whale-size 1-shot `sUSDat/USDC` liquidation (`$173.6k`), whale-size partial-chunk `sUSDat/USDT` liquidation (`$670k` position, `seizedAssets` mode), `sUSDat/AUSD` liquidation, MEV `block.coinbase` ETH builder tips, and safety reverts.
4. **Read-Only Liquidation Monitor (`bot/monitor.mjs`)** — Zero-key polling scanner tracking Morpho borrower health factors and per-market direct-Curve liquidation margins.

## Quickstart

```bash
# 1. Refresh live Ethereum mainnet telemetry (zero npm install required, Node 20+)
npm run collect

# 2. Launch the interactive Curator Proof dashboard locally
npm run serve
# -> http://127.0.0.1:4173

# 3. Run the read-only Morpho liquidation monitor
npm run monitor

# 4. Run live Ethereum mainnet fork liquidation proofs (requires Foundry)
npm run test:fork
```

## Notes on On-Chain Metrics

* **Gross Vault USDat (Shared):** Displays `sUSDat.usdatBalance()`, which is gross shared vault cash and does not subtract pending or processed withdrawal queue claims.
* **Per-Market Seizure Math:** Each Morpho market's liquidation clearance uses that market's own live `IMorphoOracle.price()` and LLTV liquidation incentive factor (`LIF`), surfacing any oracle-vs-NAV haircut explicitly.
* **Fluid DEX 49:** Queried via Fluid’s Smart Lending Resolver (`getSmartLendingEntireData(fSL49)`) rather than `ERC20.balanceOf(DEX_49)`, since Fluid holds underlying reserves in its central Liquidity Layer.

## Disclaimer

This repository provides read-only on-chain telemetry and open-source smart contract/simulation tooling. Executable quotes reflect a single sampled Ethereum block and are not guaranteed execution commitments. Do not deploy contracts to mainnet with production searchers or funds without independent security review.
