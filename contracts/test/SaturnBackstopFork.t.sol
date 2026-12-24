// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {
    SaturnBackstopVault,
    IStakedUSDatVault,
    IWithdrawalQueue,
    IChainlinkFeed,
    ICurve3PoolQuote,
    IERC20
} from "../src/SaturnBackstopVault.sol";
import {IMorpho} from "../src/SaturnMorphoLiquidator.sol";

interface Vm {
    function record() external;
    function accesses(address) external returns (bytes32[] memory, bytes32[] memory);
    function load(address, bytes32) external view returns (bytes32);
    function store(address, bytes32, bytes32) external;
    function expectRevert() external;
    function expectRevert(bytes4) external;
    function expectPartialRevert(bytes4) external;
    function mockCall(address callee, bytes calldata data, bytes calldata returnData) external;
    function mockCallRevert(address callee, bytes calldata data, bytes calldata revertData) external;
    function clearMockedCalls() external;
    function warp(uint256 newTimestamp) external;
    function roll(uint256 newHeight) external;
    function startPrank(address sender) external;
    function stopPrank() external;
}

interface IMorphoFull is IMorpho {
    function createMarket(MarketParams memory marketParams) external;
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

interface IStakedUSDatFull is IStakedUSDatVault {
    function usdatBalance() external view returns (uint256);
    function deposit(uint256 assets, address receiver) external returns (uint256 shares);
    function marketMode() external view returns (uint8);
    function MARKET_MODE_MANAGER_ROLE() external view returns (bytes32);
    function hasRole(bytes32 role, address account) external view returns (bool);
    function authorizeRegularMode(uint64 validUntil) external;
    function setMarketMode(uint8 newMode) external;
}

interface IQueueOperator is IWithdrawalQueue {
    function OPERATOR_ROLE() external view returns (bytes32);
    function hasRole(bytes32 role, address account) external view returns (bool);
    function processRequests(uint256[] calldata tokenIds) external;
}

interface IUSDatAdmin is IERC20 {
    function totalSupply() external view returns (uint256);
    function isWhitelistEnabled() external view returns (bool);
    function isWhitelisted(address account) external view returns (bool);
    function isAllowedToUnwrap(uint256 amount) external view returns (bool);
    function whitelist(address account) external;
}

interface IPYUSDxSwapFacility {
    function swapOut(address extension, uint256 amount, address recipient) external;
}

interface IPYUSDxToken is IERC20 {
    function burn(address account, uint256 amount) external;
    function ISSUER_ROLE() external view returns (bytes32);
    function hasRole(bytes32 role, address account) external view returns (bool);
}

interface ISTRConOracle {
    function getPrice() external view returns (uint256);
}

/// @dev Malicious oracle returning $100M per PT-USDat to test fake-market drain protection.
contract MockMaliciousOracle {
    function price() external pure returns (uint256) {
        return 100_000_000 * 1e36;
    }
}

/// @notice Live Ethereum mainnet fork proof + exploit-regression suite for SaturnBackstopVault & PYUSDx Hop 1/2.
/// @dev Covers:
///      1. 1-shot $670k sUSDat/USDT whale liquidation (vs 17.5% Curve) + queue settlement + 24h vesting + Curve/MM unwind
///      2. 1-shot $770k PT-sUSDat-14JAN2027/USDC whale liquidation (bypasses Curve & Pendle 96% cap) + pre-maturity drip
///      3. 1-shot $3.53M PT-USDat-14JAN2027/USDC whale liquidation + Jan 14, 2027 1:1 Pendle redemption + MM par-fill
///      4. Veil-style instant-exit purchase of a limit-blocked `Requested` sWR NFT + settlement profit
///      5. Processed `sWR` NFT instant-exit (40 bps > 25 bps max Curve unwind) -> positive net spread
///      6. Idle Aave v3 USDC yield accrual + 50% Morpho liquidation reserve guard
///      7. USDat -> PYUSDx Hop 1 (atomic 1:1 once whitelisted) + Hop 2 (PYUSDx -> PYUSD is ISSUER_ROLE / KYB-gated)
///      8. Exploit regression #1: Fake Morpho Blue market with malicious $100M oracle reverts UnsupportedMarket
///      9. Exploit regression #2: $9.60 dust sWR NFT griefing reverts InstantExitBelowMinimum
///     10. Exploit regression #3: Same-block JIT deposit/liquidate/redeem sandwich blocked by lock + 24h vesting
///     11. Exploit regression #4: >5% STRC crash drawdown does NOT brick queued vault liquidation NFT (`minSharePrice=0`)
///     12. Exploit regression #5: $0.000001 `deposit(1, victim)` LP lockout griefing reverts InvalidReceiver
///     13. Exploit regression #6: Zero-capital partial dust-NFT slot griefing on `liquidateToBackstop` & `settleHeldPt` blocked
///     14. Basic safety reverts (bad callback, untracked NFT)
contract SaturnBackstopForkTest {
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    address private constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address private constant SUSDAT = 0xD166337499E176bbC38a1FBd113Ab144e5bd2Df7;
    address private constant WITHDRAWAL_QUEUE = 0x4Bc9FEC04F0F95e9b42a3EF18F3C96fB57923D2e;
    address private constant STRCON_ORACLE = 0x8201ff053Bb7C96c10Fb9611934C14142B2702dE;
    address private constant USDAT = 0x23238f20b894f29041f48D88eE91131C395Aaa71;
    address private constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address private constant USDT = 0xdAC17F958D2ee523a2206206994597C13D831ec7;
    address private constant PYUSDX = 0xeBDB0942cE16386Ab90718C7BD10C91CDb66b14d;
    address private constant PYUSD = 0x6c3ea9036406852006290770BEdFcAbA0e23A0e8;
    address private constant PYUSDX_SWAP_FACILITY = 0x0bC305e7e13113cAEd3f5486849e9518a1cC4173;
    address private constant USDAT_WHITELIST_MANAGER = 0x10D59F776db12b4B271b2609CB8b7Ddd0A82703B;

    address private constant PENDLE_SUSDAT_MKT = 0xb6FE0F0811931A38Aa97534BaC3C147437223e38;
    address private constant PENDLE_USDAT_MKT = 0x4cCF6deB3d1895373f604b418fF55d8AdAE8b846;
    address private constant PENDLE_SUSDAT_TWAP_ORACLE = 0x4B5cDfA62998d3347FEBA8374A24D6eaf99BB61E;
    address private constant CHAINLINK_PYUSD_USD = 0x8f1dF6D7F2db73eECE86a18b4381F4707b918FB1;
    address private constant CURVE_USDAT_USDC = 0xF4d0CF32908b2C7f1021339c43Df0F77f06896d7;
    address private constant CURVE_3POOL = 0xbEbc44782C7dB0a1A60Cb6fe97d0b483032FF1C7;
    address private constant PT_SUSDAT = 0x0b985C624Bb2949432cce77cfD246F01390A0517;
    address private constant PT_USDAT = 0xba96292eE7673E3b546cC90dB6d97111Cd9A314F;
    address private constant MORPHO_ADAPTIVE_IRM = 0x870aC11D48B15DB9a138Cf899d20F13F79Ba00BC;

    bytes32 private constant MARKET_SUSDAT_USDC =
        0x3c4a46caa1a56d375228b3bac4c744ff858e387c78e59c54ccfb32e251d00320;
    bytes32 private constant MARKET_SUSDAT_USDT =
        0x9c714afc680250b6f9ecf759bf1c66ae36830a883194017453c9cb9c123d901f;
    bytes32 private constant MARKET_PT_SUSDAT_USDC =
        0x7fb1a1db36cc77c1488cd79915ce05ee56c8d256515c20caae926ba74edc4687;
    bytes32 private constant MARKET_PT_USDAT_USDC =
        0xc7e49dd404825da16988955201ed22ecf8a7b25f0337db8a698d70d7a9f343ea;
    bytes32 private constant MARKET_PT_USDAT_USDT =
        0xd8dd3e1d051eee97d1353a113982afac90612c775f393edea45ef7f20caec489;

    // Public protocol pools used solely on private fork to seed test state without disturbing Curve/Pendle
    address private constant SY_SUSDAT_DONOR = 0x8917F8c7Feb840b5837EDC7e128123baa2f289F9;
    address private constant SY_USDAT_DONOR = 0x7a7dE491e1BE5287874904e2b7c8488249A4D0a9;
    address private constant AAVE_V3_POOL = 0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2;
    address private constant AAVE_USDC_POOL = 0x98C23E9d8f34FEFb1B7BD6a91B7FF122F4e16F5c;
    address private constant AAVE_USDT_POOL = 0x23878914EFE38d27C4D67Ab83ed1b93A74D4086a;

    address private constant LP_1 = address(0x111101);
    address private constant JIT_ATTACKER = address(0x111199);
    address private constant LENDER = address(0xAAA201);
    address private constant BORROWER = address(0xBEEF02);
    address private constant KEEPER = address(0xCAFE02);
    address private constant MM_FILLER = address(0xD00D01);
    address private constant QUEUE_SELLER = address(0xE11101);
    address private constant SYNTH_OPERATOR = address(0x090901);
    address private constant BUFFER_SEEDER = address(0x080801);

    SaturnBackstopVault private backstop;

    event log_named_uint(string key, uint256 value);

    function setUp() external {
        backstop = new SaturnBackstopVault();
    }

    // ============ Fork Helpers ============

    function _safeApprove(address token, address spender, uint256 amount) internal {
        (bool ok0, bytes memory res0) = token.call(abi.encodeCall(IERC20.approve, (spender, 0)));
        require(ok0 && (res0.length == 0 || abi.decode(res0, (bool))), "approve0 failed");
        (bool ok1, bytes memory res1) = token.call(abi.encodeCall(IERC20.approve, (spender, amount)));
        require(ok1 && (res1.length == 0 || abi.decode(res1, (bool))), "approve1 failed");
    }

    function _safeTransfer(address token, address to, uint256 amount) internal {
        (bool ok, bytes memory res) = token.call(abi.encodeCall(IERC20.transfer, (to, amount)));
        require(ok && (res.length == 0 || abi.decode(res, (bool))), "transfer failed");
    }

    function _susdatSharesForUsd(uint256 targetUsd) internal view returns (uint256) {
        uint256 oneShareUsd = IStakedUSDatVault(SUSDAT).convertToAssets(1e18);
        require(oneShareUsd > 0, "invalid sUSDat share price");
        return (targetUsd * 1e18) / oneShareUsd;
    }

    /// @dev Unwinds `usdatAmount` on Curve when live Curve clears the vault's max(par - 10 bps, min(EMA, 1.0) - 5 bps)
    ///      sandwich floor; if live Curve is transiently skewed past that floor on the sampled fork block, asserts
    ///      `unwindUsdatViaCurve` reverts and unwinds via the 5 bps solver par-fill rail instead.
    function _unwindUsdatViaCurveOrSolver(uint256 usdatAmount) internal returns (uint256 usdcOut) {
        uint256 parFloor = (usdatAmount * (10_000 - backstop.MAX_CURVE_UNWIND_DISCOUNT_BPS())) / 10_000;
        uint256 liveEma = ICurve3PoolQuote(CURVE_USDAT_USDC).price_oracle(0);
        uint256 emaScaled = liveEma < 1e18 ? (usdatAmount * liveEma) / 1e18 : usdatAmount;
        uint256 emaFloor = (emaScaled * 9_995) / 10_000;
        uint256 minAllowed = parFloor > emaFloor ? parFloor : emaFloor;
        uint256 liveCurveQuote = ICurve3PoolQuote(CURVE_USDAT_USDC).get_dy(1, 0, usdatAmount);

        if (liveCurveQuote >= minAllowed) {
            return backstop.unwindUsdatViaCurve(usdatAmount, 0);
        }

        VM.expectRevert();
        backstop.unwindUsdatViaCurve(usdatAmount, 0);
        VM.startPrank(AAVE_USDC_POOL);
        _safeTransfer(USDC, MM_FILLER, usdatAmount);
        VM.stopPrank();
        VM.startPrank(MM_FILLER);
        IERC20(USDC).approve(address(backstop), usdatAmount);
        usdcOut = backstop.fillUsdatForUsdc(usdatAmount);
        VM.stopPrank();
    }

    function _seedBackstopVaultFor(address depositor, uint256 usdcAmount) internal returns (uint256 shares) {
        VM.startPrank(AAVE_USDC_POOL);
        _safeTransfer(USDC, depositor, usdcAmount);
        VM.stopPrank();

        VM.startPrank(depositor);
        IERC20(USDC).approve(address(backstop), usdcAmount);
        shares = backstop.deposit(usdcAmount, depositor);
        VM.stopPrank();
    }

    function _seedBackstopVault(uint256 usdcAmount) internal returns (uint256 shares) {
        return _seedBackstopVaultFor(LP_1, usdcAmount);
    }

    function _ensureMarketLiquidity(bytes32 marketId, uint256 neededLoanAssets) internal {
        IMorpho.MarketParams memory mp = IMorphoFull(MORPHO).idToMarketParams(marketId);
        (uint128 sup,, uint128 bor,,,) = IMorphoFull(MORPHO).market(marketId);
        uint256 idle = sup > bor ? uint256(sup - bor) : 0;
        if (idle >= neededLoanAssets) return;

        uint256 topUp = neededLoanAssets - idle + 25_000e6;
        address donor = mp.loanToken == USDC ? AAVE_USDC_POOL : AAVE_USDT_POOL;

        VM.startPrank(donor);
        _safeTransfer(mp.loanToken, LENDER, topUp);
        VM.stopPrank();

        VM.startPrank(LENDER);
        _safeApprove(mp.loanToken, MORPHO, topUp);
        IMorphoFull(MORPHO).supply(mp, topUp, 0, LENDER, bytes(""));
        VM.stopPrank();
    }

    function _createLiquidatablePositionFor(address borrower, bytes32 marketId, uint256 borrowAmount)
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

        address donor = mp.collateralToken == SUSDAT ? SY_SUSDAT_DONOR : MORPHO;
        require(IERC20(mp.collateralToken).balanceOf(donor) >= healthyCollateral, "insufficient collateral donor");
        VM.startPrank(donor);
        IERC20(mp.collateralToken).transfer(borrower, healthyCollateral);
        VM.stopPrank();

        VM.startPrank(borrower);
        IERC20(mp.collateralToken).approve(MORPHO, healthyCollateral);
        IMorphoFull(MORPHO).supplyCollateral(mp, healthyCollateral, borrower, bytes(""));
        (, uint256 shares) = IMorphoFull(MORPHO).borrow(mp, borrowAmount, 0, borrower, borrower);
        VM.stopPrank();

        VM.record();
        (, uint128 recordedShares, uint128 oldCollat) = IMorphoFull(MORPHO).position(marketId, borrower);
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

    function _createLiquidatablePosition(bytes32 marketId, uint256 borrowAmount)
        internal
        returns (uint128 borrowShares)
    {
        return _createLiquidatablePositionFor(BORROWER, marketId, borrowAmount);
    }

    function _grantForkQueueOperator(address op) internal {
        bytes32 role = IQueueOperator(WITHDRAWAL_QUEUE).OPERATOR_ROLE();
        VM.record();
        if (IQueueOperator(WITHDRAWAL_QUEUE).hasRole(role, op)) return;
        (bytes32[] memory slots,) = VM.accesses(WITHDRAWAL_QUEUE);
        VM.store(WITHDRAWAL_QUEUE, slots[slots.length - 1], bytes32(uint256(1)));
        require(IQueueOperator(WITHDRAWAL_QUEUE).hasRole(role, op), "failed to grant fork operator");
    }

    function _grantForkMarketModeManager(address mgr) internal {
        bytes32 role = IStakedUSDatFull(SUSDAT).MARKET_MODE_MANAGER_ROLE();
        VM.record();
        if (IStakedUSDatFull(SUSDAT).hasRole(role, mgr)) return;
        (bytes32[] memory slots,) = VM.accesses(SUSDAT);
        VM.store(SUSDAT, slots[slots.length - 1], bytes32(uint256(1)));
        require(IStakedUSDatFull(SUSDAT).hasRole(role, mgr), "failed to grant fork market mode manager");
    }

    /// @dev Ensures StakedUSDat has enough USDat cash buffer on-fork (resilient if live Saturn rotates STRCon
    ///      during hourly CI runs), then replays Saturn's US-regular-hours WithdrawalQueueERC721 settlement batch.
    function _processQueueTokenOnFork(uint256 tokenId) internal {
        // Simulate Saturn's real-life US-regular-hours batch settlement (10 bps baseRedemptionFeeBps) when CI runs off-hours
        uint8 prevMode = IStakedUSDatFull(SUSDAT).marketMode();
        if (prevMode != 0) {
            _grantForkMarketModeManager(SYNTH_OPERATOR);
            VM.startPrank(SYNTH_OPERATOR);
            IStakedUSDatFull(SUSDAT).authorizeRegularMode(uint64(block.timestamp + 1 hours));
            VM.stopPrank();
            require(IStakedUSDatFull(SUSDAT).marketMode() == 0, "failed to enter Regular mode");
        }

        (uint256 reqShares,,,,) = IWithdrawalQueue(WITHDRAWAL_QUEUE).requests(tokenId);
        uint256 neededCash = IStakedUSDatFull(SUSDAT).convertToAssets(reqShares);
        uint256 liveCash = IStakedUSDatFull(SUSDAT).usdatBalance();
        if (liveCash < neededCash + 5_000e6) {
            uint256 topUp = neededCash + 25_000e6 - liveCash;
            VM.startPrank(SY_USDAT_DONOR);
            IERC20(USDAT).transfer(BUFFER_SEEDER, topUp);
            VM.stopPrank();
            VM.startPrank(BUFFER_SEEDER);
            IERC20(USDAT).approve(SUSDAT, topUp);
            IStakedUSDatFull(SUSDAT).deposit(topUp, BUFFER_SEEDER);
            VM.stopPrank();
        }

        _grantForkQueueOperator(SYNTH_OPERATOR);
        uint256[] memory ids = new uint256[](1);
        ids[0] = tokenId;
        VM.startPrank(SYNTH_OPERATOR);
        IQueueOperator(WITHDRAWAL_QUEUE).processRequests(ids);
        VM.stopPrank();

        if (prevMode != 0) {
            VM.startPrank(SYNTH_OPERATOR);
            IStakedUSDatFull(SUSDAT).setMarketMode(prevMode);
            VM.stopPrank();
        }
    }

    // ============ Proof 1: $670k sUSDat/USDT Whale 1-Shot (vs 17.5% on Curve!) ============

    function testBackstopClears670kUsdtWhaleInOneTxAndSettlesProfitably() external {
        _seedBackstopVault(2_000_000e6);

        uint128 shares = _createLiquidatablePosition(MARKET_SUSDAT_USDT, 670_000e6);
        uint256 grossBefore = backstop.grossAssets();

        VM.startPrank(KEEPER);
        (uint256 seized, uint256 repaid, uint256 usdcDeployed, uint256 expectedUsdat, uint256 tokenId) = backstop
            .liquidateToBackstop(
                SaturnBackstopVault.BackstopLiquidationParams({
                    marketId: MARKET_SUSDAT_USDT,
                    borrower: BORROWER,
                    pendleMarket: address(0),
                    seizedAssets: 0,
                    repaidShares: shares,
                    maxUsdcToDeploy: 680_000e6,
                    minUnderlyingOut: 0,
                    minVaultProfitUsdc: 15_000e6,
                    keeperRewardUsdc: 2_500e6,
                    maxBlock: block.number,
                    keeper: KEEPER,
                    holdPtToMaturity: false
                })
            );
        VM.stopPrank();

        // 100% of the $670k whale debt cleared in ONE transaction (Curve max was 17.5%!)
        (, uint128 remShares,) = IMorphoFull(MORPHO).position(MARKET_SUSDAT_USDT, BORROWER);
        require(remShares == 0, "whale USDT debt not 100% cleared");
        require(IERC20(USDC).balanceOf(KEEPER) == 2_500e6, "keeper reward missing");
        require(backstop.activeNftCount() == 1, "NFT not tracked");
        require(backstop.grossAssets() > grossBefore + 15_000e6, "gross NAV did not jump");
        require(backstop.unvestedProfit() > 15_000e6, "profit not vesting against JIT");

        // Replay Saturn operator processing the queued sWR NFT against vault cash buffer
        _processQueueTokenOnFork(tokenId);

        // Verify 0-wei grossAssets() continuity when claiming a Processed NFT during a simulated 0.80 USDat EMA depeg
        VM.mockCall(
            CURVE_USDAT_USDC,
            abi.encodeWithSignature("price_oracle(uint256)", uint256(0)),
            abi.encode(uint256(0.8e18))
        );
        uint256 grossPreClaimDepeg = backstop.grossAssets();
        uint256 usdatClaimed = backstop.claimProcessedNft(tokenId);
        require(backstop.grossAssets() == grossPreClaimDepeg, "claimProcessedNft caused NAV step-down during USDat depeg");
        VM.clearMockedCalls();
        require(usdatClaimed >= expectedUsdat - 10, "claimed USDat mismatch");
        require(backstop.activeNftCount() == 0, "NFT not untracked");

        // CI-resilient unwind: $10k via Curve StableSwapNG (after 2h solver priority window; falls back to
        // 5 bps solver par-fill if live Curve is transiently skewed past max(par-10bp, ema-5bp)) + remainder via MM par-fill
        VM.warp(block.timestamp + 2 hours);
        _unwindUsdatViaCurveOrSolver(10_000e6);

        uint256 remUsdat = IERC20(USDAT).balanceOf(address(backstop));
        VM.startPrank(AAVE_USDC_POOL);
        _safeTransfer(USDC, MM_FILLER, remUsdat);
        VM.stopPrank();
        VM.startPrank(MM_FILLER);
        IERC20(USDC).approve(address(backstop), remUsdat);
        backstop.fillUsdatForUsdc(remUsdat);
        VM.stopPrank();

        // Warp 24h so anti-JIT profit vesting finishes cleanly (vault is 100% liquid Aave USDC now)
        VM.warp(block.timestamp + 24 hours);
        require(backstop.unvestedProfit() == 0, "profit did not finish vesting");

        uint256 navAfter = backstop.totalAssets();
        uint256 netLpProfit = navAfter - grossBefore;
        // All material capital (within the $1 Curve-3pool sub-gas USDT dust threshold) is back in Aave v3 USDC
        require(backstop.liquidUsdc() >= navAfter - 1e6, "not returned to liquid Aave USDC");
        require(netLpProfit > 15_000e6, "realized LP profit too low");

        emit log_named_uint("WHALE_670K_USDT_seized_sUSDat", seized);
        emit log_named_uint("WHALE_670K_USDT_repaid_USDT", repaid);
        emit log_named_uint("WHALE_670K_USDT_usdc_deployed", usdcDeployed);
        emit log_named_uint("WHALE_670K_USDT_usdat_claimed", usdatClaimed);
        emit log_named_uint("WHALE_670K_USDT_keeper_reward_USDC", 2_500e6);
        emit log_named_uint("WHALE_670K_USDT_net_LP_profit_USDC", netLpProfit);
    }

    // ============ Proof 2: $770k PT-sUSDat-14JAN2027/USDC Whale 1-Shot (Bypasses Curve & Pendle 96% Cap!) ============

    function testBackstopClears770kPtSusdatWhaleInOneTx() external {
        _seedBackstopVault(2_000_000e6);

        uint128 shares = _createLiquidatablePosition(MARKET_PT_SUSDAT_USDC, 770_105e6);
        uint256 grossBefore = backstop.grossAssets();

        VM.startPrank(KEEPER);
        (uint256 seized, uint256 repaid, uint256 usdcDeployed, uint256 markedValue, uint256 tokenId) = backstop
            .liquidateToBackstop(
                SaturnBackstopVault.BackstopLiquidationParams({
                    marketId: MARKET_PT_SUSDAT_USDC,
                    borrower: BORROWER,
                    pendleMarket: PENDLE_SUSDAT_MKT,
                    seizedAssets: 0,
                    repaidShares: shares,
                    maxUsdcToDeploy: 775_000e6,
                    minUnderlyingOut: 0,
                    minVaultProfitUsdc: 12_000e6,
                    keeperRewardUsdc: 3_000e6,
                    maxBlock: block.number,
                    keeper: KEEPER,
                    holdPtToMaturity: true
                })
            );
        VM.stopPrank();

        (, uint128 remShares,) = IMorphoFull(MORPHO).position(MARKET_PT_SUSDAT_USDC, BORROWER);
        require(remShares == 0, "whale PT-sUSDat debt not 100% cleared");
        require(tokenId == 0 && backstop.activePtCount() == 1, "PT-sUSDat position not tracked");
        require(backstop.grossAssets() > grossBefore + 12_000e6, "PT-sUSDat gross NAV gain too low");

        // Pre-maturity partial AMM drip: unwind a low-impact 15k PT chunk (<= 12 bps vs 900s TWAP) -> batch/queue -> claim
        // Also verifies that the -5.5% ConstantOracle 0.945 haircut pop (~+$600) is vested over 24h with 0 instant jump!
        uint256 navPreDrip = backstop.totalAssets();
        uint256 unvestedPreDrip = backstop.unvestedProfit();
        (uint256 susdatOut, uint256 queuedId) = backstop.settleHeldPt(PENDLE_SUSDAT_MKT, 15_000e6, 12_000e18);
        require(susdatOut >= 12_000e18, "partial PT drip failed");
        if (queuedId == 0) {
            (queuedId,) = backstop.queueSpotSusdat();
        }
        require(queuedId != 0, "partial PT drip queue failed");
        require(backstop.unvestedProfit() > unvestedPreDrip + 300e6, "PT-sUSDat haircut pop did not vest");
        require(backstop.totalAssets() <= navPreDrip + 10, "PT-sUSDat haircut pop leaked before vesting");
        _processQueueTokenOnFork(queuedId);
        uint256 usdatClaimed = backstop.claimProcessedNft(queuedId);
        require(usdatClaimed > 12_000e6, "partial PT drip USDat claim too low");

        emit log_named_uint("WHALE_770K_PT_SUSDAT_seized_PT", seized);
        emit log_named_uint("WHALE_770K_PT_SUSDAT_repaid_USDC", repaid);
        emit log_named_uint("WHALE_770K_PT_SUSDAT_usdc_deployed", usdcDeployed);
        emit log_named_uint("WHALE_770K_PT_SUSDAT_oracle_mark_USDC", markedValue);
        emit log_named_uint("WHALE_770K_PT_SUSDAT_drip_200k_USDat", usdatClaimed);
        emit log_named_uint("WHALE_770K_PT_SUSDAT_gross_LP_profit_USDC", backstop.grossAssets() - grossBefore);
    }

    // ============ Proof 3: $3.53M PT-USDat-14JAN2027/USDC Whale 1-Shot + 1:1 Post-Maturity Settlement ============

    function testBackstopClears3530kPtUsdatWhaleInOneTx() external {
        _seedBackstopVault(5_000_000e6);

        // Cap synthetic whale clip to 65% of live MORPHO PT-USDat balance (since healthyCollateral = ~1.37x debt)
        uint256 maxDonorDebt = (IERC20(PT_USDAT).balanceOf(MORPHO) * 65) / 100;
        uint256 whaleDebt = maxDonorDebt < 3_532_391e6 ? maxDonorDebt : 3_532_391e6;
        require(whaleDebt >= 250_000e6, "expected >=$250k PT-USDat whale donor");
        uint128 shares = _createLiquidatablePosition(MARKET_PT_USDAT_USDC, whaleDebt);
        uint256 grossBefore = backstop.grossAssets();

        VM.startPrank(KEEPER);
        (uint256 seized, uint256 repaid, uint256 usdcDeployed, uint256 markedValue, uint256 tokenId) = backstop
            .liquidateToBackstop(
                SaturnBackstopVault.BackstopLiquidationParams({
                    marketId: MARKET_PT_USDAT_USDC,
                    borrower: BORROWER,
                    pendleMarket: PENDLE_USDAT_MKT,
                    seizedAssets: 0,
                    repaidShares: shares,
                    maxUsdcToDeploy: whaleDebt + 20_000e6,
                    minUnderlyingOut: 0,
                    minVaultProfitUsdc: (whaleDebt * 150) / 10_000,
                    keeperRewardUsdc: (whaleDebt * 14) / 10_000,
                    maxBlock: block.number,
                    keeper: KEEPER,
                    holdPtToMaturity: true
                })
            );
        VM.stopPrank();

        (, uint128 remShares,) = IMorphoFull(MORPHO).position(MARKET_PT_USDAT_USDC, BORROWER);
        require(remShares == 0, "whale PT-USDat debt not 100% cleared");
        require(tokenId == 0 && backstop.activePtCount() == 1, "PT-USDat should be tracked as held PT");

        // Warp past Jan 14, 2027 maturity (00:00 UTC = 1799884800) and redeem 1:1 via Pendle Router v4 (0% AMM slippage)
        VM.warp(1_799_884_800 + 3600);
        uint256 navPreSettle = backstop.totalAssets();
        (uint256 usdatReceived,) = backstop.settleHeldPt(PENDLE_USDAT_MKT, seized, seized - 10);
        require(backstop.activePtCount() == 0, "PT-USDat not untracked after full redemption");
        require(IERC20(USDAT).balanceOf(address(backstop)) == usdatReceived, "USDat balance mismatch");
        // Any post-maturity oracle-to-par delta is vested over 24h (zero instant NAV jump on settleHeldPt)
        require(backstop.totalAssets() <= navPreSettle + 10, "post-maturity pop leaked before vesting");

        // Unwind via zero-KYB MM par-fill (5 bps) back into Aave v3 USDC
        VM.startPrank(AAVE_USDC_POOL);
        _safeTransfer(USDC, MM_FILLER, usdatReceived);
        VM.stopPrank();
        VM.startPrank(MM_FILLER);
        IERC20(USDC).approve(address(backstop), usdatReceived);
        uint256 usdcReturned = backstop.fillUsdatForUsdc(usdatReceived);
        VM.stopPrank();

        // Warp 24h so post-maturity oracle-to-par gain finishes vesting into totalAssets()
        VM.warp(block.timestamp + 24 hours);
        require(backstop.unvestedProfit() == 0, "post-maturity vesting did not complete");
        uint256 netLpProfit = backstop.totalAssets() - grossBefore;
        require(usdcReturned > usdcDeployed + ((whaleDebt * 200) / 10_000), "PT-USDat realized profit too low");

        emit log_named_uint("WHALE_3530K_PT_USDAT_seized_PT", seized);
        emit log_named_uint("WHALE_3530K_PT_USDAT_repaid_USDC", repaid);
        emit log_named_uint("WHALE_3530K_PT_USDAT_oracle_mark_USDC", markedValue);
        emit log_named_uint("WHALE_3530K_PT_USDAT_matured_USDat_1to1", usdatReceived);
        emit log_named_uint("WHALE_3530K_PT_USDAT_usdc_returned", usdcReturned);
        emit log_named_uint("WHALE_3530K_PT_USDAT_net_LP_profit_USDC", netLpProfit);
    }

    // ============ Proof 4: Veil-Style Instant Exit for Limit-Blocked `Requested` sWR NFT ============

    function testInstantExitBuysLimitBlockedSwrNftAndCapturesDiscount() external {
        _seedBackstopVault(1_000_000e6);

        uint256 susdatAmount = 100_000e18;
        VM.startPrank(SY_SUSDAT_DONOR);
        IERC20(SUSDAT).transfer(QUEUE_SELLER, susdatAmount);
        VM.stopPrank();

        VM.startPrank(QUEUE_SELLER);
        uint256 tokenId = IStakedUSDatVault(SUSDAT).requestRedeem(susdatAmount, 1_050_000);
        (bool ok,) =
            WITHDRAWAL_QUEUE.call(abi.encodeWithSignature("approve(address,uint256)", address(backstop), tokenId));
        require(ok, "erc721 approve failed");

        (uint256 quotedUsdc, uint256 netClaim, uint256 discountBps,) = backstop.quoteQueuedNft(tokenId);
        uint256 grossBefore = backstop.grossAssets();
        (uint256 paidUsdc, uint256 appliedDiscount) = backstop.buyQueuedNft(tokenId, quotedUsdc);
        VM.stopPrank();

        require(paidUsdc == quotedUsdc && appliedDiscount == discountBps, "quote mismatch");
        require(IERC20(USDC).balanceOf(QUEUE_SELLER) == paidUsdc, "seller did not receive instant USDC");
        require(IWithdrawalQueue(WITHDRAWAL_QUEUE).ownerOf(tokenId) == address(backstop), "vault does not own NFT");

        // Verify seller's stuck $1.05 limit was cleared to 0 so crashes cannot brick settlement
        (,,, uint256 updatedLimit,) = IWithdrawalQueue(WITHDRAWAL_QUEUE).requests(tokenId);
        require(updatedLimit == 0, "limit price was not cleared to 0");

        _processQueueTokenOnFork(tokenId);
        uint256 usdatClaimed = backstop.claimProcessedNft(tokenId);
        require(usdatClaimed >= netClaim - 10, "queue settlement failed after limit reset");

        uint256 discountProfit = backstop.grossAssets() - grossBefore;
        require(discountProfit > 600e6, "discount capture too small");

        emit log_named_uint("INSTANT_EXIT_NFT_net_claim_USDat", netClaim);
        emit log_named_uint("INSTANT_EXIT_NFT_paid_USDC", paidUsdc);
        emit log_named_uint("INSTANT_EXIT_NFT_discount_bps", appliedDiscount);
        emit log_named_uint("INSTANT_EXIT_NFT_LP_profit_USDC", discountProfit);
    }

    // ============ Proof 5: Processed sWR NFT Discount (40 bps > 10 bps Max Curve Unwind / 5 bps EMA Floor) ============

    function testProcessedNftDiscountExceedsMaxCurveSlippage() external {
        require(
            backstop.PROCESSED_NFT_DISCOUNT_BPS() > backstop.MAX_CURVE_UNWIND_DISCOUNT_BPS(),
            "processed discount <= max Curve slippage"
        );
        _seedBackstopVault(500_000e6);

        // Mint & process a 20,000 sUSDat sWR NFT for QUEUE_SELLER
        VM.startPrank(SY_SUSDAT_DONOR);
        IERC20(SUSDAT).transfer(QUEUE_SELLER, 20_000e18);
        VM.stopPrank();

        VM.startPrank(QUEUE_SELLER);
        uint256 tokenId = IStakedUSDatVault(SUSDAT).requestRedeem(20_000e18, 0);
        VM.stopPrank();
        _processQueueTokenOnFork(tokenId);

        uint256 grossBefore = backstop.grossAssets();
        VM.startPrank(QUEUE_SELLER);
        (bool ok,) =
            WITHDRAWAL_QUEUE.call(abi.encodeWithSignature("approve(address,uint256)", address(backstop), tokenId));
        require(ok, "approve failed");
        (uint256 paidUsdc, uint256 discountBps) = backstop.buyQueuedNft(tokenId, 0);
        VM.stopPrank();

        require(discountBps == 40, "expected 40 bps processed discount");
        require(backstop.activeNftCount() == 0, "processed NFT should claim immediately");

        // Unwind claimed USDat directly on Curve after 2h solver priority window when live Curve clears
        // max(par - 10 bps, min(EMA, 1.0) - 5 bps); if live Curve is transiently skewed past that sandwich floor,
        // verify Curve unwind reverts cleanly and the 5 bps solver par-fill rail still locks in strictly positive profit.
        VM.warp(block.timestamp + 2 hours);
        uint256 usdatBal = IERC20(USDAT).balanceOf(address(backstop));
        uint256 usdcOut = _unwindUsdatViaCurveOrSolver(usdatBal);
        require(usdcOut > paidUsdc, "processed NFT unwind lost money");
        require(backstop.grossAssets() > grossBefore, "vault did not profit");

        emit log_named_uint("PROCESSED_NFT_paid_USDC", paidUsdc);
        emit log_named_uint("PROCESSED_NFT_curve_usdc_out", usdcOut);
        emit log_named_uint("PROCESSED_NFT_net_profit_USDC", usdcOut - paidUsdc);
    }

    // ============ Proof 6: Idle Aave v3 Yield Accrual + 50% Utilization Guard ============

    function testIdleAaveYieldAccruesAndGuardsHold() external {
        uint256 depositAmt = 500_000e6;
        uint256 shares = _seedBackstopVault(depositAmt);
        uint256 assetsDay0 = backstop.convertToAssets(shares);

        // Utilization guard (tested while live STRConPriceOracle is fresh):
        // Selling a ~$335k sWR NFT into a $500k vault (>50% util) MUST revert to preserve Morpho liquidation reserve.
        VM.startPrank(SY_SUSDAT_DONOR);
        IERC20(SUSDAT).transfer(QUEUE_SELLER, 350_000e18);
        VM.stopPrank();

        VM.startPrank(QUEUE_SELLER);
        uint256 bigTokenId = IStakedUSDatVault(SUSDAT).requestRedeem(350_000e18, 0);
        (bool ok,) =
            WITHDRAWAL_QUEUE.call(abi.encodeWithSignature("approve(address,uint256)", address(backstop), bigTokenId));
        require(ok, "approve failed");
        VM.expectPartialRevert(SaturnBackstopVault.UtilizationLimitExceeded.selector);
        backstop.buyQueuedNft(bigTokenId, 0);
        VM.stopPrank();

        // Warp 30 days: idle USDC earns live Aave v3 supply yield automatically and unlocks deposit lock
        VM.warp(block.timestamp + 30 days);
        uint256 assetsDay30 = backstop.convertToAssets(shares);
        require(assetsDay30 > assetsDay0, "idle Aave v3 yield did not accrue");

        VM.startPrank(LP_1);
        uint256 redeemed = backstop.redeem(shares, LP_1, LP_1);
        VM.stopPrank();
        require(redeemed > depositAmt, "LP did not receive Aave yield");

        emit log_named_uint("IDLE_AAVE_30D_yield_USDC_on_500k", redeemed - depositAmt);
    }

    // ============ Proof 7: USDat -> PYUSDx Hop 1 (Atomic) vs Hop 2 (KYB / ISSUER_ROLE Gated) ============

    function testUsdatToPyusdxHop1AtomicAndHop2KybGated() external {
        uint256 unwrapAmount = 1_000_000e6;

        require(IUSDatAdmin(USDAT).isWhitelistEnabled(), "whitelist unexpectedly disabled");
        require(IUSDatAdmin(USDAT).isAllowedToUnwrap(unwrapAmount), "1M unwrap not allowed");

        VM.startPrank(SY_USDAT_DONOR);
        IERC20(USDAT).transfer(MM_FILLER, unwrapAmount);
        VM.stopPrank();

        VM.startPrank(MM_FILLER);
        IERC20(USDAT).approve(PYUSDX_SWAP_FACILITY, unwrapAmount);
        VM.expectRevert();
        IPYUSDxSwapFacility(PYUSDX_SWAP_FACILITY).swapOut(USDAT, unwrapAmount, MM_FILLER);
        VM.stopPrank();

        VM.startPrank(USDAT_WHITELIST_MANAGER);
        IUSDatAdmin(USDAT).whitelist(MM_FILLER);
        VM.stopPrank();
        require(IUSDatAdmin(USDAT).isWhitelisted(MM_FILLER), "whitelist call failed");

        uint256 supplyBefore = IUSDatAdmin(USDAT).totalSupply();
        VM.startPrank(MM_FILLER);
        IPYUSDxSwapFacility(PYUSDX_SWAP_FACILITY).swapOut(USDAT, unwrapAmount, MM_FILLER);
        VM.stopPrank();

        require(IERC20(PYUSDX).balanceOf(MM_FILLER) == unwrapAmount, "Hop 1 did not release 1:1 PYUSDx");
        require(IUSDatAdmin(USDAT).totalSupply() == supplyBefore - unwrapAmount, "USDat supply did not burn 1:1");

        require(IERC20(PYUSD).balanceOf(PYUSDX) == 0, "unexpected PYUSD inside PYUSDx");
        require(IERC20(PYUSD).balanceOf(PYUSDX_SWAP_FACILITY) == 0, "unexpected PYUSD inside SwapFacility");
        bytes32 issuerRole = IPYUSDxToken(PYUSDX).ISSUER_ROLE();
        require(!IPYUSDxToken(PYUSDX).hasRole(issuerRole, MM_FILLER), "MM unexpectedly has ISSUER_ROLE");

        VM.startPrank(MM_FILLER);
        VM.expectRevert();
        IPYUSDxToken(PYUSDX).burn(MM_FILLER, unwrapAmount);
        VM.stopPrank();

        emit log_named_uint("HOP1_UNWRAPPED_PYUSDX_1TO1", IERC20(PYUSDX).balanceOf(MM_FILLER));
    }

    // ============ Exploit Regression #1: Fake Morpho Market / Malicious $100M Oracle Blocked ============

    function testFakeMorphoMarketWithMaliciousOracleReverts() external {
        _seedBackstopVault(2_000_000e6);

        MockMaliciousOracle fakeOracle = new MockMaliciousOracle();
        IMorpho.MarketParams memory fakeMp = IMorpho.MarketParams({
            loanToken: USDC,
            collateralToken: PT_USDAT,
            oracle: address(fakeOracle),
            irm: MORPHO_ADAPTIVE_IRM,
            lltv: 915000000000000000
        });
        IMorphoFull(MORPHO).createMarket(fakeMp);
        bytes32 fakeMarketId = keccak256(abi.encode(fakeMp));

        require(!backstop.isApprovedMarket(fakeMarketId), "fake market unexpectedly approved");

        VM.expectPartialRevert(SaturnBackstopVault.UnsupportedMarket.selector);
        backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: fakeMarketId,
                borrower: BORROWER,
                pendleMarket: PENDLE_USDAT_MKT,
                seizedAssets: 1e6,
                repaidShares: 0,
                maxUsdcToDeploy: 2_000_000e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 0,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: KEEPER,
                holdPtToMaturity: true
            })
        );
    }

    // ============ Exploit Regression #2: $9.60 Dust sWR NFT Griefing Blocked ============

    function testDustNftSlotGriefingBlockedByMinTicket() external {
        _seedBackstopVault(500_000e6);

        // Mint minimum-allowed 10 sUSDat (~$9.60) sWR NFT
        VM.startPrank(SY_SUSDAT_DONOR);
        IERC20(SUSDAT).transfer(QUEUE_SELLER, 10e18);
        VM.stopPrank();

        VM.startPrank(QUEUE_SELLER);
        uint256 dustTokenId = IStakedUSDatVault(SUSDAT).requestRedeem(10e18, 0);
        (bool ok,) =
            WITHDRAWAL_QUEUE.call(abi.encodeWithSignature("approve(address,uint256)", address(backstop), dustTokenId));
        require(ok, "approve failed");

        VM.expectPartialRevert(SaturnBackstopVault.InstantExitBelowMinimum.selector);
        backstop.buyQueuedNft(dustTokenId, 0);
        VM.stopPrank();

        require(backstop.activeNftCount() == 0, "dust NFT entered vault");
    }

    // ============ Exploit Regression #3: Same-Block JIT Deposit/Liquidate/Redeem Sandwich Blocked ============

    function testJitSandwichBlockedByLockAndProfitVesting() external {
        _seedBackstopVault(2_000_000e6);
        uint128 borrowShares = _createLiquidatablePosition(MARKET_SUSDAT_USDT, 670_000e6);

        // Attacker front-runs liquidation with a $10M JIT deposit
        uint256 attackerShares = _seedBackstopVaultFor(JIT_ATTACKER, 10_000_000e6);
        uint256 attackerValueBefore = backstop.convertToAssets(attackerShares);

        // Liquidation executes in the same block
        VM.startPrank(KEEPER);
        backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_SUSDAT_USDT,
                borrower: BORROWER,
                pendleMarket: address(0),
                seizedAssets: 0,
                repaidShares: borrowShares,
                maxUsdcToDeploy: 680_000e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 15_000e6,
                keeperRewardUsdc: 2_500e6,
                maxBlock: block.number,
                keeper: KEEPER,
                holdPtToMaturity: false
            })
        );
        VM.stopPrank();

        // 1. Share-pricing NAV did NOT jump instantaneously (entire net gain is vesting linearly over 24h)
        uint256 attackerValueImmediate = backstop.convertToAssets(attackerShares);
        require(attackerValueImmediate <= attackerValueBefore + 50, "JIT attacker captured instant NAV jump");

        // 2. Same-block redeem() reverts DepositLocked
        VM.startPrank(JIT_ATTACKER);
        VM.expectPartialRevert(SaturnBackstopVault.DepositLocked.selector);
        backstop.redeem(attackerShares, JIT_ATTACKER, JIT_ATTACKER);

        // 3. Same-block transfer() to a second wallet ALSO reverts DepositLocked
        VM.expectPartialRevert(SaturnBackstopVault.DepositLocked.selector);
        backstop.transfer(KEEPER, attackerShares);
        VM.stopPrank();
    }

    // ============ Exploit Regression #4: >5% STRC Crash Drawdown Does NOT Brick Queued Liquidation NFT ============

    function testCrashDrawdownDoesNotBrickQueuedLiquidationNft() external {
        _seedBackstopVault(2_000_000e6);
        uint128 shares = _createLiquidatablePosition(MARKET_SUSDAT_USDT, 670_000e6);

        VM.startPrank(KEEPER);
        (,,,, uint256 tokenId) = backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_SUSDAT_USDT,
                borrower: BORROWER,
                pendleMarket: address(0),
                seizedAssets: 0,
                repaidShares: shares,
                maxUsdcToDeploy: 680_000e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 15_000e6,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: false
            })
        );
        VM.stopPrank();

        // Confirm vault set minSharePrice == 0 on the queued NFT
        (,,, uint256 minPrice,) = IWithdrawalQueue(WITHDRAWAL_QUEUE).requests(tokenId);
        require(minPrice == 0, "liquidation NFT minSharePrice not 0");

        // Simulate a sharp -6% STRC drawdown BEFORE Saturn's operator processes the queue
        uint256 liveStrconPrice = ISTRConOracle(STRCON_ORACLE).getPrice();
        uint256 crashedPrice = (liveStrconPrice * 94) / 100;
        VM.mockCall(
            STRCON_ORACLE,
            abi.encodeCall(ISTRConOracle.getPrice, ()),
            abi.encode(crashedPrice)
        );

        // Queue MUST still settle cleanly instead of skipping with BelowLimit
        _processQueueTokenOnFork(tokenId);
        (,,,, IWithdrawalQueue.RequestStatus statusAfter) = IWithdrawalQueue(WITHDRAWAL_QUEUE).requests(tokenId);
        require(statusAfter == IWithdrawalQueue.RequestStatus.Processed, "crash bricked queued liquidation NFT");

        uint256 claimedDuringCrash = backstop.claimProcessedNft(tokenId);
        require(claimedDuringCrash > 600_000e6, "unexpected crash claim amount");
        VM.clearMockedCalls();

        emit log_named_uint("CRASH_MINUS_6PCT_settled_USDat", claimedDuringCrash);
    }

    // ============ Exploit Regression #5: $0.000001 deposit(1, victim) Lockout Griefing Blocked ============

    function testDepositLockGriefingBlocked() external {
        uint256 shares = _seedBackstopVault(100_000e6);
        // LP_1 waits out the 1h deposit lock and is now unlocked
        VM.warp(block.timestamp + 2 hours);

        // Attacker tries to deposit 1 wei ($0.000001) on behalf of LP_1 to reset LP_1's lock timer
        VM.startPrank(AAVE_USDC_POOL);
        _safeTransfer(USDC, JIT_ATTACKER, 1e6);
        VM.stopPrank();

        VM.startPrank(JIT_ATTACKER);
        IERC20(USDC).approve(address(backstop), 1e6);
        VM.expectRevert(SaturnBackstopVault.InvalidReceiver.selector);
        backstop.deposit(1, LP_1);
        VM.stopPrank();

        // LP_1 remains completely unlocked and can redeem immediately
        VM.startPrank(LP_1);
        uint256 out = backstop.redeem(shares, LP_1, LP_1);
        VM.stopPrank();
        require(out >= 100_000e6, "LP_1 redemption blocked");
    }

    // ============ Exploit Regression #6: Zero-Capital Partial Dust-NFT Griefing on Liquidations & PT Drips ============

    function testPartialDustQueueChunkGriefingBlocked() external {
        _seedBackstopVault(2_000_000e6);

        // 1. Partial dust liquidation (11 sUSDat on a $670k underwater whale) MUST revert PartialQueueChunkBelowMinimum
        _createLiquidatablePosition(MARKET_SUSDAT_USDT, 670_000e6);
        VM.startPrank(KEEPER);
        VM.expectPartialRevert(SaturnBackstopVault.PartialQueueChunkBelowMinimum.selector);
        backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_SUSDAT_USDT,
                borrower: BORROWER,
                pendleMarket: address(0),
                seizedAssets: 11e18,
                repaidShares: 0,
                maxUsdcToDeploy: 20e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 0,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: false
            })
        );
        VM.stopPrank();
        require(backstop.activeNftCount() == 0, "dust partial liquidation consumed NFT slot");

        // 2. Partial dust settleHeldPt (12 PT-sUSDat on a held $770k PT-sUSDat whale) MUST revert PartialQueueChunkBelowMinimum
        uint128 ptShares = _createLiquidatablePosition(MARKET_PT_SUSDAT_USDC, 770_105e6);
        VM.startPrank(KEEPER);
        backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_PT_SUSDAT_USDC,
                borrower: BORROWER,
                pendleMarket: PENDLE_SUSDAT_MKT,
                seizedAssets: 0,
                repaidShares: ptShares,
                maxUsdcToDeploy: 775_000e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 12_000e6,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: true
            })
        );
        VM.stopPrank();

        VM.expectPartialRevert(SaturnBackstopVault.PartialQueueChunkBelowMinimum.selector);
        backstop.settleHeldPt(PENDLE_SUSDAT_MKT, 12e6, 0);
        require(backstop.activeNftCount() == 0, "dust partial PT drip consumed NFT slot");
    }

    // ============ Exploit Regression #7 (C-1): InProgress sWR NFT Must Never Drop to $0 NAV ============

    function testInProgressNftValuedCorrectlyNoShareCrash() external {
        _seedBackstopVault(2_000_000e6);
        uint128 shares = _createLiquidatablePosition(MARKET_SUSDAT_USDT, 670_000e6);

        VM.startPrank(KEEPER);
        (,,, uint256 expectedUsdat, uint256 tokenId) = backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_SUSDAT_USDT,
                borrower: BORROWER,
                pendleMarket: address(0),
                seizedAssets: 0,
                repaidShares: shares,
                maxUsdcToDeploy: 680_000e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 15_000e6,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: false
            })
        );
        VM.stopPrank();

        uint256 grossRequested = backstop.grossAssets();
        (uint256 reqShares,, uint256 reqTs, uint256 reqMin,) = IWithdrawalQueue(WITHDRAWAL_QUEUE).requests(tokenId);

        // Mock NFT transitioning into `InProgress` with usdatOwed == 0
        VM.mockCall(
            WITHDRAWAL_QUEUE,
            abi.encodeCall(IWithdrawalQueue.requests, (tokenId)),
            abi.encode(reqShares, uint256(0), reqTs, reqMin, IWithdrawalQueue.RequestStatus.InProgress)
        );
        require(backstop.grossAssets() == grossRequested, "InProgress (usdatOwed=0) crashed NAV");

        // Mock NFT transitioning into `InProgress` with populated usdatOwed
        VM.mockCall(
            WITHDRAWAL_QUEUE,
            abi.encodeCall(IWithdrawalQueue.requests, (tokenId)),
            abi.encode(reqShares, expectedUsdat, reqTs, reqMin, IWithdrawalQueue.RequestStatus.InProgress)
        );
        uint256 grossInProgress = backstop.grossAssets();
        require(grossInProgress + 10 >= grossRequested && grossInProgress <= grossRequested + 10, "InProgress NAV mismatch");

        // Attacker depositing during InProgress cannot mint inflated shares at a crashed NAV
        uint256 attackerShares = _seedBackstopVaultFor(JIT_ATTACKER, 1_000_000e6);
        require(attackerShares <= 1_000_000e6, "attacker minted inflated shares during InProgress");
        VM.clearMockedCalls();
    }

    // ============ Exploit Regression #8 (H-1): 1h Deposit Dilution & Pre-Trade Curve Pricing Blocked ============

    function testOneHourDepositDilutionCannotBypass50PctReserve() external {
        _seedBackstopVault(1_000_000e6);
        uint256 attackerShares = _seedBackstopVaultFor(JIT_ATTACKER, 10_000_000e6);

        // Attacker sells a ~$2.4M Requested sWR NFT (pushes util from 0% -> ~22%, under 25% Requested cap)
        uint256 susdatAmt = 2_400_000e18;
        VM.startPrank(SY_SUSDAT_DONOR);
        IERC20(SUSDAT).transfer(QUEUE_SELLER, susdatAmt);
        VM.stopPrank();

        VM.startPrank(QUEUE_SELLER);
        uint256 nftId = IStakedUSDatVault(SUSDAT).requestRedeem(susdatAmt, 0);
        (bool ok,) =
            WITHDRAWAL_QUEUE.call(abi.encodeWithSignature("approve(address,uint256)", address(backstop), nftId));
        require(ok, "approve failed");
        (, uint256 appliedDiscount) = backstop.buyQueuedNft(nftId, 0);
        VM.stopPrank();

        // Midpoint pricing charges strictly more than the 75 bps 0%-utilization floor
        require(appliedDiscount > 120, "midpoint utilization discount did not apply");

        // Warp 1h + 1s (past 1h deposit lock, still within 24h seasoning)
        VM.warp(block.timestamp + 1 hours + 1);

        // Attacker attempting to withdraw $7M (pushing util > 50%) MUST revert UtilizationLimitExceeded
        VM.startPrank(JIT_ATTACKER);
        VM.expectPartialRevert(SaturnBackstopVault.UtilizationLimitExceeded.selector);
        backstop.withdraw(7_000_000e6, JIT_ATTACKER, JIT_ATTACKER);

        // Attacker attempting to hop wallets via share transfer while vault is utilized within 24h MUST revert DepositLocked
        VM.expectPartialRevert(SaturnBackstopVault.DepositLocked.selector);
        backstop.transfer(KEEPER, attackerShares);
        VM.stopPrank();
    }

    // ============ Exploit Regression #9 (H-2): Post-Liquidation Back-Runner Cannot Steal Unvested Profit ============

    function testPostLiquidationBackRunnerCannotStealUnvestedProfit() external {
        uint256 lpShares = _seedBackstopVault(2_000_000e6);
        uint128 borrowShares = _createLiquidatablePosition(MARKET_SUSDAT_USDT, 670_000e6);

        VM.startPrank(KEEPER);
        (,,,, uint256 tokenId) = backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_SUSDAT_USDT,
                borrower: BORROWER,
                pendleMarket: address(0),
                seizedAssets: 0,
                repaidShares: borrowShares,
                maxUsdcToDeploy: 680_000e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 15_000e6,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: false
            })
        );
        VM.stopPrank();

        uint256 unvested = backstop.unvestedProfit();
        require(unvested > 15_000e6, "expected >$15k unvested profit");

        // Back-runner deposits $10M immediately AFTER liquidation while $25k+ profit is unvested
        // Because deposit() prices shares at grossAssets(), back-runner gets strictly fewer than 10M shares!
        uint256 backRunnerShares = _seedBackstopVaultFor(JIT_ATTACKER, 10_000_000e6);
        require(backRunnerShares < 9_950_000e6, "back-runner bought diluted shares using totalAssets()");

        // Settle NFT & unwind via MM filler, then warp 24h so vesting completes
        _processQueueTokenOnFork(tokenId);
        uint256 claimed = backstop.claimProcessedNft(tokenId);
        VM.startPrank(AAVE_USDC_POOL);
        _safeTransfer(USDC, MM_FILLER, claimed);
        VM.stopPrank();
        VM.startPrank(MM_FILLER);
        IERC20(USDC).approve(address(backstop), claimed);
        backstop.fillUsdatForUsdc(claimed);
        VM.stopPrank();

        VM.warp(block.timestamp + 24 hours + 1);
        require(backstop.unvestedProfit() == 0, "vesting did not finish");

        // Back-runner gets ZERO of LP_1's liquidation profit (only ~1 day of Aave v3 yield)
        uint256 backRunnerOut = backstop.convertToAssets(backRunnerShares);
        uint256 lpOut = backstop.convertToAssets(lpShares);
        require(backRunnerOut < 10_003_000e6, "back-runner stole LP liquidation profit");
        require(lpOut > 2_015_000e6, "original LP lost liquidation profit to back-runner");
    }

    // ============ Exploit Regression #10 (H-3): Curve Unwind Respects 2h Solver Priority Window ============

    function testUsdatCurveUnwindRespectsSolverPriorityWindow() external {
        _seedBackstopVault(500_000e6);

        VM.startPrank(SY_SUSDAT_DONOR);
        IERC20(SUSDAT).transfer(QUEUE_SELLER, 20_000e18);
        VM.stopPrank();
        VM.startPrank(QUEUE_SELLER);
        uint256 tokenId = IStakedUSDatVault(SUSDAT).requestRedeem(20_000e18, 0);
        VM.stopPrank();
        _processQueueTokenOnFork(tokenId);

        VM.startPrank(QUEUE_SELLER);
        (bool ok,) =
            WITHDRAWAL_QUEUE.call(abi.encodeWithSignature("approve(address,uint256)", address(backstop), tokenId));
        require(ok, "approve failed");
        backstop.buyQueuedNft(tokenId, 0);
        VM.stopPrank();

        uint256 usdatBal = IERC20(USDAT).balanceOf(address(backstop));
        require(usdatBal > 10_000e6, "missing claimed USDat");

        // 1. Immediate permissionless Curve unwind MUST revert SolverPriorityActive during 2h window
        VM.expectPartialRevert(SaturnBackstopVault.SolverPriorityActive.selector);
        backstop.unwindUsdatViaCurve(5_000e6, 0);

        // 2. Whitelisted PYUSDx solver (5 bps) CAN fill immediately during priority window
        VM.startPrank(AAVE_USDC_POOL);
        _safeTransfer(USDC, MM_FILLER, 5_000e6);
        VM.stopPrank();
        VM.startPrank(MM_FILLER);
        IERC20(USDC).approve(address(backstop), 5_000e6);
        uint256 usdcPaid = backstop.fillUsdatForUsdc(5_000e6);
        VM.stopPrank();
        require(usdcPaid == 4_997_500_000, "unexpected 5 bps par-fill amount");

        // 3. After 2h solver priority window elapses, Curve unwind opens cleanly for the same $5k chunk
        VM.warp(block.timestamp + 2 hours);
        uint256 curveOut = backstop.unwindUsdatViaCurve(5_000e6, 0);
        require(curveOut > 0, "Curve unwind failed after priority window");
    }

    // ============ Exploit Regression #11 (H-4): Loan-Token Peg Cap (+25 bps) & Pendle 900s TWAP Floor ============

    function testLoanTokenPegCapAndPendleTwapFloorBlockSandwiches() external {
        _seedBackstopVault(2_000_000e6);

        // 1. Loan-token +25 bps hard peg cap: mock Curve 3pool returning 1% less USDT (simulating a 1% sandwich)
        //    Even with maxUsdcToDeploy = type(uint256).max, vault MUST revert InsufficientOutput!
        uint128 usdtShares = _createLiquidatablePosition(MARKET_SUSDAT_USDT, 50_000e6);
        VM.mockCall(
            CURVE_3POOL,
            abi.encodeWithSignature("get_dy(int128,int128,uint256)", int128(1), int128(2)),
            abi.encode(uint256(49_500e6))
        );
        VM.startPrank(KEEPER);
        VM.expectPartialRevert(SaturnBackstopVault.InsufficientOutput.selector);
        backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_SUSDAT_USDT,
                borrower: BORROWER,
                pendleMarket: address(0),
                seizedAssets: 0,
                repaidShares: usdtShares,
                maxUsdcToDeploy: type(uint256).max,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 0,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: false
            })
        );
        VM.stopPrank();
        VM.clearMockedCalls();

        // 2. Pendle 900s TWAP floor on PT-sUSDat: hold a $770k PT-sUSDat whale, then mock TWAP 3% higher
        //    (equivalent to a 3% Pendle AMM sandwich that would pass ConstantOracle 0.945) -> MUST revert!
        uint128 ptShares = _createLiquidatablePosition(MARKET_PT_SUSDAT_USDC, 770_105e6);
        VM.startPrank(KEEPER);
        backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_PT_SUSDAT_USDC,
                borrower: BORROWER,
                pendleMarket: PENDLE_SUSDAT_MKT,
                seizedAssets: 0,
                repaidShares: ptShares,
                maxUsdcToDeploy: 775_000e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 12_000e6,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: true
            })
        );
        VM.stopPrank();

        // Mock Pendle TWAP 3% above live TWAP (forcing floor ~2.78% above live AMM regardless of pull-to-par / NAV)
        (, int256 liveTwap,,,) = IChainlinkFeed(PENDLE_SUSDAT_TWAP_ORACLE).latestRoundData();
        require(liveTwap > 0, "invalid live Pendle TWAP");
        int256 inflatedTwap = (liveTwap * 103) / 100;
        VM.mockCall(
            PENDLE_SUSDAT_TWAP_ORACLE,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(0), inflatedTwap, uint256(0), block.timestamp, uint80(0))
        );
        VM.expectPartialRevert(SaturnBackstopVault.InsufficientOutput.selector);
        backstop.settleHeldPt(PENDLE_SUSDAT_MKT, 200_000e6, 0);
        VM.clearMockedCalls();
    }

    // ============ Exploit Regression #12 (H-5): Sybil Small Liquidations Batch Without Consuming 64 NFT Slots ============

    function testSybilSmallLiquidationsBatchWithoutExhausting64Slots() external {
        _seedBackstopVault(500_000e6);

        address sybil1 = address(0x51B101);
        address sybil2 = address(0x51B102);
        uint128 shares1 = _createLiquidatablePositionFor(sybil1, MARKET_SUSDAT_USDT, 100e6);
        uint128 shares2 = _createLiquidatablePositionFor(sybil2, MARKET_SUSDAT_USDT, 100e6);

        VM.startPrank(KEEPER);
        (,,,, uint256 tid1) = backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_SUSDAT_USDT,
                borrower: sybil1,
                pendleMarket: address(0),
                seizedAssets: 0,
                repaidShares: shares1,
                maxUsdcToDeploy: 120e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 0,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: false
            })
        );
        (,,,, uint256 tid2) = backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_SUSDAT_USDT,
                borrower: sybil2,
                pendleMarket: address(0),
                seizedAssets: 0,
                repaidShares: shares2,
                maxUsdcToDeploy: 120e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 0,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: false
            })
        );
        VM.stopPrank();

        // Both small full liquidations batched into trackedSpotSusdat -> 0 sWR NFT slots consumed!
        require(tid1 == 0 && tid2 == 0 && backstop.activeNftCount() == 0, "small liquidations consumed NFT slots");
        uint256 batchedSpotUsd = IStakedUSDatVault(SUSDAT).convertToAssets(backstop.trackedSpotSusdat());
        require(batchedSpotUsd > 200e6, "small liquidations not accumulated in trackedSpotSusdat");

        // Cannot queue <$5k batch before 24h dwell time
        VM.expectRevert(SaturnBackstopVault.SpotQueueNotReady.selector);
        backstop.queueSpotSusdat();

        // After 24h, both small liquidations flush cleanly into ONE single sWR NFT
        // (Pin live STRCon price across the synthetic 24h warp so post-close CI runs don't hit API staleness)
        uint256 livePrice = ISTRConOracle(STRCON_ORACLE).getPrice();
        VM.warp(block.timestamp + 24 hours);
        VM.mockCall(STRCON_ORACLE, abi.encodeCall(ISTRConOracle.getPrice, ()), abi.encode(livePrice));
        (uint256 batchedId, uint256 batchedUsdat) = backstop.queueSpotSusdat();
        VM.clearMockedCalls();
        require(batchedId != 0 && batchedUsdat > 200e6, "batched spot queue failed");
        require(backstop.activeNftCount() == 1 && backstop.trackedSpotSusdat() == 0, "batch tracking mismatch");
    }

    // ============ Exploit Regression #13 (H-6 & M-1): 1-Wei sUSDat Donation, 1-Wei PT Trap, Cancelled NFT & USDat Depeg ============

    function testSusdatDonationPtDustRemainderCancelledNftAndUsdatDepegGuards() external {
        uint256 lpShares = _seedBackstopVault(2_000_000e6);

        // 1. Donate 1 wei of sUSDat directly to liquid vault + simulate weekend STRConPriceOracle freeze
        //    Vault MUST NOT brick grossAssets() / deposit() / redeem() because trackedSpotSusdat == 0!
        VM.startPrank(SY_SUSDAT_DONOR);
        IERC20(SUSDAT).transfer(address(backstop), 1);
        VM.stopPrank();

        VM.mockCall(STRCON_ORACLE, abi.encodeCall(ISTRConOracle.getPrice, ()), bytes("")); // invalid return -> revert
        require(backstop.grossAssets() >= 2_000_000e6 - 10, "1-wei sUSDat donation bricked grossAssets()");
        uint256 extraShares = _seedBackstopVaultFor(JIT_ATTACKER, 10_000e6);
        require(extraShares > 0, "1-wei sUSDat donation bricked deposit()");
        VM.clearMockedCalls();
        require(lpShares > 0, "lp shares missing");

        // 2. 1-wei PT remainder trap on settleHeldPt MUST revert PartialQueueChunkBelowMinimum
        uint128 ptShares = _createLiquidatablePosition(MARKET_PT_SUSDAT_USDC, 770_105e6);
        VM.startPrank(KEEPER);
        backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_PT_SUSDAT_USDC,
                borrower: BORROWER,
                pendleMarket: PENDLE_SUSDAT_MKT,
                seizedAssets: 0,
                repaidShares: ptShares,
                maxUsdcToDeploy: 775_000e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 12_000e6,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: true
            })
        );
        VM.stopPrank();

        uint256 heldPtBal = IERC20(PT_SUSDAT).balanceOf(address(backstop));
        VM.expectPartialRevert(SaturnBackstopVault.PartialQueueChunkBelowMinimum.selector);
        backstop.settleHeldPt(PENDLE_SUSDAT_MKT, heldPtBal - 1, 0);

        // 3. Cancelled NFT NAV continuity & pruning: queue a whale NFT (>= $125k immediate threshold), simulate
        //    operator cancellation returning sUSDat shares to vault, verify 0-wei NAV drop BEFORE & 0-wei jump AFTER!
        uint128 usdtShares = _createLiquidatablePositionFor(address(0xBEEF99), MARKET_SUSDAT_USDT, 150_000e6);
        VM.startPrank(KEEPER);
        (,,,, uint256 tid) = backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_SUSDAT_USDT,
                borrower: address(0xBEEF99),
                pendleMarket: address(0),
                seizedAssets: 0,
                repaidShares: usdtShares,
                maxUsdcToDeploy: 155_000e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 3_000e6,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: false
            })
        );
        VM.stopPrank();
        require(backstop.activeNftCount() == 1, "expected 1 active NFT");

        (uint256 cancelledShares,,,,) = IWithdrawalQueue(WITHDRAWAL_QUEUE).requests(tid);
        uint256 grossBeforeCancel = backstop.grossAssets();

        // Simulate operator cancel: WithdrawalQueue returns sUSDat shares to vault and marks request Cancelled
        VM.startPrank(SY_SUSDAT_DONOR);
        IERC20(SUSDAT).transfer(address(backstop), cancelledShares);
        VM.stopPrank();
        VM.mockCall(
            WITHDRAWAL_QUEUE,
            abi.encodeCall(IWithdrawalQueue.requests, (tid)),
            abi.encode(cancelledShares, uint256(0), block.timestamp, uint256(0), IWithdrawalQueue.RequestStatus.Cancelled)
        );
        // Zero transient NAV drop BEFORE pruneInactiveNft() is called
        require(backstop.grossAssets() == grossBeforeCancel, "Cancelled NFT caused transient NAV drop before prune");
        backstop.pruneInactiveNft(tid);
        require(backstop.activeNftCount() == 0, "Cancelled NFT was not pruned");
        // Zero unvested NAV jump AFTER pruneInactiveNft() transfers shares into trackedSpotSusdat
        require(backstop.grossAssets() == grossBeforeCancel, "pruneInactiveNft caused NAV jump");
        require(backstop.trackedSpotSusdat() == cancelledShares, "returned sUSDat not credited to trackedSpotSusdat");
        VM.clearMockedCalls();

        // 3b. Partial dust PT-USDat drip (< $5k) MUST revert PartialQueueChunkBelowMinimum (blocks timer-reset griefing)
        uint128 ptUsdShares = _createLiquidatablePositionFor(address(0xBEEF88), MARKET_PT_USDAT_USDC, 25_000e6);
        VM.startPrank(KEEPER);
        backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_PT_USDAT_USDC,
                borrower: address(0xBEEF88),
                pendleMarket: PENDLE_USDAT_MKT,
                seizedAssets: 0,
                repaidShares: ptUsdShares,
                maxUsdcToDeploy: 26_000e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 300e6,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: true
            })
        );
        VM.stopPrank();
        VM.expectPartialRevert(SaturnBackstopVault.PartialQueueChunkBelowMinimum.selector);
        backstop.settleHeldPt(PENDLE_USDAT_MKT, 100e6, 0);

        // 4. USDat Curve depeg circuit-breaker: if USDat trades at $0.98 on Curve, buyQueuedNft MUST revert!
        VM.startPrank(SY_SUSDAT_DONOR);
        IERC20(SUSDAT).transfer(QUEUE_SELLER, 10_000e18);
        VM.stopPrank();
        VM.startPrank(QUEUE_SELLER);
        uint256 depegNft = IStakedUSDatVault(SUSDAT).requestRedeem(10_000e18, 0);
        (bool ok,) =
            WITHDRAWAL_QUEUE.call(abi.encodeWithSignature("approve(address,uint256)", address(backstop), depegNft));
        require(ok, "approve failed");
        VM.mockCall(
            CURVE_USDAT_USDC,
            abi.encodeWithSignature("get_dy(int128,int128,uint256)", int128(1), int128(0), uint256(1_000e6)),
            abi.encode(uint256(980e6))
        );
        VM.expectPartialRevert(SaturnBackstopVault.InsufficientOutput.selector);
        backstop.buyQueuedNft(depegNft, 0);
        VM.stopPrank();
        VM.clearMockedCalls();
    }

    // ============ Exploit Regression #14 (H-1 & H-2): Idle 1h Wallet-Hop & Flash-Loan EMA Bypass Blocked ============

    function testIdleOneHourWalletHopBlockedAndCurveEmaCircuitBreakerHolds() external {
        _seedBackstopVault(1_000_000e6);
        uint256 attackerShares = _seedBackstopVaultFor(JIT_ATTACKER, 10_000_000e6);
        require(backstop.utilizationBps() == 0, "expected 0% utilization");

        // 1. Even when vault is 100% idle (utilizationBps() == 0), transferring shares after 1h MUST revert DepositLocked
        VM.warp(block.timestamp + 1 hours + 1);
        VM.startPrank(JIT_ATTACKER);
        VM.expectPartialRevert(SaturnBackstopVault.DepositLocked.selector);
        backstop.transfer(KEEPER, attackerShares);
        VM.stopPrank();

        // 2. Curve EMA price_oracle(0) < $0.997 blocks buyQueuedNft even if attacker flash-pumps spot get_dy >= $1.00
        VM.startPrank(SY_SUSDAT_DONOR);
        IERC20(SUSDAT).transfer(QUEUE_SELLER, 10_000e18);
        VM.stopPrank();
        VM.startPrank(QUEUE_SELLER);
        uint256 nftId = IStakedUSDatVault(SUSDAT).requestRedeem(10_000e18, 0);
        (bool ok,) =
            WITHDRAWAL_QUEUE.call(abi.encodeWithSignature("approve(address,uint256)", address(backstop), nftId));
        require(ok, "approve failed");

        VM.mockCall(
            CURVE_USDAT_USDC,
            abi.encodeWithSignature("price_oracle(uint256)", uint256(0)),
            abi.encode(uint256(0.99e18))
        );
        VM.mockCall(
            CURVE_USDAT_USDC,
            abi.encodeWithSignature("get_dy(int128,int128,uint256)", int128(1), int128(0), uint256(1_000e6)),
            abi.encode(uint256(1_000e6))
        );
        VM.expectPartialRevert(SaturnBackstopVault.InsufficientOutput.selector);
        backstop.buyQueuedNft(nftId, 0);
        VM.stopPrank();
        VM.clearMockedCalls();
    }

    // ============ Exploit Regression #15 (H-3): $6k Whale Slicing Batches Into Spot & Rate-Limits Queue Flushes ============

    function testWhaleSlicingBatchesIntoSpotAndRateLimitsQueueFlushes() external {
        _seedBackstopVault(2_000_000e6);
        // Create 4 distressed $6.5k+ whales (each < $125k immediate threshold) -> slicing/small whales batch into spot
        address[4] memory borrowers = [address(0x511C01), address(0x511C02), address(0x511C03), address(0x511C04)];
        uint128[4] memory bShares;
        for (uint256 i; i < 4; ++i) {
            bShares[i] = _createLiquidatablePositionFor(borrowers[i], MARKET_SUSDAT_USDT, 6_500e6);
        }

        // First 3 liquidations (~$6.5k each, < $125k immediate threshold) -> ZERO NFT slots consumed!
        VM.startPrank(KEEPER);
        for (uint256 i; i < 3; ++i) {
            (,,,, uint256 tid) = backstop.liquidateToBackstop(
                SaturnBackstopVault.BackstopLiquidationParams({
                    marketId: MARKET_SUSDAT_USDT,
                    borrower: borrowers[i],
                    pendleMarket: address(0),
                    seizedAssets: 0,
                    repaidShares: bShares[i],
                    maxUsdcToDeploy: 7_500e6,
                    minUnderlyingOut: 0,
                    minVaultProfitUsdc: 0,
                    keeperRewardUsdc: 0,
                    maxBlock: block.number,
                    keeper: address(0),
                    holdPtToMaturity: false
                })
            );
            require(tid == 0, "sliced <$100k liquidation consumed an NFT slot");
        }
        VM.stopPrank();
        require(backstop.activeNftCount() == 0 && backstop.trackedSpotSusdat() >= 19_000e18, "slices did not batch");

        // First flush succeeds and batches all 3 slices into ONE single NFT
        (uint256 firstId,) = backstop.queueSpotSusdat();
        require(firstId != 0 && backstop.activeNftCount() == 1, "first batched flush failed");

        // 4th $6.5k liquidation cannot immediately mint a second NFT (6h SPOT_QUEUE_COOLDOWN enforced)
        VM.startPrank(KEEPER);
        backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_SUSDAT_USDT,
                borrower: borrowers[3],
                pendleMarket: address(0),
                seizedAssets: 0,
                repaidShares: bShares[3],
                maxUsdcToDeploy: 7_500e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 0,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: false
            })
        );
        VM.stopPrank();
        VM.expectRevert(SaturnBackstopVault.SpotQueueNotReady.selector);
        backstop.queueSpotSusdat();
    }

    // ============ Exploit Regression #16 (H-4, M-2 & M-3): PT-USDat Oracle Floor, Reused USDT & PT-sUSDat Deposit Uplift ============

    function testPtUsdatOracleFloorReusedUsdtAccountingAndPtSusdatDepositUplift() external {
        _seedBackstopVault(2_000_000e6);

        // 1. H-4: Pre-maturity PT-USDat liquidation with holdPtToMaturity == false enforces Morpho oracle floor
        //    (Live $100k PT-USDat Pendle AMM swap incurs price impact below Morpho's 900s TWAP oracle -> reverts!)
        uint128 ptUsdShares = _createLiquidatablePositionFor(address(0xBEEF71), MARKET_PT_USDAT_USDC, 100_000e6);
        VM.startPrank(KEEPER);
        VM.expectPartialRevert(SaturnBackstopVault.InsufficientOutput.selector);
        backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_PT_USDAT_USDC,
                borrower: address(0xBEEF71),
                pendleMarket: PENDLE_USDAT_MKT,
                seizedAssets: 0,
                repaidShares: ptUsdShares,
                maxUsdcToDeploy: 105_000e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 0,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: false
            })
        );
        VM.stopPrank();

        // 2. M-2: Reused vault USDT balance MUST be counted in usdcDeployed so keeper cannot steal 20% of principal
        VM.startPrank(AAVE_USDT_POOL);
        _safeTransfer(USDT, address(backstop), 60_000e6);
        VM.stopPrank();
        uint128 usdtShares = _createLiquidatablePositionFor(address(0xBEEF72), MARKET_SUSDAT_USDT, 50_000e6);
        VM.startPrank(KEEPER);
        VM.expectPartialRevert(SaturnBackstopVault.KeeperRewardTooHigh.selector);
        backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_SUSDAT_USDT,
                borrower: address(0xBEEF72),
                pendleMarket: address(0),
                seizedAssets: 0,
                repaidShares: usdtShares,
                maxUsdcToDeploy: 60_000e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 0,
                keeperRewardUsdc: 1_000e6,
                maxBlock: block.number,
                keeper: KEEPER,
                holdPtToMaturity: false
            })
        );
        VM.stopPrank();

        // 3. M-3: Held PT-sUSDat marks at Pendle 900s TWAP inside previewDeposit() so whales cannot dilute -5.5% haircut
        uint128 ptSusShares = _createLiquidatablePosition(MARKET_PT_SUSDAT_USDC, 770_105e6);
        VM.startPrank(KEEPER);
        backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_PT_SUSDAT_USDC,
                borrower: BORROWER,
                pendleMarket: PENDLE_SUSDAT_MKT,
                seizedAssets: 0,
                repaidShares: ptSusShares,
                maxUsdcToDeploy: 775_000e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 12_000e6,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: true
            })
        );
        VM.stopPrank();

        uint256 rawGrossShares =
            (1_000_000e6 * (backstop.totalSupply() + 1e6)) / (backstop.grossAssets() + 1e6);
        uint256 actualDepositShares = backstop.previewDeposit(1_000_000e6);
        require(actualDepositShares < rawGrossShares - 10_000e6, "previewDeposit did not price in PT-sUSDat TWAP uplift");
    }

    // ============ Exploit Regression #17 (M-1, L-1 & L-3): <10 sUSDat Dust Weekend Safe, MaxUint PT Sweep & Aave Cap Fallback ============

    function testSub10ShareDustWeekendSafeMaxUintPtSweepAndAaveCapFallback() external {
        _seedBackstopVault(2_000_000e6);

        // 1. M-1: Full $2 self-liquidation (< 10 sUSDat dust) MUST NOT brick weekend oracle freeze
        uint128 dustShares = _createLiquidatablePositionFor(address(0xBEEF73), MARKET_SUSDAT_USDC, 2e6);
        VM.startPrank(KEEPER);
        backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_SUSDAT_USDC,
                borrower: address(0xBEEF73),
                pendleMarket: address(0),
                seizedAssets: 0,
                repaidShares: dustShares,
                maxUsdcToDeploy: 5e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 0,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: false
            })
        );
        VM.stopPrank();
        require(backstop.trackedSpotSusdat() > 0 && backstop.trackedSpotSusdat() < 10e18, "expected <10 sUSDat dust");

        VM.mockCall(STRCON_ORACLE, abi.encodeCall(ISTRConOracle.getPrice, ()), bytes(""));
        require(backstop.grossAssets() >= 1_999_990e6, "sub-10 sUSDat dust bricked weekend grossAssets()");
        uint256 depShares = _seedBackstopVaultFor(JIT_ATTACKER, 5_000e6);
        require(depShares > 0, "sub-10 sUSDat dust bricked weekend deposit()");
        VM.clearMockedCalls();

        // 2. L-1: 1-wei PT donation cannot front-run settleHeldPt(..., type(uint256).max, 0)
        uint128 ptShares = _createLiquidatablePositionFor(address(0xBEEF74), MARKET_PT_USDAT_USDC, 25_000e6);
        VM.startPrank(KEEPER);
        backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_PT_USDAT_USDC,
                borrower: address(0xBEEF74),
                pendleMarket: PENDLE_USDAT_MKT,
                seizedAssets: 0,
                repaidShares: ptShares,
                maxUsdcToDeploy: 26_000e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 300e6,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: true
            })
        );
        VM.stopPrank();
        // Front-run with 1 wei of PT-USDat before post-maturity full sweep
        VM.startPrank(MORPHO);
        IERC20(PT_USDAT).transfer(address(backstop), 1);
        VM.stopPrank();
        VM.warp(1_799_884_800 + 3600);
        (uint256 usdatOut,) = backstop.settleHeldPt(PENDLE_USDAT_MKT, type(uint256).max, 0);
        require(usdatOut > 25_000e6 && backstop.activePtCount() == 0, "max-uint PT full sweep failed");

        // 3. L-3: If Aave v3 supply cap reverts, fillUsdatForUsdc() MUST still succeed keeping USDC safely idle
        VM.mockCallRevert(
            AAVE_V3_POOL,
            abi.encodeWithSignature("supply(address,uint256,address,uint16)"),
            abi.encodeWithSignature("Error(string)", "SUPPLY_CAP_EXCEEDED")
        );
        VM.startPrank(AAVE_USDC_POOL);
        _safeTransfer(USDC, MM_FILLER, usdatOut);
        VM.stopPrank();
        VM.startPrank(MM_FILLER);
        IERC20(USDC).approve(address(backstop), usdatOut);
        uint256 filledUsdc = backstop.fillUsdatForUsdc(usdatOut);
        VM.stopPrank();
        require(filledUsdc > 25_000e6 && IERC20(USDC).balanceOf(address(backstop)) >= filledUsdc, "Aave cap fallback failed");
        VM.clearMockedCalls();
    }

    // ============ Exploit Regression #18 (CRIT-1): Non-Canonical Pendle Markets Rejected & Same-PT Deduplicated ============

    function testNonCanonicalPendleMarketRejectedAndPtKeyedUniquely() external {
        _seedBackstopVault(2_000_000e6);

        // 1. Passing a non-canonical or mismatched Pendle market MUST revert InvalidPendleMarket
        address fakePendleMkt = address(0xDEAD1234);
        VM.expectPartialRevert(SaturnBackstopVault.InvalidPendleMarket.selector);
        backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_PT_USDAT_USDC,
                borrower: BORROWER,
                pendleMarket: fakePendleMkt,
                seizedAssets: 100e6,
                repaidShares: 0,
                maxUsdcToDeploy: 200e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 0,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: true
            })
        );
        VM.expectPartialRevert(SaturnBackstopVault.InvalidPendleMarket.selector);
        backstop.settleHeldPt(fakePendleMkt, 100e6, 0);

        // 2. Holding PT-USDat seized across BOTH MARKET_PT_USDAT_USDC and MARKET_PT_USDAT_USDT keeps activePtCount == 1
        //    (zero double-counting in grossAssets()) and cleans up cleanly on full sweep!
        uint128 s1 = _createLiquidatablePositionFor(address(0xC101), MARKET_PT_USDAT_USDC, 25_000e6);
        uint128 s2 = _createLiquidatablePositionFor(address(0xC102), MARKET_PT_USDAT_USDT, 25_000e6);
        VM.startPrank(KEEPER);
        backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_PT_USDAT_USDC,
                borrower: address(0xC101),
                pendleMarket: PENDLE_USDAT_MKT,
                seizedAssets: 0,
                repaidShares: s1,
                maxUsdcToDeploy: 26_000e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 200e6,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: true
            })
        );
        backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_PT_USDAT_USDT,
                borrower: address(0xC102),
                pendleMarket: PENDLE_USDAT_MKT,
                seizedAssets: 0,
                repaidShares: s2,
                maxUsdcToDeploy: 26_000e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 200e6,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: true
            })
        );
        VM.stopPrank();
        require(backstop.activePtCount() == 1, "PT_USDAT duplicated across two Morpho markets");
        uint256 grossWithPt = backstop.grossAssets();
        require(grossWithPt < 2_010_000e6, "PT_USDAT double-counted in grossAssets()");

        // 3. Direct PT-USDat donation while actively tracked causes 0-wei NAV inflation (trackedBal ignores donations),
        //    and Curve USDat EMA depeg scales held PT-USDat NAV down proportionally!
        VM.startPrank(MORPHO);
        IERC20(PT_USDAT).transfer(address(backstop), 500_000e6);
        VM.stopPrank();
        require(backstop.grossAssets() == grossWithPt, "unsolicited PT-USDat donation inflated grossAssets()");

        VM.mockCall(
            CURVE_USDAT_USDC,
            abi.encodeWithSignature("price_oracle(uint256)", uint256(0)),
            abi.encode(uint256(0.8e18))
        );
        require(backstop.grossAssets() < grossWithPt - 9_000e6, "held PT-USDat NAV did not discount on USDat depeg");
        VM.clearMockedCalls();
    }

    // ============ Exploit Regression #19 (HIGH-1, LOW-1 & LOW-5): USDat/USDT Donations Ignored, Liquidation Depeg Breaker, Aave Deposit Fallback & MaxUint Spec ============

    function testDepeggedUsdatUsdtDonationsIgnoredAndLiquidationDepegBreakerAndMaxUintRejected() external {
        _seedBackstopVault(2_000_000e6);
        uint256 grossBefore = backstop.grossAssets();

        // 1. HIGH-1a: Unsolicited $1M USDat + $50k USDT direct transfers cause 0-wei NAV inflation & cannot be unwound
        VM.startPrank(SY_USDAT_DONOR);
        IERC20(USDAT).transfer(address(backstop), 1_000_000e6);
        VM.stopPrank();
        VM.startPrank(AAVE_USDT_POOL);
        _safeTransfer(USDT, address(backstop), 50_000e6);
        VM.stopPrank();

        require(backstop.grossAssets() == grossBefore, "unsolicited USDat/USDT donation inflated grossAssets()");
        VM.expectRevert(SaturnBackstopVault.InsufficientBalance.selector);
        backstop.fillUsdatForUsdc(1_000e6);

        // 2. HIGH-1b: Structural USDat depeg (EMA < $0.985) halts liquidateToBackstop()
        VM.mockCall(
            CURVE_USDAT_USDC,
            abi.encodeWithSignature("price_oracle(uint256)", uint256(0)),
            abi.encode(uint256(0.97e18))
        );
        VM.expectPartialRevert(SaturnBackstopVault.InsufficientOutput.selector);
        backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_PT_USDAT_USDC,
                borrower: BORROWER,
                pendleMarket: PENDLE_USDAT_MKT,
                seizedAssets: 100e6,
                repaidShares: 0,
                maxUsdcToDeploy: 200e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 0,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: true
            })
        );
        VM.clearMockedCalls();

        // 3. LOW-1: deposit() degrades gracefully to idle USDC when Aave v3 supply cap reverts
        VM.mockCallRevert(
            AAVE_V3_POOL,
            abi.encodeWithSignature("supply(address,uint256,address,uint16)"),
            abi.encodeWithSignature("Error(string)", "SUPPLY_CAP_EXCEEDED")
        );
        uint256 capShares = _seedBackstopVaultFor(JIT_ATTACKER, 10_000e6);
        require(capShares > 0 && IERC20(USDC).balanceOf(address(backstop)) >= 10_000e6, "deposit Aave fallback failed");
        VM.clearMockedCalls();

        // 4. LOW-5: Passing type(uint256).max for seizedAssets or repaidShares reverts InvalidAmountSpec
        VM.expectRevert(SaturnBackstopVault.InvalidAmountSpec.selector);
        backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_SUSDAT_USDC,
                borrower: BORROWER,
                pendleMarket: address(0),
                seizedAssets: type(uint256).max,
                repaidShares: 0,
                maxUsdcToDeploy: 100e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 0,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: false
            })
        );
    }

    // ============ Exploit Regression #20 (Round-4 H-1): Spot Depeg Lag & Scaled Liquidation Profitability ============

    function testLiquidationSpotDepegBreakerAndScaledProfitability() external {
        _seedBackstopVault(2_000_000e6);
        uint128 shares = _createLiquidatablePosition(MARKET_PT_USDAT_USDC, 100_000e6);

        // 1. Sudden Curve spot depeg ($0.96) while EMA lags at $1.00 MUST halt liquidateToBackstop immediately
        VM.mockCall(
            CURVE_USDAT_USDC,
            abi.encodeWithSignature("price_oracle(uint256)", uint256(0)),
            abi.encode(uint256(1e18))
        );
        VM.mockCall(
            CURVE_USDAT_USDC,
            abi.encodeWithSignature("get_dy(int128,int128,uint256)", int128(1), int128(0), uint256(1_000e6)),
            abi.encode(uint256(960e6))
        );
        VM.startPrank(KEEPER);
        VM.expectPartialRevert(SaturnBackstopVault.InsufficientOutput.selector);
        backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_PT_USDAT_USDC,
                borrower: BORROWER,
                pendleMarket: PENDLE_USDAT_MKT,
                seizedAssets: 0,
                repaidShares: shares,
                maxUsdcToDeploy: 105_000e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 0,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: true
            })
        );
        VM.stopPrank();

        // 2. Steady 0.985 depeg (passes >= 0.985 breaker): expectedValueUsdc is scaled by 0.985 so a 91.5% LLTV
        //    PT-USDat liquidation (~2.6% nominal LIF -> ~1.1% real USDC spread) cannot pay a fake-profit bounty
        //    or clear an overstated minVaultProfitUsdc!
        VM.mockCall(
            CURVE_USDAT_USDC,
            abi.encodeWithSignature("price_oracle(uint256)", uint256(0)),
            abi.encode(uint256(0.985e18))
        );
        VM.mockCall(
            CURVE_USDAT_USDC,
            abi.encodeWithSignature("get_dy(int128,int128,uint256)", int128(1), int128(0), uint256(1_000e6)),
            abi.encode(uint256(985e6))
        );
        VM.startPrank(KEEPER);
        VM.expectPartialRevert(SaturnBackstopVault.InsufficientVaultProfit.selector);
        backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_PT_USDAT_USDC,
                borrower: BORROWER,
                pendleMarket: PENDLE_USDAT_MKT,
                seizedAssets: 0,
                repaidShares: shares,
                maxUsdcToDeploy: 105_000e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 1_800e6, // would falsely pass unscaled (~2,600), MUST revert scaled (~1,078)
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: true
            })
        );
        VM.stopPrank();
        VM.clearMockedCalls();
    }

    // ============ Exploit Regression #21 (Round-4 H-2 & M-1): EMA-Consistent Unwind Vesting & Instant-Exit Pricing ============

    function testEmaConsistentUnwindVestingAndInstantExitPricing() external {
        _seedBackstopVault(2_000_000e6);

        // Prepare a Processed sWR NFT (~$20k USDat)
        VM.startPrank(SY_SUSDAT_DONOR);
        IERC20(SUSDAT).transfer(QUEUE_SELLER, 20_000e18);
        VM.stopPrank();
        VM.startPrank(QUEUE_SELLER);
        uint256 tokenId = IStakedUSDatVault(SUSDAT).requestRedeem(20_000e18, 0);
        VM.stopPrank();
        _processQueueTokenOnFork(tokenId);

        // 1. M-1: At ema == spot == $0.997, buyQueuedNft() scales payout & gain by 0.997 -> zero totalAssets() drop!
        VM.mockCall(
            CURVE_USDAT_USDC,
            abi.encodeWithSignature("price_oracle(uint256)", uint256(0)),
            abi.encode(uint256(0.997e18))
        );
        VM.mockCall(
            CURVE_USDAT_USDC,
            abi.encodeWithSignature("get_dy(int128,int128,uint256)", int128(1), int128(0), uint256(1_000e6)),
            abi.encode(uint256(997e6))
        );
        uint256 totalBeforeBuy = backstop.totalAssets();
        VM.startPrank(QUEUE_SELLER);
        (bool ok,) =
            WITHDRAWAL_QUEUE.call(abi.encodeWithSignature("approve(address,uint256)", address(backstop), tokenId));
        require(ok, "approve failed");
        (uint256 usdcPaid,) = backstop.buyQueuedNft(tokenId, 0);
        VM.stopPrank();
        require(usdcPaid > 0, "buyQueuedNft failed at 0.997");
        require(backstop.totalAssets() + 2 >= totalBeforeBuy, "M-1: totalAssets dropped on 0.997 buyQueuedNft");

        // 2. H-1 & H-2: During an EMA dip ($0.95), a flash-loan pushing Curve spot to $1.00 MUST NOT distort
        //    previewDeposit() (zero EOA deposit sandwich!), AND filling trackedUsdat at 99.95c vests the +4.95%
        //    EMA-recovery step-up over 24h (0-wei instant jump in totalAssets()).
        VM.mockCall(
            CURVE_USDAT_USDC,
            abi.encodeWithSignature("price_oracle(uint256)", uint256(0)),
            abi.encode(uint256(0.95e18))
        );
        VM.mockCall(
            CURVE_USDAT_USDC,
            abi.encodeWithSignature("get_dy(int128,int128,uint256)", int128(1), int128(0), uint256(1_000e6)),
            abi.encode(uint256(950e6))
        );
        uint256 sharesBeforeSpotPump = backstop.previewDeposit(1_000_000e6);
        VM.mockCall(
            CURVE_USDAT_USDC,
            abi.encodeWithSignature("get_dy(int128,int128,uint256)", int128(1), int128(0), uint256(1_000e6)),
            abi.encode(uint256(1_000e6))
        );
        uint256 sharesAfterSpotPump = backstop.previewDeposit(1_000_000e6);
        require(sharesAfterSpotPump == sharesBeforeSpotPump, "H-1: flash-loan spot pump sandwiched previewDeposit()");

        uint256 totalBeforeFill = backstop.totalAssets();
        uint256 unvestedBeforeFill = backstop.unvestedProfit();
        uint256 fillAmt = 10_000e6;
        VM.startPrank(AAVE_USDC_POOL);
        _safeTransfer(USDC, MM_FILLER, fillAmt);
        VM.stopPrank();
        VM.startPrank(MM_FILLER);
        IERC20(USDC).approve(address(backstop), fillAmt);
        backstop.fillUsdatForUsdc(fillAmt);
        VM.stopPrank();

        require(backstop.unvestedProfit() > unvestedBeforeFill + 400e6, "H-2: unwind gain not vested");
        require(backstop.totalAssets() <= totalBeforeFill + 2, "H-2: unvested instant NAV step-up on fillUsdatForUsdc");
        VM.clearMockedCalls();
    }

    // ============ Exploit Regression #22 (Round-4 M-2 & L-1): Held-PT Weekend Dust Resilience & Canonical PT-USDat Oracle ============

    function testHeldPtWeekendDustResilienceAndCanonicalPtUsdatOracle() external {
        _seedBackstopVault(2_000_000e6);

        // 1. M-2a: Partial sub-15-PT holdPtToMaturity liquidation MUST revert PartialQueueChunkBelowMinimum
        uint128 whaleShares = _createLiquidatablePosition(MARKET_PT_SUSDAT_USDC, 50_000e6);
        require(whaleShares > 0, "missing whale position");
        VM.startPrank(KEEPER);
        VM.expectPartialRevert(SaturnBackstopVault.PartialQueueChunkBelowMinimum.selector);
        backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_PT_SUSDAT_USDC,
                borrower: BORROWER,
                pendleMarket: PENDLE_SUSDAT_MKT,
                seizedAssets: 1_000, // 0.001 PT partial dust
                repaidShares: 0,
                maxUsdcToDeploy: 10e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 0,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: true
            })
        );
        VM.stopPrank();

        // 2. M-2b: 1-shot tiny borrower (<15 PT-sUSDat) held into a weekend STRConPriceOracle freeze MUST NOT brick grossAssets/deposit
        address tinyPtBorrower = address(0xD0571);
        uint128 tinyShares = _createLiquidatablePositionFor(tinyPtBorrower, MARKET_PT_SUSDAT_USDC, 8e6);
        VM.startPrank(KEEPER);
        backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_PT_SUSDAT_USDC,
                borrower: tinyPtBorrower,
                pendleMarket: PENDLE_SUSDAT_MKT,
                seizedAssets: 0,
                repaidShares: tinyShares,
                maxUsdcToDeploy: 15e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 0,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: true
            })
        );
        VM.stopPrank();

        // Simulate weekend FeedDeviation() freeze on STRConPriceOracle -> grossAssets() & deposit() remain live!
        VM.mockCall(STRCON_ORACLE, abi.encodeCall(ISTRConOracle.getPrice, ()), bytes(""));
        uint256 weekendNav = backstop.grossAssets();
        require(weekendNav > 1_990_000e6, "M-2: sub-15-PT dust bricked weekend grossAssets()");
        uint256 weekendDep = _seedBackstopVaultFor(JIT_ATTACKER, 10_000e6);
        require(weekendDep > 0, "M-2: sub-15-PT dust bricked weekend deposit()");
        VM.clearMockedCalls();

        // 3. L-1: PT-USDat seized first from MARKET_PT_USDAT_USDT still uses canonical PT_USDAT_USDC_ORACLE
        address usdtPtBorrower = address(0xD0572);
        uint128 usdtPtShares = _createLiquidatablePositionFor(usdtPtBorrower, MARKET_PT_USDAT_USDT, 25_000e6);
        VM.startPrank(KEEPER);
        backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_PT_USDAT_USDT,
                borrower: usdtPtBorrower,
                pendleMarket: PENDLE_USDAT_MKT,
                seizedAssets: 0,
                repaidShares: usdtPtShares,
                maxUsdcToDeploy: 26_000e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 200e6,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: true
            })
        );
        VM.stopPrank();
        uint256 navBeforeUsdtDepeg = backstop.grossAssets();
        IMorphoFull.MarketParams memory usdtMp = IMorphoFull(MORPHO).idToMarketParams(MARKET_PT_USDAT_USDT);
        VM.mockCall(usdtMp.oracle, abi.encodeWithSignature("price()"), abi.encode(uint256(2e36)));
        require(backstop.grossAssets() == navBeforeUsdtDepeg, "L-1: USDT-market oracle drift affected PT-USDat NAV");
        VM.clearMockedCalls();
    }

    // ============ Exploit Regression #23 (Round-5 M-1, M-2 & L-1): Non-Starving Solver Timer, $0.30 Weekend DoS & Sole-LP maxRedeem ============

    function testNonStarvingSolverTimerAndSmallSelfLiqWeekendSafeAndSoleLpMaxRedeem() external {
        _seedBackstopVault(2_000_000e6);
        uint256 liveStrconPrice = ISTRConOracle(STRCON_ORACLE).getPrice();

        // 1. M-1: Second >=$5k USDat arrival at t+1h55m MUST NOT reset the 2h solver priority window
        VM.startPrank(SY_SUSDAT_DONOR);
        IERC20(SUSDAT).transfer(QUEUE_SELLER, 25_000e18);
        VM.stopPrank();
        VM.startPrank(QUEUE_SELLER);
        uint256 tid1 = IStakedUSDatVault(SUSDAT).requestRedeem(12_000e18, 0);
        uint256 tid2 = IStakedUSDatVault(SUSDAT).requestRedeem(12_000e18, 0);
        VM.stopPrank();
        _processQueueTokenOnFork(tid1);
        _processQueueTokenOnFork(tid2);

        VM.startPrank(QUEUE_SELLER);
        (bool ok1,) =
            WITHDRAWAL_QUEUE.call(abi.encodeWithSignature("approve(address,uint256)", address(backstop), tid1));
        require(ok1, "approve tid1 failed");
        backstop.buyQueuedNft(tid1, 0);
        VM.stopPrank();

        // Advance 1h55m and arrive a second $12k Processed NFT -> must NOT reset priority timer!
        VM.warp(block.timestamp + 115 minutes);
        VM.startPrank(QUEUE_SELLER);
        (bool ok2,) =
            WITHDRAWAL_QUEUE.call(abi.encodeWithSignature("approve(address,uint256)", address(backstop), tid2));
        require(ok2, "approve tid2 failed");
        backstop.buyQueuedNft(tid2, 0);
        VM.stopPrank();

        // Advance just 6 more minutes (2h01m since first arrival, only 6m since second) -> Curve unwind MUST be open!
        VM.warp(block.timestamp + 6 minutes);
        VM.mockCall(STRCON_ORACLE, abi.encodeCall(ISTRConOracle.getPrice, ()), abi.encode(liveStrconPrice));
        _mockFreshPyusd();
        uint256 curveOut = backstop.unwindUsdatViaCurve(5_000e6, 0);
        require(curveOut > 4_990e6, "M-1: second USDat arrival starved unwindUsdatViaCurve()");

        // 2. M-2: Full self-liquidation of 11 sUSDat (~$11) + 16 PT-sUSDat (~$14) (<5 bps of $2M vault)
        //    MUST NOT brick weekend grossAssets() / deposit() / withdraw() during FeedDeviation() freeze!
        address dust1 = address(0xD5001);
        address dust2 = address(0xD5002);
        uint128 sSus = _createLiquidatablePositionFor(dust1, MARKET_SUSDAT_USDC, 11e6);
        uint128 sPt = _createLiquidatablePositionFor(dust2, MARKET_PT_SUSDAT_USDC, 15e6);
        VM.startPrank(KEEPER);
        backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_SUSDAT_USDC,
                borrower: dust1,
                pendleMarket: address(0),
                seizedAssets: 0,
                repaidShares: sSus,
                maxUsdcToDeploy: 20e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 0,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: false
            })
        );
        backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_PT_SUSDAT_USDC,
                borrower: dust2,
                pendleMarket: PENDLE_SUSDAT_MKT,
                seizedAssets: 0,
                repaidShares: sPt,
                maxUsdcToDeploy: 25e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 0,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: true
            })
        );
        VM.stopPrank();

        VM.mockCall(STRCON_ORACLE, abi.encodeCall(ISTRConOracle.getPrice, ()), bytes(""));
        uint256 navWeekend = backstop.grossAssets();
        require(navWeekend > 1_990_000e6, "M-2: 11 sUSDat / 16 PT-sUSDat self-liq bricked weekend grossAssets()");
        // Round-6 H-1: While withdrawals/grossAssets stay 100% live up to 5 bps, deposits MUST fail closed when
        // combinedStrc >= minFloor ($15) fell back to $0 during a weekend freeze (blocks Monday-open deposit/redeem arb!)
        VM.expectPartialRevert(SaturnBackstopVault.InsufficientOutput.selector);
        backstop.previewDeposit(10_000e6);
        // Seasoned LP_1 can STILL withdraw liquid USDC cleanly during the weekend freeze!
        VM.warp(block.timestamp + 2 hours);
        VM.startPrank(LP_1);
        uint256 weekendWithdrawn = backstop.withdraw(10_000e6, LP_1, LP_1);
        VM.stopPrank();
        require(weekendWithdrawn > 0, "M-2: small self-liq bricked weekend withdraw()");
        VM.clearMockedCalls();

        // 3. L-1: Sole seasoned LP calling redeem(maxRedeem(LP)) when liquidUsdc() < grossAssets() MUST succeed!
        //    Reuse initial live STRCON price across the synthetic +25h warp (avoids weekend/24h API feed StalePrice() revert)
        VM.warp(block.timestamp + 25 hours);
        VM.mockCall(STRCON_ORACLE, abi.encodeCall(ISTRConOracle.getPrice, ()), abi.encode(liveStrconPrice));
        _mockFreshPyusd();
        // Add a small fresh Processed NFT so unvestedProfit() > 0 while liquidUsdc() < grossAssets()
        VM.startPrank(SY_SUSDAT_DONOR);
        IERC20(SUSDAT).transfer(QUEUE_SELLER, 10_000e18);
        VM.stopPrank();
        VM.startPrank(QUEUE_SELLER);
        uint256 tid3 = IStakedUSDatVault(SUSDAT).requestRedeem(10_000e18, 0);
        VM.stopPrank();
        _processQueueTokenOnFork(tid3);
        VM.startPrank(QUEUE_SELLER);
        (bool ok3,) =
            WITHDRAWAL_QUEUE.call(abi.encodeWithSignature("approve(address,uint256)", address(backstop), tid3));
        require(ok3, "approve tid3 failed");
        backstop.buyQueuedNft(tid3, 0);
        VM.stopPrank();

        require(backstop.balanceOf(LP_1) == backstop.totalSupply(), "LP_1 not sole LP");
        require(backstop.liquidUsdc() < backstop.grossAssets(), "expected partial illiquidity");
        uint256 mr = backstop.maxRedeem(LP_1);
        require(mr > 0, "expected positive maxRedeem");
        VM.startPrank(LP_1);
        uint256 redeemed = backstop.redeem(mr, LP_1, LP_1);
        VM.stopPrank();
        require(redeemed > 1_900_000e6, "L-1: sole seasoned LP redeem(maxRedeem) failed");
        VM.clearMockedCalls();
    }

    // ============ Exploit Regression #24 (Round-6 M-1 & M-2): 25% Requested NFT Cap & Atomic Same-Tx Reserve Bypass Blocked ============

    function testRequestedNft25PctCapAndAtomicSameTxReserveBypassBlocked() external {
        _seedBackstopVault(1_000_000e6);

        // 1. M-1: Unprocessed Requested sWR NFT pushing util to ~35% (>25% cap) MUST revert UtilizationLimitExceeded,
        //    while the exact same NFT once Processed (zero STRC price risk) clears cleanly under the 50% cap!
        VM.startPrank(SY_SUSDAT_DONOR);
        IERC20(SUSDAT).transfer(QUEUE_SELLER, 350_000e18);
        VM.stopPrank();
        VM.startPrank(QUEUE_SELLER);
        uint256 reqId = IStakedUSDatVault(SUSDAT).requestRedeem(350_000e18, 0);
        (bool okReq,) =
            WITHDRAWAL_QUEUE.call(abi.encodeWithSignature("approve(address,uint256)", address(backstop), reqId));
        require(okReq, "approve reqId failed");
        VM.expectPartialRevert(SaturnBackstopVault.UtilizationLimitExceeded.selector);
        backstop.buyQueuedNft(reqId, 0);
        VM.stopPrank();

        // 2. M-2: A 24h-seasoned whale LP cannot atomically sell an sWR NFT and immediately redeem all seasoned
        //    liquidity in the same tx to leave honest LPs >50% illiquid (blocked via transient instantExitThisTx!)
        uint256 whaleShares = _seedBackstopVaultFor(JIT_ATTACKER, 5_000_000e6);
        uint256 liveStrcon = ISTRConOracle(STRCON_ORACLE).getPrice();
        uint256 t0 = block.timestamp;
        VM.warp(t0 + 25 hours);
        VM.mockCall(STRCON_ORACLE, abi.encodeCall(ISTRConOracle.getPrice, ()), abi.encode(liveStrcon));
        _mockFreshPyusd();

        // Now vault TVL is $6M; selling $1M Requested NFT is ~16.7% util (<25% cap) -> succeeds
        VM.startPrank(SY_SUSDAT_DONOR);
        IERC20(SUSDAT).transfer(JIT_ATTACKER, 1_000_000e18);
        VM.stopPrank();
        VM.startPrank(JIT_ATTACKER);
        uint256 whaleNft = IStakedUSDatVault(SUSDAT).requestRedeem(1_000_000e18, 0);
        (bool okWhale,) =
            WITHDRAWAL_QUEUE.call(abi.encodeWithSignature("approve(address,uint256)", address(backstop), whaleNft));
        require(okWhale, "approve whaleNft failed");
        backstop.buyQueuedNft(whaleNft, 0);

        // Redeem 95% of whaleShares (~$4.75M) so the claim stays below liquidUsdc() even past $1.25 sUSDat NAV
        // while still pushing honest LPs >80% illiquid, cleanly asserting UtilizationLimitExceeded across all 5 checks.
        uint256 whaleDrainShares = (whaleShares * 95) / 100;

        // Immediately trying to redeem seasoned ~$4.75M in the SAME tx (would push honest $1M LPs >80% util) MUST revert!
        VM.expectPartialRevert(SaturnBackstopVault.UtilizationLimitExceeded.selector);
        backstop.redeem(whaleDrainShares, JIT_ATTACKER, JIT_ATTACKER);

        // Round-7 M-1: Advancing 1 block (12 seconds) OR 2 hours MUST STILL block the full-drain bypass!
        VM.roll(block.number + 1);
        VM.warp(block.timestamp + 12);
        VM.expectPartialRevert(SaturnBackstopVault.UtilizationLimitExceeded.selector);
        backstop.redeem(whaleDrainShares, JIT_ATTACKER, JIT_ATTACKER);

        VM.warp(block.timestamp + 2 hours);
        VM.expectPartialRevert(SaturnBackstopVault.UtilizationLimitExceeded.selector);
        backstop.redeem(whaleDrainShares, JIT_ATTACKER, JIT_ATTACKER);

        // Round-8 M-4 / Round-9 M-2 / Round-10 H-2: Even after 48 hours (>24h vesting) while the Requested NFT is STILL unsettled,
        // the live mark-to-market Requested reserve guard MUST remain active (`instantExitRequestedShares > 0`)!
        VM.warp(block.timestamp + 48 hours);
        require(backstop.instantExitRequestedShares() == 1_000_000e18, "expected instantExitRequestedShares tracked");
        VM.expectPartialRevert(SaturnBackstopVault.UtilizationLimitExceeded.selector);
        backstop.redeem(whaleDrainShares, JIT_ATTACKER, JIT_ATTACKER);

        // Honest withdrawal that preserves the 35% Requested reserve floor still succeeds while the Requested NFT settles
        uint256 maxAllowed = backstop.maxRedeem(JIT_ATTACKER);
        require(maxAllowed > 0 && maxAllowed < whaleShares, "expected partial reserve-safe maxRedeem");
        VM.stopPrank();

        // Once Saturn processes the Requested NFT, BEFORE claimProcessedNft() is called, the reserve floor MUST
        // transition seamlessly from Requested (35%) into Total (65%) with ZERO gap (whale still cannot drain ~$4.9M)!
        _processQueueTokenOnFork(whaleNft);
        VM.startPrank(JIT_ATTACKER);
        VM.expectPartialRevert(SaturnBackstopVault.UtilizationLimitExceeded.selector);
        backstop.redeem(whaleDrainShares, JIT_ATTACKER, JIT_ATTACKER);
        VM.stopPrank();

        // After claimProcessedNft() settles it, principal migrates cleanly from instantExitRequestedShares -> instantExitUsdat
        uint256 claimed = backstop.claimProcessedNft(whaleNft);
        require(backstop.instantExitRequestedShares() == 0, "expected instantExitRequestedShares == 0 after claim");
        require(backstop.instantExitUsdat() == claimed, "expected principal migrated to instantExitUsdat");
        VM.clearMockedCalls();
    }

    // ============ Exploit Regression #27 (Round-8 M-1, M-3, L-1, I-4): Processed NFT No-Freeze, Full Non-STRC Dust Cap & EMA Curve Floor ============

    function testProcessedNftNoFreezeAndFullNonStrcDustCapAndEmaCurveFloor() external {
        _seedBackstopVault(2_000_000e6);

        // 1. Vault deploys $900k into held PT-USDat (45% util, STRC-independent) + acquires ~$700 spot sUSDat (3.5 bps of $2M)
        address ptWhale = address(0xB8001);
        uint128 ptSh = _createLiquidatablePositionFor(ptWhale, MARKET_PT_USDAT_USDC, 900_000e6);
        address susTiny = address(0xB8002);
        uint128 susSh = _createLiquidatablePositionFor(susTiny, MARKET_SUSDAT_USDC, 700e6);
        VM.startPrank(KEEPER);
        backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_PT_USDAT_USDC,
                borrower: ptWhale,
                pendleMarket: PENDLE_USDAT_MKT,
                seizedAssets: 0,
                repaidShares: ptSh,
                maxUsdcToDeploy: 905_000e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 1_000e6,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: true
            })
        );
        backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_SUSDAT_USDC,
                borrower: susTiny,
                pendleMarket: address(0),
                seizedAssets: 0,
                repaidShares: susSh,
                maxUsdcToDeploy: 710e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 0,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: false
            })
        );
        VM.stopPrank();

        // 2. Round-8 L-1: Freeze STRConPriceOracle -> $700 spot sUSDat is 3.5 bps of $2M non-STRC TVL (< 5 bps = $1,000),
        //    even though liquidUsdc() alone is ~$1.1M (5 bps = $550). grossAssets() & withdraw() MUST stay live!
        uint256 liveStrcon = ISTRConOracle(STRCON_ORACLE).getPrice();
        VM.warp(block.timestamp + 25 hours);
        VM.mockCall(STRCON_ORACLE, abi.encodeCall(ISTRConOracle.getPrice, ()), bytes(""));
        uint256 navWeekend = backstop.grossAssets();
        require(navWeekend > 1_990_000e6, "L-1: PT-USDat deployment shrank strcDustCap and bricked weekend grossAssets()");
        VM.clearMockedCalls();
        VM.mockCall(STRCON_ORACLE, abi.encodeCall(ISTRConOracle.getPrice, ()), abi.encode(liveStrcon));
        _mockFreshPyusd();

        // 3. Round-8 M-3: Attacker sells a $5k Processed NFT and immediately calls fillUsdatForUsdc($5k) ($17.50 grief attempt).
        //    activeInstantExitNfts MUST stay 0, and seasoned LP_1 MUST NOT have their liquid USDC frozen!
        VM.startPrank(SY_SUSDAT_DONOR);
        IERC20(SUSDAT).transfer(QUEUE_SELLER, 6_000e18);
        VM.stopPrank();
        VM.startPrank(QUEUE_SELLER);
        uint256 procId = IStakedUSDatVault(SUSDAT).requestRedeem(6_000e18, 0);
        VM.stopPrank();
        _processQueueTokenOnFork(procId);

        VM.startPrank(QUEUE_SELLER);
        (bool okP,) =
            WITHDRAWAL_QUEUE.call(abi.encodeWithSignature("approve(address,uint256)", address(backstop), procId));
        require(okP, "approve procId failed");
        backstop.buyQueuedNft(procId, 0);
        VM.stopPrank();
        require(backstop.instantExitRequestedShares() == 0, "Processed NFT incremented instantExitRequestedShares");
        require(backstop.instantExitUsdat() > 5_000e6, "Processed NFT did not track instantExitUsdat");

        // LP_1 is seasoned (>24h) and can freely withdraw >$500k of liquid USDC (would have been capped at ~$200k under M-3!)
        VM.startPrank(LP_1);
        uint256 lpOut = backstop.withdraw(500_000e6, LP_1, LP_1);
        require(lpOut > 0, "M-3: Processed NFT froze seasoned LP liquid USDC");

        // 4. Round-8 I-4: address(backstop) rejected as receiver on withdraw() and transfer()
        VM.expectRevert(SaturnBackstopVault.InvalidReceiver.selector);
        backstop.withdraw(1_000e6, address(backstop), LP_1);
        VM.expectRevert(SaturnBackstopVault.InvalidReceiver.selector);
        backstop.transfer(address(backstop), 1_000e6);
        VM.stopPrank();

        // 5. Round-8 M-1: EMA-anchored Curve unwind floor (EMA - 5 bps) blocks 8 bps self-sandwich when EMA == $1.00
        VM.warp(block.timestamp + 3 hours);
        VM.mockCall(
            CURVE_USDAT_USDC,
            abi.encodeWithSignature("price_oracle(uint256)", uint256(0)),
            abi.encode(uint256(1e18))
        );
        // Match exact floorOut == $4,997.50 (EMA - 5 bps): if floorOut fell back to par - 15 bps ($4,992.50),
        // live Curve would execute instead of matching this exact-calldata mock and reverting InsufficientOutput.
        VM.mockCall(
            CURVE_USDAT_USDC,
            abi.encodeWithSignature("exchange(int128,int128,uint256,uint256)", int128(1), int128(0), uint256(5_000e6), uint256(4_997_500_000)),
            abi.encode(uint256(0))
        );
        VM.expectPartialRevert(SaturnBackstopVault.InsufficientOutput.selector);
        backstop.unwindUsdatViaCurve(5_000e6, 0);
        VM.clearMockedCalls();
    }

    // ============ Exploit Regression #28 (Round-8 I-5 & L-3): Post-Maturity PT-sUSDat Redemption & Standalone USDT Sweep ============

    function testPostMaturityPtSusdatRedeemAndSweepTrackedUsdt() external {
        _seedBackstopVault(2_000_000e6);
        uint256 liveStrcon = ISTRConOracle(STRCON_ORACLE).getPrice();

        uint128 ptSh = _createLiquidatablePosition(MARKET_PT_SUSDAT_USDC, 100_000e6);
        VM.startPrank(KEEPER);
        (uint256 seizedPt,,,,) = backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_PT_SUSDAT_USDC,
                borrower: BORROWER,
                pendleMarket: PENDLE_SUSDAT_MKT,
                seizedAssets: 0,
                repaidShares: ptSh,
                maxUsdcToDeploy: 105_000e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 500e6,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: true
            })
        );
        VM.stopPrank();
        require(seizedPt > 100_000e6, "expected >100k seized PT-sUSDat");

        // Warp past Jan 14, 2027 expiry (mocking STRC oracle across synthetic warp) and settle PT-sUSDat via redeemPyToToken()
        (bool expOk, bytes memory expData) = PENDLE_SUSDAT_MKT.staticcall(abi.encodeWithSignature("expiry()"));
        require(expOk, "expiry read failed");
        uint256 expiry = abi.decode(expData, (uint256));
        VM.warp(expiry + 1 hours);
        VM.mockCall(STRCON_ORACLE, abi.encodeCall(ISTRConOracle.getPrice, ()), abi.encode(liveStrcon));

        (uint256 susdatGot,) = backstop.settleHeldPt(PENDLE_SUSDAT_MKT, type(uint256).max, 0);
        require(susdatGot > 90_000e18, "post-maturity PT-sUSDat redeemPyToToken failed");
        require(backstop.activePtCount() == 0, "PT-sUSDat slot not cleared");
        require(backstop.sweepTrackedUsdt() == 0, "expected 0 swept when trackedUsdt == 0");
        VM.clearMockedCalls();
    }

    // ============ Exploit Regression #29 (Round-9 SBV-H1 & SBV-M2): Processed Whale Drain & Requested 25%->50% Escalation Blocked ============

    function testProcessedWhaleDrainAndRequestedEscalationBlocked() external {
        // 1. SBV-H1: Honest LP ($1M) + Seasoned Whale ($1M). Whale sells $900k Processed NFT and tries same-tx redeem($1M).
        _seedBackstopVault(1_000_000e6);
        uint256 whaleShares = _seedBackstopVaultFor(JIT_ATTACKER, 1_000_000e6);
        uint256 liveStrcon = ISTRConOracle(STRCON_ORACLE).getPrice();
        uint256 t0 = block.timestamp;
        VM.warp(t0 + 25 hours);
        VM.mockCall(STRCON_ORACLE, abi.encodeCall(ISTRConOracle.getPrice, ()), abi.encode(liveStrcon));
        _mockFreshPyusd();

        uint256 procShares = _susdatSharesForUsd(900_000e6);
        VM.startPrank(SY_SUSDAT_DONOR);
        IERC20(SUSDAT).transfer(JIT_ATTACKER, procShares);
        VM.stopPrank();
        VM.startPrank(JIT_ATTACKER);
        uint256 procNft = IStakedUSDatVault(SUSDAT).requestRedeem(procShares, 0);
        VM.stopPrank();
        _processQueueTokenOnFork(procNft);

        VM.startPrank(JIT_ATTACKER);
        (bool ok1,) =
            WITHDRAWAL_QUEUE.call(abi.encodeWithSignature("approve(address,uint256)", address(backstop), procNft));
        require(ok1, "approve procNft failed");
        backstop.buyQueuedNft(procNft, 0);
        uint256 ieUsdat = backstop.instantExitUsdat();
        require(ieUsdat > 800_000e6, "SBV-H1: Processed NFT not tracked in instantExitUsdat");

        // Same-tx full seasoned redeem would push instantExitUsdat / navAfter to ~88% (>50%) -> MUST revert!
        VM.expectPartialRevert(SaturnBackstopVault.UtilizationLimitExceeded.selector);
        backstop.redeem(whaleShares, JIT_ATTACKER, JIT_ATTACKER);
        VM.stopPrank();

        // Once a PYUSDx solver unwinds the tracked USDat via fillUsdatForUsdc(), instantExitUsdat drops to 0 & whale can exit
        VM.startPrank(AAVE_USDC_POOL);
        _safeTransfer(USDC, KEEPER, ieUsdat);
        VM.stopPrank();
        VM.startPrank(KEEPER);
        IERC20(USDC).approve(address(backstop), ieUsdat);
        backstop.fillUsdatForUsdc(ieUsdat);
        VM.stopPrank();
        require(backstop.instantExitUsdat() == 0, "SBV-H1: fillUsdatForUsdc did not clear instantExitUsdat");

        // 2. SBV-M2: Add $2M more seasoned whale liquidity (TVL ~$4M). Selling $950k Requested NFT (~23.75% <= 25%)
        //    and withdrawing $1.5M in the same tx (would escalate Requested util to ~38% > 25%) MUST revert!
        uint256 moreWhaleShares = _seedBackstopVaultFor(JIT_ATTACKER, 2_000_000e6);
        VM.warp(t0 + 50 hours);
        VM.mockCall(STRCON_ORACLE, abi.encodeCall(ISTRConOracle.getPrice, ()), abi.encode(liveStrcon));
        _mockFreshPyusd();

        uint256 reqShares = _susdatSharesForUsd(950_000e6);
        VM.startPrank(SY_SUSDAT_DONOR);
        IERC20(SUSDAT).transfer(JIT_ATTACKER, reqShares);
        VM.stopPrank();
        VM.startPrank(JIT_ATTACKER);
        uint256 reqNft = IStakedUSDatVault(SUSDAT).requestRedeem(reqShares, 0);
        (bool ok2,) =
            WITHDRAWAL_QUEUE.call(abi.encodeWithSignature("approve(address,uint256)", address(backstop), reqNft));
        require(ok2, "approve reqNft failed");
        backstop.buyQueuedNft(reqNft, 0);
        VM.expectPartialRevert(SaturnBackstopVault.UtilizationLimitExceeded.selector);
        backstop.withdraw(1_500_000e6, JIT_ATTACKER, JIT_ATTACKER);
        require(whaleShares + moreWhaleShares > 0, "sanity");
        VM.stopPrank();
        VM.clearMockedCalls();
    }

    // ============ Exploit Regression #30 (Round-9 SBV-M1): $5k Requested NFT Does Not Freeze Seasoned LP Morpho Liquidity ============

    function testRequested5kNftDoesNotFreezeMorphoLiquidity() external {
        // $2M vault deploys $480k into Morpho PT-USDat (24% util, ~655k PT-USDat donor vs 3M+ live in Morpho).
        // Griefer sells ~$5.8k Requested NFT (~24.3% total util <= 25%); seasoned LP_1 MUST withdraw $1.4M freely!
        _seedBackstopVault(2_000_000e6);
        address ptWhale = address(0xB9001);
        uint128 ptSh = _createLiquidatablePositionFor(ptWhale, MARKET_PT_USDAT_USDC, 480_000e6);
        VM.startPrank(KEEPER);
        backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_PT_USDAT_USDC,
                borrower: ptWhale,
                pendleMarket: PENDLE_USDAT_MKT,
                seizedAssets: 0,
                repaidShares: ptSh,
                maxUsdcToDeploy: 490_000e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 200e6,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: true
            })
        );
        VM.stopPrank();

        uint256 liveStrcon = ISTRConOracle(STRCON_ORACLE).getPrice();
        VM.warp(block.timestamp + 25 hours);
        VM.mockCall(STRCON_ORACLE, abi.encodeCall(ISTRConOracle.getPrice, ()), abi.encode(liveStrcon));
        _mockFreshPyusd();

        VM.startPrank(SY_SUSDAT_DONOR);
        IERC20(SUSDAT).transfer(QUEUE_SELLER, 6_000e18);
        VM.stopPrank();
        VM.startPrank(QUEUE_SELLER);
        uint256 smallReq = IStakedUSDatVault(SUSDAT).requestRedeem(6_000e18, 0);
        (bool okS,) =
            WITHDRAWAL_QUEUE.call(abi.encodeWithSignature("approve(address,uint256)", address(backstop), smallReq));
        require(okS, "approve smallReq failed");
        backstop.buyQueuedNft(smallReq, 0);
        VM.stopPrank();

        VM.startPrank(LP_1);
        uint256 lpWithdrawn = backstop.withdraw(1_400_000e6, LP_1, LP_1);
        require(lpWithdrawn > 0, "SBV-M1: $5.8k Requested NFT froze $480k of seasoned LP Morpho liquidity");
        VM.stopPrank();
        VM.clearMockedCalls();
    }

    // ============ Exploit Regression #31 (Round-9 SBV-L1): Sole-LP withdraw() Preserves Unvested Profit ============

    function testSoleLpWithdrawPreservesUnvestedProfit() external {
        // Sole LP ($200k). After capturing +$175 unvested profit from a $50k Processed NFT and unwinding to
        // 100% liquid USDC, sole LP calling withdraw(100k) before 24h MUST NOT lose unvested profit to VIRTUAL_SHARES!
        _seedBackstopVault(200_000e6);
        VM.startPrank(AAVE_USDC_POOL);
        _safeTransfer(USDC, KEEPER, 60_000e6);
        VM.stopPrank();

        VM.startPrank(SY_SUSDAT_DONOR);
        IERC20(SUSDAT).transfer(QUEUE_SELLER, 50_000e18);
        VM.stopPrank();
        VM.startPrank(QUEUE_SELLER);
        uint256 p2 = IStakedUSDatVault(SUSDAT).requestRedeem(50_000e18, 0);
        VM.stopPrank();
        _processQueueTokenOnFork(p2);
        VM.startPrank(QUEUE_SELLER);
        (bool ok2,) =
            WITHDRAWAL_QUEUE.call(abi.encodeWithSignature("approve(address,uint256)", address(backstop), p2));
        require(ok2, "approve p2 failed");
        (, uint256 disc2) = backstop.buyQueuedNft(p2, 0);
        require(disc2 == 40, "expected 40 bps");
        VM.stopPrank();

        uint256 ie2 = backstop.instantExitUsdat();
        VM.startPrank(KEEPER);
        IERC20(USDC).approve(address(backstop), ie2);
        backstop.fillUsdatForUsdc(ie2);
        VM.stopPrank();

        VM.warp(block.timestamp + 2 hours); // past 1h lock, still inside 24h vesting!
        uint256 grossPre = backstop.grossAssets();
        require(backstop.unvestedProfit() > 100e6, "expected >$100 unvested profit");
        VM.startPrank(LP_1);
        backstop.withdraw(200_000e6, LP_1, LP_1);
        uint256 remAssets = backstop.convertToAssets(backstop.balanceOf(LP_1));
        VM.stopPrank();
        require(backstop.unvestedProfit() == 0, "SBV-L1: sole LP withdraw() did not release unvested profit");
        // Without SBV-L1 fix, withdraw(200k) leaves <$1 in remAssets (losing ~99.9% of ~$175 unvested profit to VIRTUAL_SHARES)
        require(remAssets > 120e6 && remAssets + 200_000e6 >= grossPre - 2e6, "SBV-L1: unvested profit lost into VIRTUAL_SHARES");
    }

    // ============ Exploit Regression #25 (Round-7 M-2): PT-USDat Liquidates & Settles 24/7 During Weekend STRC Freeze ============

    function testPtUsdatLiquidatesAndSettlesDuringWeekendStrcFreeze() external {
        _seedBackstopVault(2_000_000e6);

        // 1. Vault acquires real unsettled sUSDat (>5 bps of TVL) via a $150k sUSDat/USDC liquidation
        uint128 susShares = _createLiquidatablePosition(MARKET_SUSDAT_USDC, 150_000e6);
        VM.startPrank(KEEPER);
        backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_SUSDAT_USDC,
                borrower: BORROWER,
                pendleMarket: address(0),
                seizedAssets: 0,
                repaidShares: susShares,
                maxUsdcToDeploy: 160_000e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 0,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: false
            })
        );
        VM.stopPrank();
        require(backstop.activeNftCount() == 1, "expected 1 active sWR NFT");

        // 2. Create a $200k underwater PT-USDat/USDC whale on a second address
        address ptBorrower = address(0xB7001);
        uint128 ptShares = _createLiquidatablePositionFor(ptBorrower, MARKET_PT_USDAT_USDC, 200_000e6);

        // 3. Simulate a weekend STRConPriceOracle FeedDeviation() freeze
        VM.mockCall(STRCON_ORACLE, abi.encodeCall(ISTRConOracle.getPrice, ()), bytes(""));

        // Confirm STRC-dependent grossAssets() fails closed during the freeze (as intended)
        (bool grossOk,) = address(backstop).staticcall(abi.encodeCall(SaturnBackstopVault.grossAssets, ()));
        require(!grossOk, "expected grossAssets() to fail closed during STRC freeze");

        // 4. Yet PT-USDat/USDC liquidation (zero STRC dependency!) MUST execute cleanly & vest profit!
        uint256 unvestedBefore = backstop.unvestedProfit();
        VM.startPrank(KEEPER);
        (uint256 seizedPt,, uint256 deployed,,) = backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_PT_USDAT_USDC,
                borrower: ptBorrower,
                pendleMarket: PENDLE_USDAT_MKT,
                seizedAssets: 0,
                repaidShares: ptShares,
                maxUsdcToDeploy: 205_000e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 1_000e6,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: true
            })
        );
        VM.stopPrank();
        require(seizedPt > 200_000e6 && deployed > 195_000e6, "PT-USDat liquidation failed during STRC freeze");
        require(backstop.unvestedProfit() > unvestedBefore, "PT-USDat profit not vested during STRC freeze");

        // 5. Warp past Jan 14, 2027 maturity while STRC oracle is STILL frozen -> settleHeldPt MUST redeem 1:1!
        (bool expOk, bytes memory expData) = PENDLE_USDAT_MKT.staticcall(abi.encodeWithSignature("expiry()"));
        require(expOk, "expiry read failed");
        uint256 expiry = abi.decode(expData, (uint256));
        VM.warp(expiry + 1 hours);
        (uint256 usdatReceived,) = backstop.settleHeldPt(PENDLE_USDAT_MKT, type(uint256).max, seizedPt);
        require(usdatReceived >= seizedPt, "post-maturity PT-USDat settlement failed during STRC freeze");
        VM.clearMockedCalls();
    }

    // ============ Exploit Regression #26 (Round-7 L-2): quoteQueuedNft Uses Conservative min(EMA, Spot) ============

    function testQuoteQueuedNftUsesConservativeMinEmaSpot() external {
        _seedBackstopVault(1_000_000e6);

        VM.startPrank(SY_SUSDAT_DONOR);
        IERC20(SUSDAT).transfer(QUEUE_SELLER, 50_000e18);
        VM.stopPrank();
        VM.startPrank(QUEUE_SELLER);
        uint256 tid = IStakedUSDatVault(SUSDAT).requestRedeem(50_000e18, 0);
        VM.stopPrank();
        _processQueueTokenOnFork(tid);

        (uint256 payoutNormal, uint256 netClaim,,) = backstop.quoteQueuedNft(tid);
        // Simulate sudden Curve USDat/USDC spot dip to $0.9975 while EMA still lags at $1.000
        VM.mockCall(
            CURVE_USDAT_USDC,
            abi.encodeWithSignature("price_oracle(uint256)", uint256(0)),
            abi.encode(uint256(1e18))
        );
        VM.mockCall(
            CURVE_USDAT_USDC,
            abi.encodeWithSignature("get_dy(int128,int128,uint256)", int128(1), int128(0), uint256(1_000e6)),
            abi.encode(uint256(997_500_000))
        );
        (uint256 payoutDip,,,) = backstop.quoteQueuedNft(tid);
        VM.clearMockedCalls();

        uint256 expectedDipPayout = (((netClaim * 997_500_000 * 1e9) / 1e18) * 9_960) / 10_000;
        require(payoutDip == expectedDipPayout, "quoteQueuedNft did not scale by min(EMA, spot)");
        require(payoutDip < payoutNormal, "spot dip did not reduce instant-exit payout");
    }

    // ============ Exploit Regression #32 (Round-10 SBV-H1): Lagging EMA Recovery Cannot Dilute Honest LPs ============

    function testEmaLagRecoveryCannotDiluteLps() external {
        _seedBackstopVault(2_000_000e6);

        // Vault acquires ~$900k trackedUsdat via a Processed NFT
        uint256 procShares = _susdatSharesForUsd(900_000e6);
        VM.startPrank(SY_SUSDAT_DONOR);
        IERC20(SUSDAT).transfer(QUEUE_SELLER, procShares);
        VM.stopPrank();
        VM.startPrank(QUEUE_SELLER);
        uint256 tid = IStakedUSDatVault(SUSDAT).requestRedeem(procShares, 0);
        VM.stopPrank();
        _processQueueTokenOnFork(tid);
        VM.startPrank(QUEUE_SELLER);
        (bool ok,) =
            WITHDRAWAL_QUEUE.call(abi.encodeWithSignature("approve(address,uint256)", address(backstop), tid));
        require(ok, "approve failed");
        backstop.buyQueuedNft(tid, 0);
        VM.stopPrank();

        // Simulate Curve spot recovered to $1.00 while EMA still lags at $0.98
        VM.mockCall(
            CURVE_USDAT_USDC,
            abi.encodeWithSignature("price_oracle(uint256)", uint256(0)),
            abi.encode(uint256(0.98e18))
        );
        uint256 grossAtLag = backstop.grossAssets();
        require(grossAtLag < 1_990_000e6, "expected EMA-discounted grossAssets");

        // Attacker deposits $10M during EMA lag -> previewDeposit() MUST price USDat at 1:1 par (zero dilution!)
        uint256 attackerShares = _seedBackstopVaultFor(JIT_ATTACKER, 10_000_000e6);
        // Without SBV-H1 fix, attacker mints ~10,085,000 shares (stealing ~$15k when EMA recovers 1h later)
        require(attackerShares <= 10_005_000e6, "SBV-H1: attacker minted discounted shares during EMA lag");

        // Warp 1h + 1s and let EMA recover to $1.00 -> attacker redeems and cannot steal honest LP funds
        VM.clearMockedCalls();
        VM.warp(block.timestamp + 1 hours + 1);
        VM.startPrank(JIT_ATTACKER);
        uint256 attackerOut = backstop.redeem(attackerShares, JIT_ATTACKER, JIT_ATTACKER);
        VM.stopPrank();
        require(attackerOut <= 10_005_000e6, "SBV-H1: attacker extracted risk-free EMA-lag dilution");
    }

    // ============ Exploit Regression #33 (Round-10 SBV-H2): Normal Cap Usage & STRC Drawdown Do Not Freeze Honest LPs ============

    function testNormalCapUsageAndStrcDrawdownDoNotFreezeHonestLps() external {
        _seedBackstopVault(2_000_000e6);
        uint256 liveStrcon = ISTRConOracle(STRCON_ORACLE).getPrice();
        VM.warp(block.timestamp + 25 hours); // LP_1 is seasoned
        VM.mockCall(STRCON_ORACLE, abi.encodeCall(ISTRConOracle.getPrice, ()), abi.encode(liveStrcon));
        _mockFreshPyusd();

        // Legitimate queue seller fills ~24% Requested cap (~$480k on $2M vault, leaving ~$1.53M liquid USDC)
        uint256 reqShares = _susdatSharesForUsd(480_000e6);
        VM.startPrank(SY_SUSDAT_DONOR);
        IERC20(SUSDAT).transfer(QUEUE_SELLER, reqShares);
        VM.stopPrank();
        VM.startPrank(QUEUE_SELLER);
        uint256 reqId = IStakedUSDatVault(SUSDAT).requestRedeem(reqShares, 0);
        (bool ok,) =
            WITHDRAWAL_QUEUE.call(abi.encodeWithSignature("approve(address,uint256)", address(backstop), reqId));
        require(ok, "approve failed");
        backstop.buyQueuedNft(reqId, 0);
        VM.stopPrank();

        // At 24% purchase cap, seasoned LP_1 MUST still have substantial immediate liquidity (35% withdrawal floor -> >$500k!)
        uint256 maxAtCap = backstop.maxWithdraw(LP_1);
        require(maxAtCap > 500_000e6, "SBV-H2: normal 24% Requested cap froze honest LP liquidity");

        // Now simulate a 10% STRC drawdown: live Requested NFT value drops 10% -> maxWithdraw MUST increase, NOT drop to $0!
        VM.mockCall(STRCON_ORACLE, abi.encodeCall(ISTRConOracle.getPrice, ()), abi.encode((liveStrcon * 90) / 100));
        uint256 maxAfterDrop = backstop.maxWithdraw(LP_1);
        require(maxAfterDrop > maxAtCap, "SBV-H2: 10% STRC drawdown froze or shrank honest LP maxWithdraw");

        VM.startPrank(LP_1);
        uint256 burned = backstop.withdraw(500_000e6, LP_1, LP_1);
        VM.stopPrank();
        require(burned > 0, "SBV-H2: seasoned LP withdraw failed after STRC drawdown");
        VM.clearMockedCalls();
    }

    // ============ Exploit Regression #34 (Round-10 SBV-M3): 1h Aave-Neutral Deposit Dilution Blocked on Requested NFTs ============

    function testOneHourDepositDilutionBlockedWhileRequestedNftActive() external {
        _seedBackstopVault(1_000_000e6);
        // Attacker parks $10M USDC to collapse Requested NFT midpoint utilization discount from ~162bp to ~83bp
        _seedBackstopVaultFor(JIT_ATTACKER, 10_000_000e6);

        VM.startPrank(SY_SUSDAT_DONOR);
        IERC20(SUSDAT).transfer(QUEUE_SELLER, 250_000e18);
        VM.stopPrank();
        VM.startPrank(QUEUE_SELLER);
        uint256 reqId = IStakedUSDatVault(SUSDAT).requestRedeem(250_000e18, 0);
        (bool ok,) =
            WITHDRAWAL_QUEUE.call(abi.encodeWithSignature("approve(address,uint256)", address(backstop), reqId));
        require(ok, "approve failed");
        backstop.buyQueuedNft(reqId, 0);
        VM.stopPrank();

        // At t + 1h + 1s (unseasoned < 24h), attacker MUST NOT be able to pull $10M while Requested NFT is active!
        VM.warp(block.timestamp + 1 hours + 1);
        require(backstop.maxWithdraw(JIT_ATTACKER) == 0, "SBV-M3: unseasoned LP maxWithdraw != 0 with Requested NFT");
        VM.startPrank(JIT_ATTACKER);
        VM.expectPartialRevert(SaturnBackstopVault.UtilizationLimitExceeded.selector);
        backstop.withdraw(10_000_000e6, JIT_ATTACKER, JIT_ATTACKER);
        VM.stopPrank();
    }

    // ============ Exploit Regression #35 (Round-10 SBV-M1): Sole-LP Redeem Survives Sub-$1 USDT Dust from 3pool ============

    function testSoleLpRedeemSurvivesSubDollarUsdtDust() external {
        _seedBackstopVault(200_000e6);
        uint128 usdtShares = _createLiquidatablePosition(MARKET_SUSDAT_USDT, 105_000e6);

        // Execute MARKET_SUSDAT_USDT liquidation -> Curve 3pool +100 wei leaves sub-$1 trackedUsdt dust
        VM.startPrank(KEEPER);
        (,,,, uint256 tid) = backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_SUSDAT_USDT,
                borrower: BORROWER,
                pendleMarket: address(0),
                seizedAssets: 0,
                repaidShares: usdtShares,
                maxUsdcToDeploy: 108_000e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 1_000e6,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: false
            })
        );
        VM.stopPrank();
        require(tid != 0, "expected immediate whale NFT");

        // Settle NFT and unwind USDat via solver so cash = $200k + profit while sub-$1 trackedUsdt dust remains
        _processQueueTokenOnFork(tid);
        uint256 claimed = backstop.claimProcessedNft(tid);
        VM.startPrank(AAVE_USDC_POOL);
        _safeTransfer(USDC, KEEPER, claimed);
        VM.stopPrank();
        VM.startPrank(KEEPER);
        IERC20(USDC).approve(address(backstop), claimed);
        backstop.fillUsdatForUsdc(claimed);
        VM.stopPrank();

        // Warp 2h (past 1h lock, inside 24h vesting) -> sole LP full redeem MUST receive full >$203k (not lose profit!)
        VM.warp(block.timestamp + 2 hours);
        require(backstop.unvestedProfit() > 2_000e6, "expected >$2k unvested profit");
        VM.startPrank(LP_1);
        uint256 redeemed = backstop.redeem(backstop.balanceOf(LP_1), LP_1, LP_1);
        VM.stopPrank();
        require(redeemed > 202_000e6, "SBV-M1: sub-$1 trackedUsdt dust trapped sole LP unvested profit in VIRTUAL_SHARES");
    }

    // ============ Exploit Regression #36 (Round-10 SBV-M2 & SBV-L4): Merged Re-Queue Pro-Rata & Self-Keeper Reverts ============

    function testMergedCancelledRequeueProRataAndSelfKeeperRejected() external {
        _seedBackstopVault(2_000_000e6);

        // 1. SBV-L4: params.keeper == address(backstop) with keeperRewardUsdc > 0 MUST revert InvalidReceiver
        VM.expectRevert(SaturnBackstopVault.InvalidReceiver.selector);
        backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_SUSDAT_USDC,
                borrower: BORROWER,
                pendleMarket: address(0),
                seizedAssets: 1_000e18,
                repaidShares: 0,
                maxUsdcToDeploy: 2_000e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 0,
                keeperRewardUsdc: 10e6,
                maxBlock: block.number,
                keeper: address(backstop),
                holdPtToMaturity: false
            })
        );

        // 2. SBV-M2: Buy a $10k Requested instant-exit NFT, simulate cancellation + prune, then merge with $60k Morpho
        //    liquidation sUSDat inside queueSpotSusdat(). Claiming the merged NFT MUST credit only ~$10k (pro-rata), NOT $70k!
        VM.startPrank(SY_SUSDAT_DONOR);
        IERC20(SUSDAT).transfer(QUEUE_SELLER, 10_000e18);
        VM.stopPrank();
        VM.startPrank(QUEUE_SELLER);
        uint256 ieNft = IStakedUSDatVault(SUSDAT).requestRedeem(10_000e18, 0);
        (bool ok,) =
            WITHDRAWAL_QUEUE.call(abi.encodeWithSignature("approve(address,uint256)", address(backstop), ieNft));
        require(ok, "approve failed");
        backstop.buyQueuedNft(ieNft, 0);
        VM.stopPrank();

        // Simulate operator cancel of the $10k instant-exit NFT
        VM.startPrank(SY_SUSDAT_DONOR);
        IERC20(SUSDAT).transfer(address(backstop), 10_000e18);
        VM.stopPrank();
        VM.mockCall(
            WITHDRAWAL_QUEUE,
            abi.encodeCall(IWithdrawalQueue.requests, (ieNft)),
            abi.encode(uint256(10_000e18), uint256(0), block.timestamp, uint256(0), IWithdrawalQueue.RequestStatus.Cancelled)
        );
        backstop.pruneInactiveNft(ieNft);
        VM.clearMockedCalls();

        // Add $60k of Morpho liquidation sUSDat into trackedSpotSusdat (below $125k immediate threshold)
        uint128 morphoShares = _createLiquidatablePosition(MARKET_SUSDAT_USDC, 60_000e6);
        VM.startPrank(KEEPER);
        (,,,, uint256 tidZero) = backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_SUSDAT_USDC,
                borrower: BORROWER,
                pendleMarket: address(0),
                seizedAssets: 0,
                repaidShares: morphoShares,
                maxUsdcToDeploy: 65_000e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 500e6,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: false
            })
        );
        VM.stopPrank();
        require(tidZero == 0, "expected $60k Morpho liquidation to batch into trackedSpotSusdat");

        // Flush combined ~$75k batch into 1 merged NFT, process it, and claim -> instantExitUsdat MUST be ~$10k (< $15k)!
        (uint256 mergedNft,) = backstop.queueSpotSusdat();
        _processQueueTokenOnFork(mergedNft);
        uint256 totalClaimed = backstop.claimProcessedNft(mergedNft);
        require(totalClaimed > 65_000e6, "expected >$65k merged claim");
        require(
            backstop.instantExitUsdat() > 8_000e6 && backstop.instantExitUsdat() < 15_000e6,
            "SBV-M2: claimProcessedNft misclassified Morpho liquidation sUSDat as instantExitUsdat"
        );
    }

    // ============ Exploit Regression #37 (Round-11 MEDIUM-1 & LOW-1): Sole-LP Redeem Cannot Forfeit Illiquid USDat ============

    function testSoleLpRedeemWithIlliquidUsdatCannotForfeitToVirtualShares() external {
        _seedBackstopVault(1_000_000e6);
        uint256 liveStrcon = ISTRConOracle(STRCON_ORACLE).getPrice();
        VM.warp(block.timestamp + 25 hours);
        VM.mockCall(STRCON_ORACLE, abi.encodeCall(ISTRConOracle.getPrice, ()), abi.encode(liveStrcon));
        _mockFreshPyusd();

        // Liquidate $300k sUSDat/USDC (~+$20k unvested profit), settle NFT, and unwind all EXCEPT $10k trackedUsdat.
        // Now avail (~$1.01M) > totalAssets (~$1.00M) while $10k illiquid USDat remains (gross - avail = $10k > $1 dust).
        uint128 susShares = _createLiquidatablePosition(MARKET_SUSDAT_USDC, 300_000e6);
        VM.startPrank(KEEPER);
        (,,,, uint256 tid) = backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_SUSDAT_USDC,
                borrower: BORROWER,
                pendleMarket: address(0),
                seizedAssets: 0,
                repaidShares: susShares,
                maxUsdcToDeploy: 305_000e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 10_000e6,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: false
            })
        );
        VM.stopPrank();
        require(tid != 0, "expected whale NFT");

        _processQueueTokenOnFork(tid);
        uint256 claimed = backstop.claimProcessedNft(tid);
        uint256 toFill = claimed - 10_000e6;
        VM.startPrank(AAVE_USDC_POOL);
        _safeTransfer(USDC, KEEPER, toFill);
        VM.stopPrank();
        VM.startPrank(KEEPER);
        IERC20(USDC).approve(address(backstop), toFill);
        backstop.fillUsdatForUsdc(toFill);
        VM.stopPrank();

        uint256 lpShares = backstop.balanceOf(LP_1);
        require(backstop.unvestedProfit() > 12_000e6, "expected >$12k unvested profit");

        // MEDIUM-1: maxRedeem MUST be strictly < totalSupply, and redeem(totalSupply) MUST revert InsufficientLiquidUsdc!
        uint256 maxR = backstop.maxRedeem(LP_1);
        require(maxR > 0 && maxR < lpShares, "MEDIUM-1: maxRedeem advertised 100% totalSupply despite $10k illiquid USDat");
        // LOW-1: maxWithdraw quotes against grossAssets (capped at avail) matching withdraw()
        require(backstop.maxWithdraw(LP_1) > 1_005_000e6, "LOW-1: sole-LP maxWithdraw did not reflect grossAssets");

        VM.startPrank(LP_1);
        VM.expectPartialRevert(SaturnBackstopVault.InsufficientLiquidUsdc.selector);
        backstop.redeem(lpShares, LP_1, LP_1);

        // Redeeming maxRedeem(LP_1) succeeds AND retains LP_1 shares backing the remaining $10k illiquid USDat!
        uint256 redeemed = backstop.redeem(maxR, LP_1, LP_1);
        VM.stopPrank();
        require(redeemed > 980_000e6 && backstop.balanceOf(LP_1) > 5_000e6, "MEDIUM-1: safe maxRedeem exit failed");
        VM.clearMockedCalls();
    }

    // ============ Exploit Regression #38 (Round-13 SBV-M1, M2, L1, L3): Multi-Source Peg Guard, Claimed Prune, Dust Exit & Direct NFT Reject ============

    function _mockFreshPyusd() internal {
        VM.mockCall(
            CHAINLINK_PYUSD_USD,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), int256(1e8), block.timestamp, block.timestamp, uint80(1))
        );
    }

    function testRound13PegGuardClaimedPruneZeroVestDustAndDirectNftReject() external {
        _seedBackstopVault(2_000_000e6);

        // 1. SBV-L3: Unsolicited direct safeTransferFrom of sWR NFT to vault (locked == 0) MUST revert ActiveExecution!
        VM.startPrank(SY_SUSDAT_DONOR);
        IERC20(SUSDAT).transfer(QUEUE_SELLER, 15_000e18);
        VM.stopPrank();
        VM.startPrank(QUEUE_SELLER);
        uint256 directNft = IStakedUSDatVault(SUSDAT).requestRedeem(15_000e18, 0);
        (bool okSafe, bytes memory retSafe) = WITHDRAWAL_QUEUE.call(
            abi.encodeWithSignature("safeTransferFrom(address,address,uint256)", QUEUE_SELLER, address(backstop), directNft)
        );
        require(!okSafe && retSafe.length >= 4 && bytes4(retSafe) == SaturnBackstopVault.ActiveExecution.selector, "SBV-L3: direct safeTransferFrom was not rejected");

        // 2. SBV-M1: Both prior-block Curve last_price(0) depeg AND Chainlink PYUSD/USD depeg/staleness block buyQueuedNft()
        //    even when live Curve get_dy() spot and EMA are lifted to $1.00!
        (bool okApp,) = WITHDRAWAL_QUEUE.call(abi.encodeWithSignature("approve(address,uint256)", address(backstop), directNft));
        require(okApp, "approve directNft failed");

        VM.mockCall(CURVE_USDAT_USDC, abi.encodeWithSignature("last_price(uint256)", uint256(0)), abi.encode(uint256(0.97e18)));
        VM.expectPartialRevert(SaturnBackstopVault.InsufficientOutput.selector);
        backstop.buyQueuedNft(directNft, 0);
        VM.clearMockedCalls();

        VM.mockCall(
            CHAINLINK_PYUSD_USD,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), int256(97_000_000), block.timestamp, block.timestamp, uint80(1))
        );
        VM.expectPartialRevert(SaturnBackstopVault.InsufficientOutput.selector);
        backstop.buyQueuedNft(directNft, 0);
        VM.clearMockedCalls();

        // Buy directNft cleanly under normal peg
        backstop.buyQueuedNft(directNft, 0);
        VM.stopPrank();
        uint256 navWithReq = backstop.grossAssets();

        // 3. SBV-M2: Simulate external/operator-pushed Claimed transition transferring 14,500 USDat to vault.
        //    Pre-prune grossAssets() MUST NOT drop, and pruneInactiveNft() MUST credit trackedUsdat & instantExitUsdat!
        uint256 pushedUsdat = 14_500e6;
        VM.startPrank(SY_USDAT_DONOR);
        IERC20(USDAT).transfer(address(backstop), pushedUsdat);
        VM.stopPrank();
        VM.mockCall(
            WITHDRAWAL_QUEUE,
            abi.encodeCall(IWithdrawalQueue.requests, (directNft)),
            abi.encode(uint256(15_000e18), pushedUsdat, block.timestamp, uint256(0), IWithdrawalQueue.RequestStatus.Claimed)
        );
        uint256 navPrePrune = backstop.grossAssets();
        require(navPrePrune + 2_000e6 >= navWithReq, "SBV-M2: external Claimed NFT caused NAV cliff pre-prune");

        backstop.pruneInactiveNft(directNft);
        VM.clearMockedCalls();
        require(backstop.activeNftCount() == 0, "SBV-M2: Claimed NFT not untracked");
        require(backstop.instantExitUsdat() == pushedUsdat, "SBV-M2: pruneInactiveNft dropped instantExitUsdat");
        require(backstop.grossAssets() + 2_000e6 >= navWithReq, "SBV-M2: pruneInactiveNft dropped claimed USDat from NAV");

        // Unwind pushedUsdat via solver and execute a USDT liquidation to leave sub-$1 trackedUsdt dust
        VM.startPrank(AAVE_USDC_POOL);
        _safeTransfer(USDC, KEEPER, pushedUsdat);
        VM.stopPrank();
        VM.startPrank(KEEPER);
        IERC20(USDC).approve(address(backstop), pushedUsdat);
        backstop.fillUsdatForUsdc(pushedUsdat);
        VM.stopPrank();

        // 4. SBV-L1: Sole-LP <= $1 USDT dust full redeem MUST succeed even when vestingProfitAmount == 0!
        uint128 usdtShares = _createLiquidatablePosition(MARKET_SUSDAT_USDT, 150_000e6);
        VM.startPrank(KEEPER);
        (,,,, uint256 tidU) = backstop.liquidateToBackstop(
            SaturnBackstopVault.BackstopLiquidationParams({
                marketId: MARKET_SUSDAT_USDT,
                borrower: BORROWER,
                pendleMarket: address(0),
                seizedAssets: 0,
                repaidShares: usdtShares,
                maxUsdcToDeploy: 155_000e6,
                minUnderlyingOut: 0,
                minVaultProfitUsdc: 1_000e6,
                keeperRewardUsdc: 0,
                maxBlock: block.number,
                keeper: address(0),
                holdPtToMaturity: false
            })
        );
        VM.stopPrank();
        _processQueueTokenOnFork(tidU);
        uint256 claimedU = backstop.claimProcessedNft(tidU);
        VM.startPrank(AAVE_USDC_POOL);
        _safeTransfer(USDC, KEEPER, claimedU);
        VM.stopPrank();
        VM.startPrank(KEEPER);
        IERC20(USDC).approve(address(backstop), claimedU);
        backstop.fillUsdatForUsdc(claimedU);
        VM.stopPrank();

        VM.warp(block.timestamp + 2 hours);
        // Partial withdraw() zeroes vestingProfitAmount while leaving sub-$1 trackedUsdt dust
        VM.startPrank(LP_1);
        backstop.withdraw(1_000e6, LP_1, LP_1);
        require(backstop.unvestedProfit() == 0, "expected vestingProfitAmount == 0 after partial sole-LP withdraw");
        uint256 remShares = backstop.balanceOf(LP_1);
        require(backstop.maxRedeem(LP_1) == remShares, "SBV-L1: maxRedeem did not allow full sole-LP exit with zero vesting");
        uint256 out = backstop.redeem(remShares, LP_1, LP_1);
        VM.stopPrank();
        require(out > 1_999_000e6 && backstop.totalSupply() == 0, "SBV-L1: sole-LP full redeem failed with zero vesting");
    }

    // ============ Exploit Regression #39 (Round-16 SBV-M1 & SBV-L1): Chainlink PYUSD NAV Mark-Down & Weekend IE Reserve Floor ============

    function testPyusdDepegMarksNavDownAndWeekendSoftFailPreservesIeFloor() external {
        // 1. SBV-M1: Two seasoned LPs ($500k each); vault holds ~$20k trackedUsdat (from Processed NFT claim).
        //    When Chainlink PYUSD/USD drops to $0.90 while Curve EMA still lags at $1.00, grossAssets() MUST mark
        //    down trackedUsdat immediately (blocking EMA-lag bank-run extraction), while a Chainlink revert soft-fails
        //    cleanly so LP withdrawals stay live (and new deployments still fail closed).
        _seedBackstopVault(500_000e6);
        address lp2 = address(0x5A702222);
        VM.startPrank(AAVE_USDC_POOL);
        _safeTransfer(USDC, lp2, 500_000e6);
        VM.stopPrank();
        VM.startPrank(lp2);
        IERC20(USDC).approve(address(backstop), 500_000e6);
        backstop.deposit(500_000e6, lp2);
        VM.stopPrank();

        VM.startPrank(SY_SUSDAT_DONOR);
        IERC20(SUSDAT).transfer(QUEUE_SELLER, 20_000e18);
        VM.stopPrank();
        VM.startPrank(QUEUE_SELLER);
        uint256 tid = IStakedUSDatVault(SUSDAT).requestRedeem(20_000e18, 0);
        VM.stopPrank();
        _processQueueTokenOnFork(tid);
        VM.startPrank(QUEUE_SELLER);
        (bool okApp,) = WITHDRAWAL_QUEUE.call(abi.encodeWithSignature("approve(address,uint256)", address(backstop), tid));
        require(okApp, "approve failed");
        backstop.buyQueuedNft(tid, 0);
        VM.stopPrank();
        uint256 claimedUsdat = backstop.instantExitUsdat();
        require(claimedUsdat > 15_000e6, "expected claimed USDat");

        _mockFreshPyusd();
        uint256 navAtPar = backstop.grossAssets();

        // Mock PYUSD depeg to $0.90 on Chainlink while Curve EMA lags at $1.00
        VM.mockCall(
            CHAINLINK_PYUSD_USD,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), int256(0.90e8), block.timestamp, block.timestamp, uint80(1))
        );
        uint256 navAtDepeg = backstop.grossAssets();
        uint256 expectedDrop = claimedUsdat / 10;
        require(navAtPar > navAtDepeg + (expectedDrop * 9) / 10, "SBV-M1: Chainlink PYUSD depeg did not mark down grossAssets()");

        // Verify Chainlink revert soft-fails cleanly in grossAssets() so LP withdrawals never brick
        VM.mockCallRevert(CHAINLINK_PYUSD_USD, abi.encodeWithSignature("latestRoundData()"), bytes("feed down"));
        uint256 navOnOutage = backstop.grossAssets();
        require(navOnOutage + 1e6 >= navAtPar, "SBV-M1: Chainlink outage bricked or collapsed grossAssets()");
        VM.clearMockedCalls();

        // 2. SBV-L1: Seed vault to $20M so 5 bps strcDustCap (~$10k) exceeds an 8,000 sUSDat Requested NFT.
        //    During a weekend STRConPriceOracle freeze (convertToAssets reverts -> susFb = true), the 35% instant-exit
        //    reserve floor MUST remain active instead of collapsing to $0!
        _mockFreshPyusd();
        _seedBackstopVault(19_000_000e6);
        VM.startPrank(SY_SUSDAT_DONOR);
        IERC20(SUSDAT).transfer(QUEUE_SELLER, 8_000e18);
        VM.stopPrank();
        VM.startPrank(QUEUE_SELLER);
        uint256 reqTid = IStakedUSDatVault(SUSDAT).requestRedeem(8_000e18, 0);
        (bool okApp2,) =
            WITHDRAWAL_QUEUE.call(abi.encodeWithSignature("approve(address,uint256)", address(backstop), reqTid));
        require(okApp2, "approve req failed");
        backstop.buyQueuedNft(reqTid, 0);
        VM.stopPrank();

        VM.warp(block.timestamp + 25 hours);
        _mockFreshPyusd();
        uint256 liqBeforeFreeze = backstop.liquidUsdc();
        VM.mockCallRevert(
            SUSDAT,
            abi.encodeWithSignature("convertToAssets(uint256)"),
            bytes("FeedDeviation()")
        );
        uint256 maxOutFrozen = backstop.maxWithdraw(LP_1);
        // 35% reserve floor on 8,000 sUSDat (~$8k / 0.35 = ~$22,857) + $18k instantExitUsdat -> maxWithdraw MUST reserve >$20k
        require(maxOutFrozen + 20_000e6 <= liqBeforeFreeze, "SBV-L1: weekend soft-fail collapsed 35% IE reserve floor");
        VM.clearMockedCalls();
    }

    // ============ Proof 39: Basic Safety Reverts ============

    function testBackstopSafetyReverts() external {
        VM.expectRevert(SaturnBackstopVault.BadCallback.selector);
        backstop.onMorphoLiquidate(1e6, bytes(""));

        VM.expectPartialRevert(SaturnBackstopVault.NftNotTracked.selector);
        backstop.claimProcessedNft(999_999);

        VM.expectPartialRevert(SaturnBackstopVault.NftNotTracked.selector);
        backstop.refreshNftMinSharePrice(999_999);
    }
}
