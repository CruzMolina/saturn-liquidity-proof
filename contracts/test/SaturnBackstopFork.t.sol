// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {
    SaturnBackstopVault,
    IStakedUSDatVault,
    IWithdrawalQueue,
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
    function clearMockedCalls() external;
    function warp(uint256 newTimestamp) external;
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
    address private constant PT_USDAT = 0xba96292eE7673E3b546cC90dB6d97111Cd9A314F;
    address private constant MORPHO_ADAPTIVE_IRM = 0x870aC11D48B15DB9a138Cf899d20F13F79Ba00BC;

    bytes32 private constant MARKET_SUSDAT_USDT =
        0x9c714afc680250b6f9ecf759bf1c66ae36830a883194017453c9cb9c123d901f;
    bytes32 private constant MARKET_PT_SUSDAT_USDC =
        0x7fb1a1db36cc77c1488cd79915ce05ee56c8d256515c20caae926ba74edc4687;
    bytes32 private constant MARKET_PT_USDAT_USDC =
        0xc7e49dd404825da16988955201ed22ecf8a7b25f0337db8a698d70d7a9f343ea;

    // Public protocol pools used solely on private fork to seed test state without disturbing Curve/Pendle
    address private constant SY_SUSDAT_DONOR = 0x8917F8c7Feb840b5837EDC7e128123baa2f289F9;
    address private constant SY_USDAT_DONOR = 0x7a7dE491e1BE5287874904e2b7c8488249A4D0a9;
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

        address donor = mp.collateralToken == SUSDAT ? SY_SUSDAT_DONOR : MORPHO;
        require(IERC20(mp.collateralToken).balanceOf(donor) >= healthyCollateral, "insufficient collateral donor");
        VM.startPrank(donor);
        IERC20(mp.collateralToken).transfer(BORROWER, healthyCollateral);
        VM.stopPrank();

        VM.startPrank(BORROWER);
        IERC20(mp.collateralToken).approve(MORPHO, healthyCollateral);
        IMorphoFull(MORPHO).supplyCollateral(mp, healthyCollateral, BORROWER, bytes(""));
        (, uint256 shares) = IMorphoFull(MORPHO).borrow(mp, borrowAmount, 0, BORROWER, BORROWER);
        VM.stopPrank();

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

    function _grantForkQueueOperator(address op) internal {
        bytes32 role = IQueueOperator(WITHDRAWAL_QUEUE).OPERATOR_ROLE();
        VM.record();
        if (IQueueOperator(WITHDRAWAL_QUEUE).hasRole(role, op)) return;
        (bytes32[] memory slots,) = VM.accesses(WITHDRAWAL_QUEUE);
        VM.store(WITHDRAWAL_QUEUE, slots[slots.length - 1], bytes32(uint256(1)));
        require(IQueueOperator(WITHDRAWAL_QUEUE).hasRole(role, op), "failed to grant fork operator");
    }

    /// @dev Ensures StakedUSDat has enough USDat cash buffer on-fork (resilient if live Saturn rotates STRCon
    ///      during 6-hourly CI runs), then replays Saturn's WithdrawalQueueERC721 operator settlement batch.
    function _processQueueTokenOnFork(uint256 tokenId) internal {
        (uint256 reqShares,,,,) = IWithdrawalQueue(WITHDRAWAL_QUEUE).requests(tokenId);
        uint256 neededCash = IStakedUSDatFull(SUSDAT).previewRedeem(reqShares);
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

        // Permissionless claim of USDat
        uint256 usdatClaimed = backstop.claimProcessedNft(tokenId);
        require(usdatClaimed >= expectedUsdat - 10, "claimed USDat mismatch");
        require(backstop.activeNftCount() == 0, "NFT not untracked");

        // CI-resilient unwind: $50k via Curve StableSwapNG + remainder via MM par-fill (5 bps)
        backstop.unwindUsdatViaCurve(50_000e6, 49_875e6);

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

        // Pre-maturity partial AMM drip: unwind a 200k PT chunk (6 decimals) below Pendle's 96% cap -> queue -> claim
        // Also verifies that the -5.5% ConstantOracle 0.945 haircut pop (~+$8k) is vested over 24h with 0 instant jump!
        uint256 navPreDrip = backstop.totalAssets();
        uint256 unvestedPreDrip = backstop.unvestedProfit();
        (uint256 susdatOut, uint256 queuedId) = backstop.settleHeldPt(PENDLE_SUSDAT_MKT, 200_000e6, 175_000e18);
        require(susdatOut >= 175_000e18 && queuedId != 0, "partial PT drip failed");
        require(backstop.unvestedProfit() > unvestedPreDrip + 5_000e6, "PT-sUSDat haircut pop did not vest");
        require(backstop.totalAssets() <= navPreDrip + 10, "PT-sUSDat haircut pop leaked before vesting");
        _processQueueTokenOnFork(queuedId);
        uint256 usdatClaimed = backstop.claimProcessedNft(queuedId);
        require(usdatClaimed > 175_000e6, "partial PT drip USDat claim too low");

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

        uint128 shares = _createLiquidatablePosition(MARKET_PT_USDAT_USDC, 3_532_391e6);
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
                    maxUsdcToDeploy: 3_550_000e6,
                    minUnderlyingOut: 0,
                    minVaultProfitUsdc: 60_000e6,
                    keeperRewardUsdc: 5_000e6,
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
        require(usdcReturned > usdcDeployed + 80_000e6, "PT-USDat realized profit too low");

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

    // ============ Proof 5: Processed sWR NFT Discount (40 bps > 25 bps Max Curve Unwind) ============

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

        // Unwind claimed USDat directly on Curve and verify strictly positive realized profit
        uint256 usdatBal = IERC20(USDAT).balanceOf(address(backstop));
        uint256 usdcOut = backstop.unwindUsdatViaCurve(usdatBal, 0);
        require(usdcOut > paidUsdc, "processed NFT -> Curve unwind lost money");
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

    // ============ Proof 14: Basic Safety Reverts ============

    function testBackstopSafetyReverts() external {
        VM.expectRevert(SaturnBackstopVault.BadCallback.selector);
        backstop.onMorphoLiquidate(1e6, bytes(""));

        VM.expectPartialRevert(SaturnBackstopVault.NftNotTracked.selector);
        backstop.claimProcessedNft(999_999);

        VM.expectPartialRevert(SaturnBackstopVault.NftNotTracked.selector);
        backstop.refreshNftMinSharePrice(999_999);
    }
}
