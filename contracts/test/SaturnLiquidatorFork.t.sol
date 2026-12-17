// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {SaturnMorphoLiquidator, IMorpho, IERC20, IPendleRouterV4} from "../src/SaturnMorphoLiquidator.sol";

interface Vm {
    function record() external;
    function accesses(address) external returns (bytes32[] memory, bytes32[] memory);
    function load(address, bytes32) external view returns (bytes32);
    function store(address, bytes32, bytes32) external;
    function expectRevert() external;
    function expectRevert(bytes4) external;
    function expectPartialRevert(bytes4) external;
    function expectRevert(bytes calldata) external;
    function coinbase(address newCoinbase) external;
    function warp(uint256 newTimestamp) external;
    function mockCall(address callee, bytes calldata data, bytes calldata returnData) external;
    function startPrank(address sender) external;
    function stopPrank() external;
}

interface IMorphoFull is IMorpho {
    function accrueInterest(MarketParams memory marketParams) external;

    function market(bytes32 id)
        external
        view
        returns (
            uint128 totalSupplyAssets,
            uint128 totalSupplyShares,
            uint128 totalBorrowAssets,
            uint128 totalBorrowShares,
            uint128 lastUpdate,
            uint128 fee
        );

    function supply(
        MarketParams memory marketParams,
        uint256 assets,
        uint256 shares,
        address onBehalf,
        bytes calldata data
    ) external returns (uint256 assetsSupplied, uint256 sharesSupplied);

    function supplyCollateral(
        MarketParams memory marketParams,
        uint256 assets,
        address onBehalf,
        bytes calldata data
    ) external;

    function borrow(
        MarketParams memory marketParams,
        uint256 assets,
        uint256 shares,
        address onBehalf,
        address receiver
    ) external returns (uint256 assetsBorrowed, uint256 sharesBorrowed);
}

interface IMorphoOracle {
    function price() external view returns (uint256);
}

interface IVault {
    function usdatBalance() external view returns (uint256);
}

/// @notice Live Ethereum mainnet fork proof suite for SaturnMorphoLiquidator (v2 — 100% Morpho coverage).
/// @dev Covers spot sUSDat (USDC/USDT/AUSD), Pendle PT-sUSDat-14JAN2027/USDC, Pendle PT-USDat-14JAN2027/USDC,
///      Pendle PT-USDat-14JAN2027/USDT, partial front-run chunk clamping, MEV builder tips, and safety reverts.
contract SaturnLiquidatorForkTest {
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    address private constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address private constant SUSDAT = 0xD166337499E176bbC38a1FBd113Ab144e5bd2Df7;
    address private constant PENDLE_SUSDAT_MKT = 0xb6FE0F0811931A38Aa97534BaC3C147437223e38;
    address private constant PENDLE_USDAT_MKT = 0x4cCF6deB3d1895373f604b418fF55d8AdAE8b846;

    bytes32 private constant MARKET_SUSDAT_USDC =
        0x3c4a46caa1a56d375228b3bac4c744ff858e387c78e59c54ccfb32e251d00320;
    bytes32 private constant MARKET_SUSDAT_USDT =
        0x9c714afc680250b6f9ecf759bf1c66ae36830a883194017453c9cb9c123d901f;
    bytes32 private constant MARKET_SUSDAT_AUSD =
        0x582fdc4176da0ab5c65e086603ab9ecd9188e889e16efef6e35854cf14e15065;
    bytes32 private constant MARKET_PT_SUSDAT_USDC =
        0x7fb1a1db36cc77c1488cd79915ce05ee56c8d256515c20caae926ba74edc4687;
    bytes32 private constant MARKET_PT_USDAT_USDC =
        0xc7e49dd404825da16988955201ed22ecf8a7b25f0337db8a698d70d7a9f343ea;
    bytes32 private constant MARKET_PT_USDAT_USDT =
        0xd8dd3e1d051eee97d1353a113982afac90612c775f393edea45ef7f20caec489;

    // Public protocol contracts used ONLY on private fork to seed synthetic positions without touching
    // Curve pools, Pendle pools, or private user wallets.
    address private constant SY_SUSDAT_DONOR = 0x8917F8c7Feb840b5837EDC7e128123baa2f289F9;
    address private constant AAVE_USDC_POOL = 0x98C23E9d8f34FEFb1B7BD6a91B7FF122F4e16F5c;
    address private constant AAVE_USDT_POOL = 0x23878914EFE38d27C4D67Ab83ed1b93A74D4086a;

    address private constant LENDER = address(0xAAA101);
    address private constant BORROWER = address(0xBEEF01);
    address private constant SEARCHER = address(0xCAFE01);
    address private constant BUILDER = address(0xB11D01);

    SaturnMorphoLiquidator private liquidator;

    event log_named_uint(string key, uint256 value);

    function setUp() external {
        liquidator = new SaturnMorphoLiquidator();
    }

    function _safeApprove(address token, address spender, uint256 amount) internal {
        (bool ok0, bytes memory res0) =
            token.call(abi.encodeCall(IERC20.approve, (spender, 0)));
        require(ok0 && (res0.length == 0 || abi.decode(res0, (bool))), "approve0 failed");
        (bool ok1, bytes memory res1) =
            token.call(abi.encodeCall(IERC20.approve, (spender, amount)));
        require(ok1 && (res1.length == 0 || abi.decode(res1, (bool))), "approve1 failed");
    }

    function _safeTransfer(address token, address to, uint256 amount) internal {
        (bool ok, bytes memory res) =
            token.call(abi.encodeCall(IERC20.transfer, (to, amount)));
        require(ok && (res.length == 0 || abi.decode(res, (bool))), "transfer failed");
    }

    function _ensureMarketLiquidity(bytes32 marketId, uint256 neededLoanAssets) internal {
        IMorpho.MarketParams memory mp = IMorphoFull(MORPHO).idToMarketParams(marketId);
        (uint128 sup,, uint128 bor,,,) = IMorphoFull(MORPHO).market(marketId);
        uint256 idle = sup > bor ? uint256(sup - bor) : 0;
        if (idle >= neededLoanAssets) return;

        uint256 topUp = neededLoanAssets - idle + 10_000e6;
        address donor = mp.loanToken == liquidator.USDC()
            ? AAVE_USDC_POOL
            : mp.loanToken == liquidator.USDT() ? AAVE_USDT_POOL : MORPHO;

        VM.startPrank(donor);
        _safeTransfer(mp.loanToken, LENDER, topUp);
        VM.stopPrank();

        VM.startPrank(LENDER);
        _safeApprove(mp.loanToken, MORPHO, topUp);
        IMorphoFull(MORPHO).supply(mp, topUp, 0, LENDER, bytes(""));
        VM.stopPrank();
    }

    // Fund BORROWER with synthetic collateral without disturbing Curve or Pendle AMM reserves.
    // For spot sUSDat: transfer from SY-sUSDat. For Pendle PT: transfer from Morpho Blue (which already holds millions of PT as collateral!).
    function _seedCollateral(address collateralToken, uint256 amount) internal {
        address donor = collateralToken == SUSDAT ? SY_SUSDAT_DONOR : MORPHO;
        require(IERC20(collateralToken).balanceOf(donor) >= amount, "insufficient collateral donor");
        VM.startPrank(donor);
        IERC20(collateralToken).transfer(BORROWER, amount);
        VM.stopPrank();
    }

    function _createLiquidatablePosition(bytes32 marketId, uint256 borrowAmount)
        internal
        returns (uint128 borrowShares, uint128 distressedCollat)
    {
        _ensureMarketLiquidity(marketId, borrowAmount);

        IMorpho.MarketParams memory mp = IMorphoFull(MORPHO).idToMarketParams(marketId);
        IMorphoFull(MORPHO).accrueInterest(mp);

        uint256 oraclePrice = IMorphoOracle(mp.oracle).price();
        require(oraclePrice > 0, "oracle unavailable");

        uint256 minCollateral = (borrowAmount * 1e36 / oraclePrice) * 1e18 / mp.lltv;
        uint256 healthyCollateral = (minCollateral * 125) / 100;

        _seedCollateral(mp.collateralToken, healthyCollateral);

        VM.startPrank(BORROWER);
        IERC20(mp.collateralToken).approve(MORPHO, healthyCollateral);
        IMorphoFull(MORPHO).supplyCollateral(mp, healthyCollateral, BORROWER, bytes(""));
        (, uint256 shares) = IMorphoFull(MORPHO).borrow(mp, borrowAmount, 0, BORROWER, BORROWER);
        VM.stopPrank();

        VM.record();
        (, uint128 recordedShares, uint128 oldCollat) = IMorphoFull(MORPHO).position(marketId, BORROWER);
        (bytes32[] memory slots,) = VM.accesses(MORPHO);

        distressedCollat = uint128((minCollateral * 999) / 1000);
        bytes32 oldWord = bytes32(uint256(recordedShares) | (uint256(oldCollat) << 128));
        bytes32 newWord = bytes32(uint256(recordedShares) | (uint256(distressedCollat) << 128));

        bool updated;
        for (uint256 i; i < slots.length; ++i) {
            if (VM.load(MORPHO, slots[i]) == oldWord) {
                VM.store(MORPHO, slots[i], newWord);
                updated = true;
                break;
            }
        }
        require(updated, "failed to locate position storage slot");
        require(shares == recordedShares, "share mismatch");
        return (recordedShares, distressedCollat);
    }

    // ---- 1. Spot sUSDat/USDC Whale 1-Shot ($173.6k representative whale size) ----
    function testUsdcWhale173kOneShotLiquidation() external {
        (uint128 shares,) = _createLiquidatablePosition(MARKET_SUSDAT_USDC, 173_590e6);
        uint256 vaultCashBefore = IVault(SUSDAT).usdatBalance();

        (uint256 seized, uint256 repaid, uint256 profit) = liquidator.liquidate(
            SaturnMorphoLiquidator.LiquidationParams({
                marketId: MARKET_SUSDAT_USDC,
                borrower: BORROWER,
                pendleMarket: address(0),
                seizedAssets: 0,
                repaidShares: shares,
                minUnderlyingOut: 0,
                minUsdcOut: 173_590e6,
                minLoanOut: 173_590e6,
                minProfit: 500e6,
                coinbasePaymentWei: 0,
                maxUsdcForCoinbase: 0,
                maxBlock: block.number,
                recipient: SEARCHER
            })
        );

        (, uint128 remShares,) = IMorphoFull(MORPHO).position(MARKET_SUSDAT_USDC, BORROWER);
        require(remShares == 0, "whale USDC debt not cleared");
        require(IVault(SUSDAT).usdatBalance() == vaultCashBefore, "vault cash touched");
        emit log_named_uint("WHALE_USDC_173k_profit_USDC", profit);
        emit log_named_uint("WHALE_USDC_173k_seized_sUSDat", seized);
        emit log_named_uint("WHALE_USDC_173k_repaid_USDC", repaid);
    }

    // ---- 2. Spot sUSDat/USDT Whale Partial Chunk ($670k position -> 50k sUSDat chunk) ----
    function testUsdtWhale670kPartialChunkLiquidation() external {
        _createLiquidatablePosition(MARKET_SUSDAT_USDT, 670_000e6);

        (uint256 seized, uint256 repaid, uint256 profit) = liquidator.liquidate(
            SaturnMorphoLiquidator.LiquidationParams({
                marketId: MARKET_SUSDAT_USDT,
                borrower: BORROWER,
                pendleMarket: address(0),
                seizedAssets: 50_000e18,
                repaidShares: 0,
                minUnderlyingOut: 0,
                minUsdcOut: 40_000e6,
                minLoanOut: 40_000e6,
                minProfit: 100e6,
                coinbasePaymentWei: 0,
                maxUsdcForCoinbase: 0,
                maxBlock: block.number,
                recipient: SEARCHER
            })
        );

        (, uint128 remShares,) = IMorphoFull(MORPHO).position(MARKET_SUSDAT_USDT, BORROWER);
        require(remShares > 0 && seized == 50_000e18, "partial chunk mismatch");
        emit log_named_uint("WHALE_USDT_670k_chunk_profit_USDT", profit);
        emit log_named_uint("WHALE_USDT_670k_chunk_repaid_USDT", repaid);
    }

    // ---- 3. Spot sUSDat/AUSD Atomic Liquidation (Curve -> UniV3 1bp) ----
    function testAusdMarketAtomicLiquidation25k() external {
        (uint128 shares,) = _createLiquidatablePosition(MARKET_SUSDAT_AUSD, 25_000e6);

        (,, uint256 profit) = liquidator.liquidate(
            SaturnMorphoLiquidator.LiquidationParams({
                marketId: MARKET_SUSDAT_AUSD,
                borrower: BORROWER,
                pendleMarket: address(0),
                seizedAssets: 0,
                repaidShares: shares,
                minUnderlyingOut: 0,
                minUsdcOut: 25_000e6,
                minLoanOut: 25_000e6,
                minProfit: 100e6,
                coinbasePaymentWei: 0,
                maxUsdcForCoinbase: 0,
                maxBlock: block.number,
                recipient: SEARCHER
            })
        );
        emit log_named_uint("AUSD_25k_profit_AUSD", profit);
    }

    // ---- 4. Pendle PT-sUSDat-14JAN2027 / USDC Atomic Liquidation ($100k via Pendle Router v4 -> Curve) ----
    function testPtSusdatUsdcAtomicLiquidation100k() external {
        (uint128 shares,) = _createLiquidatablePosition(MARKET_PT_SUSDAT_USDC, 100_000e6);

        (uint256 seizedPt, uint256 repaid, uint256 profit) = liquidator.liquidate(
            SaturnMorphoLiquidator.LiquidationParams({
                marketId: MARKET_PT_SUSDAT_USDC,
                borrower: BORROWER,
                pendleMarket: PENDLE_SUSDAT_MKT,
                seizedAssets: 0,
                repaidShares: shares,
                minUnderlyingOut: 100_000e18,
                minUsdcOut: 100_000e6,
                minLoanOut: 100_000e6,
                minProfit: 1_000e6,
                coinbasePaymentWei: 0,
                maxUsdcForCoinbase: 0,
                maxBlock: block.number,
                recipient: SEARCHER
            })
        );

        (, uint128 remShares,) = IMorphoFull(MORPHO).position(MARKET_PT_SUSDAT_USDC, BORROWER);
        require(remShares == 0, "PT-sUSDat debt not cleared");
        require(IERC20(liquidator.USDC()).balanceOf(SEARCHER) == profit, "PT-sUSDat profit mismatch");
        emit log_named_uint("PT_SUSDAT_100k_seized_PT", seizedPt);
        emit log_named_uint("PT_SUSDAT_100k_repaid_USDC", repaid);
        emit log_named_uint("PT_SUSDAT_100k_profit_USDC", profit);
    }

    // ---- 5. Pendle PT-USDat-14JAN2027 / USDC Atomic Liquidation ($150k via Pendle Router v4 -> Curve StableSwapNG) ----
    function testPtUsdatUsdcAtomicLiquidation150k() external {
        (uint128 shares,) = _createLiquidatablePosition(MARKET_PT_USDAT_USDC, 150_000e6);

        (uint256 seizedPt, uint256 repaid, uint256 profit) = liquidator.liquidate(
            SaturnMorphoLiquidator.LiquidationParams({
                marketId: MARKET_PT_USDAT_USDC,
                borrower: BORROWER,
                pendleMarket: PENDLE_USDAT_MKT,
                seizedAssets: 0,
                repaidShares: shares,
                minUnderlyingOut: 150_000e6,
                minUsdcOut: 150_000e6,
                minLoanOut: 150_000e6,
                minProfit: 1_500e6,
                coinbasePaymentWei: 0,
                maxUsdcForCoinbase: 0,
                maxBlock: block.number,
                recipient: SEARCHER
            })
        );

        (, uint128 remShares,) = IMorphoFull(MORPHO).position(MARKET_PT_USDAT_USDC, BORROWER);
        require(remShares == 0, "PT-USDat/USDC debt not cleared");
        emit log_named_uint("PT_USDAT_USDC_150k_seized_PT", seizedPt);
        emit log_named_uint("PT_USDAT_USDC_150k_repaid_USDC", repaid);
        emit log_named_uint("PT_USDAT_USDC_150k_profit_USDC", profit);
    }

    // ---- 6. Pendle PT-USDat-14JAN2027 / USDT Atomic Liquidation ($150k via Pendle -> Curve -> 3pool USDT) ----
    function testPtUsdatUsdtAtomicLiquidation150k() external {
        (uint128 shares,) = _createLiquidatablePosition(MARKET_PT_USDAT_USDT, 150_000e6);

        (uint256 seizedPt, uint256 repaid, uint256 profit) = liquidator.liquidate(
            SaturnMorphoLiquidator.LiquidationParams({
                marketId: MARKET_PT_USDAT_USDT,
                borrower: BORROWER,
                pendleMarket: PENDLE_USDAT_MKT,
                seizedAssets: 0,
                repaidShares: shares,
                minUnderlyingOut: 150_000e6,
                minUsdcOut: 150_000e6,
                minLoanOut: 150_000e6,
                minProfit: 1_500e6,
                coinbasePaymentWei: 0,
                maxUsdcForCoinbase: 0,
                maxBlock: block.number,
                recipient: SEARCHER
            })
        );

        (, uint128 remShares,) = IMorphoFull(MORPHO).position(MARKET_PT_USDAT_USDT, BORROWER);
        require(remShares == 0, "PT-USDat/USDT debt not cleared");
        emit log_named_uint("PT_USDAT_USDT_150k_seized_PT", seizedPt);
        emit log_named_uint("PT_USDAT_USDT_150k_repaid_USDT", repaid);
        emit log_named_uint("PT_USDAT_USDT_150k_profit_USDT", profit);
    }

    // ---- 7. On-Chain Chunk Clamping + Proportional Floor Scaling (Partial Front-Run Resilience) ----
    function testChunkClampingWithProportionalFloorScaling() external {
        (uint128 shares,) = _createLiquidatablePosition(MARKET_SUSDAT_USDC, 40_000e6);

        // Request 2x actual borrow shares WITH full 2x ($80k) slippage thresholds and absolute $500 profit floor!
        // Contract clamps shares to live balance, scales minUsdcOut/minLoanOut by 50%, and keeps minProfit unscaled.
        (, uint256 repaid, uint256 profit) = liquidator.liquidate(
            SaturnMorphoLiquidator.LiquidationParams({
                marketId: MARKET_SUSDAT_USDC,
                borrower: BORROWER,
                pendleMarket: address(0),
                seizedAssets: 0,
                repaidShares: uint256(shares) * 2,
                minUnderlyingOut: 0,
                minUsdcOut: 80_000e6,  // Scales proportionally to 40_000e6
                minLoanOut: 80_000e6,  // Scales proportionally to 40_000e6
                minProfit: 500e6,      // Unscaled absolute gas/profit floor
                coinbasePaymentWei: 0,
                maxUsdcForCoinbase: 0,
                maxBlock: block.number,
                recipient: SEARCHER
            })
        );

        (, uint128 remShares,) = IMorphoFull(MORPHO).position(MARKET_SUSDAT_USDC, BORROWER);
        require(remShares == 0 && repaid >= 40_000e6 && profit >= 500e6, "clamped liquidation failed");
        emit log_named_uint("CLAMPED_repaid_USDC", repaid);
        emit log_named_uint("CLAMPED_profit_USDC", profit);
    }

    // ---- 8. Post-Maturity Pendle PT Redemption Proof (After Jan 14, 2027 Expiry via redeemPyToToken) ----
    function testPostMaturityPtUsdatRedemptionAfterExpiry() external {
        (uint128 shares,) = _createLiquidatablePosition(MARKET_PT_USDAT_USDC, 100_000e6);
        IMorpho.MarketParams memory mp = IMorphoFull(MORPHO).idToMarketParams(MARKET_PT_USDAT_USDC);
        uint256 preExpiryPrice = IMorphoOracle(mp.oracle).price();

        // Warp past PT-USDat-14JAN2027 maturity (1799884800) so IPendleMarket.isExpired() == true
        VM.warp(1799884801);
        // Keep Morpho oracle returning a valid post-maturity PT price (~$1.00) despite 37d warp staleness
        VM.mockCall(
            mp.oracle,
            abi.encodeWithSelector(IMorphoOracle.price.selector),
            abi.encode(preExpiryPrice)
        );

        (uint256 seizedPt, uint256 repaid, uint256 profit) = liquidator.liquidate(
            SaturnMorphoLiquidator.LiquidationParams({
                marketId: MARKET_PT_USDAT_USDC,
                borrower: BORROWER,
                pendleMarket: PENDLE_USDAT_MKT,
                seizedAssets: 0,
                repaidShares: shares,
                minUnderlyingOut: 100_000e6,
                minUsdcOut: 100_000e6,
                minLoanOut: 100_000e6,
                minProfit: 1_000e6,
                coinbasePaymentWei: 0,
                maxUsdcForCoinbase: 0,
                maxBlock: block.number,
                recipient: SEARCHER
            })
        );

        (, uint128 remShares,) = IMorphoFull(MORPHO).position(MARKET_PT_USDAT_USDC, BORROWER);
        require(remShares == 0, "post-maturity PT debt not cleared");
        emit log_named_uint("POST_EXPIRY_PT_USDAT_seized_PT", seizedPt);
        emit log_named_uint("POST_EXPIRY_PT_USDAT_repaid_USDC", repaid);
        emit log_named_uint("POST_EXPIRY_PT_USDAT_profit_USDC", profit);
    }

    // ---- 9. Optional MEV Builder Coinbase ETH Tip ----
    function testCoinbaseBuilderTipPayment() external {
        (uint128 shares,) = _createLiquidatablePosition(MARKET_SUSDAT_USDC, 50_000e6);
        VM.coinbase(BUILDER);
        uint256 builderEthBefore = BUILDER.balance;
        uint256 tipWei = 0.05 ether;

        (,, uint256 profit) = liquidator.liquidate(
            SaturnMorphoLiquidator.LiquidationParams({
                marketId: MARKET_SUSDAT_USDC,
                borrower: BORROWER,
                pendleMarket: address(0),
                seizedAssets: 0,
                repaidShares: shares,
                minUnderlyingOut: 0,
                minUsdcOut: 50_000e6,
                minLoanOut: 50_000e6,
                minProfit: 100e6,
                coinbasePaymentWei: tipWei,
                maxUsdcForCoinbase: 500e6,
                maxBlock: block.number,
                recipient: SEARCHER
            })
        );

        require(BUILDER.balance == builderEthBefore + tipWei, "builder did not receive ETH tip");
        require(IERC20(liquidator.USDC()).balanceOf(SEARCHER) == profit, "searcher profit mismatch");
    }

    // ---- 10–15. Safety Reverts ----
    function testUnprofitableLiquidationRevertsCleanly() external {
        (uint128 shares,) = _createLiquidatablePosition(MARKET_SUSDAT_USDC, 50_000e6);
        VM.expectRevert();
        liquidator.liquidate(
            SaturnMorphoLiquidator.LiquidationParams({
                marketId: MARKET_SUSDAT_USDC,
                borrower: BORROWER,
                pendleMarket: address(0),
                seizedAssets: 0,
                repaidShares: shares,
                minUnderlyingOut: 0,
                minUsdcOut: 50_000e6,
                minLoanOut: 50_000e6,
                minProfit: 50_000e6,
                coinbasePaymentWei: 0,
                maxUsdcForCoinbase: 0,
                maxBlock: block.number,
                recipient: SEARCHER
            })
        );
    }

    function testMaxBlockExpiredReverts() external {
        VM.expectRevert(
            abi.encodeWithSelector(
                SaturnMorphoLiquidator.BlockExpired.selector, block.number, block.number - 1
            )
        );
        liquidator.liquidate(
            SaturnMorphoLiquidator.LiquidationParams({
                marketId: MARKET_SUSDAT_USDC,
                borrower: BORROWER,
                pendleMarket: address(0),
                seizedAssets: 1e18,
                repaidShares: 0,
                minUnderlyingOut: 0,
                minUsdcOut: 1,
                minLoanOut: 1,
                minProfit: 0,
                coinbasePaymentWei: 0,
                maxUsdcForCoinbase: 0,
                maxBlock: block.number - 1,
                recipient: SEARCHER
            })
        );
    }

    function testUnauthorizedCallbackReverts() external {
        VM.expectRevert(SaturnMorphoLiquidator.BadCallback.selector);
        liquidator.onMorphoLiquidate(1_000e6, bytes("fake"));
    }

    function testSelfRecipientReverts() external {
        VM.expectRevert(SaturnMorphoLiquidator.InvalidRecipient.selector);
        liquidator.liquidate(
            SaturnMorphoLiquidator.LiquidationParams({
                marketId: MARKET_SUSDAT_USDC,
                borrower: BORROWER,
                pendleMarket: address(0),
                seizedAssets: 1e18,
                repaidShares: 0,
                minUnderlyingOut: 0,
                minUsdcOut: 1,
                minLoanOut: 1,
                minProfit: 0,
                coinbasePaymentWei: 0,
                maxUsdcForCoinbase: 0,
                maxBlock: block.number,
                recipient: address(liquidator)
            })
        );
    }

    function testFakePendleMarketReverts() external {
        address fakeMarket = address(0x000000000000000000000000000000000000dEaD);
        VM.expectRevert(
            abi.encodeWithSelector(SaturnMorphoLiquidator.InvalidPendleMarket.selector, fakeMarket)
        );
        liquidator.liquidate(
            SaturnMorphoLiquidator.LiquidationParams({
                marketId: MARKET_PT_USDAT_USDC,
                borrower: BORROWER,
                pendleMarket: fakeMarket,
                seizedAssets: 1e6,
                repaidShares: 0,
                minUnderlyingOut: 0,
                minUsdcOut: 1,
                minLoanOut: 1,
                minProfit: 0,
                coinbasePaymentWei: 0,
                maxUsdcForCoinbase: 0,
                maxBlock: block.number,
                recipient: SEARCHER
            })
        );
    }

    // ---- 16. SML-L1: seizedAssets-mode chunk clamping when remaining liveBorrowShares is tighter than liveCollateral ----
    function testSeizedAssetsClampsToRemainingDebtAfterPartialFrontRun() external {
        // At HF ~0.99 on 91.5% LLTV, liveCollateral (~1.104x debt) strictly exceeds maxSeizable (~1.026x debt).
        // Previously, requesting seizedAssets = totalCollateral (or 2x) clamped to liveCollateral and underflowed
        // inside Morpho! SML-L1 switches cleanly to repaidShares = liveBorrowShares and scales slippage floors.
        (, uint128 totalCollateral) = _createLiquidatablePosition(MARKET_SUSDAT_USDC, 40_000e6);

        uint256 requestedSeized = uint256(totalCollateral) * 2;
        (uint256 seized, uint256 repaid, uint256 profit) = liquidator.liquidate(
            SaturnMorphoLiquidator.LiquidationParams({
                marketId: MARKET_SUSDAT_USDC,
                borrower: BORROWER,
                pendleMarket: address(0),
                seizedAssets: requestedSeized,
                repaidShares: 0,
                minUnderlyingOut: 0,
                minUsdcOut: 80_000e6, // Full 2x threshold -> scales down cleanly by maxSeizable / requestedSeized
                minLoanOut: 80_000e6,
                minProfit: 100e6,
                coinbasePaymentWei: 0,
                maxUsdcForCoinbase: 0,
                maxBlock: block.number,
                recipient: SEARCHER
            })
        );
        (, uint128 remShares,) = IMorphoFull(MORPHO).position(MARKET_SUSDAT_USDC, BORROWER);
        require(remShares == 0 && seized > 0 && repaid >= 39_900e6 && profit > 100e6, "SML-L1 debt clamping failed");
    }

    // ---- 17. Round-16 Partial Front-Run Coinbase Tip Scaling & Dust Rejection ----
    function testPartialFrontRunScalesCoinbaseTipAndRejectsDustTip() external {
        // 1. 50% partial front-run with builder tip: coinbasePaymentWei and maxUsdcForCoinbase scale proportionally
        //    so the partial fill still executes cleanly and pays ~50% of the bid tip to block.coinbase.
        (uint128 shares, uint128 totalCollateral) = _createLiquidatablePosition(MARKET_SUSDAT_USDC, 50_000e6);
        uint256 tipBefore = block.coinbase.balance;
        uint256 bidTip = 0.004 ether;

        (uint256 seized, uint256 repaid, uint256 profit) = liquidator.liquidate(
            SaturnMorphoLiquidator.LiquidationParams({
                marketId: MARKET_SUSDAT_USDC,
                borrower: BORROWER,
                pendleMarket: address(0),
                seizedAssets: 0,
                repaidShares: uint256(shares) * 2, // 50% front-run -> scaleNum/scaleDen = 0.5
                minUnderlyingOut: 0,
                minUsdcOut: 95_000e6,
                minLoanOut: 95_000e6,
                minProfit: 100e6,
                coinbasePaymentWei: bidTip,
                maxUsdcForCoinbase: 100e6,
                maxBlock: block.number,
                recipient: SEARCHER
            })
        );
        uint256 tipPaid = block.coinbase.balance - tipBefore;
        require(seized > 0 && repaid > 0 && profit >= 100e6, "50% clamped liquidation with tip failed");
        require(tipPaid == bidTip / 2, "coinbasePaymentWei did not scale proportionally on 50% front-run");

        // 2. Extreme front-run where scaled coinbase budget truncates to 0 MUST revert InsufficientSwapOutput.
        (, totalCollateral) = _createLiquidatablePosition(MARKET_SUSDAT_USDT, 5_000e6);
        VM.expectPartialRevert(SaturnMorphoLiquidator.InsufficientSwapOutput.selector);
        liquidator.liquidate(
            SaturnMorphoLiquidator.LiquidationParams({
                marketId: MARKET_SUSDAT_USDT,
                borrower: BORROWER,
                pendleMarket: address(0),
                seizedAssets: uint256(totalCollateral) * 1_000_000,
                repaidShares: 0,
                minUnderlyingOut: 0,
                minUsdcOut: 0,
                minLoanOut: 990_000e6,
                minProfit: 0,
                coinbasePaymentWei: 0.01 ether,
                maxUsdcForCoinbase: 10_000, // scales to 0 under 1e6x clamp
                maxBlock: block.number,
                recipient: SEARCHER
            })
        );
    }

    // ---- 18. Round-16 SML-L1: 1-wei toAssetsDown boundary in repaidShares mode succeeds without Panic(0x11) ----
    function testRepaidSharesToAssetsDownBoundaryNoPanicUnderflow() external {
        (uint128 borrowShares,) = _createLiquidatablePosition(MARKET_SUSDAT_USDC, 40_000e6);
        IMorpho.MarketParams memory mp = IMorpho(MORPHO).idToMarketParams(MARKET_SUSDAT_USDC);
        IMorpho(MORPHO).accrueInterest(mp);
        (,, uint128 totBorrowAssets, uint128 totBorrowShares,,) = IMorpho(MORPHO).market(MARKET_SUSDAT_USDC);
        uint256 oraclePx = IMorphoOracle(mp.oracle).price();
        uint256 lifDenom = 1e18 - ((0.3e18 * (1e18 - mp.lltv)) / 1e18);
        uint256 lif = 1e36 / lifDenom;
        if (lif > 1.15e18) lif = 1.15e18;
        uint256 shareDenom = uint256(totBorrowShares) + 1e6;

        // Compute exact Morpho Blue seizedAssets (toAssetsDown) vs toAssetsUp bound
        uint256 debtDown = (uint256(borrowShares) * (uint256(totBorrowAssets) + 1)) / shareDenom;
        uint256 debtUp = ((uint256(borrowShares) * (uint256(totBorrowAssets) + 1)) + shareDenom - 1) / shareDenom;
        uint256 seizedDown = (((debtDown * lif) / 1e18) * 1e36) / oraclePx;
        uint256 seizedUp = (((debtUp * lif) / 1e18) * 1e36) / oraclePx;
        require(seizedUp > seizedDown + 1, "expected strict [seizedDown, seizedUp) gap");

        // Place reported liveCollateral strictly inside [seizedDown, seizedUp):
        // old toAssetsUp logic falsely switched to seizedAssets = seizedDown + 1 -> Morpho Panic(0x11);
        // fixed toAssetsDown logic stays in repaidShares mode and succeeds cleanly!
        VM.mockCall(
            MORPHO,
            abi.encodeCall(IMorpho.position, (MARKET_SUSDAT_USDC, BORROWER)),
            abi.encode(uint256(0), borrowShares, uint128(seizedDown + 1))
        );
        (uint256 seized, uint256 repaid, uint256 profit) = liquidator.liquidate(
            SaturnMorphoLiquidator.LiquidationParams({
                marketId: MARKET_SUSDAT_USDC,
                borrower: BORROWER,
                pendleMarket: address(0),
                seizedAssets: 0,
                repaidShares: borrowShares,
                minUnderlyingOut: 0,
                minUsdcOut: 38_000e6,
                minLoanOut: 38_000e6,
                minProfit: 100e6,
                coinbasePaymentWei: 0,
                maxUsdcForCoinbase: 0,
                maxBlock: block.number,
                recipient: SEARCHER
            })
        );
        require(seized == seizedDown && repaid > 0 && profit >= 100e6, "SML-L1: exact seizedDown mismatch");
    }

    // ---- 18. Round-14 SML-L2: Severe bad-debt dust in repaidShares mode reverts NothingToLiquidate instead of zeroing slippage floors ----
    function testRepaidSharesBadDebtDustScaleZeroRevertsNothingToLiquidate() external {
        (uint128 borrowShares,) = _createLiquidatablePosition(MARKET_SUSDAT_USDC, 40_000e6);
        // Simulate extreme bad-debt residual collateral (1 wei sUSDat vs $40k debt -> scaleNum truncates to 0)
        VM.mockCall(
            MORPHO,
            abi.encodeCall(IMorpho.position, (MARKET_SUSDAT_USDC, BORROWER)),
            abi.encode(uint256(0), borrowShares, uint128(1))
        );
        VM.expectRevert(SaturnMorphoLiquidator.NothingToLiquidate.selector);
        liquidator.liquidate(
            SaturnMorphoLiquidator.LiquidationParams({
                marketId: MARKET_SUSDAT_USDC,
                borrower: BORROWER,
                pendleMarket: address(0),
                seizedAssets: 0,
                repaidShares: borrowShares,
                minUnderlyingOut: 0,
                minUsdcOut: 39_000e6,
                minLoanOut: 39_000e6,
                minProfit: 0,
                coinbasePaymentWei: 0,
                maxUsdcForCoinbase: 0,
                maxBlock: block.number,
                recipient: SEARCHER
            })
        );
    }

    // ---- 19. Round-15 SML-L1: Pendle balance-delta check blocks malicious SY return-value spoofing from sweeping stranded underlying ----
    function testPendleReturnValueSpoofingCannotSweepStrandedUnderlying() external {
        // Seed stranded sUSDat on the liquidator contract and mock PendleRouterV4.swapExactPtForToken to return
        // a spoofed 50,000e18 without transferring any sUSDat -> balance-delta check MUST revert InsufficientSwapOutput!
        (, uint128 totalCollateral) = _createLiquidatablePosition(MARKET_PT_SUSDAT_USDC, 50_000e6);
        // Transfer 50,000 sUSDat into liquidator (from public SY_SUSDAT pool on fork)
        VM.startPrank(0x8917F8c7Feb840b5837EDC7e128123baa2f289F9);
        IERC20(0xD166337499E176bbC38a1FBd113Ab144e5bd2Df7).transfer(address(liquidator), 50_000e18);
        VM.stopPrank();

        VM.mockCall(
            0x888888888889758F76e7103c6CbF23ABbF58F946,
            abi.encodeWithSelector(IPendleRouterV4.swapExactPtForToken.selector),
            abi.encode(uint256(50_000e18), uint256(0), uint256(0))
        );
        VM.expectPartialRevert(SaturnMorphoLiquidator.InsufficientSwapOutput.selector);
        liquidator.liquidate(
            SaturnMorphoLiquidator.LiquidationParams({
                marketId: MARKET_PT_SUSDAT_USDC,
                borrower: BORROWER,
                pendleMarket: PENDLE_SUSDAT_MKT,
                seizedAssets: totalCollateral,
                repaidShares: 0,
                minUnderlyingOut: 1e18,
                minUsdcOut: 0,
                minLoanOut: 0,
                minProfit: 0,
                coinbasePaymentWei: 0,
                maxUsdcForCoinbase: 0,
                maxBlock: block.number,
                recipient: SEARCHER
            })
        );
    }

    function testDirectEthTransferReverts() external {
        (bool ok, bytes memory ret) = address(liquidator).call{value: 1 wei}("");
        require(
            !ok && ret.length >= 4 && bytes4(ret) == SaturnMorphoLiquidator.DirectEthRejected.selector,
            "direct ETH transfer should revert with DirectEthRejected"
        );
    }
}
