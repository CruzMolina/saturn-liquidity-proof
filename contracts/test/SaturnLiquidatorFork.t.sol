// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {SaturnMorphoLiquidator, IMorpho, IERC20} from "../src/SaturnMorphoLiquidator.sol";

interface Vm {
    function record() external;
    function accesses(address) external returns (bytes32[] memory, bytes32[] memory);
    function load(address, bytes32) external view returns (bytes32);
    function store(address, bytes32, bytes32) external;
    function expectRevert() external;
    function expectRevert(bytes4) external;
    function expectRevert(bytes calldata) external;
    function coinbase(address newCoinbase) external;
    function startPrank(address sender) external;
    function stopPrank() external;
}

interface IMorphoFull is IMorpho {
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

/// @notice Live Ethereum mainnet fork proof suite for SaturnMorphoLiquidator.
/// @dev Proves zero-inventory atomic liquidations across sUSDat/USDC, sUSDat/USDT, and sUSDat/AUSD,
///      including whale-size 1-shot ($173.6k USDC), whale-size partial chunk ($670k USDT),
///      `seizedAssets` mode, MEV `block.coinbase` builder tips, and safety reverts.
contract SaturnLiquidatorForkTest {
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    address private constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address private constant SUSDAT = 0xD166337499E176bbC38a1FBd113Ab144e5bd2Df7;

    bytes32 private constant MARKET_SUSDAT_USDC =
        0x3c4a46caa1a56d375228b3bac4c744ff858e387c78e59c54ccfb32e251d00320;
    bytes32 private constant MARKET_SUSDAT_USDT =
        0x9c714afc680250b6f9ecf759bf1c66ae36830a883194017453c9cb9c123d901f;
    bytes32 private constant MARKET_SUSDAT_AUSD =
        0x582fdc4176da0ab5c65e086603ab9ecd9188e889e16efef6e35854cf14e15065;

    // Public protocol liquidity contracts used ONLY on private fork to seed synthetic positions
    // without touching Curve sUSDat/USDC reserves or private user wallets.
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
        address donor = mp.loanToken == liquidator.USDC() ? AAVE_USDC_POOL : AAVE_USDT_POOL;

        VM.startPrank(donor);
        _safeTransfer(mp.loanToken, LENDER, topUp);
        VM.stopPrank();

        VM.startPrank(LENDER);
        _safeApprove(mp.loanToken, MORPHO, topUp);
        IMorphoFull(MORPHO).supply(mp, topUp, 0, LENDER, bytes(""));
        VM.stopPrank();
    }

    function _createLiquidatablePosition(bytes32 marketId, uint256 borrowAmount)
        internal
        returns (uint128 borrowShares)
    {
        _ensureMarketLiquidity(marketId, borrowAmount);

        IMorpho.MarketParams memory mp = IMorphoFull(MORPHO).idToMarketParams(marketId);
        IMorphoFull(MORPHO).accrueInterest(mp);

        uint256 oraclePrice = IMorphoOracle(mp.oracle).price();
        require(oraclePrice > 0, "oracle unavailable");

        uint256 minCollateral = (borrowAmount * 1e36 / oraclePrice) * 1e18 / mp.lltv;
        uint256 healthyCollateral = (minCollateral * 125) / 100;

        // Seed synthetic borrower collateral from Pendle SY-sUSDat (keeps Curve pool untouched!)
        uint256 avail = IERC20(SUSDAT).balanceOf(SY_SUSDAT_DONOR);
        require(avail >= healthyCollateral, "insufficient fork sUSDat donor");

        VM.startPrank(SY_SUSDAT_DONOR);
        IERC20(SUSDAT).transfer(BORROWER, healthyCollateral);
        VM.stopPrank();

        VM.startPrank(BORROWER);
        IERC20(SUSDAT).approve(MORPHO, healthyCollateral);
        IMorphoFull(MORPHO).supplyCollateral(mp, healthyCollateral, BORROWER, bytes(""));
        (, uint256 shares) = IMorphoFull(MORPHO).borrow(mp, borrowAmount, 0, BORROWER, BORROWER);
        VM.stopPrank();

        // Lower BORROWER's collateral slot to 99.9% of liquidation threshold
        VM.record();
        (, uint128 recordedShares, uint128 oldCollat) = IMorphoFull(MORPHO).position(marketId, BORROWER);
        (bytes32[] memory slots,) = VM.accesses(MORPHO);

        uint128 distressedCollat = uint128((minCollateral * 999) / 1000);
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
        return recordedShares;
    }

    // ---- 1. Whale-Size 1-Shot sUSDat/USDC Proof ($173.6k matches live largest borrower!) ----
    function testUsdcWhale173kOneShotLiquidation() external {
        uint128 shares = _createLiquidatablePosition(MARKET_SUSDAT_USDC, 173_590e6);
        uint256 vaultCashBefore = IVault(SUSDAT).usdatBalance();
        require(IERC20(liquidator.USDC()).balanceOf(address(liquidator)) == 0, "must start zero inventory");

        (uint256 seized, uint256 repaid, uint256 profit) = liquidator.liquidate(
            SaturnMorphoLiquidator.LiquidationParams({
                marketId: MARKET_SUSDAT_USDC,
                borrower: BORROWER,
                seizedAssets: 0,
                repaidShares: shares,
                minUsdcOut: 173_590e6,
                minLoanOut: 173_590e6,
                minProfit: 3_000e6, // Live market clears >$6k+ due to oracle haircut + bonus
                coinbasePaymentWei: 0,
                maxUsdcForCoinbase: 0,
                maxBlock: block.number,
                recipient: SEARCHER
            })
        );

        (, uint128 remShares,) = IMorphoFull(MORPHO).position(MARKET_SUSDAT_USDC, BORROWER);
        require(remShares == 0, "whale USDC debt not cleared");
        require(IERC20(SUSDAT).balanceOf(address(liquidator)) == 0, "leftover sUSDat dust");
        require(IERC20(liquidator.USDC()).balanceOf(SEARCHER) == profit, "profit mismatch");
        require(IVault(SUSDAT).usdatBalance() == vaultCashBefore, "vault cash touched");

        emit log_named_uint("WHALE_USDC_173k_seized_sUSDat", seized);
        emit log_named_uint("WHALE_USDC_173k_repaid_USDC", repaid);
        emit log_named_uint("WHALE_USDC_173k_profit_USDC", profit);
    }

    // ---- 2. Whale-Size Partial Chunk sUSDat/USDT Proof ($670k whale cleared via $100k seizedAssets slice) ----
    function testUsdtWhale670kPartialChunkLiquidation() external {
        _createLiquidatablePosition(MARKET_SUSDAT_USDT, 670_000e6);

        // Liquidate 100,000 sUSDat chunk using seizedAssets mode (stays well inside Curve profitable ceiling)
        uint256 chunkSusdat = 100_000e18;
        (uint256 seized, uint256 repaid, uint256 profit) = liquidator.liquidate(
            SaturnMorphoLiquidator.LiquidationParams({
                marketId: MARKET_SUSDAT_USDT,
                borrower: BORROWER,
                seizedAssets: chunkSusdat,
                repaidShares: 0,
                minUsdcOut: 90_000e6,
                minLoanOut: 90_000e6,
                minProfit: 1_000e6,
                coinbasePaymentWei: 0,
                maxUsdcForCoinbase: 0,
                maxBlock: block.number,
                recipient: SEARCHER
            })
        );

        (, uint128 remShares,) = IMorphoFull(MORPHO).position(MARKET_SUSDAT_USDT, BORROWER);
        require(remShares > 0, "expected partial remaining debt");
        require(seized == chunkSusdat, "seizedAssets mismatch");
        require(IERC20(liquidator.USDT()).balanceOf(SEARCHER) == profit, "USDT profit mismatch");

        emit log_named_uint("WHALE_USDT_670k_chunk_seized_sUSDat", seized);
        emit log_named_uint("WHALE_USDT_670k_chunk_repaid_USDT", repaid);
        emit log_named_uint("WHALE_USDT_670k_chunk_profit_USDT", profit);
    }

    // ---- 3. sUSDat/AUSD Atomic Liquidation (Curve CryptoPool -> Uniswap v3 1bp) ----
    function testAusdMarketAtomicLiquidation25k() external {
        uint128 shares = _createLiquidatablePosition(MARKET_SUSDAT_AUSD, 25_000e6);

        (uint256 seized, uint256 repaid, uint256 profit) = liquidator.liquidate(
            SaturnMorphoLiquidator.LiquidationParams({
                marketId: MARKET_SUSDAT_AUSD,
                borrower: BORROWER,
                seizedAssets: 0,
                repaidShares: shares,
                minUsdcOut: 25_000e6,
                minLoanOut: 25_000e6,
                minProfit: 100e6,
                coinbasePaymentWei: 0,
                maxUsdcForCoinbase: 0,
                maxBlock: block.number,
                recipient: SEARCHER
            })
        );

        (, uint128 remShares,) = IMorphoFull(MORPHO).position(MARKET_SUSDAT_AUSD, BORROWER);
        require(remShares == 0, "AUSD debt not cleared");
        require(IERC20(liquidator.AUSD()).balanceOf(SEARCHER) == profit, "AUSD profit mismatch");

        emit log_named_uint("AUSD_25k_seized_sUSDat", seized);
        emit log_named_uint("AUSD_25k_repaid_AUSD", repaid);
        emit log_named_uint("AUSD_25k_profit_AUSD", profit);
    }

    // ---- 4. MEV Builder Coinbase ETH Tip Proof ----
    function testCoinbaseBuilderTipPayment() external {
        uint128 shares = _createLiquidatablePosition(MARKET_SUSDAT_USDC, 50_000e6);
        VM.coinbase(BUILDER);
        uint256 builderEthBefore = BUILDER.balance;
        uint256 tipWei = 0.05 ether;

        (,, uint256 profit) = liquidator.liquidate(
            SaturnMorphoLiquidator.LiquidationParams({
                marketId: MARKET_SUSDAT_USDC,
                borrower: BORROWER,
                seizedAssets: 0,
                repaidShares: shares,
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
        emit log_named_uint("MEV_TIP_builder_wei", tipWei);
        emit log_named_uint("MEV_TIP_net_profit_USDC", profit);
    }

    // ---- 5. Safety Reverts: Profit Floor, Expired Block, Unauthorized Callback ----
    function testUnprofitableLiquidationRevertsCleanly() external {
        uint128 shares = _createLiquidatablePosition(MARKET_SUSDAT_USDC, 50_000e6);
        VM.expectRevert();
        liquidator.liquidate(
            SaturnMorphoLiquidator.LiquidationParams({
                marketId: MARKET_SUSDAT_USDC,
                borrower: BORROWER,
                seizedAssets: 0,
                repaidShares: shares,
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
                seizedAssets: 1e18,
                repaidShares: 0,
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
                seizedAssets: 1e18,
                repaidShares: 0,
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
}
