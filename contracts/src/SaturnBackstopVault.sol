// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {
    IERC20,
    IMorpho,
    IPendleMarket,
    IPendleRouterV4,
    ICurveStablePool,
    ICurve3Pool,
    IUniswapSwapRouter02,
    SafeERC20
} from "./SaturnMorphoLiquidator.sol";

interface IERC20TransferFrom is IERC20 {
    function transferFrom(address sender, address recipient, uint256 amount) external returns (bool);
}

interface IAaveV3Pool {
    function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode) external;
    function withdraw(address asset, uint256 amount, address to) external returns (uint256);
}

interface IStakedUSDatVault is IERC20 {
    function convertToAssets(uint256 shares) external view returns (uint256);
    function previewRedeem(uint256 shares) external view returns (uint256);
    function baseRedemptionFeeBps() external view returns (uint16);
    function requestRedeem(uint256 shares, uint256 minSharePrice) external returns (uint256 requestId);
    function isRestricted(address account) external view returns (bool);
}

interface IWithdrawalQueue {
    enum RequestStatus {
        NULL,
        Requested,
        InProgress,
        Processed,
        Claimed,
        Cancelled
    }

    struct Request {
        uint256 shares;
        uint256 usdatOwed;
        uint256 timestamp;
        uint256 minSharePrice;
        RequestStatus status;
    }

    function requests(uint256 tokenId)
        external
        view
        returns (
            uint256 shares,
            uint256 usdatOwed,
            uint256 timestamp,
            uint256 minSharePrice,
            RequestStatus status
        );

    function ownerOf(uint256 tokenId) external view returns (address);
    function transferFrom(address from, address to, uint256 tokenId) external;
    function updateMinSharePrice(uint256 tokenId, uint256 newMinSharePrice) external;
    function claim(uint256 tokenId) external returns (uint256 amount);
}

interface IMorphoOraclePrice {
    function price() external view returns (uint256);
}

interface IChainlinkFeed {
    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}

interface ICurve3PoolQuote is ICurve3Pool {
    function get_dy(int128 i, int128 j, uint256 dx) external view returns (uint256);
    function price_oracle(uint256 i) external view returns (uint256);
    function last_price(uint256 i) external view returns (uint256);
}

/// @title SaturnBackstopVault
/// @notice Permissionless, immutable, yield-bearing USDC backstop vault for Saturn (sUSDat / PT-sUSDat / PT-USDat).
/// @dev Combines three 2017-2021 economic primitives rebuilt for 2026 DeFi + agentic keepers:
///      1. Yield-bearing idle capital (Aave v3 aEthUSDC): LPs earn baseline USDC yield while waiting for events.
///      2. Pooled liquidation backstop (KeeperDAO / Stability Pool): atomically withdraws USDC from Aave v3 inside
///         Morpho Blue's `onMorphoLiquidate` callback to clear whale sUSDat, PT-sUSDat, and PT-USDat positions
///         on canonical Saturn Morpho markets, queuing seized sUSDat into WithdrawalQueueERC721 (with `minSharePrice=0`
///         so crash drawdowns never brick settlement) and supporting `holdPtToMaturity` to bypass Pendle's 96% cap.
///      3. Instant-exit queue discount clearing (Veil early-payout): buys transferable WithdrawalQueueERC721 (`sWR`)
///         NFTs for instant USDC at a utilization-curved discount while reserving >=50% of vault NAV and 48/64 NFT
///         slots exclusively for Morpho liquidations, with a $5,000 minimum ticket to prevent dust-NFT slot griefing.
///      4. Anti-JIT MEV defense: linear 24-hour vesting on realized non-Aave profits + 1-hour deposit hold lock
///         prevent same-block deposit/liquidate/redeem sandwiches.
///      5. Fail-closed oracle behavior: while holding active sUSDat, pending sWR, or PT-sUSDat, `totalAssets()` reads
///         `StakedUSDat.convertToAssets()` / Morpho's canonical oracle, intentionally failing closed during a weekend
///         `STRConPriceOracle.FeedDeviation()` freeze rather than permitting stale-NAV deposit/withdraw arbitrage.
///      REFERENCE IMPLEMENTATION — UNAUDITED. Do not deploy with production funds without an independent audit.
contract SaturnBackstopVault {

    // ============ Errors ============

    error ActiveExecution();
    error BadCallback();
    error BlockExpired(uint256 currentBlock, uint256 maxBlock);
    error DepositLocked(uint256 unlockTimestamp);
    error InstantExitBelowMinimum(uint256 netClaimUsdat, uint256 minClaimUsdat);
    error InsufficientAllowance();
    error InsufficientBalance();
    error InsufficientLiquidUsdc(uint256 requested, uint256 available);
    error InsufficientOutput(uint256 actual, uint256 minimum);
    error InsufficientVaultProfit(uint256 expectedOut, uint256 requiredOut);
    error InvalidAmount();
    error InvalidAmountSpec();
    error InvalidNftStatus(uint8 status);
    error InvalidPendleMarket(address pendleMarket);
    error InvalidReceiver();
    error KeeperRewardTooHigh(uint256 requested, uint256 maxAllowed);
    error MaxActiveNftsReached();
    error MaxInstantExitNftsReached();
    error NftNotTracked(uint256 tokenId);
    error NothingToLiquidate();
    error PartialQueueChunkBelowMinimum(uint256 expectedUsdat, uint256 minChunkUsdat);
    error PtNotTracked(address pendleMarket);
    error RestrictedSender();
    error SolverPriorityActive(uint256 unlockTimestamp);
    error SpotQueueNotReady();
    error UnauthorizedErc721(address sender);
    error UnsupportedMarket(bytes32 marketId);
    error UtilizationLimitExceeded(uint256 projectedUtilBps, uint256 maxUtilBps);

    // ============ Events ============

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    event Deposit(address indexed sender, address indexed owner, uint256 assets, uint256 shares);
    event Withdraw(
        address indexed sender,
        address indexed receiver,
        address indexed owner,
        uint256 assets,
        uint256 shares
    );
    event BackstopLiquidationExecuted(
        bytes32 indexed marketId,
        address indexed borrower,
        address indexed keeper,
        address collateralToken,
        address loanToken,
        uint256 seizedCollateral,
        uint256 repaidLoanAssets,
        uint256 usdcDeployed,
        uint256 expectedNetUsdat,
        uint256 queuedTokenId,
        uint256 keeperRewardUsdc
    );
    event QueuedNftPurchased(
        uint256 indexed tokenId,
        address indexed seller,
        uint256 netClaimUsdat,
        uint256 usdcPaid,
        uint256 discountBps
    );
    event QueuedNftMinPriceRefreshed(uint256 indexed tokenId);
    event QueuedNftClaimed(uint256 indexed tokenId, uint256 usdatClaimed);
    event InactiveNftPruned(uint256 indexed tokenId, uint8 status);
    event SpotSusdatQueued(uint256 indexed tokenId, uint256 susdatShares, uint256 expectedUsdat);
    event HeldPtSettled(
        address indexed pendleMarket,
        uint256 ptAmount,
        address underlyingToken,
        uint256 underlyingReceived,
        uint256 queuedTokenId
    );
    event UsdatUnwoundViaCurve(uint256 usdatIn, uint256 usdcOut);
    event UsdatFilledForUsdc(address indexed filler, uint256 usdatOut, uint256 usdcIn);

    // ============ Mainnet Constants ============

    address private constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address private constant SUSDAT = 0xD166337499E176bbC38a1FBd113Ab144e5bd2Df7;
    address private constant WITHDRAWAL_QUEUE = 0x4Bc9FEC04F0F95e9b42a3EF18F3C96fB57923D2e;
    address private constant USDAT = 0x23238f20b894f29041f48D88eE91131C395Aaa71;
    address private constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address private constant USDT = 0xdAC17F958D2ee523a2206206994597C13D831ec7;
    address private constant AUSD = 0x00000000eFE302BEAA2b3e6e1b18d08D69a9012a;

    address private constant AAVE_V3_POOL = 0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2;
    address private constant AAVE_ETH_USDC = 0x98C23E9d8f34FEFb1B7BD6a91B7FF122F4e16F5c;

    address private constant PENDLE_ROUTER_V4 = 0x888888888889758F76e7103c6CbF23ABbF58F946;
    address private constant PENDLE_SUSDAT_MKT = 0xb6FE0F0811931A38Aa97534BaC3C147437223e38;
    address private constant PENDLE_USDAT_MKT = 0x4cCF6deB3d1895373f604b418fF55d8AdAE8b846;
    address private constant PT_SUSDAT = 0x0b985C624Bb2949432cce77cfD246F01390A0517;
    address private constant PT_USDAT = 0xba96292eE7673E3b546cC90dB6d97111Cd9A314F;
    address private constant PT_SUSDAT_USDC_ORACLE = 0xf8D5E47A54DA277F3D6b8946D8D87969469CDC4D;
    address private constant PT_USDAT_USDC_ORACLE = 0x034f45AcCB8949e55366BEc6d4023d1C1E372Dad;
    address private constant PENDLE_SUSDAT_TWAP_ORACLE = 0x4B5cDfA62998d3347FEBA8374A24D6eaf99BB61E;
    address private constant CHAINLINK_PYUSD_USD = 0x8f1dF6D7F2db73eECE86a18b4381F4707b918FB1;
    address private constant CURVE_USDAT_USDC = 0xF4d0CF32908b2C7f1021339c43Df0F77f06896d7;
    address private constant CURVE_3POOL = 0xbEbc44782C7dB0a1A60Cb6fe97d0b483032FF1C7;
    address private constant UNISWAP_ROUTER = 0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45;

    uint24 private constant UNI_USDC_AUSD_FEE = 100; // 0.01%

    // ============ Canonical Ethereum Saturn Morpho Blue Markets (Allowlist) ============
    // Prevents malicious/permissionless Morpho Blue markets with forged oracles from draining the vault.
    // Future Pendle maturities require deploying a fresh immutable vault or a timelocked allowlist upgrade.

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

    // ============ Risk & Pricing Parameters (Immutable) ============

    uint256 private constant BPS = 10_000;
    uint256 private constant VIRTUAL_SHARES = 1e6;
    uint256 private constant VIRTUAL_ASSETS = 1e6;

    /// @notice Minimum net liquidation margin required for the vault (50 bps = 0.50%).
    uint256 private constant MIN_LIQUIDATION_SPREAD_BPS = 50;
    /// @notice Maximum share of realized liquidation spread payable to the triggering keeper (20%).
    uint256 private constant MAX_KEEPER_SHARE_BPS = 2_000;
    /// @notice Instant-exit discount range for pending `Requested` sWR NFTs (75 bps -> 250 bps).
    uint256 private constant BASE_QUEUE_DISCOUNT_BPS = 75;
    uint256 private constant MAX_QUEUE_DISCOUNT_BPS = 250;
    /// @notice Flat discount for already-`Processed` sWR NFTs (40 bps > 10 bps max Curve unwind discount).
    uint256 public constant PROCESSED_NFT_DISCOUNT_BPS = 40;
    /// @notice Hard utilization ceiling for instant-exit NFT purchases (50% Processed; 25% unprocessed Requested).
    uint256 private constant MAX_INSTANT_EXIT_UTIL_BPS = 5_000;
    uint256 private constant MAX_REQUESTED_EXIT_UTIL_BPS = 2_500;
    /// @notice Seasoned LP withdrawal emergency floors (65% total instant-exit; 35% Requested) so normal purchase-cap
    ///         usage leaves ~39%-47% immediate cash liquidity for honest LPs while blocking whale exit-drain attacks.
    uint256 private constant MAX_TOTAL_WITHDRAW_UTIL_BPS = 6_500;
    uint256 private constant MAX_REQUESTED_WITHDRAW_UTIL_BPS = 3_500;
    /// @notice Minimum net claim size ($5,000 USDat) for instant-exit NFT purchases (blocks dust-NFT slot griefing).
    uint256 private constant MIN_INSTANT_EXIT_CLAIM_USDAT = 5_000e6;
    /// @notice Max slots usable by instant-exit NFTs (leaves 48/64 slots reserved strictly for Morpho liquidations).
    uint256 private constant MAX_INSTANT_EXIT_NFTS = 16;
    /// @notice Max slippage allowed when permissionlessly unwinding USDat -> USDC on Curve (10 bps).
    uint256 public constant MAX_CURVE_UNWIND_DISCOUNT_BPS = 10;
    /// @notice Fixed arb spread when a whitelisted MM / PYUSDx solver fills vault USDat for USDC (5 bps).
    uint256 private constant PAR_FILL_FEE_BPS = 5;
    /// @notice Priority window giving 5 bps PYUSDx solvers first look at arrived USDat before Curve unwind opens.
    uint256 private constant SOLVER_PRIORITY_WINDOW = 2 hours;
    /// @notice Hard peg cap above 1:1 par when sourcing USDT on Curve 3pool (10 bps) and AUSD on UniV3 1bp (5 bps).
    uint256 private constant MAX_STABLE_SWAP_PREMIUM_BPS = 10;
    uint256 private constant MAX_AUSD_SWAP_PREMIUM_BPS = 5;
    /// @notice Max AMM slippage net of baseRedemptionFeeBps() below Pendle 900s TWAP for pre-maturity PT-sUSDat unwinds (12 bps).
    uint256 private constant MAX_PT_SUSDAT_AMM_SLIPPAGE_BPS = 12;
    /// @notice Minimum non-zero PT remainder after partial settleHeldPt (blocks 1-wei slot-stranding).
    uint256 private constant MIN_PT_REMAINDER = 15e6;
    /// @notice Minimum sUSDat shares required by StakedUSDat.requestRedeem().
    uint256 private constant MIN_SPOT_QUEUE_SHARES = 10e18;
    /// @notice Minimum immediate-mint threshold ($100k, or TVL/16) preventing 64-slot slicing DoS on whale liquidations.
    uint256 private constant MIN_IMMEDIATE_NFT_USDAT = 100_000e6;
    /// @notice Cooldown between <$100k batched spot-sUSDat queue flushes (caps small-batch rate at 4 NFTs/day).
    uint256 private constant SPOT_QUEUE_COOLDOWN = 6 hours;
    /// @notice Anti-JIT profit vesting window (24h linear ramp prevents same-block sandwich profit extraction).
    uint256 private constant PROFIT_VESTING_PERIOD = 24 hours;
    /// @notice Anti-JIT minimum hold lock after depositing (blocks same-block/flash deposit-redeem sandwiches).
    uint256 private constant DEPOSIT_LOCK_PERIOD = 1 hours;
    /// @notice Bounds gas cost of totalAssets() NFT enumeration.
    uint256 private constant MAX_ACTIVE_NFTS = 64;
    uint256 private constant ORACLE_PRICE_SCALE = 1e36;

    // ============ ERC-20 / ERC-4626 Storage ============

    string public constant name = "Saturn Liquidation Backstop USDC";
    string public constant symbol = "sbUSDC";
    uint8 public constant decimals = 6;

    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    mapping(address => uint256) private lastDepositTimestamp;

    // ============ Anti-JIT Profit Vesting & Settlement Batching ============

    uint256 private vestingProfitAmount;
    uint256 private vestingStart;
    uint256 private vestingDuration;
    uint256 public trackedSpotSusdat;
    uint256 private trackedUsdat;
    uint256 private trackedUsdt;
    uint256 private spotSusdatOldestTimestamp;
    uint256 private lastSpotQueueTimestamp;
    uint256 private lastUsdatArrivalTimestamp;
    uint256 public instantExitUsdat;
    uint256 public instantExitRequestedShares;
    uint256 private instantExitPendingRequeueShares;
    mapping(uint256 => uint256) private instantExitNftShares;

    // ============ Vault Settlement Tracking ============

    uint256 private trackedPtSusdat;
    uint256 private trackedPtUsdat;

    uint256[] private activeTokenIds;
    mapping(uint256 => uint256) private activeTokenIndexPlusOne;

    // Transient callback context (zeroed automatically per tx on Cancun; hash-validated in onMorphoLiquidate)
    uint256 private transient locked;
    bytes32 private transient expectedCallbackHash;
    address private transient cbCollateralToken;
    address private transient cbUnderlyingToken;
    address private transient cbPendleMarket;
    address private transient cbPendleYt;
    address private transient cbLoanToken;
    address private transient cbOracle;
    uint256 private transient cbMaxUsdcToDeploy;
    uint256 private transient cbMinUnderlyingOut;
    uint256 private transient cbStartingCollatBal;
    uint256 private transient cbHoldPt;

    // Transient result written during Morpho callback and read immediately after liquidate() returns
    uint256 private transient lastCallbackUsdcDeployed;
    uint256 private transient lastCallbackExpectedUsdat;
    uint256 private transient lastCallbackQueuedTokenId;

    // ============ Structs ============

    struct BackstopLiquidationParams {
        bytes32 marketId;
        address borrower;
        address pendleMarket; // address(0) for spot sUSDat; Pendle market address for PT-sUSDat / PT-USDat
        uint256 seizedAssets; // Set exactly one of seizedAssets or repaidShares
        uint256 repaidShares;
        uint256 maxUsdcToDeploy; // Upper bound on USDC pulled from Aave v3 for loan repayment
        uint256 minUnderlyingOut; // Min sUSDat/USDat from Pendle Router (0 if spot sUSDat or holdPtToMaturity)
        uint256 minVaultProfitUsdc; // Min net profit (expectedValueUsdc - usdcDeployed - keeperReward)
        uint256 keeperRewardUsdc; // Requested USDC bounty to `keeper` (capped at 20% of gross profit)
        uint256 maxBlock; // Block deadline (0 = none)
        address keeper; // Bounty receiver (address(0) if keeperRewardUsdc == 0)
        bool holdPtToMaturity; // True = retain seized PT directly (bypasses Pendle 96% AMM proportion cap!)
    }

    modifier nonReentrant() {
        _lock();
        _;
        _unlock();
    }

    function _lock() internal {
        if (locked != 0) revert ActiveExecution();
        locked = 1;
    }

    function _unlock() internal {
        locked = 0;
    }

    // ============ ERC-721 Receiver ============

    function onERC721Received(address, address, uint256, bytes calldata) external view returns (bytes4) {
        if (msg.sender != WITHDRAWAL_QUEUE) revert UnauthorizedErc721(msg.sender);
        if (locked == 0) revert ActiveExecution();
        return this.onERC721Received.selector;
    }

    // ============ Market Allowlist View ============

    function isApprovedMarket(bytes32 marketId) public pure returns (bool) {
        return marketId == MARKET_SUSDAT_USDC || marketId == MARKET_SUSDAT_USDT || marketId == MARKET_SUSDAT_AUSD
            || marketId == MARKET_PT_SUSDAT_USDC || marketId == MARKET_PT_USDAT_USDC
            || marketId == MARKET_PT_USDAT_USDT;
    }

    // ============ ERC-20 Methods ============

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _transferShares(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        _spendAllowance(from, amount);
        _transferShares(from, to, amount);
        return true;
    }

    function _spendAllowance(address owner, uint256 amount) internal {
        uint256 allowed = allowance[owner][msg.sender];
        if (allowed != type(uint256).max) {
            if (allowed < amount) revert InsufficientAllowance();
            allowance[owner][msg.sender] = allowed - amount;
        }
    }

    function _transferShares(address from, address to, uint256 amount) internal {
        if (to == address(0) || to == address(this)) revert InvalidReceiver();
        uint256 lastDep = lastDepositTimestamp[from];
        // Unconditionally block share transfers during full 24h seasoning so attackers cannot deposit while idle,
        // wait 1h, transfer to a fresh wallet, and bypass the 50% liquidation-reserve guard.
        if (lastDep != 0 && block.timestamp < lastDep + PROFIT_VESTING_PERIOD) {
            revert DepositLocked(lastDep + PROFIT_VESTING_PERIOD);
        }
        uint256 bal = balanceOf[from];
        if (bal < amount) revert InsufficientBalance();
        balanceOf[from] = bal - amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
    }

    function _requireUnlocked(address account) internal view {
        uint256 lastDep = lastDepositTimestamp[account];
        if (lastDep != 0 && block.timestamp < lastDep + DEPOSIT_LOCK_PERIOD) {
            revert DepositLocked(lastDep + DEPOSIT_LOCK_PERIOD);
        }
    }

    // ============ ERC-4626 Views ============

    function asset() external pure returns (address) {
        return USDC;
    }

    /// @notice Liquid USDC immediately available for withdrawals or Morpho liquidations (idle + Aave v3 aEthUSDC).
    function liquidUsdc() public view returns (uint256) {
        return _bal(USDC) + _bal(AAVE_ETH_USDC);
    }

    function _bal(address token) internal view returns (uint256 b) {
        (b,) = _staticUint(token, abi.encodeCall(IERC20.balanceOf, (address(this))), false);
    }

    function _usdatEma() internal view returns (uint256 v) {
        (v,) = _staticUint(CURVE_USDAT_USDC, abi.encodeCall(ICurve3PoolQuote.price_oracle, (0)), false);
    }

    function _chainlinkLatest(address feed) internal view returns (bool ok, int256 ans, uint256 upd) {
        bytes memory ret;
        (ok, ret) = feed.staticcall(abi.encodeCall(IChainlinkFeed.latestRoundData, ()));
        if (ok && ret.length >= 160) {
            (, ans,, upd,) = abi.decode(ret, (uint80, int256, uint256, uint256, uint80));
        } else {
            ok = false;
        }
    }

    function _pyusdFresh() internal view returns (bool fresh, uint256 pyPx) {
        (bool ok, int256 pyAns, uint256 pyUpd) = _chainlinkLatest(CHAINLINK_PYUSD_USD);
        if (ok && pyAns > 0 && block.timestamp <= pyUpd + 26 hours) {
            return (true, uint256(pyAns) * 1e10);
        }
    }

    function _usdatNavPrice() internal view returns (uint256 px) {
        px = _usdatEma();
        (bool fresh, uint256 pyPx) = _pyusdFresh();
        if (fresh && pyPx < px) px = pyPx;
    }

    function _usdatPriceGuard() internal view returns (uint256 px, uint256 navPx) {
        navPx = _usdatEma();
        px = navPx;
        (uint256 lp,) = _staticUint(CURVE_USDAT_USDC, abi.encodeCall(ICurve3PoolQuote.last_price, (0)), false);
        if (lp < px) px = lp;
        (uint256 spRaw,) = _staticUint(CURVE_USDAT_USDC, abi.encodeCall(ICurve3PoolQuote.get_dy, (1, 0, 1_000e6)), false);
        uint256 sp = spRaw * 1e9;
        if (sp < px) px = sp;
        (bool fresh, uint256 pyPx) = _pyusdFresh();
        if (!fresh) return (0, navPx);
        if (pyPx < navPx) navPx = pyPx;
        if (pyPx < px) px = pyPx;
    }

    function _curve3GetDy(int128 i, int128 j, uint256 dx) internal view returns (uint256 v) {
        (v,) = _staticUint(CURVE_3POOL, abi.encodeCall(ICurve3PoolQuote.get_dy, (i, j, dx)), false);
    }

    function _oraclePrice(address oracle) internal view returns (uint256 v) {
        (v,) = _staticUint(oracle, abi.encodeCall(IMorphoOraclePrice.price, ()), false);
    }

    function _isExpired(address pendleMarket) internal view returns (bool) {
        (uint256 v,) = _staticUint(pendleMarket, abi.encodeCall(IPendleMarket.isExpired, ()), false);
        return v != 0;
    }

    function _uncounted(address token, uint256 tracked) internal view returns (uint256) {
        uint256 actual = _bal(token);
        return actual > tracked ? actual - tracked : 0;
    }

    function _min(uint256 a, uint256 b) internal pure returns (uint256) {
        return a < b ? a : b;
    }

    function _ieProRata(uint256 ieSh, uint256 totalSh, uint256 amount) internal pure returns (uint256) {
        return (totalSh > ieSh && totalSh != 0) ? (amount * ieSh) / totalSh : amount;
    }

    function _scaleUsdat(uint256 amount, uint256 price) internal pure returns (uint256) {
        return price < 1e18 ? (amount * price) / 1e18 : amount;
    }

    function _staticUint(address target, bytes memory callData, bool softFail)
        internal
        view
        returns (uint256 val, bool fellBack)
    {
        (bool ok, bytes memory ret) = target.staticcall(callData);
        if (ok && ret.length >= 32) return (abi.decode(ret, (uint256)), false);
        if (softFail) return (0, true);
        assembly {
            revert(add(ret, 32), mload(ret))
        }
    }

    function _readQueueRequest(uint256 tokenId)
        internal
        view
        returns (uint256 shares, uint256 usdatOwed, IWithdrawalQueue.RequestStatus status)
    {
        (shares, usdatOwed,,, status) = IWithdrawalQueue(WITHDRAWAL_QUEUE).requests(tokenId);
    }

    function _usdatOnlyNav() internal view returns (uint256) {
        (uint256 ptUsdVal,) = _ptValueUsdat(trackedPtUsdat, PT_USDAT_USDC_ORACLE, trackedPtUsdat < MIN_PT_REMAINDER);
        uint256 usdatPart = trackedUsdat + ptUsdVal;
        return liquidUsdc() + trackedUsdt + (usdatPart != 0 ? _scaleUsdat(usdatPart, _usdatNavPrice()) : 0);
    }

    function _snapshotNav(bool includeStrc) internal view returns (uint256) {
        return includeStrc ? grossAssets() : _usdatOnlyNav();
    }

    function _tokenCall(address token, bytes memory data) internal {
        (bool ok, bytes memory res) = token.call(data);
        if (!ok || (res.length != 0 && !abi.decode(res, (bool)))) {
            bytes4 sel;
            assembly {
                sel := mload(add(data, 32))
            }
            revert SafeERC20.TokenCallFailed(token, sel);
        }
    }

    function _approve(address token, address spender, uint256 amount) internal {
        if (amount != 0) _tokenCall(token, abi.encodeCall(IERC20.approve, (spender, 0)));
        _tokenCall(token, abi.encodeCall(IERC20.approve, (spender, amount)));
    }

    function _safeTransfer(address token, address to, uint256 amount) internal {
        _tokenCall(token, abi.encodeCall(IERC20.transfer, (to, amount)));
    }

    function activeNftCount() external view returns (uint256) {
        return activeTokenIds.length;
    }

    function activePtCount() external view returns (uint256) {
        return (trackedPtSusdat != 0 ? 1 : 0) + (trackedPtUsdat != 0 ? 1 : 0);
    }

    /// @notice Remaining unvested portion of non-Aave liquidation / instant-exit profits.
    function unvestedProfit() public view returns (uint256) {
        uint256 amt = vestingProfitAmount;
        uint256 dur = vestingDuration;
        if (amt == 0 || dur == 0) return 0;
        uint256 elapsed = block.timestamp - vestingStart;
        if (elapsed >= dur) return 0;
        return (amt * (dur - elapsed)) / dur;
    }

    function _ptValueUsdat(uint256 ptBal, address oracle, bool softFail)
        internal
        view
        returns (uint256 val, bool fellBack)
    {
        if (ptBal == 0) return (0, false);
        uint256 p;
        (p, fellBack) = _staticUint(oracle, abi.encodeCall(IMorphoOraclePrice.price, ()), softFail);
        val = (ptBal * p) / ORACLE_PRICE_SCALE;
    }

    function _susdatValueUsdat(uint256 shares, bool softFail) internal view returns (uint256 val, bool fellBack) {
        if (shares == 0) return (0, false);
        uint256 gross;
        (gross, fellBack) = _staticUint(SUSDAT, abi.encodeCall(IStakedUSDatVault.convertToAssets, (shares)), softFail);
        if (fellBack) return (0, true);
        (uint256 baseFee,) = _staticUint(SUSDAT, abi.encodeCall(IStakedUSDatVault.baseRedemptionFeeBps, ()), false);
        uint256 fee = (gross * baseFee + BPS - 1) / BPS;
        val = gross > fee ? gross - fee : 0;
    }

    function _grossNavState()
        internal
        view
        returns (uint256 total, uint256 depositGross, uint256 ieMinNav, bool depositUnsafeFallback)
    {
        uint256 cashBase = liquidUsdc() + trackedUsdt;
        (uint256 ptUsdVal,) = _ptValueUsdat(trackedPtUsdat, PT_USDAT_USDC_ORACLE, trackedPtUsdat < MIN_PT_REMAINDER);
        uint256 usdatTotal = trackedUsdat + ptUsdVal;

        uint256 pendingShares;
        uint256 cancelledSusdat;
        uint256 claimedUsdat;
        uint256 ieUnclaimedUsdat;
        uint256 ieClaimedUsdat;
        uint256 iePricedShares;
        uint256 len = activeTokenIds.length;
        for (uint256 i; i < len; ++i) {
            uint256 tid = activeTokenIds[i];
            (uint256 shares, uint256 usdatOwed, IWithdrawalQueue.RequestStatus status) = _readQueueRequest(tid);
            if (
                status == IWithdrawalQueue.RequestStatus.Processed
                    || (
                        (
                            status == IWithdrawalQueue.RequestStatus.Requested
                                || status == IWithdrawalQueue.RequestStatus.InProgress
                        ) && usdatOwed != 0
                    )
            ) {
                usdatTotal += usdatOwed;
                uint256 ieSh = instantExitNftShares[tid];
                if (ieSh != 0) {
                    iePricedShares += ieSh;
                    ieUnclaimedUsdat += _ieProRata(ieSh, shares, usdatOwed);
                }
            } else if (
                status == IWithdrawalQueue.RequestStatus.Requested
                    || status == IWithdrawalQueue.RequestStatus.InProgress
            ) {
                pendingShares += shares;
            } else if (status == IWithdrawalQueue.RequestStatus.Cancelled && shares != 0) {
                cancelledSusdat += shares;
            } else if (status == IWithdrawalQueue.RequestStatus.Claimed && usdatOwed != 0) {
                claimedUsdat += usdatOwed;
                uint256 ieSh = instantExitNftShares[tid];
                if (ieSh != 0) {
                    iePricedShares += ieSh;
                    ieClaimedUsdat += _ieProRata(ieSh, shares, usdatOwed);
                }
            }
        }

        if (claimedUsdat != 0) {
            uint256 addUsdat = _min(claimedUsdat, _uncounted(USDAT, trackedUsdat));
            usdatTotal += addUsdat;
            ieUnclaimedUsdat += _min(ieClaimedUsdat, addUsdat);
        }

        uint256 spotSusdat = trackedSpotSusdat;
        if (cancelledSusdat != 0) {
            spotSusdat += _min(cancelledSusdat, _uncounted(SUSDAT, spotSusdat));
        }
        uint256 totalSusdat = pendingShares + spotSusdat;
        uint256 ema = (usdatTotal != 0 || totalSusdat != 0 || trackedPtSusdat != 0) ? _usdatNavPrice() : 1e18;

        // Enforce one shared combined 5 bps materiality cap across all STRC-oracle buckets (PT-sUSDat + pending + spot)
        // Base denominator includes all STRC-independent assets (USDC + USDT + USDat + PT-USDat + Processed NFTs)
        uint256 nonStrcBase = cashBase + _scaleUsdat(usdatTotal, ema);
        uint256 combinedStrc = (trackedPtSusdat * 1e12) + totalSusdat;
        uint256 strcDustCap = (nonStrcBase / 2_000) * 1e12;
        uint256 minFloor = trackedPtSusdat != 0 ? MIN_PT_REMAINDER * 1e12 : MIN_SPOT_QUEUE_SHARES;
        if (strcDustCap < minFloor) strcDustCap = minFloor;
        bool strcSoftFail = combinedStrc < strcDustCap;

        (uint256 ptSusVal, bool ptFb) = _ptValueUsdat(trackedPtSusdat, PT_SUSDAT_USDC_ORACLE, strcSoftFail);
        (uint256 susVal, bool susFb) = _susdatValueUsdat(totalSusdat, strcSoftFail);
        usdatTotal += ptSusVal + susVal;
        // Decouple deposit pricing from >$10-$15 weekend soft-fail: withdrawals stay live up to 5 bps,
        // while deposits fail closed so attackers cannot buy shares at a $0-fallback NAV before Monday open!
        depositUnsafeFallback = (ptFb || susFb) && combinedStrc >= minFloor;

        total = cashBase + _scaleUsdat(usdatTotal, ema);
        // Price USDat-denominated assets at 1:1 par for new deposits (defeats 1h lagging-EMA recovery & fillUsdatForUsdc arb)
        depositGross = cashBase + usdatTotal;

        // Live mark-to-market instant-exit reserve floor (scales proportionally with STRC & USDat EMA drawdowns,
        // and transitions seamlessly across Requested -> Processed (unclaimed) -> Claimed with zero gap!)
        uint256 ieReqSh = instantExitRequestedShares;
        uint256 ieUsdatRaw = instantExitUsdat;
        if (ieReqSh != 0 || ieUsdatRaw != 0 || ieUnclaimedUsdat != 0) {
            uint256 unpricedReq = ieReqSh > iePricedShares ? ieReqSh - iePricedShares : 0;
            uint256 cappedReqSh = unpricedReq < totalSusdat ? unpricedReq : totalSusdat;
            uint256 rawReqUsd =
                susFb ? (cappedReqSh / 1e12) : (totalSusdat != 0 ? (susVal * cappedReqSh) / totalSusdat : 0);
            uint256 ieReqUsd = _scaleUsdat(rawReqUsd, ema);
            uint256 cappedUsdat = ieUsdatRaw < trackedUsdat ? ieUsdatRaw : trackedUsdat;
            uint256 ieUsdatUsd = _scaleUsdat(cappedUsdat + ieUnclaimedUsdat, ema);
            uint256 reqMin = (ieReqUsd * BPS) / MAX_REQUESTED_WITHDRAW_UTIL_BPS;
            uint256 totMin = ((ieReqUsd + ieUsdatUsd) * BPS) / MAX_TOTAL_WITHDRAW_UTIL_BPS;
            ieMinNav = reqMin > totMin ? reqMin : totMin;
        }
    }

    /// @notice Gross mark-to-market NAV before subtracting unvested anti-JIT profit.
    /// @dev Uses internal tracked balances for sUSDat, USDat, USDT, and held PTs so unsolicited donations
    ///      (including depegged USDat/PT-USDat or small self-liquidations) can never inflate NAV or brick weekend freezes.
    function grossAssets() public view returns (uint256 total) {
        (total,,,) = _grossNavState();
    }

    function _ptSusdatTwapNet(uint256 ptAmount, uint256 extraSlipBps, bool revertOnInvalid)
        internal
        view
        returns (uint256)
    {
        (bool ok, int256 twapPrice,) = _chainlinkLatest(PENDLE_SUSDAT_TWAP_ORACLE);
        (uint256 feeBps,) = _staticUint(SUSDAT, abi.encodeCall(IStakedUSDatVault.baseRedemptionFeeBps, ()), false);
        uint256 totalBps = feeBps + extraSlipBps;
        if (!ok || twapPrice <= 0 || totalBps >= BPS) {
            if (revertOnInvalid) revert InsufficientOutput(0, 1);
            return 0;
        }
        return (ptAmount * uint256(twapPrice) * (BPS - totalBps)) / (1e18 * BPS);
    }

    function _ptDepositUplift() internal view returns (uint256 uplift) {
        uint256 ptBal = trackedPtSusdat;
        if (ptBal < MIN_PT_REMAINDER) return 0;
        uint256 oracleVal = (ptBal * _oraclePrice(PT_SUSDAT_USDC_ORACLE)) / ORACLE_PRICE_SCALE;
        uint256 twapVal = _ptSusdatTwapNet(ptBal, 0, false);
        if (twapVal > oracleVal) {
            uplift = twapVal - oracleVal;
        }
    }

    /// @notice Share-pricing ERC-4626 NAV (grossAssets minus unvested anti-JIT profits).
    function totalAssets() public view returns (uint256) {
        uint256 gross = grossAssets();
        uint256 unvested = unvestedProfit();
        return gross > unvested ? gross - unvested : 0;
    }

    function convertToShares(uint256 assets) public view returns (uint256) {
        return (assets * (totalSupply + VIRTUAL_SHARES)) / (totalAssets() + VIRTUAL_ASSETS);
    }

    function convertToAssets(uint256 shares) public view returns (uint256) {
        return (shares * (totalAssets() + VIRTUAL_ASSETS)) / (totalSupply + VIRTUAL_SHARES);
    }

    /// @notice Prices new deposits against par-marked `depositGross + _ptDepositUplift()` (immune to lagging-EMA recovery
    ///         dilution), failing closed if STRC oracle fallback zeroed >=$10-$15 of STRC exposure on a weekend freeze.
    function previewDeposit(uint256 assets) public view returns (uint256) {
        (, uint256 depositGross,, bool depositUnsafeFallback) = _grossNavState();
        if (depositUnsafeFallback) revert InsufficientOutput(0, 1);
        return (assets * (totalSupply + VIRTUAL_SHARES)) / (depositGross + _ptDepositUplift() + VIRTUAL_ASSETS);
    }

    function previewRedeem(uint256 shares) external view returns (uint256) {
        return convertToAssets(shares);
    }

    function _withdrawableCash() internal view returns (uint256) {
        uint256 aBal = _bal(AAVE_ETH_USDC);
        (uint256 poolCash,) = _staticUint(USDC, abi.encodeCall(IERC20.balanceOf, (AAVE_ETH_USDC)), false);
        return _bal(USDC) + _min(aBal, poolCash);
    }

    function _maxLiquidExit(address owner) internal view returns (uint256) {
        uint256 lastDep = lastDepositTimestamp[owner];
        if (lastDep != 0 && block.timestamp < lastDep + DEPOSIT_LOCK_PERIOD) return 0;
        uint256 avail = _withdrawableCash();
        bool unseasoned = lastDep != 0 && block.timestamp < lastDep + PROFIT_VESTING_PERIOD;
        // Require full 24h seasoning while Requested instant-exit NFTs are open (blocks 1h Aave-neutral fee dilution)
        if (unseasoned && instantExitRequestedShares != 0) return 0;
        if (!unseasoned && instantExitRequestedShares == 0 && instantExitUsdat == 0) return avail;
        (uint256 nav,, uint256 ieMinNav,) = _grossNavState();
        uint256 cap = avail;
        if (ieMinNav != 0) {
            uint256 ieCap = nav > ieMinNav ? nav - ieMinNav : 0;
            if (ieCap < cap) cap = ieCap;
        }
        if (unseasoned) {
            uint256 liq = liquidUsdc();
            if (liq < nav) {
                uint256 illiquid = nav - liq;
                uint256 unseasCap = liq > illiquid ? liq - illiquid : 0;
                if (unseasCap < cap) cap = unseasCap;
            }
        }
        return cap;
    }

    function maxWithdraw(address owner) public view returns (uint256) {
        uint256 avail = _maxLiquidExit(owner);
        if (avail == 0) return 0;
        uint256 bal = balanceOf[owner];
        // Consistent with sole-LP vesting release in withdraw(): quote against grossAssets() when sole LP
        uint256 nav = bal == totalSupply ? grossAssets() : totalAssets();
        if (nav == 0) return 0;
        uint256 ownerAssets = (bal * (nav + VIRTUAL_ASSETS)) / (totalSupply + VIRTUAL_SHARES);
        return ownerAssets < avail ? ownerAssets : avail;
    }

    function maxRedeem(address owner) external view returns (uint256) {
        uint256 avail = _maxLiquidExit(owner);
        if (avail == 0) return 0;
        uint256 ownerShares = balanceOf[owner];
        uint256 maxByLiquidity;
        if (ownerShares == totalSupply) {
            uint256 gross = grossAssets();
            // Never quote 100% totalSupply when >$1 illiquid assets remain or share price < 1.0 (VIRTUAL_ASSETS bound)
            maxByLiquidity = (gross <= avail + 1e6 && avail >= totalSupply)
                ? ownerShares
                : (avail * (totalSupply + VIRTUAL_SHARES)) / (gross + VIRTUAL_ASSETS);
        } else {
            maxByLiquidity = convertToShares(avail);
        }
        return ownerShares < maxByLiquidity ? ownerShares : maxByLiquidity;
    }

    /// @notice Current vault deployment utilization in bps based on gross NAV.
    function utilizationBps() public view returns (uint256) {
        uint256 nav = grossAssets();
        if (nav == 0) return 0;
        uint256 liq = liquidUsdc();
        if (liq >= nav) return 0;
        return ((nav - liq) * BPS) / nav;
    }

    /// @notice Quotes the exact USDC payout and midpoint-utilization discount bps for selling an sWR NFT.
    function quoteQueuedNft(uint256 tokenId)
        public
        view
        returns (uint256 usdcPayout, uint256 netClaimUsdat, uint256 discountBps, uint8 status)
    {
        (uint256 usdatPx,) = _usdatPriceGuard();
        (usdcPayout, netClaimUsdat, discountBps, status,) = _quoteQueuedNft(tokenId, usdatPx);
    }

    function _quoteQueuedNft(uint256 tokenId, uint256 usdatPx)
        internal
        view
        returns (uint256 usdcPayout, uint256 netClaimUsdat, uint256 discountBps, uint8 status, uint256 shares)
    {
        uint256 usdatOwed;
        IWithdrawalQueue.RequestStatus st;
        (shares, usdatOwed, st) = _readQueueRequest(tokenId);
        status = uint8(st);

        uint256 claimUsd;
        if (st == IWithdrawalQueue.RequestStatus.Processed) {
            netClaimUsdat = usdatOwed;
            claimUsd = _scaleUsdat(netClaimUsdat, usdatPx);
            discountBps = PROCESSED_NFT_DISCOUNT_BPS;
        } else if (st == IWithdrawalQueue.RequestStatus.Requested && usdatOwed == 0) {
            // Use live previewRedeem() (300 bps off-hours Elevated fee + 75-250 bps discount = 375-550 bps > 300 bps
            // oracle band) so permissionless sellers cannot arb stale off-hours STRC NAV via buyQueuedNft().
            netClaimUsdat = IStakedUSDatVault(SUSDAT).previewRedeem(shares);
            claimUsd = _scaleUsdat(netClaimUsdat, usdatPx);
            uint256 nav = grossAssets();
            uint256 liq = liquidUsdc();
            uint256 illiquid = nav > liq ? nav - liq : 0;
            uint256 utilBefore = nav == 0 ? 0 : (illiquid * BPS) / nav;
            uint256 utilAfter = nav == 0 ? BPS : ((illiquid + claimUsd) * BPS) / nav;
            if (utilAfter > BPS) utilAfter = BPS;
            uint256 effUtil = (utilBefore + utilAfter) / 2;
            uint256 slope = effUtil >= MAX_REQUESTED_EXIT_UTIL_BPS
                ? (MAX_QUEUE_DISCOUNT_BPS - BASE_QUEUE_DISCOUNT_BPS)
                : ((MAX_QUEUE_DISCOUNT_BPS - BASE_QUEUE_DISCOUNT_BPS) * effUtil) / MAX_REQUESTED_EXIT_UTIL_BPS;
            discountBps = BASE_QUEUE_DISCOUNT_BPS + slope;
        } else {
            revert InvalidNftStatus(status);
        }

        usdcPayout = (claimUsd * (BPS - discountBps)) / BPS;
    }

    // ============ ERC-4626 Deposit / Withdraw ============

    function deposit(uint256 assets, address receiver) external nonReentrant returns (uint256 shares) {
        if (assets == 0) revert InvalidAmount();
        // Enforce self-deposit so a griefer cannot call deposit(1, victim) to reset victim's DEPOSIT_LOCK_PERIOD
        if (receiver != msg.sender) revert InvalidReceiver();

        shares = previewDeposit(assets);
        if (shares == 0) revert InvalidAmount();

        _safeTransferFrom(USDC, msg.sender, address(this), assets);
        _trySupplyToAave(_bal(USDC));

        lastDepositTimestamp[receiver] = block.timestamp;
        totalSupply += shares;
        balanceOf[receiver] += shares;
        emit Transfer(address(0), receiver, shares);
        emit Deposit(msg.sender, receiver, assets, shares);
    }

    function withdraw(uint256 assets, address receiver, address owner) external nonReentrant returns (uint256 shares) {
        if (assets == 0) revert InvalidAmount();
        if (balanceOf[owner] == totalSupply && vestingProfitAmount != 0) {
            vestingProfitAmount = 0;
        }
        uint256 tot = totalAssets();
        if (tot == 0) revert InvalidAmount();
        uint256 num = assets * (totalSupply + VIRTUAL_SHARES);
        uint256 den = tot + VIRTUAL_ASSETS;
        shares = (num + den - 1) / den;
        _finishExit(owner, receiver, assets, shares);
    }

    function redeem(uint256 shares, address receiver, address owner) external nonReentrant returns (uint256 assets) {
        if (shares == 0) revert InvalidAmount();
        if (balanceOf[owner] == totalSupply) {
            uint256 gross = grossAssets();
            uint256 avail = _maxLiquidExit(owner);
            if (shares < totalSupply || avail >= gross || gross > avail + 1e6 || avail < totalSupply) {
                // Release vesting on partial sole-LP exit or fully-liquid exit; if >$1 illiquid assets remain on
                // full exit, releasing vesting makes assets > avail so _finishExit reverts InsufficientLiquidUsdc.
                if (vestingProfitAmount != 0) vestingProfitAmount = 0;
            } else {
                // Strictly bounded to <= $1 3pool USDT dust when avail >= totalSupply so sole LP exits cleanly
                vestingProfitAmount = gross - avail;
                vestingStart = block.timestamp;
                vestingDuration = PROFIT_VESTING_PERIOD;
            }
        }
        assets = convertToAssets(shares);
        if (assets == 0) revert InvalidAmount();
        _finishExit(owner, receiver, assets, shares);
    }

    function _finishExit(address owner, address receiver, uint256 assets, uint256 shares) internal {
        if (receiver == address(0) || receiver == address(this)) revert InvalidReceiver();
        _requireUnlocked(owner);
        uint256 avail = _withdrawableCash();
        if (assets > avail) revert InsufficientLiquidUsdc(assets, avail);
        uint256 maxExit = _maxLiquidExit(owner);
        if (assets > maxExit) {
            revert UtilizationLimitExceeded(BPS, MAX_INSTANT_EXIT_UTIL_BPS);
        }
        _burnSharesFrom(owner, shares);
        _withdrawUsdcTo(assets, receiver);
        emit Withdraw(msg.sender, receiver, owner, assets, shares);
    }

    function _burnSharesFrom(address owner, uint256 shares) internal {
        if (msg.sender != owner) {
            _spendAllowance(owner, shares);
        }
        uint256 bal = balanceOf[owner];
        if (bal < shares) revert InsufficientBalance();
        balanceOf[owner] = bal - shares;
        totalSupply -= shares;
        emit Transfer(owner, address(0), shares);
    }

    // ============ Core Action 1: Permissionless Morpho Backstop Liquidation ============

    /// @notice Atomically liquidates an unhealthy position on an allowlisted canonical Saturn Morpho market.
    function liquidateToBackstop(BackstopLiquidationParams calldata params)
        external
        nonReentrant
        returns (
            uint256 seizedCollateral,
            uint256 repaidAssets,
            uint256 usdcDeployed,
            uint256 expectedNetUsdat,
            uint256 queuedTokenId
        )
    {
        if (!isApprovedMarket(params.marketId)) revert UnsupportedMarket(params.marketId);
        // Multi-source circuit-breaker: Curve EMA, prior-block last_price, live spot, and Chainlink PYUSD/USD >= $0.985
        (uint256 effUsdatPrice,) = _usdatPriceGuard();
        if (effUsdatPrice < 0.985e18) revert InsufficientOutput(effUsdatPrice, 0.985e18);
        if (params.maxBlock != 0 && block.number > params.maxBlock) {
            revert BlockExpired(block.number, params.maxBlock);
        }
        if (
            (params.seizedAssets == 0) == (params.repaidShares == 0)
                || params.seizedAssets == type(uint256).max || params.repaidShares == type(uint256).max
        ) {
            revert InvalidAmountSpec();
        }
        if (params.keeperRewardUsdc != 0 && (params.keeper == address(0) || params.keeper == address(this))) {
            revert InvalidReceiver();
        }

        IMorpho.MarketParams memory mp = IMorpho(MORPHO).idToMarketParams(params.marketId);

        address underlyingToken;
        address pendleYt;
        if (mp.collateralToken == SUSDAT) {
            if (params.pendleMarket != address(0)) revert InvalidPendleMarket(params.pendleMarket);
            underlyingToken = SUSDAT;
        } else {
            // Pin each allowlisted PT Morpho market to its single canonical Pendle market (blocks duplicate-PT inflation)
            bool isPtSus = params.marketId == MARKET_PT_SUSDAT_USDC;
            address expectedPendle = isPtSus ? PENDLE_SUSDAT_MKT : PENDLE_USDAT_MKT;
            if (params.pendleMarket != expectedPendle) revert InvalidPendleMarket(params.pendleMarket);
            (, address pt, address yt) = IPendleMarket(expectedPendle).readTokens();
            if (pt != mp.collateralToken) revert InvalidPendleMarket(expectedPendle);
            underlyingToken = isPtSus ? SUSDAT : USDAT;
            pendleYt = yt;
        }

        bool effectiveHoldPt = params.holdPtToMaturity && params.pendleMarket != address(0);

        (, uint128 liveBorrowShares, uint128 liveCollateral) =
            IMorpho(MORPHO).position(params.marketId, params.borrower);
        if (liveBorrowShares == 0 || liveCollateral == 0) revert NothingToLiquidate();

        uint256 clampedSeized =
            params.seizedAssets > liveCollateral ? liveCollateral : params.seizedAssets;
        uint256 clampedRepaid =
            params.repaidShares > liveBorrowShares ? liveBorrowShares : params.repaidShares;

        uint256 scaleNum = params.seizedAssets != 0 ? clampedSeized : clampedRepaid;
        uint256 scaleDen = params.seizedAssets != 0 ? params.seizedAssets : params.repaidShares;
        uint256 effMinUnderlying =
            scaleNum < scaleDen ? (params.minUnderlyingOut * scaleNum) / scaleDen : params.minUnderlyingOut;

        bool includeStrc = underlyingToken != USDAT;
        uint256 grossBefore = _snapshotNav(includeStrc);

        cbCollateralToken = mp.collateralToken;
        cbUnderlyingToken = underlyingToken;
        cbPendleMarket = params.pendleMarket;
        cbPendleYt = pendleYt;
        cbLoanToken = mp.loanToken;
        // Always pin PT-USDat valuation to the canonical USDC-quoted oracle (blocks USDT-depeg valuation drift)
        cbOracle = params.marketId == MARKET_PT_USDAT_USDT ? PT_USDAT_USDC_ORACLE : mp.oracle;
        cbMaxUsdcToDeploy = params.maxUsdcToDeploy;
        cbMinUnderlyingOut = effMinUnderlying;
        cbStartingCollatBal = _bal(mp.collateralToken);
        cbHoldPt = effectiveHoldPt ? 1 : 0;

        bytes memory encoded = abi.encode(params.marketId, params.borrower);
        expectedCallbackHash = keccak256(encoded);

        (seizedCollateral, repaidAssets) =
            IMorpho(MORPHO).liquidate(mp, params.borrower, clampedSeized, clampedRepaid, encoded);

        if (expectedCallbackHash != bytes32(0)) revert BadCallback();

        usdcDeployed = lastCallbackUsdcDeployed;
        expectedNetUsdat = lastCallbackExpectedUsdat;
        queuedTokenId = lastCallbackQueuedTokenId;

        // Block zero-capital dust-chunk griefing on partial liquidations (including sub-15-PT holdPtToMaturity dust)
        if (
            (!effectiveHoldPt && underlyingToken == SUSDAT && expectedNetUsdat < MIN_INSTANT_EXIT_CLAIM_USDAT)
                || (effectiveHoldPt && seizedCollateral < MIN_PT_REMAINDER)
        ) {
            (, uint128 remBorrowShares, uint128 remCollateral) =
                IMorpho(MORPHO).position(params.marketId, params.borrower);
            if (remBorrowShares != 0 && remCollateral != 0) {
                revert PartialQueueChunkBelowMinimum(
                    effectiveHoldPt ? seizedCollateral : expectedNetUsdat,
                    effectiveHoldPt ? MIN_PT_REMAINDER : MIN_INSTANT_EXIT_CLAIM_USDAT
                );
            }
        }
        // Hard profitability invariant in USDC terms (scaled by min($1, EMA, spot) to block depeg self-liquidation)
        uint256 expectedValueUsdc = _scaleUsdat(expectedNetUsdat, effUsdatPrice);
        uint256 minRequiredOut =
            usdcDeployed + ((usdcDeployed * MIN_LIQUIDATION_SPREAD_BPS) / BPS) + params.keeperRewardUsdc;
        uint256 callerRequiredOut = usdcDeployed + params.minVaultProfitUsdc + params.keeperRewardUsdc;
        if (callerRequiredOut > minRequiredOut) minRequiredOut = callerRequiredOut;
        if (expectedValueUsdc < minRequiredOut) {
            revert InsufficientVaultProfit(expectedValueUsdc, minRequiredOut);
        }

        uint256 grossProfit = expectedValueUsdc - usdcDeployed;

        // Bounded keeper bounty (max 20% of realized gross profit)
        if (params.keeperRewardUsdc != 0) {
            uint256 maxKeeperReward = (grossProfit * MAX_KEEPER_SHARE_BPS) / BPS;
            if (params.keeperRewardUsdc > maxKeeperReward) {
                revert KeeperRewardTooHigh(params.keeperRewardUsdc, maxKeeperReward);
            }
            _withdrawUsdcTo(params.keeperRewardUsdc, params.keeper);
        }

        // Opportunistically sweep tracked USDT change (> $1) back to USDC when 3pool is within 10 bps
        if (mp.loanToken == USDT) {
            _sweepTrackedUsdt();
        }

        // Re-park any idle USDC dust back into Aave v3 (gracefully stays idle if Aave supply cap is full)
        uint256 idleDust = _bal(USDC);
        if (idleDust != 0) {
            _trySupplyToAave(idleDust);
        }

        // Vest the exact measured gross NAV delta linearly over 24h -> 0-wei instant NAV jump for JIT attackers
        _vestNavDelta(grossBefore, includeStrc);

        emit BackstopLiquidationExecuted(
            params.marketId,
            params.borrower,
            params.keeper,
            mp.collateralToken,
            mp.loanToken,
            seizedCollateral,
            repaidAssets,
            usdcDeployed,
            expectedNetUsdat,
            queuedTokenId,
            params.keeperRewardUsdc
        );
    }

    /// @notice Morpho Blue liquidation callback. Pulls USDC from Aave v3 to repay debt and retains/queues collateral.
    function onMorphoLiquidate(uint256 repaidAssets, bytes calldata data) external {
        if (msg.sender != MORPHO || expectedCallbackHash == bytes32(0) || keccak256(data) != expectedCallbackHash) {
            revert BadCallback();
        }
        expectedCallbackHash = bytes32(0);

        address collat = cbCollateralToken;
        address under = cbUnderlyingToken;
        address pMkt = cbPendleMarket;
        uint256 startBal = cbStartingCollatBal;

        uint256 expectedUsdat;
        uint256 tokenId;
        if (cbHoldPt != 0) {
            uint256 seizedPt = _bal(collat) - startBal;
            if (collat == PT_SUSDAT) {
                trackedPtSusdat += seizedPt;
            } else {
                trackedPtUsdat += seizedPt;
            }
            expectedUsdat = (seizedPt * _oraclePrice(cbOracle)) / ORACLE_PRICE_SCALE;
        } else {
            uint256 underlyingAmount;
            uint256 seizedPt;
            if (pMkt != address(0)) {
                seizedPt = _bal(collat) - startBal;
                underlyingAmount =
                    _unwindPtViaPendle(pMkt, collat, cbPendleYt, under, seizedPt, cbMinUnderlyingOut);
            } else {
                underlyingAmount = _bal(SUSDAT) - startBal;
            }

            if (under == SUSDAT) {
                (expectedUsdat,) = _susdatValueUsdat(underlyingAmount, false);
                if (pMkt != address(0) && !_isExpired(pMkt)) {
                    uint256 twapFloor = _ptSusdatTwapFloor(seizedPt);
                    if (expectedUsdat < twapFloor) revert InsufficientOutput(expectedUsdat, twapFloor);
                }
                tokenId = _queueOrBatchSusdat(underlyingAmount, expectedUsdat);
            } else {
                expectedUsdat = underlyingAmount;
                if (pMkt != address(0) && !_isExpired(pMkt)) {
                    uint256 oracleFloor = (seizedPt * _oraclePrice(cbOracle)) / ORACLE_PRICE_SCALE;
                    if (expectedUsdat < oracleFloor) revert InsufficientOutput(expectedUsdat, oracleFloor);
                }
                _creditTrackedUsdat(underlyingAmount);
            }
        }

        address loanTok = cbLoanToken;
        uint256 usdcUsed = _sourceLoanTokenFromAave(loanTok, repaidAssets, cbMaxUsdcToDeploy);
        _approve(loanTok, MORPHO, repaidAssets);

        lastCallbackUsdcDeployed = usdcUsed;
        lastCallbackExpectedUsdat = expectedUsdat;
        lastCallbackQueuedTokenId = tokenId;
    }

    // ============ Core Action 2: Veil-Style Instant Exit for Queued sWR NFTs ============

    /// @notice Purchases a transferable WithdrawalQueueERC721 (`sWR`) NFT for instant USDC at a dynamic discount.
    /// @dev Enforces $5,000 minimum ticket, 16-slot instant-exit cap (48/64 slots reserved for Morpho liquidations),
    ///      and 50% hard utilization ceiling. Clears seller's minSharePrice to 0 so drawdowns cannot brick settlement.
    function buyQueuedNft(uint256 tokenId, uint256 minUsdcOut)
        external
        nonReentrant
        returns (uint256 usdcPaid, uint256 discountBps)
    {
        if (IStakedUSDatVault(SUSDAT).isRestricted(msg.sender)) revert RestrictedSender();
        // Multi-source circuit-breaker: Curve EMA, prior-block last_price, live spot, and Chainlink PYUSD/USD >= $0.997
        // (strictly tighter than 40 bps Processed NFT discount; blocks PYUSD depegs immediately and cross-block Curve flash lifts from block N+1)
        (uint256 effPrice, uint256 emaPrice) = _usdatPriceGuard();
        if (effPrice < 0.997e18) revert InsufficientOutput(effPrice, 0.997e18);

        uint256 netClaimUsdat;
        uint8 status;
        uint256 nftShares;
        (usdcPaid, netClaimUsdat, discountBps, status, nftShares) = _quoteQueuedNft(tokenId, effPrice);
        if (netClaimUsdat < MIN_INSTANT_EXIT_CLAIM_USDAT) {
            revert InstantExitBelowMinimum(netClaimUsdat, MIN_INSTANT_EXIT_CLAIM_USDAT);
        }
        if (usdcPaid < minUsdcOut) revert InsufficientOutput(usdcPaid, minUsdcOut);

        uint256 avail = liquidUsdc();
        if (usdcPaid > avail) revert InsufficientLiquidUsdc(usdcPaid, avail);

        // Enforce 50% hard reserve for Morpho liquidations (using EMA-marked NAV claim matching grossAssets so
        // the full off-hours spread vests over 24h instead of leaking unvested profit to JIT depositors)
        uint256 navBefore = grossAssets();
        uint256 navClaimUsdat = netClaimUsdat;
        if (status == uint8(IWithdrawalQueue.RequestStatus.Requested)) {
            (navClaimUsdat,) = _susdatValueUsdat(nftShares, false);
        }
        uint256 claimUsd = _scaleUsdat(navClaimUsdat, emaPrice);
        uint256 gain = claimUsd > usdcPaid ? claimUsd - usdcPaid : 0;
        uint256 navAfter = navBefore + gain;
        uint256 liqAfter = avail - usdcPaid;
        uint256 projectedUtilBps = navAfter == 0 ? BPS : ((navAfter - liqAfter) * BPS) / navAfter;
        uint256 maxUtil = status == uint8(IWithdrawalQueue.RequestStatus.Requested)
            ? MAX_REQUESTED_EXIT_UTIL_BPS
            : MAX_INSTANT_EXIT_UTIL_BPS;
        if (projectedUtilBps > maxUtil) {
            revert UtilizationLimitExceeded(projectedUtilBps, maxUtil);
        }

        if (status == uint8(IWithdrawalQueue.RequestStatus.Requested)) {
            // Reserve 48 of 64 NFT slots strictly for Morpho liquidations
            if (activeTokenIds.length >= MAX_INSTANT_EXIT_NFTS) revert MaxInstantExitNftsReached();
        }

        IWithdrawalQueue(WITHDRAWAL_QUEUE).transferFrom(msg.sender, address(this), tokenId);

        if (status == uint8(IWithdrawalQueue.RequestStatus.Processed)) {
            uint256 claimed = IWithdrawalQueue(WITHDRAWAL_QUEUE).claim(tokenId);
            if (claimed < netClaimUsdat) revert InsufficientOutput(claimed, netClaimUsdat);
            instantExitUsdat += claimed;
            _creditTrackedUsdat(claimed);
        } else {
            // Clear seller's limit price to 0 so STRC drawdowns can never brick settlement, and track exact
            // Requested sUSDat shares so live STRC & USDat EMA drawdowns scale the reserve floor proportionally.
            IWithdrawalQueue(WITHDRAWAL_QUEUE).updateMinSharePrice(tokenId, 0);
            instantExitNftShares[tokenId] = nftShares;
            instantExitRequestedShares += nftShares;
            _trackNft(tokenId);
        }

        // Vest captured instant-exit discount over 24h to block JIT sandwiches
        if (gain != 0) {
            _addVestingProfit(gain);
        }

        _withdrawUsdcTo(usdcPaid, msg.sender);

        emit QueuedNftPurchased(tokenId, msg.sender, netClaimUsdat, usdcPaid, discountBps);
    }

    // ============ Core Action 3: Permissionless Settlement & Unwind ============

    /// @notice Safety valve: permissionlessly zeroes minSharePrice on any tracked Requested sWR NFT.
    function refreshNftMinSharePrice(uint256 tokenId) external nonReentrant {
        if (activeTokenIndexPlusOne[tokenId] == 0) revert NftNotTracked(tokenId);
        IWithdrawalQueue(WITHDRAWAL_QUEUE).updateMinSharePrice(tokenId, 0);
        emit QueuedNftMinPriceRefreshed(tokenId);
    }

    /// @notice Batches accumulated `trackedSpotSusdat` into one sWR NFT immediately at whale scale (>= max($100k, TVL/16)),
    ///         every 6h once >= $5k, or after 24h for any >= 10 sUSDat batch (blocks 64-slot slicing DoS).
    function queueSpotSusdat() external nonReentrant returns (uint256 tokenId, uint256 expectedUsdat) {
        uint256 amt = trackedSpotSusdat;
        if (amt < MIN_SPOT_QUEUE_SHARES) revert InvalidAmount();
        if (activeTokenIds.length >= MAX_ACTIVE_NFTS) revert MaxActiveNftsReached();

        (expectedUsdat,) = _susdatValueUsdat(amt, false);
        uint256 immThreshold = _immediateNftThreshold();
        bool readyByWhaleSize = expectedUsdat >= immThreshold;
        bool readyByCooldown = expectedUsdat >= MIN_INSTANT_EXIT_CLAIM_USDAT
            && (lastSpotQueueTimestamp == 0 || block.timestamp >= lastSpotQueueTimestamp + SPOT_QUEUE_COOLDOWN);
        bool readyByAge = block.timestamp >= spotSusdatOldestTimestamp + 24 hours;
        if (!readyByWhaleSize && !readyByCooldown && !readyByAge) {
            revert SpotQueueNotReady();
        }

        trackedSpotSusdat = 0;
        spotSusdatOldestTimestamp = 0;
        lastSpotQueueTimestamp = block.timestamp;
        tokenId = IStakedUSDatVault(SUSDAT).requestRedeem(amt, 0);
        uint256 pendingRequeue = instantExitPendingRequeueShares;
        if (pendingRequeue != 0) {
            instantExitPendingRequeueShares = 0;
            instantExitNftShares[tokenId] = pendingRequeue;
        }
        _trackNft(tokenId);

        emit SpotSusdatQueued(tokenId, amt, expectedUsdat);
    }

    /// @notice Prunes any tracked sWR NFT whose status became Cancelled, Claimed, or NULL; re-tracks returned sUSDat/USDat.
    function pruneInactiveNft(uint256 tokenId) external nonReentrant {
        if (activeTokenIndexPlusOne[tokenId] == 0) revert NftNotTracked(tokenId);
        (uint256 shares, uint256 usdatOwed, IWithdrawalQueue.RequestStatus st) = _readQueueRequest(tokenId);
        if (
            st != IWithdrawalQueue.RequestStatus.Cancelled && st != IWithdrawalQueue.RequestStatus.Claimed
                && st != IWithdrawalQueue.RequestStatus.NULL
        ) {
            revert InvalidNftStatus(uint8(st));
        }

        uint256 credit = (st == IWithdrawalQueue.RequestStatus.Claimed && usdatOwed != 0)
            ? _min(usdatOwed, _uncounted(USDAT, trackedUsdat))
            : 0;

        uint256 reqShares = instantExitNftShares[tokenId];
        if (reqShares != 0) {
            delete instantExitNftShares[tokenId];
            if (st == IWithdrawalQueue.RequestStatus.Cancelled && shares != 0) {
                // Keep instantExitRequestedShares active until queueSpotSusdat() re-queues & settles returned sUSDat
                instantExitPendingRequeueShares += reqShares;
            } else {
                instantExitRequestedShares =
                    instantExitRequestedShares > reqShares ? instantExitRequestedShares - reqShares : 0;
                if (credit != 0) {
                    instantExitUsdat += _ieProRata(reqShares, shares, credit);
                }
            }
        }
        _untrackNft(tokenId);
        if (credit != 0) {
            _creditTrackedUsdat(credit);
        } else if (st == IWithdrawalQueue.RequestStatus.Cancelled && shares != 0) {
            trackedSpotSusdat += _min(shares, _uncounted(SUSDAT, trackedSpotSusdat));
            if (spotSusdatOldestTimestamp == 0) spotSusdatOldestTimestamp = block.timestamp;
        }

        emit InactiveNftPruned(tokenId, uint8(st));
    }

    /// @notice Permissionlessly settles held Pendle PT (1:1 zero-slippage redemption post-maturity, or
    ///         partial AMM drip pre-maturity when output clears conservative oracle + Pendle 900s TWAP floors).
    function settleHeldPt(address pendleMarket, uint256 ptAmount, uint256 minUnderlyingOut)
        external
        nonReentrant
        returns (uint256 underlyingReceived, uint256 queuedTokenId)
    {
        if (pendleMarket != PENDLE_SUSDAT_MKT && pendleMarket != PENDLE_USDAT_MKT) {
            revert InvalidPendleMarket(pendleMarket);
        }
        bool isSus = pendleMarket == PENDLE_SUSDAT_MKT;
        uint256 bal = isSus ? trackedPtSusdat : trackedPtUsdat;
        if (bal == 0) revert PtNotTracked(pendleMarket);

        if (ptAmount == type(uint256).max) ptAmount = bal;
        if (ptAmount == 0) revert InvalidAmount();
        if (ptAmount > bal) revert InsufficientBalance();
        uint256 rem = bal - ptAmount;
        if (rem != 0 && rem < MIN_PT_REMAINDER) revert PartialQueueChunkBelowMinimum(rem, MIN_PT_REMAINDER);

        address underTok = isSus ? SUSDAT : USDAT;
        (, address posPt, address posYt) = IPendleMarket(pendleMarket).readTokens();
        address posOracle = isSus ? PT_SUSDAT_USDC_ORACLE : PT_USDAT_USDC_ORACLE;
        bool expired = _isExpired(pendleMarket);
        uint256 oracleFloorUsd = expired ? 0 : (ptAmount * _oraclePrice(posOracle)) / ORACLE_PRICE_SCALE;
        uint256 grossBefore = _snapshotNav(isSus);

        if (isSus) {
            trackedPtSusdat = rem;
        } else {
            trackedPtUsdat = rem;
        }

        underlyingReceived =
            _unwindPtViaPendle(pendleMarket, posPt, posYt, underTok, ptAmount, minUnderlyingOut);

        if (isSus) {
            (uint256 expectedUsdat,) = _susdatValueUsdat(underlyingReceived, false);
            if (!expired) {
                uint256 twapFloor = _ptSusdatTwapFloor(ptAmount);
                uint256 floorUsd = twapFloor > oracleFloorUsd ? twapFloor : oracleFloorUsd;
                if (expectedUsdat < floorUsd) revert InsufficientOutput(expectedUsdat, floorUsd);
            }
            // Block zero-capital dust-NFT slot griefing on partial PT-sUSDat drips (tiny full sweeps batch to spot)
            if (ptAmount < bal && expectedUsdat < MIN_INSTANT_EXIT_CLAIM_USDAT) {
                revert PartialQueueChunkBelowMinimum(expectedUsdat, MIN_INSTANT_EXIT_CLAIM_USDAT);
            }
            queuedTokenId = _queueOrBatchSusdat(underlyingReceived, expectedUsdat);
        } else {
            if (ptAmount < bal && underlyingReceived < MIN_INSTANT_EXIT_CLAIM_USDAT) {
                revert PartialQueueChunkBelowMinimum(underlyingReceived, MIN_INSTANT_EXIT_CLAIM_USDAT);
            }
            if (!expired && underlyingReceived < oracleFloorUsd) {
                revert InsufficientOutput(underlyingReceived, oracleFloorUsd);
            }
            _creditTrackedUsdat(underlyingReceived);
        }

        // Vest any oracle-to-par / post-maturity gain linearly over 24h (mirrors liquidateToBackstop anti-JIT guard)
        _vestNavDelta(grossBefore, isSus);

        emit HeldPtSettled(pendleMarket, ptAmount, underTok, underlyingReceived, queuedTokenId);
    }

    /// @notice Claims USDat for any tracked sWR NFT once Saturn's operator has processed it.
    function claimProcessedNft(uint256 tokenId) external nonReentrant returns (uint256 usdatClaimed) {
        if (activeTokenIndexPlusOne[tokenId] == 0) revert NftNotTracked(tokenId);

        uint256 reqShares = instantExitNftShares[tokenId];
        uint256 totalNftShares;
        if (reqShares != 0) {
            (totalNftShares,,) = _readQueueRequest(tokenId);
        }
        usdatClaimed = IWithdrawalQueue(WITHDRAWAL_QUEUE).claim(tokenId);
        if (reqShares != 0) {
            delete instantExitNftShares[tokenId];
            instantExitRequestedShares =
                instantExitRequestedShares > reqShares ? instantExitRequestedShares - reqShares : 0;
            instantExitUsdat += _ieProRata(reqShares, totalNftShares, usdatClaimed);
        }
        _untrackNft(tokenId);
        _creditTrackedUsdat(usdatClaimed);

        emit QueuedNftClaimed(tokenId, usdatClaimed);
    }

    /// @notice Permissionlessly swaps settled USDat back to USDC via Curve StableSwapNG after the solver priority window.
    function unwindUsdatViaCurve(uint256 usdatAmount, uint256 minUsdcOut)
        external
        nonReentrant
        returns (uint256 usdcOut)
    {
        if (usdatAmount == 0) revert InvalidAmount();
        if (usdatAmount > trackedUsdat) revert InsufficientBalance();
        uint256 unlockAt = lastUsdatArrivalTimestamp + SOLVER_PRIORITY_WINDOW;
        if (lastUsdatArrivalTimestamp != 0 && block.timestamp < unlockAt) {
            revert SolverPriorityActive(unlockAt);
        }
        // Anchor Curve unwind to max(par - 10 bps, EMA - 5 bps) to block flash-loan self-sandwich extraction
        uint256 parFloor = (usdatAmount * (BPS - MAX_CURVE_UNWIND_DISCOUNT_BPS)) / BPS;
        uint256 emaFloor = (_scaleUsdat(usdatAmount, _usdatEma()) * (BPS - PAR_FILL_FEE_BPS)) / BPS;
        uint256 minAllowed = parFloor > emaFloor ? parFloor : emaFloor;
        uint256 floorOut = minUsdcOut > minAllowed ? minUsdcOut : minAllowed;

        trackedUsdat -= usdatAmount;
        uint256 usdcBefore = _bal(USDC);
        _approve(USDAT, CURVE_USDAT_USDC, usdatAmount);
        ICurveStablePool(CURVE_USDAT_USDC).exchange(1, 0, usdatAmount, floorOut);
        usdcOut = _bal(USDC) - usdcBefore;
        if (usdcOut < floorOut) revert InsufficientOutput(usdcOut, floorOut);

        _reconcileUsdatUnwind(usdatAmount, usdcOut);
        _trySupplyToAave(_bal(USDC));
        emit UsdatUnwoundViaCurve(usdatAmount, usdcOut);
    }

    /// @notice Zero-KYB par-unwind rail: any whitelisted PYUSDx MM/solver delivers USDC (at 1:1 minus 5 bps)
    ///         and receives USDat atomically, letting them unwrap USDat -> PYUSDx without requiring KYB on this vault.
    function fillUsdatForUsdc(uint256 usdatAmount) external nonReentrant returns (uint256 usdcIn) {
        if (usdatAmount == 0) revert InvalidAmount();
        if (usdatAmount > trackedUsdat) revert InsufficientBalance();

        trackedUsdat -= usdatAmount;
        usdcIn = (usdatAmount * (BPS - PAR_FILL_FEE_BPS) + BPS - 1) / BPS;
        if (usdcIn == 0) revert InvalidAmount();
        _safeTransferFrom(USDC, msg.sender, address(this), usdcIn);
        _reconcileUsdatUnwind(usdatAmount, usdcIn);
        _trySupplyToAave(_bal(USDC));

        _safeTransfer(USDAT, msg.sender, usdatAmount);
        emit UsdatFilledForUsdc(msg.sender, usdatAmount, usdcIn);
    }

    /// @notice Permissionlessly sweeps any tracked USDT change (> $1) back to USDC via Curve 3pool when within 10 bps.
    function sweepTrackedUsdt() external nonReentrant returns (uint256 usdtSwept) {
        usdtSwept = _sweepTrackedUsdt();
        if (usdtSwept != 0) _trySupplyToAave(_bal(USDC));
    }

    // ============ Internal Helpers ============

    function _sweepTrackedUsdt() internal returns (uint256 usdtChange) {
        usdtChange = trackedUsdt;
        if (usdtChange > 1e6) {
            uint256 minOut = (usdtChange * (BPS - MAX_STABLE_SWAP_PREMIUM_BPS)) / BPS;
            if (_curve3GetDy(2, 1, usdtChange) >= minOut) {
                trackedUsdt = 0;
                _approve(USDT, CURVE_3POOL, usdtChange);
                ICurve3Pool(CURVE_3POOL).exchange(2, 1, usdtChange, minOut);
                return usdtChange;
            }
        }
        return 0;
    }

    function _creditTrackedUsdat(uint256 amount) internal {
        uint256 prev = trackedUsdat;
        trackedUsdat = prev + amount;
        // Start the 2h solver priority window only when inventory crosses from <$5k to >=$5k,
        // preventing repeated >=$5k arrivals from indefinitely starving unwindUsdatViaCurve().
        if (prev < MIN_INSTANT_EXIT_CLAIM_USDAT && prev + amount >= MIN_INSTANT_EXIT_CLAIM_USDAT) {
            lastUsdatArrivalTimestamp = block.timestamp;
        }
    }

    function _reconcileUsdatUnwind(uint256 usdatAmount, uint256 usdcReceived) internal {
        uint256 ie = instantExitUsdat;
        if (ie != 0) {
            instantExitUsdat = ie > usdatAmount ? ie - usdatAmount : 0;
        }
        uint256 usdatVal = _scaleUsdat(usdatAmount, _usdatNavPrice());
        if (usdcReceived > usdatVal) {
            _addVestingProfit(usdcReceived - usdatVal);
        } else if (usdatVal > usdcReceived) {
            _consumeVestingLoss(usdatVal - usdcReceived);
        }
    }

    function _immediateNftThreshold() internal view returns (uint256) {
        uint256 tvlSlice = grossAssets() / 16;
        return tvlSlice > MIN_IMMEDIATE_NFT_USDAT ? tvlSlice : MIN_IMMEDIATE_NFT_USDAT;
    }

    function _queueOrBatchSusdat(uint256 susdatAmt, uint256 expectedUsdat) internal returns (uint256 tokenId) {
        // Only mint immediately at whale scale (>= max($100k, TVL/16)) -> caps immediate consumption to <= 16/64 slots.
        // Smaller liquidations/drips accumulate into `trackedSpotSusdat` and flush cleanly via rate-limited `queueSpotSusdat()`.
        if (expectedUsdat >= _immediateNftThreshold()) {
            if (activeTokenIds.length >= MAX_ACTIVE_NFTS) revert MaxActiveNftsReached();
            tokenId = IStakedUSDatVault(SUSDAT).requestRedeem(susdatAmt, 0);
            _trackNft(tokenId);
        } else {
            trackedSpotSusdat += susdatAmt;
            if (spotSusdatOldestTimestamp == 0) spotSusdatOldestTimestamp = block.timestamp;
        }
    }

    function _vestNavDelta(uint256 grossBefore, bool includeStrc) internal {
        uint256 grossAfter = _snapshotNav(includeStrc);
        if (grossAfter > grossBefore) {
            _addVestingProfit(grossAfter - grossBefore);
        }
    }

    function _ptSusdatTwapFloor(uint256 ptAmount) internal view returns (uint256) {
        return _ptSusdatTwapNet(ptAmount, MAX_PT_SUSDAT_AMM_SLIPPAGE_BPS, true);
    }

    function _addVestingProfit(uint256 addedProfit) internal {
        uint256 remaining = unvestedProfit();
        uint256 totalNew = remaining + addedProfit;
        if (remaining == 0) {
            vestingProfitAmount = addedProfit;
            vestingStart = block.timestamp;
            vestingDuration = PROFIT_VESTING_PERIOD;
            return;
        }
        uint256 elapsed = block.timestamp - vestingStart;
        uint256 remTime = elapsed < vestingDuration ? vestingDuration - elapsed : 0;
        uint256 newDur = ((remaining * remTime) + (addedProfit * PROFIT_VESTING_PERIOD)) / totalNew;
        vestingProfitAmount = totalNew;
        vestingStart = block.timestamp;
        vestingDuration = newDur == 0 ? 1 : newDur;
    }

    function _consumeVestingLoss(uint256 loss) internal {
        uint256 rem = unvestedProfit();
        if (rem == 0) return;
        if (rem <= loss) {
            vestingProfitAmount = 0;
            return;
        }
        vestingProfitAmount = (vestingProfitAmount * (rem - loss)) / rem;
    }

    function _unwindPtViaPendle(
        address pendleMarket,
        address pt,
        address yt,
        address underlyingToken,
        uint256 ptAmount,
        uint256 minUnderlyingOut
    ) internal returns (uint256 underlyingAmount) {
        _approve(pt, PENDLE_ROUTER_V4, ptAmount);

        IPendleRouterV4.TokenOutput memory output = IPendleRouterV4.TokenOutput({
            tokenOut: underlyingToken,
            minTokenOut: minUnderlyingOut,
            tokenRedeemSy: underlyingToken,
            pendleSwap: address(0),
            swapData: IPendleRouterV4.SwapData({
                swapType: IPendleRouterV4.SwapType.NONE,
                extRouter: address(0),
                extCalldata: bytes(""),
                needScale: false
            })
        });

        if (IPendleMarket(pendleMarket).isExpired()) {
            (underlyingAmount,) = IPendleRouterV4(PENDLE_ROUTER_V4).redeemPyToToken(
                address(this), yt, ptAmount, output
            );
        } else {
            IPendleRouterV4.LimitOrderData memory emptyLimit;
            (underlyingAmount,,) = IPendleRouterV4(PENDLE_ROUTER_V4).swapExactPtForToken(
                address(this), pendleMarket, ptAmount, output, emptyLimit
            );
        }
        if (underlyingAmount < minUnderlyingOut) {
            revert InsufficientOutput(underlyingAmount, minUnderlyingOut);
        }
    }

    function _sourceLoanTokenFromAave(address loanToken, uint256 repaidAssets, uint256 maxUsdcToDeploy)
        internal
        returns (uint256 usdcUsed)
    {
        if (loanToken == USDC) {
            if (repaidAssets > maxUsdcToDeploy) revert InsufficientOutput(maxUsdcToDeploy, repaidAssets);
            _withdrawUsdcTo(repaidAssets, address(this));
            return repaidAssets;
        }

        if (loanToken == USDT) {
            // Reuse only tracked vault USDT (ignores unsolicited depegged donations), always counting spent USDT in usdcUsed
            uint256 existingUsdt = trackedUsdt;
            uint256 usdtFromVault = existingUsdt < repaidAssets ? existingUsdt : repaidAssets;
            if (usdtFromVault != 0) trackedUsdt = existingUsdt - usdtFromVault;
            if (usdtFromVault == repaidAssets) {
                if (repaidAssets > maxUsdcToDeploy) revert InsufficientOutput(maxUsdcToDeploy, repaidAssets);
                return repaidAssets;
            }
            uint256 usdtShortfall = repaidAssets - usdtFromVault;
            uint256 remMaxUsdc = maxUsdcToDeploy > usdtFromVault ? maxUsdcToDeploy - usdtFromVault : 0;

            uint256 maxPegUsdc = ((usdtShortfall * (BPS + MAX_STABLE_SWAP_PREMIUM_BPS)) / BPS) + 100;
            uint256 capUsdc = remMaxUsdc < maxPegUsdc ? remMaxUsdc : maxPegUsdc;

            uint256 quoteOut = _curve3GetDy(1, 2, usdtShortfall);
            if (quoteOut == 0) revert InsufficientOutput(0, usdtShortfall);
            uint256 usdcNeeded = ((usdtShortfall * usdtShortfall) / quoteOut) + 100;
            uint256 checkOut = _curve3GetDy(1, 2, usdcNeeded);
            if (checkOut == 0) revert InsufficientOutput(0, usdtShortfall);
            if (checkOut < usdtShortfall || checkOut > usdtShortfall + 100) {
                uint256 pad = checkOut < usdtShortfall ? (usdtShortfall / 1e6) + 100 : 100;
                usdcNeeded = ((usdcNeeded * usdtShortfall) / checkOut) + pad;
            }
            if (usdcNeeded > capUsdc) revert InsufficientOutput(capUsdc, usdcNeeded);

            _withdrawUsdcTo(usdcNeeded, address(this));
            uint256 usdtBalBefore = _bal(USDT);
            _approve(USDC, CURVE_3POOL, usdcNeeded);
            ICurve3Pool(CURVE_3POOL).exchange(1, 2, usdcNeeded, usdtShortfall);
            uint256 usdtGot = _bal(USDT) - usdtBalBefore;
            if (usdtGot < usdtShortfall) revert InsufficientOutput(usdtGot, usdtShortfall);
            if (usdtGot > usdtShortfall) trackedUsdt += usdtGot - usdtShortfall;
            return usdtFromVault + usdcNeeded;
        }

        // AUSD via Uniswap v3 1bp exactOutputSingle (tighter +5 bps cap blocks atomic UniV3 self-sandwiching)
        uint256 maxPegAusd = ((repaidAssets * (BPS + MAX_AUSD_SWAP_PREMIUM_BPS)) / BPS) + 100;
        uint256 capAusd = maxUsdcToDeploy < maxPegAusd ? maxUsdcToDeploy : maxPegAusd;
        uint256 availLiq = _withdrawableCash();
        if (capAusd > availLiq) capAusd = availLiq;
        _withdrawUsdcTo(capAusd, address(this));
        _approve(USDC, UNISWAP_ROUTER, capAusd);
        usdcUsed = IUniswapSwapRouter02(UNISWAP_ROUTER).exactOutputSingle(
            IUniswapSwapRouter02.ExactOutputSingleParams({
                tokenIn: USDC,
                tokenOut: AUSD,
                fee: UNI_USDC_AUSD_FEE,
                recipient: address(this),
                amountOut: repaidAssets,
                amountInMaximum: capAusd,
                sqrtPriceLimitX96: 0
            })
        );
        _approve(USDC, UNISWAP_ROUTER, 0);
        return usdcUsed;
    }

    function _trySupplyToAave(uint256 amount) internal {
        _approve(USDC, AAVE_V3_POOL, amount);
        try IAaveV3Pool(AAVE_V3_POOL).supply(USDC, amount, address(this), 0) {} catch {
            _approve(USDC, AAVE_V3_POOL, 0);
        }
    }

    function _withdrawUsdcTo(uint256 amount, address recipient) internal {
        uint256 idle = _bal(USDC);
        if (idle >= amount) {
            if (recipient != address(this)) {
                _safeTransfer(USDC, recipient, amount);
            }
            return;
        }
        if (idle != 0 && recipient != address(this)) {
            _safeTransfer(USDC, recipient, idle);
        }
        uint256 fromAave = amount - idle;
        uint256 withdrawn = IAaveV3Pool(AAVE_V3_POOL).withdraw(USDC, fromAave, recipient);
        if (withdrawn < fromAave) revert InsufficientLiquidUsdc(fromAave, withdrawn);
    }

    function _trackNft(uint256 tokenId) internal {
        if (activeTokenIndexPlusOne[tokenId] != 0) return;
        activeTokenIds.push(tokenId);
        activeTokenIndexPlusOne[tokenId] = activeTokenIds.length;
    }

    function _untrackNft(uint256 tokenId) internal {
        uint256 idxPlusOne = activeTokenIndexPlusOne[tokenId];
        if (idxPlusOne == 0) return;
        uint256 idx = idxPlusOne - 1;
        uint256 lastIdx = activeTokenIds.length - 1;
        if (idx != lastIdx) {
            uint256 lastId = activeTokenIds[lastIdx];
            activeTokenIds[idx] = lastId;
            activeTokenIndexPlusOne[lastId] = idx + 1;
        }
        activeTokenIds.pop();
        delete activeTokenIndexPlusOne[tokenId];
    }

    function _safeTransferFrom(address token, address from, address to, uint256 amount) internal {
        _tokenCall(token, abi.encodeCall(IERC20TransferFrom.transferFrom, (from, to, amount)));
    }
}
