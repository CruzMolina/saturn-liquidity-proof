# Saturn Liquidity & Curator Proof

Permissionless, open-source market-structure infrastructure for **Saturn (`USDat` / `sUSDat`)** on Ethereum mainnet:

1. **Scheduled Exit Liquidity, Oracle & Curator Proof Dashboard (`public/index.html` + `collector/collect.mjs`)** — Zero-dependency Node 24 telemetry reading authoritative on-chain `IMorpho.market()` state, Morpho REST AdaptiveCurveIRM parameters, per-market `IMorphoOracle.price()` seizure math, real `eth_call` Curve CryptoPool / StableSwapNG / 3pool / Uniswap v3 QuoterV2 quotes, live Pendle `PT-sUSDat` and `PT-USDat` AMM quotes, on-chain net-of-queue vault cash (`StakedUSDat` − `WithdrawalQueueERC721` pending shares), Fluid Smart Lending Resolver (`fSL49`) Liquidity Layer reserves, and `STRConPriceOracle` tripwire headroom.
2. **Permissionless Multi-Collateral Morpho Liquidator (`contracts/src/SaturnMorphoLiquidator.sol`)** — Zero-inventory Morpho Blue `onMorphoLiquidate` callback liquidator covering **all Ethereum Saturn Morpho collateral types** (spot `sUSDat`, any Pendle `PT-sUSDat` maturity, and any Pendle `PT-USDat` maturity — validated against Pendle's mainnet market factory and automatically routing pre-maturity via `swapExactPtForToken()` and post-maturity via `redeemPyToToken()` on Pendle Router v4) across `USDC`, `USDT` (Curve 3pool), and `AUSD` (Uniswap v3 1bp) loan markets. Features on-chain chunk clamping with proportional slippage scaling and an **unscaled absolute `minProfit` gas/profit floor**, collateral balance-delta accounting (no stray-balance sweeping), `WETH`-only `receive()`, gas-optimized approvals (zero-reset only on `USDT`), `maxBlock` deadlines, and optional `block.coinbase` MEV builder tips (`0` = zero overhead).
3. **Permissionless Yield-Bearing Liquidation & Queue-Discount Backstop Vault (`contracts/src/SaturnBackstopVault.sol`)** — Immutable ERC-4626 `USDC` vault (`sbUSDC`, `22.6 KB` runtime bytecode, Cancun transient guards) combining three 2017–2021 mechanisms for 2026 DeFi, hardened against adversarial MEV, oracle, & slot-griefing attacks:
   - **Idle Aave v3 yield (`aEthUSDC`):** Zero idle-capital drag and zero Saturn retainer while waiting for events.
   - **Canonical Morpho Blue allowlist + backstop liquidations (`KeeperDAO` / Stability Pool):** Strictly allowlists the 6 canonical Ethereum Saturn Morpho market IDs (blocking forged-oracle drain markets), pulls `USDC` from Aave v3 atomically inside `onMorphoLiquidate` to clear 100% of whale `sUSDat`, `PT-sUSDat`, and `PT-USDat` positions in 1 tx — enforcing a `+25 bps` hard peg cap on `USDT`/`AUSD` sourcing and a Pendle 900s TWAP floor (`-150 bps`) on pre-maturity `PT-sUSDat` AMM unwinds, queuing `>= $5,000` seized `sUSDat` with `minSharePrice = 0` while batching `< $5,000` small full liquidations into `trackedSpotSusdat` (blocking Sybil 64-slot DoS and 1-wei `sUSDat` weekend-oracle donation bricks), supporting `holdPtToMaturity` (with a 15-PT min remainder guard) to bypass **both** thin Curve depth *and* Pendle AMM's 96% `MarketProportionTooHigh` cap, and paying bounded keeper bounties (`<= 20%` of gross spread, net of the 50 bps vault profit floor).
   - **Instant-exit `sWR` NFT discount clearing (`Veil` early-payout):** Purchases transferable `WithdrawalQueueERC721` (`sWR`) NFTs for instant `USDC` at a midpoint-utilization discount (`75–250 bps` pending; `40 bps` processed > `15 bps` max Curve unwind), circuit-breaks if Curve `USDat/USDC` depegs `> 50 bps`, clears limit-blocked `minSharePrice` floors to `0`, properly values `InProgress` NFTs and prunes `Cancelled` NFTs via `pruneInactiveNft()`, enforces a `$5,000` minimum ticket/partial-chunk floor, reserves `>= 50%` of vault NAV and `48/64` NFT slots exclusively for Morpho liquidations, and blocks 1h flash-deposit reserve dilution via a 24h post-utilization withdrawal/transfer guard.
   - **Anti-JIT & back-runner MEV defense + zero-KYB solver priority rail:** Prices new `deposit()` shares at `grossAssets()` (blocking post-liquidation back-runners from stealing unvested profits) while pricing `withdraw()`/`redeem()` at `totalAssets() = grossAssets() - unvestedProfit()` with weighted-average 24h vesting and a 1h self-deposit hold lock; gives `fillUsdatForUsdc()` (`5 bps` spread, rounded up) a `2h` priority window ahead of permissionless Curve unwind (`15 bps` max discount) so whitelisted `PYUSDx` solvers unwind settled `USDat` without KYB on the vault itself.
4. **Live Mainnet Fork Proof Suites (36/36 Passing — `contracts/test/SaturnLiquidatorFork.t.sol` + `contracts/test/SaturnBackstopFork.t.sol`)** —
   - **15 zero-inventory liquidator proofs:** 1-shot `sUSDat/USDC` (`$173.6k`), partial-chunk `sUSDat/USDT` (`$670k` whale), `sUSDat/AUSD` (`$25k`), `PT-sUSDat-14JAN2027/USDC` (`$100k`), `PT-USDat-14JAN2027/USDC` (`$150k`), `PT-USDat-14JAN2027/USDT` (`$150k`), post-maturity `PT-USDat` redemption, partial front-run chunk clamping with unscaled `minProfit`, optional MEV builder tips, and 6 safety reverts.
   - **21 backstop vault, exploit-regression, & `PYUSDx` Hop 1/2 proofs:** 100% 1-shot `$670k` `sUSDat/USDT` whale liquidation + full queue settlement + 24h vesting, 100% 1-shot `$770k` `PT-sUSDat` whale via `holdPtToMaturity` + pre-maturity drip with `-5.5%` haircut pop vesting, 100% 1-shot `$3.53M` `PT-USDat` whale + Jan 14, 2027 1:1 Pendle redemption, limit-blocked & processed `sWR` instant-exit, 30-day idle Aave v3 yield + 50% utilization cap, **`USDat → PYUSDx` Hop 1 atomic 1:1 / Hop 2 MoonPay `ISSUER_ROLE` KYB-gate proof**, plus 13 explicit exploit regressions covering fake `$100M`-oracle markets, dust-NFT & partial dust-chunk griefing, same-block `$10M` JIT front-running, post-liquidation `$10M` back-running, `InProgress` NFT NAV valuation, 1h deposit-dilution reserve bypass, 2h Curve-unwind solver priority window, `+25 bps` stablecoin peg cap & Pendle 900s TWAP sandwich floors, Sybil small-liquidation slot batching, 1-wei `sUSDat` donation weekend-oracle resilience, 1-wei PT remainder trapping, `Cancelled` NFT pruning, `USDat` Curve depeg circuit-breaker, `-6%` STRC crash-drawdown settlement, and `deposit(1, victim)` LP lockout griefing.
5. **Read-Only Liquidation Monitor (`bot/monitor.mjs`)** — Zero-key polling scanner tracking Morpho borrower health factors and per-market direct-Curve / Pendle liquidation margins.

## Quickstart

```bash
# 1. Refresh live Ethereum mainnet telemetry (zero npm install required, Node 20+)
npm run collect

# 2. Launch the interactive Curator Proof dashboard locally
npm run serve
# -> http://127.0.0.1:4173

# 3. Run the read-only Morpho liquidation monitor
npm run monitor

# 4. Run all 36 live Ethereum mainnet fork proofs (requires Foundry)
forge test --fork-url https://ethereum-rpc.publicnode.com --threads 2 -vv
```

## Notes on On-Chain Metrics

* **Net Unencumbered Vault USDat:** Verified directly on-chain as `StakedUSDat.usdatBalance()` minus estimated `USDat` needed for pending unprocessed `sUSDat` shares escrowed in `WithdrawalQueueERC721`. Per `StakedUSDat.redeemQueuedShares()`, processed unclaimed `USDat` is already deducted from `usdatBalance()` and segregated inside `WithdrawalQueueERC721` (displayed separately).
* **Per-Market Seizure Math:** Each Morpho market's liquidation ceiling uses that market's own live `IMorphoOracle.price()` and LLTV liquidation incentive factor (`LIF`), surfacing any oracle-vs-NAV haircut explicitly. Single-tx ceilings above Curve's available USDC reserves require arbitrageur / primary `USDat` (or backstop) replenishment between liquidations.
* **Fluid DEX 49:** Queried via Fluid’s Smart Lending Resolver (`getSmartLendingEntireData(fSL49)`) rather than `ERC20.balanceOf(DEX_49)`, since Fluid holds underlying reserves in its central Liquidity Layer.

## Disclaimer

This repository provides read-only on-chain telemetry and open-source smart contract/simulation tooling. Executable quotes reflect a single sampled Ethereum block and are not guaranteed execution commitments. `SaturnMorphoLiquidator.sol` and `SaturnBackstopVault.sol` are undeployed, unaudited reference implementations — do not deploy to mainnet with production funds without independent security review.
