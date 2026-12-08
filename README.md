# Saturn Liquidity & Curator Proof

Permissionless, open-source market-structure infrastructure for **Saturn (`USDat` / `sUSDat`)** on Ethereum mainnet:

1. **Scheduled Exit Liquidity, Oracle & Curator Proof Dashboard (`public/index.html` + `collector/collect.mjs`)** — Zero-dependency Node 24 telemetry reading authoritative on-chain `IMorpho.market()` state, Morpho REST AdaptiveCurveIRM parameters, per-market `IMorphoOracle.price()` seizure math, real `eth_call` Curve CryptoPool / StableSwapNG / 3pool / Uniswap v3 QuoterV2 quotes, live Pendle `PT-sUSDat` and `PT-USDat` AMM quotes, on-chain net-of-queue vault cash (`StakedUSDat` − `WithdrawalQueueERC721` pending shares), Fluid Smart Lending Resolver (`fSL49`) Liquidity Layer reserves, and `STRConPriceOracle` tripwire headroom.
2. **Permissionless Multi-Collateral Morpho Liquidator (`contracts/src/SaturnMorphoLiquidator.sol`)** — Zero-inventory Morpho Blue `onMorphoLiquidate` callback liquidator covering **all Ethereum Saturn Morpho collateral types** (spot `sUSDat`, any Pendle `PT-sUSDat` maturity, and any Pendle `PT-USDat` maturity — validated against Pendle's mainnet market factory and automatically routing pre-maturity via `swapExactPtForToken()` and post-maturity via `redeemPyToToken()` on Pendle Router v4) across `USDC`, `USDT` (Curve 3pool), and `AUSD` (Uniswap v3 1bp) loan markets. Features on-chain chunk clamping with proportional slippage/profit floor scaling, collateral balance-delta accounting (no stray-balance sweeping), `WETH`-only `receive()`, gas-optimized approvals (zero-reset only on `USDT`), `maxBlock` deadlines, strict `minProfit`, and optional `block.coinbase` MEV builder tips (`0` = zero overhead).
3. **Permissionless Yield-Bearing Liquidation & Queue-Discount Backstop Vault (`contracts/src/SaturnBackstopVault.sol`)** — Immutable ERC-4626 `USDC` vault (`sbUSDC`) combining three 2017–2021 mechanisms for 2026 DeFi, hardened against adversarial MEV & oracle attacks:
   - **Idle Aave v3 yield (`aEthUSDC`):** Zero idle-capital drag and zero Saturn retainer while waiting for events.
   - **Canonical Morpho Blue allowlist + backstop liquidations (`KeeperDAO` / Stability Pool):** Strictly allowlists the 6 canonical Ethereum Saturn Morpho market IDs (blocking forged-oracle drain markets), pulls `USDC` from Aave v3 atomically inside `onMorphoLiquidate` to clear 100% of whale `sUSDat`, `PT-sUSDat`, and `PT-USDat` positions in 1 tx — queuing seized `sUSDat` into `WithdrawalQueueERC721` with `minSharePrice = 0` (plus a permissionless `refreshNftMinSharePrice()` safety valve so crash drawdowns never brick settlement) and supporting `holdPtToMaturity` to bypass **both** thin Curve depth *and* Pendle AMM's 96% `MarketProportionTooHigh` cap, with bounded keeper bounties (`<= 20%` of gross spread).
   - **Instant-exit `sWR` NFT discount clearing (`Veil` early-payout):** Purchases transferable `WithdrawalQueueERC721` (`sWR`) NFTs for instant `USDC` at a utilization-curved discount (`75–250 bps` pending; `40 bps` processed > `25 bps` max Curve unwind), clears limit-blocked `minSharePrice` floors to `0`, enforces a `$5,000` minimum ticket/partial-chunk floor across all three NFT-minting entry points (`buyQueuedNft`, partial `liquidateToBackstop`, and partial `settleHeldPt`), and reserves `>= 50%` of vault NAV and `48/64` NFT slots exclusively for Morpho liquidations.
   - **Anti-JIT MEV & zero-KYB par-unwind:** Vests realized non-Aave gains (including `settleHeldPt()` oracle-to-par pops) linearly over 24h (0-wei instant NAV jump) alongside a 1h self-deposit hold/transfer lock (preventing third-party `deposit(1, victim)` lockout griefing), and exposes `fillUsdatForUsdc()` (5 bps spread) so any whitelisted `PYUSDx` MM/solver can atomically deliver `USDC` for settled vault `USDat` without KYB on the vault itself.
4. **Live Mainnet Fork Proof Suites (29/29 Passing — `contracts/test/SaturnLiquidatorFork.t.sol` + `contracts/test/SaturnBackstopFork.t.sol`)** —
   - **15 zero-inventory liquidator proofs:** 1-shot `sUSDat/USDC` (`$173.6k`), partial-chunk `sUSDat/USDT` (`$670k` whale), `sUSDat/AUSD` (`$25k`), `PT-sUSDat-14JAN2027/USDC` (`$100k`), `PT-USDat-14JAN2027/USDC` (`$150k`), `PT-USDat-14JAN2027/USDT` (`$150k`), post-maturity `PT-USDat` redemption, partial front-run chunk clamping, optional MEV builder tips, and 6 safety reverts.
   - **14 backstop vault, exploit-regression, & `PYUSDx` Hop 1/2 proofs:** 100% 1-shot `$670k` `sUSDat/USDT` whale liquidation + full queue settlement + 24h vesting (`+$23.14k` net LP profit), 100% 1-shot `$770k` `PT-sUSDat` whale via `holdPtToMaturity` + pre-maturity drip with `-5.5%` haircut pop vesting (`+$25.57k` gross LP profit), 100% 1-shot `$3.53M` `PT-USDat` whale + Jan 14, 2027 1:1 Pendle redemption (`+$107.78k` realized LP profit), limit-blocked `sWR` instant-exit (`+$717` at `75 bps`), processed `sWR` instant-exit (`40 bps` > `25 bps` max Curve slippage -> `+$71.60` realized profit), 30-day idle Aave v3 yield + 50% utilization cap, **`USDat → PYUSDx` Hop 1 atomic 1:1 / Hop 2 MoonPay `ISSUER_ROLE` KYB-gate proof**, plus explicit exploit regressions blocking fake `$100M`-oracle Morpho markets, `$9.60` dust-NFT slot griefing, zero-capital partial dust-chunk griefing on `liquidateToBackstop` & `settleHeldPt`, same-block `$10M` JIT deposit sandwiches, `-6%` STRC crash-drawdown queue bricking, and `$0.000001` `deposit(1, victim)` LP lockout griefing.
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

# 4. Run all 29 live Ethereum mainnet fork proofs (requires Foundry)
forge test --fork-url https://ethereum-rpc.publicnode.com --threads 2 -vv
```

## Notes on On-Chain Metrics

* **Net Unencumbered Vault USDat:** Verified directly on-chain as `StakedUSDat.usdatBalance()` minus estimated `USDat` needed for pending unprocessed `sUSDat` shares escrowed in `WithdrawalQueueERC721`. Per `StakedUSDat.redeemQueuedShares()`, processed unclaimed `USDat` is already deducted from `usdatBalance()` and segregated inside `WithdrawalQueueERC721` (displayed separately).
* **Per-Market Seizure Math:** Each Morpho market's liquidation ceiling uses that market's own live `IMorphoOracle.price()` and LLTV liquidation incentive factor (`LIF`), surfacing any oracle-vs-NAV haircut explicitly. Single-tx ceilings above Curve's available USDC reserves require arbitrageur / primary `USDat` (or backstop) replenishment between liquidations.
* **Fluid DEX 49:** Queried via Fluid’s Smart Lending Resolver (`getSmartLendingEntireData(fSL49)`) rather than `ERC20.balanceOf(DEX_49)`, since Fluid holds underlying reserves in its central Liquidity Layer.

## Disclaimer

This repository provides read-only on-chain telemetry and open-source smart contract/simulation tooling. Executable quotes reflect a single sampled Ethereum block and are not guaranteed execution commitments. `SaturnMorphoLiquidator.sol` and `SaturnBackstopVault.sol` are undeployed, unaudited reference implementations — do not deploy to mainnet with production funds without independent security review.
