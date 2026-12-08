// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {
    IERC20,
    IMorpho,
    IPendleMarketFactory,
    IPendleMarket,
    IPendleSY,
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
    function previewRedeem(uint256 shares) external view returns (uint256);
    function redemptionFeeBps() external view returns (uint16);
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

interface ICurve3PoolQuote is ICurve3Pool {
    function get_dy(int128 i, int128 j, uint256 dx) external view returns (uint256);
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
///         `StakedUSDat.previewRedeem()` / Morpho's canonical oracle, intentionally failing closed during a weekend
///         `STRConPriceOracle.FeedDeviation()` freeze rather than permitting stale-NAV deposit/withdraw arbitrage.
///      REFERENCE IMPLEMENTATION — UNAUDITED. Do not deploy with production funds without an independent audit.
contract SaturnBackstopVault {
    using SafeERC20 for address;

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
    error MaxActivePtPositionsReached();
    error MaxInstantExitNftsReached();
    error NftNotTracked(uint256 tokenId);
    error NothingToLiquidate();
    error PartialQueueChunkBelowMinimum(uint256 expectedUsdat, uint256 minChunkUsdat);
    error PtNotTracked(address pendleMarket);
    error RestrictedSender();
    error UnauthorizedErc721(address sender);
    error UnsupportedCollateral(address collateralToken);
    error UnsupportedLoanToken(address loanToken);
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

    address public constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address public constant SUSDAT = 0xD166337499E176bbC38a1FBd113Ab144e5bd2Df7;
    address public constant WITHDRAWAL_QUEUE = 0x4Bc9FEC04F0F95e9b42a3EF18F3C96fB57923D2e;
    address public constant USDAT = 0x23238f20b894f29041f48D88eE91131C395Aaa71;
    address public constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address public constant USDT = 0xdAC17F958D2ee523a2206206994597C13D831ec7;
    address public constant AUSD = 0x00000000eFE302BEAA2b3e6e1b18d08D69a9012a;

    address public constant AAVE_V3_POOL = 0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2;
    address public constant AAVE_ETH_USDC = 0x98C23E9d8f34FEFb1B7BD6a91B7FF122F4e16F5c;

    address public constant PENDLE_ROUTER_V4 = 0x888888888889758F76e7103c6CbF23ABbF58F946;
    address public constant PENDLE_MARKET_FACTORY = 0x6d247b1c044fA1E22e6B04fA9F71Baf99EB29A9f;
    address public constant CURVE_USDAT_USDC = 0xF4d0CF32908b2C7f1021339c43Df0F77f06896d7;
    address public constant CURVE_3POOL = 0xbEbc44782C7dB0a1A60Cb6fe97d0b483032FF1C7;
    address public constant UNISWAP_ROUTER = 0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45;

    uint24 public constant UNI_USDC_AUSD_FEE = 100; // 0.01%

    // ============ Canonical Ethereum Saturn Morpho Blue Markets (Allowlist) ============
    // Prevents malicious/permissionless Morpho Blue markets with forged oracles from draining the vault.
    // Future Pendle maturities require deploying a fresh immutable vault or a timelocked allowlist upgrade.

    bytes32 public constant MARKET_SUSDAT_USDC =
        0x3c4a46caa1a56d375228b3bac4c744ff858e387c78e59c54ccfb32e251d00320;
    bytes32 public constant MARKET_SUSDAT_USDT =
        0x9c714afc680250b6f9ecf759bf1c66ae36830a883194017453c9cb9c123d901f;
    bytes32 public constant MARKET_SUSDAT_AUSD =
        0x582fdc4176da0ab5c65e086603ab9ecd9188e889e16efef6e35854cf14e15065;
    bytes32 public constant MARKET_PT_SUSDAT_USDC =
        0x7fb1a1db36cc77c1488cd79915ce05ee56c8d256515c20caae926ba74edc4687;
    bytes32 public constant MARKET_PT_USDAT_USDC =
        0xc7e49dd404825da16988955201ed22ecf8a7b25f0337db8a698d70d7a9f343ea;
    bytes32 public constant MARKET_PT_USDAT_USDT =
        0xd8dd3e1d051eee97d1353a113982afac90612c775f393edea45ef7f20caec489;

    // ============ Risk & Pricing Parameters (Immutable) ============

    uint256 public constant BPS = 10_000;
    uint256 public constant VIRTUAL_SHARES = 1e6;
    uint256 public constant VIRTUAL_ASSETS = 1e6;

    /// @notice Minimum net liquidation margin required for the vault (50 bps = 0.50%).
    uint256 public constant MIN_LIQUIDATION_SPREAD_BPS = 50;
    /// @notice Maximum share of realized liquidation spread payable to the triggering keeper (20%).
    uint256 public constant MAX_KEEPER_SHARE_BPS = 2_000;
    /// @notice Instant-exit discount range for pending `Requested` sWR NFTs (75 bps -> 250 bps).
    uint256 public constant BASE_QUEUE_DISCOUNT_BPS = 75;
    uint256 public constant MAX_QUEUE_DISCOUNT_BPS = 250;
    /// @notice Flat discount for already-`Processed` sWR NFTs (40 bps > 25 bps max Curve unwind discount).
    uint256 public constant PROCESSED_NFT_DISCOUNT_BPS = 40;
    /// @notice Hard utilization ceiling for instant-exit NFT purchases (50% reserved exclusively for liquidations).
    uint256 public constant MAX_INSTANT_EXIT_UTIL_BPS = 5_000;
    /// @notice Minimum net claim size ($5,000 USDat) for instant-exit NFT purchases (blocks dust-NFT slot griefing).
    uint256 public constant MIN_INSTANT_EXIT_CLAIM_USDAT = 5_000e6;
    /// @notice Max slots usable by instant-exit NFTs (leaves 48/64 slots reserved strictly for Morpho liquidations).
    uint256 public constant MAX_INSTANT_EXIT_NFTS = 16;
    /// @notice Max slippage allowed when permissionlessly unwinding USDat -> USDC on Curve (25 bps).
    uint256 public constant MAX_CURVE_UNWIND_DISCOUNT_BPS = 25;
    /// @notice Fixed arb spread when a whitelisted MM / PYUSDx solver fills vault USDat for USDC (5 bps).
    uint256 public constant PAR_FILL_FEE_BPS = 5;
    /// @notice Anti-JIT profit vesting window (24h linear ramp prevents same-block sandwich profit extraction).
    uint256 public constant PROFIT_VESTING_PERIOD = 24 hours;
    /// @notice Anti-JIT minimum hold lock after depositing (blocks same-block/flash deposit-redeem sandwiches).
    uint256 public constant DEPOSIT_LOCK_PERIOD = 1 hours;
    /// @notice Bounds gas cost of totalAssets() NFT and PT enumeration.
    uint256 public constant MAX_ACTIVE_NFTS = 64;
    uint256 public constant MAX_ACTIVE_PT_POSITIONS = 8;
    uint256 public constant ORACLE_PRICE_SCALE = 1e36;

    // ============ ERC-20 / ERC-4626 Storage ============

    string public constant name = "Saturn Liquidation Backstop USDC";
    string public constant symbol = "sbUSDC";
    uint8 public constant decimals = 6;

    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    mapping(address => uint256) public lastDepositTimestamp;

    // ============ Anti-JIT Profit Vesting ============

    uint256 public vestingProfitAmount;
    uint256 public vestingStart;

    // ============ Vault Settlement Tracking ============

    struct HeldPtPosition {
        address pendleMarket;
        address pt;
        address yt;
        address underlyingToken;
        address oracle;
    }

    uint256[] public activeTokenIds;
    mapping(uint256 => uint256) private activeTokenIndexPlusOne;

    HeldPtPosition[] public activePtPositions;
    mapping(address => uint256) private activePtIndexPlusOne;

    // Reentrancy & callback guards
    uint256 private locked;
    bytes32 private expectedCallbackHash;

    // Transient result written during Morpho callback and read immediately after liquidate() returns
    uint256 private lastCallbackUsdcDeployed;
    uint256 private lastCallbackExpectedUsdat;
    uint256 private lastCallbackQueuedTokenId;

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

    struct CallbackPayload {
        address collateralToken;
        address underlyingToken;
        address pendleMarket;
        address pendleYt;
        address loanToken;
        address oracle;
        uint256 maxUsdcToDeploy;
        uint256 minUnderlyingOut;
        uint256 startingCollateralBalance;
        bool holdPtToMaturity;
    }

    modifier nonReentrant() {
        if (locked != 0) revert ActiveExecution();
        locked = 1;
        _;
        locked = 0;
    }

    // ============ ERC-721 Receiver ============

    function onERC721Received(address, address, uint256, bytes calldata) external view returns (bytes4) {
        if (msg.sender != WITHDRAWAL_QUEUE) revert UnauthorizedErc721(msg.sender);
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
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) {
            if (allowed < amount) revert InsufficientAllowance();
            allowance[from][msg.sender] = allowed - amount;
        }
        _transferShares(from, to, amount);
        return true;
    }

    function _transferShares(address from, address to, uint256 amount) internal {
        if (to == address(0)) revert InvalidReceiver();
        _requireUnlocked(from);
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
        return IERC20(USDC).balanceOf(address(this)) + IERC20(AAVE_ETH_USDC).balanceOf(address(this));
    }

    function activeNftCount() external view returns (uint256) {
        return activeTokenIds.length;
    }

    function activePtCount() external view returns (uint256) {
        return activePtPositions.length;
    }

    /// @notice Remaining unvested portion of non-Aave liquidation / instant-exit profits.
    function unvestedProfit() public view returns (uint256) {
        uint256 amt = vestingProfitAmount;
        if (amt == 0) return 0;
        uint256 elapsed = block.timestamp - vestingStart;
        if (elapsed >= PROFIT_VESTING_PERIOD) return 0;
        return (amt * (PROFIT_VESTING_PERIOD - elapsed)) / PROFIT_VESTING_PERIOD;
    }

    /// @notice Gross mark-to-market NAV before subtracting unvested anti-JIT profit.
    /// @dev Intentionally fails closed if STRConPriceOracle reverts while holding sUSDat / pending sWR / PT-sUSDat.
    function grossAssets() public view returns (uint256 total) {
        total = liquidUsdc() + IERC20(USDAT).balanceOf(address(this)) + IERC20(USDT).balanceOf(address(this));

        uint256 spotSusdat = IERC20(SUSDAT).balanceOf(address(this));
        if (spotSusdat != 0) {
            total += IStakedUSDatVault(SUSDAT).previewRedeem(spotSusdat);
        }

        uint256 ptLen = activePtPositions.length;
        for (uint256 i; i < ptLen; ++i) {
            HeldPtPosition storage pos = activePtPositions[i];
            uint256 ptBal = IERC20(pos.pt).balanceOf(address(this));
            if (ptBal != 0) {
                uint256 oraclePrice = IMorphoOraclePrice(pos.oracle).price();
                total += (ptBal * oraclePrice) / ORACLE_PRICE_SCALE;
            }
        }

        uint256 len = activeTokenIds.length;
        for (uint256 i; i < len; ++i) {
            (uint256 shares, uint256 usdatOwed,,, IWithdrawalQueue.RequestStatus status) =
                IWithdrawalQueue(WITHDRAWAL_QUEUE).requests(activeTokenIds[i]);
            if (status == IWithdrawalQueue.RequestStatus.Processed) {
                total += usdatOwed;
            } else if (status == IWithdrawalQueue.RequestStatus.Requested) {
                total += IStakedUSDatVault(SUSDAT).previewRedeem(shares);
            }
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

    function previewDeposit(uint256 assets) external view returns (uint256) {
        return convertToShares(assets);
    }

    function previewRedeem(uint256 shares) external view returns (uint256) {
        return convertToAssets(shares);
    }

    function maxWithdraw(address owner) public view returns (uint256) {
        uint256 lastDep = lastDepositTimestamp[owner];
        if (lastDep != 0 && block.timestamp < lastDep + DEPOSIT_LOCK_PERIOD) return 0;
        uint256 ownerAssets = convertToAssets(balanceOf[owner]);
        uint256 avail = liquidUsdc();
        return ownerAssets < avail ? ownerAssets : avail;
    }

    function maxRedeem(address owner) external view returns (uint256) {
        uint256 lastDep = lastDepositTimestamp[owner];
        if (lastDep != 0 && block.timestamp < lastDep + DEPOSIT_LOCK_PERIOD) return 0;
        uint256 ownerShares = balanceOf[owner];
        uint256 maxByLiquidity = convertToShares(liquidUsdc());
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

    /// @notice Quotes the exact USDC payout and discount bps for selling a queued sWR NFT to the vault.
    function quoteQueuedNft(uint256 tokenId)
        public
        view
        returns (uint256 usdcPayout, uint256 netClaimUsdat, uint256 discountBps, uint8 status)
    {
        (uint256 shares, uint256 usdatOwed,,, IWithdrawalQueue.RequestStatus st) =
            IWithdrawalQueue(WITHDRAWAL_QUEUE).requests(tokenId);
        status = uint8(st);

        if (st == IWithdrawalQueue.RequestStatus.Processed) {
            netClaimUsdat = usdatOwed;
            discountBps = PROCESSED_NFT_DISCOUNT_BPS;
        } else if (st == IWithdrawalQueue.RequestStatus.Requested) {
            netClaimUsdat = IStakedUSDatVault(SUSDAT).previewRedeem(shares);
            uint256 util = utilizationBps();
            uint256 slope = util >= MAX_INSTANT_EXIT_UTIL_BPS
                ? (MAX_QUEUE_DISCOUNT_BPS - BASE_QUEUE_DISCOUNT_BPS)
                : ((MAX_QUEUE_DISCOUNT_BPS - BASE_QUEUE_DISCOUNT_BPS) * util) / MAX_INSTANT_EXIT_UTIL_BPS;
            discountBps = BASE_QUEUE_DISCOUNT_BPS + slope;
        } else {
            revert InvalidNftStatus(status);
        }

        usdcPayout = (netClaimUsdat * (BPS - discountBps)) / BPS;
    }

    // ============ ERC-4626 Deposit / Withdraw ============

    function deposit(uint256 assets, address receiver) external nonReentrant returns (uint256 shares) {
        if (assets == 0) revert InvalidAmount();
        // Enforce self-deposit so a griefer cannot call deposit(1, victim) to reset victim's DEPOSIT_LOCK_PERIOD
        if (receiver != msg.sender) revert InvalidReceiver();

        shares = convertToShares(assets);
        if (shares == 0) revert InvalidAmount();

        _safeTransferFrom(USDC, msg.sender, address(this), assets);
        _supplyToAave(assets);

        lastDepositTimestamp[receiver] = block.timestamp;
        totalSupply += shares;
        balanceOf[receiver] += shares;
        emit Transfer(address(0), receiver, shares);
        emit Deposit(msg.sender, receiver, assets, shares);
    }

    function withdraw(uint256 assets, address receiver, address owner) external nonReentrant returns (uint256 shares) {
        if (assets == 0) revert InvalidAmount();
        if (receiver == address(0)) revert InvalidReceiver();
        _requireUnlocked(owner);

        uint256 avail = liquidUsdc();
        if (assets > avail) revert InsufficientLiquidUsdc(assets, avail);

        uint256 num = assets * (totalSupply + VIRTUAL_SHARES);
        uint256 den = totalAssets() + VIRTUAL_ASSETS;
        shares = (num + den - 1) / den;

        _burnSharesFrom(owner, shares);
        _withdrawUsdcTo(assets, receiver);

        emit Withdraw(msg.sender, receiver, owner, assets, shares);
    }

    function redeem(uint256 shares, address receiver, address owner) external nonReentrant returns (uint256 assets) {
        if (shares == 0) revert InvalidAmount();
        if (receiver == address(0)) revert InvalidReceiver();
        _requireUnlocked(owner);

        assets = convertToAssets(shares);
        if (assets == 0) revert InvalidAmount();

        uint256 avail = liquidUsdc();
        if (assets > avail) revert InsufficientLiquidUsdc(assets, avail);

        _burnSharesFrom(owner, shares);
        _withdrawUsdcTo(assets, receiver);

        emit Withdraw(msg.sender, receiver, owner, assets, shares);
    }

    function _burnSharesFrom(address owner, uint256 shares) internal {
        if (msg.sender != owner) {
            uint256 allowed = allowance[owner][msg.sender];
            if (allowed != type(uint256).max) {
                if (allowed < shares) revert InsufficientAllowance();
                allowance[owner][msg.sender] = allowed - shares;
            }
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
        if (params.maxBlock != 0 && block.number > params.maxBlock) {
            revert BlockExpired(block.number, params.maxBlock);
        }
        if ((params.seizedAssets == 0) == (params.repaidShares == 0)) {
            revert InvalidAmountSpec();
        }
        if (params.keeperRewardUsdc != 0 && params.keeper == address(0)) {
            revert InvalidReceiver();
        }

        IMorpho.MarketParams memory mp = IMorpho(MORPHO).idToMarketParams(params.marketId);
        if (mp.loanToken != USDC && mp.loanToken != USDT && mp.loanToken != AUSD) {
            revert UnsupportedLoanToken(mp.loanToken);
        }

        address underlyingToken;
        address pendleYt;
        if (mp.collateralToken == SUSDAT) {
            if (params.pendleMarket != address(0)) revert InvalidPendleMarket(params.pendleMarket);
            underlyingToken = SUSDAT;
        } else {
            if (params.pendleMarket == address(0)) revert UnsupportedCollateral(mp.collateralToken);
            if (!IPendleMarketFactory(PENDLE_MARKET_FACTORY).isValidMarket(params.pendleMarket)) {
                revert InvalidPendleMarket(params.pendleMarket);
            }
            (address sy, address pt, address yt) = IPendleMarket(params.pendleMarket).readTokens();
            if (pt != mp.collateralToken) revert InvalidPendleMarket(params.pendleMarket);
            underlyingToken = IPendleSY(sy).yieldToken();
            if (underlyingToken != SUSDAT && underlyingToken != USDAT) {
                revert UnsupportedCollateral(mp.collateralToken);
            }
            pendleYt = yt;
        }

        bool effectiveHoldPt = params.holdPtToMaturity && params.pendleMarket != address(0);
        if (!effectiveHoldPt && underlyingToken == SUSDAT && activeTokenIds.length >= MAX_ACTIVE_NFTS) {
            revert MaxActiveNftsReached();
        }
        if (
            effectiveHoldPt && activePtIndexPlusOne[params.pendleMarket] == 0
                && activePtPositions.length >= MAX_ACTIVE_PT_POSITIONS
        ) {
            revert MaxActivePtPositionsReached();
        }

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

        uint256 grossBefore = grossAssets();

        CallbackPayload memory payload = CallbackPayload({
            collateralToken: mp.collateralToken,
            underlyingToken: underlyingToken,
            pendleMarket: params.pendleMarket,
            pendleYt: pendleYt,
            loanToken: mp.loanToken,
            oracle: mp.oracle,
            maxUsdcToDeploy: params.maxUsdcToDeploy,
            minUnderlyingOut: effMinUnderlying,
            startingCollateralBalance: IERC20(mp.collateralToken).balanceOf(address(this)),
            holdPtToMaturity: effectiveHoldPt
        });
        bytes memory encoded = abi.encode(payload);
        expectedCallbackHash = keccak256(encoded);

        (seizedCollateral, repaidAssets) =
            IMorpho(MORPHO).liquidate(mp, params.borrower, clampedSeized, clampedRepaid, encoded);

        expectedCallbackHash = bytes32(0);

        usdcDeployed = lastCallbackUsdcDeployed;
        expectedNetUsdat = lastCallbackExpectedUsdat;
        queuedTokenId = lastCallbackQueuedTokenId;

        lastCallbackUsdcDeployed = 0;
        lastCallbackExpectedUsdat = 0;
        lastCallbackQueuedTokenId = 0;

        // Block zero-capital dust-NFT slot griefing via partial liquidations while leaving 1-shot small-borrower
        // liquidations unrestricted: if a new sWR NFT was minted AND borrower still has debt & collateral, require >= $5k.
        if (queuedTokenId != 0 && expectedNetUsdat < MIN_INSTANT_EXIT_CLAIM_USDAT) {
            (, uint128 remBorrowShares, uint128 remCollateral) =
                IMorpho(MORPHO).position(params.marketId, params.borrower);
            if (remBorrowShares != 0 && remCollateral != 0) {
                revert PartialQueueChunkBelowMinimum(expectedNetUsdat, MIN_INSTANT_EXIT_CLAIM_USDAT);
            }
        }

        // Hard profitability invariant: vault must clear at least MIN_LIQUIDATION_SPREAD_BPS + caller floor
        uint256 minRequiredOut = usdcDeployed + ((usdcDeployed * MIN_LIQUIDATION_SPREAD_BPS) / BPS);
        uint256 callerRequiredOut = usdcDeployed + params.minVaultProfitUsdc + params.keeperRewardUsdc;
        if (callerRequiredOut > minRequiredOut) minRequiredOut = callerRequiredOut;
        if (expectedNetUsdat < minRequiredOut) {
            revert InsufficientVaultProfit(expectedNetUsdat, minRequiredOut);
        }

        uint256 grossProfit = expectedNetUsdat - usdcDeployed;

        // Bounded keeper bounty (max 20% of realized gross profit)
        if (params.keeperRewardUsdc != 0) {
            uint256 maxKeeperReward = (grossProfit * MAX_KEEPER_SHARE_BPS) / BPS;
            if (params.keeperRewardUsdc > maxKeeperReward) {
                revert KeeperRewardTooHigh(params.keeperRewardUsdc, maxKeeperReward);
            }
            _withdrawUsdcTo(params.keeperRewardUsdc, params.keeper);
        }

        // Sweep any material leftover USDT change (> $1) back to USDC via Curve 3pool
        if (mp.loanToken == USDT) {
            uint256 usdtChange = IERC20(USDT).balanceOf(address(this));
            if (usdtChange > 1e6) {
                USDT.safeApprove(CURVE_3POOL, usdtChange);
                ICurve3Pool(CURVE_3POOL).exchange(2, 1, usdtChange, (usdtChange * (BPS - 25)) / BPS);
            }
        }

        // Re-park any idle USDC dust back into Aave v3
        uint256 idleDust = IERC20(USDC).balanceOf(address(this));
        if (idleDust != 0) {
            _supplyToAave(idleDust);
        }

        // Vest the exact measured gross NAV delta linearly over 24h -> 0-wei instant NAV jump for JIT attackers
        uint256 grossAfter = grossAssets();
        if (grossAfter > grossBefore) {
            _addVestingProfit(grossAfter - grossBefore);
        }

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

        CallbackPayload memory payload = abi.decode(data, (CallbackPayload));

        uint256 expectedUsdat;
        uint256 tokenId;
        if (payload.holdPtToMaturity) {
            uint256 seizedPt =
                IERC20(payload.collateralToken).balanceOf(address(this)) - payload.startingCollateralBalance;
            _trackPtPosition(
                payload.pendleMarket,
                payload.collateralToken,
                payload.pendleYt,
                payload.underlyingToken,
                payload.oracle
            );
            uint256 oraclePrice = IMorphoOraclePrice(payload.oracle).price();
            expectedUsdat = (seizedPt * oraclePrice) / ORACLE_PRICE_SCALE;
        } else {
            uint256 underlyingAmount;
            if (payload.pendleMarket != address(0)) {
                uint256 seizedPt =
                    IERC20(payload.collateralToken).balanceOf(address(this)) - payload.startingCollateralBalance;
                underlyingAmount = _unwindPtViaPendle(
                    payload.pendleMarket,
                    payload.collateralToken,
                    payload.pendleYt,
                    payload.underlyingToken,
                    seizedPt,
                    payload.minUnderlyingOut
                );
            } else {
                underlyingAmount = IERC20(SUSDAT).balanceOf(address(this)) - payload.startingCollateralBalance;
            }

            if (payload.underlyingToken == SUSDAT) {
                expectedUsdat = IStakedUSDatVault(SUSDAT).previewRedeem(underlyingAmount);
                // minSharePrice = 0: backstop always exits at next operator batch rather than getting stuck in a crash
                tokenId = IStakedUSDatVault(SUSDAT).requestRedeem(underlyingAmount, 0);
                _trackNft(tokenId);
            } else {
                expectedUsdat = underlyingAmount;
            }
        }

        uint256 usdcUsed = _sourceLoanTokenFromAave(payload.loanToken, repaidAssets, payload.maxUsdcToDeploy);
        payload.loanToken.safeApprove(MORPHO, repaidAssets);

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

        uint256 netClaimUsdat;
        uint8 status;
        (usdcPaid, netClaimUsdat, discountBps, status) = quoteQueuedNft(tokenId);
        if (netClaimUsdat < MIN_INSTANT_EXIT_CLAIM_USDAT) {
            revert InstantExitBelowMinimum(netClaimUsdat, MIN_INSTANT_EXIT_CLAIM_USDAT);
        }
        if (usdcPaid < minUsdcOut) revert InsufficientOutput(usdcPaid, minUsdcOut);

        uint256 avail = liquidUsdc();
        if (usdcPaid > avail) revert InsufficientLiquidUsdc(usdcPaid, avail);

        // Enforce 50% hard reserve for Morpho liquidations
        uint256 navBefore = grossAssets();
        uint256 gain = netClaimUsdat - usdcPaid;
        uint256 navAfter = navBefore + gain;
        uint256 liqAfter = avail - usdcPaid;
        uint256 projectedUtilBps = navAfter == 0 ? BPS : ((navAfter - liqAfter) * BPS) / navAfter;
        if (projectedUtilBps > MAX_INSTANT_EXIT_UTIL_BPS) {
            revert UtilizationLimitExceeded(projectedUtilBps, MAX_INSTANT_EXIT_UTIL_BPS);
        }

        if (status == uint8(IWithdrawalQueue.RequestStatus.Requested)) {
            // Reserve 48 of 64 NFT slots strictly for Morpho liquidations
            if (activeTokenIds.length >= MAX_INSTANT_EXIT_NFTS) revert MaxInstantExitNftsReached();
        }

        IWithdrawalQueue(WITHDRAWAL_QUEUE).transferFrom(msg.sender, address(this), tokenId);

        if (status == uint8(IWithdrawalQueue.RequestStatus.Processed)) {
            uint256 claimed = IWithdrawalQueue(WITHDRAWAL_QUEUE).claim(tokenId);
            if (claimed < netClaimUsdat) revert InsufficientOutput(claimed, netClaimUsdat);
        } else {
            // Clear seller's limit price to 0 so STRC drawdowns can never brick settlement
            IWithdrawalQueue(WITHDRAWAL_QUEUE).updateMinSharePrice(tokenId, 0);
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

    /// @notice Permissionlessly settles held Pendle PT (1:1 zero-slippage redemption post-maturity, or
    ///         partial AMM drip pre-maturity when output clears conservative oracle mark).
    function settleHeldPt(address pendleMarket, uint256 ptAmount, uint256 minUnderlyingOut)
        external
        nonReentrant
        returns (uint256 underlyingReceived, uint256 queuedTokenId)
    {
        uint256 idxPlusOne = activePtIndexPlusOne[pendleMarket];
        if (idxPlusOne == 0) revert PtNotTracked(pendleMarket);
        if (ptAmount == 0) revert InvalidAmount();

        HeldPtPosition memory pos = activePtPositions[idxPlusOne - 1];
        uint256 bal = IERC20(pos.pt).balanceOf(address(this));
        if (ptAmount > bal) revert InsufficientBalance();

        bool expired = IPendleMarket(pos.pendleMarket).isExpired();
        uint256 oracleFloorUsd = expired ? 0 : (ptAmount * IMorphoOraclePrice(pos.oracle).price()) / ORACLE_PRICE_SCALE;
        uint256 grossBefore = grossAssets();

        underlyingReceived =
            _unwindPtViaPendle(pos.pendleMarket, pos.pt, pos.yt, pos.underlyingToken, ptAmount, minUnderlyingOut);

        if (pos.underlyingToken == SUSDAT) {
            if (activeTokenIds.length >= MAX_ACTIVE_NFTS) revert MaxActiveNftsReached();
            uint256 expectedUsdat = IStakedUSDatVault(SUSDAT).previewRedeem(underlyingReceived);
            if (!expired && expectedUsdat < oracleFloorUsd) {
                revert InsufficientOutput(expectedUsdat, oracleFloorUsd);
            }
            // Block zero-capital dust-NFT slot griefing on partial PT-sUSDat drips (full sweeps stay unrestricted)
            if (ptAmount < bal && expectedUsdat < MIN_INSTANT_EXIT_CLAIM_USDAT) {
                revert PartialQueueChunkBelowMinimum(expectedUsdat, MIN_INSTANT_EXIT_CLAIM_USDAT);
            }
            queuedTokenId = IStakedUSDatVault(SUSDAT).requestRedeem(underlyingReceived, 0);
            _trackNft(queuedTokenId);
        } else {
            if (!expired && underlyingReceived < oracleFloorUsd) {
                revert InsufficientOutput(underlyingReceived, oracleFloorUsd);
            }
        }

        if (IERC20(pos.pt).balanceOf(address(this)) == 0) {
            _untrackPtPosition(pendleMarket);
        }

        // Vest any oracle-to-par / post-maturity gain linearly over 24h (mirrors liquidateToBackstop anti-JIT guard)
        uint256 grossAfter = grossAssets();
        if (grossAfter > grossBefore) {
            _addVestingProfit(grossAfter - grossBefore);
        }

        emit HeldPtSettled(pendleMarket, ptAmount, pos.underlyingToken, underlyingReceived, queuedTokenId);
    }

    /// @notice Claims USDat for any tracked sWR NFT once Saturn's operator has processed it.
    function claimProcessedNft(uint256 tokenId) external nonReentrant returns (uint256 usdatClaimed) {
        if (activeTokenIndexPlusOne[tokenId] == 0) revert NftNotTracked(tokenId);

        usdatClaimed = IWithdrawalQueue(WITHDRAWAL_QUEUE).claim(tokenId);
        _untrackNft(tokenId);

        emit QueuedNftClaimed(tokenId, usdatClaimed);
    }

    /// @notice Permissionlessly swaps settled USDat back to USDC via Curve StableSwapNG within strict peg guardrails.
    function unwindUsdatViaCurve(uint256 usdatAmount, uint256 minUsdcOut)
        external
        nonReentrant
        returns (uint256 usdcOut)
    {
        if (usdatAmount == 0) revert InvalidAmount();
        uint256 minAllowed = (usdatAmount * (BPS - MAX_CURVE_UNWIND_DISCOUNT_BPS)) / BPS;
        uint256 floorOut = minUsdcOut > minAllowed ? minUsdcOut : minAllowed;

        uint256 usdcBefore = IERC20(USDC).balanceOf(address(this));
        USDAT.safeApprove(CURVE_USDAT_USDC, usdatAmount);
        ICurveStablePool(CURVE_USDAT_USDC).exchange(1, 0, usdatAmount, floorOut);
        usdcOut = IERC20(USDC).balanceOf(address(this)) - usdcBefore;
        if (usdcOut < floorOut) revert InsufficientOutput(usdcOut, floorOut);

        _supplyToAave(usdcOut);
        emit UsdatUnwoundViaCurve(usdatAmount, usdcOut);
    }

    /// @notice Zero-KYB par-unwind rail: any whitelisted PYUSDx MM/solver delivers USDC (at 1:1 minus 5 bps)
    ///         and receives USDat atomically, letting them unwrap USDat -> PYUSDx without requiring KYB on this vault.
    function fillUsdatForUsdc(uint256 usdatAmount) external nonReentrant returns (uint256 usdcIn) {
        if (usdatAmount == 0) revert InvalidAmount();
        uint256 bal = IERC20(USDAT).balanceOf(address(this));
        if (usdatAmount > bal) revert InsufficientBalance();

        usdcIn = (usdatAmount * (BPS - PAR_FILL_FEE_BPS)) / BPS;
        _safeTransferFrom(USDC, msg.sender, address(this), usdcIn);
        _supplyToAave(usdcIn);

        USDAT.safeTransfer(msg.sender, usdatAmount);
        emit UsdatFilledForUsdc(msg.sender, usdatAmount, usdcIn);
    }

    // ============ Internal Helpers ============

    function _addVestingProfit(uint256 addedProfit) internal {
        uint256 remaining = unvestedProfit();
        vestingProfitAmount = remaining + addedProfit;
        vestingStart = block.timestamp;
    }

    function _unwindPtViaPendle(
        address pendleMarket,
        address pt,
        address yt,
        address underlyingToken,
        uint256 ptAmount,
        uint256 minUnderlyingOut
    ) internal returns (uint256 underlyingAmount) {
        pt.safeApprove(PENDLE_ROUTER_V4, ptAmount);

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
            // Reuse any prior USDT rounding dust before swapping fresh USDC via Curve 3pool
            uint256 existingUsdt = IERC20(USDT).balanceOf(address(this));
            if (existingUsdt >= repaidAssets) return 0;
            uint256 usdtShortfall = repaidAssets - existingUsdt;

            uint256 quoteOut = ICurve3PoolQuote(CURVE_3POOL).get_dy(1, 2, usdtShortfall);
            uint256 usdcNeeded = ((usdtShortfall * usdtShortfall) / quoteOut) + 100;
            if (ICurve3PoolQuote(CURVE_3POOL).get_dy(1, 2, usdcNeeded) < usdtShortfall) {
                usdcNeeded += ((usdtShortfall * 5) / BPS) + 100;
            }
            if (usdcNeeded > maxUsdcToDeploy) revert InsufficientOutput(maxUsdcToDeploy, usdcNeeded);

            _withdrawUsdcTo(usdcNeeded, address(this));
            USDC.safeApprove(CURVE_3POOL, usdcNeeded);
            ICurve3Pool(CURVE_3POOL).exchange(1, 2, usdcNeeded, usdtShortfall);
            if (IERC20(USDT).balanceOf(address(this)) < repaidAssets) {
                revert InsufficientOutput(IERC20(USDT).balanceOf(address(this)), repaidAssets);
            }
            return usdcNeeded;
        }

        // AUSD via Uniswap v3 1bp exactOutputSingle
        _withdrawUsdcTo(maxUsdcToDeploy, address(this));
        USDC.safeApprove(UNISWAP_ROUTER, maxUsdcToDeploy);
        usdcUsed = IUniswapSwapRouter02(UNISWAP_ROUTER).exactOutputSingle(
            IUniswapSwapRouter02.ExactOutputSingleParams({
                tokenIn: USDC,
                tokenOut: AUSD,
                fee: UNI_USDC_AUSD_FEE,
                recipient: address(this),
                amountOut: repaidAssets,
                amountInMaximum: maxUsdcToDeploy,
                sqrtPriceLimitX96: 0
            })
        );
        USDC.safeApprove(UNISWAP_ROUTER, 0);
        return usdcUsed;
    }

    function _supplyToAave(uint256 amount) internal {
        USDC.safeApprove(AAVE_V3_POOL, amount);
        IAaveV3Pool(AAVE_V3_POOL).supply(USDC, amount, address(this), 0);
    }

    function _withdrawUsdcTo(uint256 amount, address recipient) internal {
        uint256 idle = IERC20(USDC).balanceOf(address(this));
        if (idle >= amount) {
            if (recipient != address(this)) {
                USDC.safeTransfer(recipient, amount);
            }
            return;
        }
        if (idle != 0 && recipient != address(this)) {
            USDC.safeTransfer(recipient, idle);
        }
        uint256 fromAave = amount - idle;
        uint256 withdrawn = IAaveV3Pool(AAVE_V3_POOL).withdraw(USDC, fromAave, recipient);
        if (withdrawn < fromAave) revert InsufficientLiquidUsdc(fromAave, withdrawn);
    }

    function _trackPtPosition(
        address pendleMarket,
        address pt,
        address yt,
        address underlyingToken,
        address oracle
    ) internal {
        if (activePtIndexPlusOne[pendleMarket] != 0) return;
        activePtPositions.push(
            HeldPtPosition({
                pendleMarket: pendleMarket,
                pt: pt,
                yt: yt,
                underlyingToken: underlyingToken,
                oracle: oracle
            })
        );
        activePtIndexPlusOne[pendleMarket] = activePtPositions.length;
    }

    function _untrackPtPosition(address pendleMarket) internal {
        uint256 idxPlusOne = activePtIndexPlusOne[pendleMarket];
        if (idxPlusOne == 0) return;
        uint256 idx = idxPlusOne - 1;
        uint256 lastIdx = activePtPositions.length - 1;
        if (idx != lastIdx) {
            HeldPtPosition memory lastPos = activePtPositions[lastIdx];
            activePtPositions[idx] = lastPos;
            activePtIndexPlusOne[lastPos.pendleMarket] = idx + 1;
        }
        activePtPositions.pop();
        delete activePtIndexPlusOne[pendleMarket];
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
        (bool ok, bytes memory res) =
            token.call(abi.encodeCall(IERC20TransferFrom.transferFrom, (from, to, amount)));
        if (!ok || (res.length != 0 && !abi.decode(res, (bool)))) {
            revert SafeERC20.TokenCallFailed(token, IERC20TransferFrom.transferFrom.selector);
        }
    }
}
