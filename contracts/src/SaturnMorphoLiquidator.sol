// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface IERC20 {
    function balanceOf(address account) external view returns (uint256);
    function approve(address spender, uint256 amount) external returns (bool);
    function transfer(address recipient, uint256 amount) external returns (bool);
}

interface IWETH is IERC20 {
    function withdraw(uint256 amount) external;
}

interface IMorpho {
    struct MarketParams {
        address loanToken;
        address collateralToken;
        address oracle;
        address irm;
        uint256 lltv;
    }

    function idToMarketParams(bytes32 id) external view returns (MarketParams memory);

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

    function liquidate(
        MarketParams memory marketParams,
        address borrower,
        uint256 seizedAssets,
        uint256 repaidShares,
        bytes calldata data
    ) external returns (uint256 assetsSeized, uint256 assetsRepaid);

    function position(bytes32 id, address user)
        external
        view
        returns (uint256 supplyShares, uint128 borrowShares, uint128 collateral);
}

interface IMorphoOracle {
    function price() external view returns (uint256);
}

interface IPendleMarketFactory {
    function isValidMarket(address market) external view returns (bool);
}

interface IPendleMarket {
    function readTokens() external view returns (address sy, address pt, address yt);
    function isExpired() external view returns (bool);
}

interface IPendleSY {
    function yieldToken() external view returns (address);
}

interface IPendleRouterV4 {
    enum SwapType {
        NONE,
        KYBERSWAP,
        ONE_INCH,
        ETH_WETH
    }

    struct SwapData {
        SwapType swapType;
        address extRouter;
        bytes extCalldata;
        bool needScale;
    }

    struct TokenOutput {
        address tokenOut;
        uint256 minTokenOut;
        address tokenRedeemSy;
        address pendleSwap;
        SwapData swapData;
    }

    struct Order {
        uint256 salt;
        uint256 expiry;
        uint256 nonce;
        uint8 orderType;
        address token;
        address YT;
        address maker;
        address receiver;
        uint256 makingAmount;
        uint256 lnImpliedRate;
        uint256 failSafeRate;
        bytes permit;
    }

    struct FillOrderParams {
        Order order;
        bytes signature;
        uint256 makingAmount;
    }

    struct LimitOrderData {
        address limitRouter;
        uint256 epsSkipMarket;
        FillOrderParams[] normalFills;
        FillOrderParams[] flashFills;
        bytes optData;
    }

    function swapExactPtForToken(
        address receiver,
        address market,
        uint256 exactPtIn,
        TokenOutput calldata output,
        LimitOrderData calldata limit
    ) external returns (uint256 netTokenOut, uint256 netSyFee, uint256 netSyInterm);

    function redeemPyToToken(
        address receiver,
        address YT,
        uint256 netPyIn,
        TokenOutput calldata output
    ) external returns (uint256 netTokenOut, uint256 netSyInterm);
}

interface ICurveCryptoPool {
    function exchange(uint256 i, uint256 j, uint256 dx, uint256 minDy)
        external
        returns (uint256);
    function get_dy(uint256 i, uint256 j, uint256 dx) external view returns (uint256);
}

interface ICurveStablePool {
    function exchange(int128 i, int128 j, uint256 dx, uint256 minDy)
        external
        returns (uint256);
}

interface ICurve3Pool {
    function exchange(int128 i, int128 j, uint256 dx, uint256 minDy) external;
}

interface IUniswapSwapRouter02 {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    struct ExactOutputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountOut;
        uint256 amountInMaximum;
        uint160 sqrtPriceLimitX96;
    }

    function exactInputSingle(ExactInputSingleParams calldata params)
        external
        payable
        returns (uint256 amountOut);

    function exactOutputSingle(ExactOutputSingleParams calldata params)
        external
        payable
        returns (uint256 amountIn);
}

library SafeERC20 {
    error TokenCallFailed(address token, bytes4 selector);

    address private constant USDT = 0xdAC17F958D2ee523a2206206994597C13D831ec7;

    /// @dev Gas-optimized approve: resets allowance to 0 first ONLY for non-standard USDT.
    function safeApprove(address token, address spender, uint256 amount) internal {
        if (token == USDT) {
            (bool ok0, bytes memory res0) =
                token.call(abi.encodeCall(IERC20.approve, (spender, 0)));
            if (!ok0 || (res0.length != 0 && !abi.decode(res0, (bool)))) {
                revert TokenCallFailed(token, IERC20.approve.selector);
            }
            if (amount == 0) return;
        }
        (bool ok1, bytes memory res1) =
            token.call(abi.encodeCall(IERC20.approve, (spender, amount)));
        if (!ok1 || (res1.length != 0 && !abi.decode(res1, (bool)))) {
            revert TokenCallFailed(token, IERC20.approve.selector);
        }
    }

    function safeTransfer(address token, address recipient, uint256 amount) internal {
        (bool ok, bytes memory res) =
            token.call(abi.encodeCall(IERC20.transfer, (recipient, amount)));
        if (!ok || (res.length != 0 && !abi.decode(res, (bool)))) {
            revert TokenCallFailed(token, IERC20.transfer.selector);
        }
    }
}

/// @title SaturnMorphoLiquidator
/// @notice Permissionless, zero-inventory Morpho Blue liquidator covering ALL Ethereum Saturn
///         collateral types: spot sUSDat, Pendle PT-sUSDat (any maturity), and Pendle PT-USDat
///         (any maturity) across USDC, USDT, and AUSD loan markets.
/// @dev Uses Morpho's native `onMorphoLiquidate` callback (zero flash-loan fee):
///      - Spot sUSDat  -> Curve sUSDat/USDC CryptoPool
///      - PT-sUSDat    -> Pendle Router v4 (PT -> sUSDat) -> Curve sUSDat/USDC CryptoPool
///      - PT-USDat     -> Pendle Router v4 (PT -> USDat)  -> Curve USDat/USDC StableSwapNG
///      - Loan token hop: USDC -> USDT (Curve 3pool) or USDC -> AUSD (Uniswap v3 1bp)
///      Includes on-chain chunk clamping (partial front-run resilience) and optional `block.coinbase`
///      MEV builder tips (set `coinbasePaymentWei = 0` for zero overhead when tipping externally).
contract SaturnMorphoLiquidator {
    using SafeERC20 for address;

    // ============ Errors ============

    error ActiveExecution();
    error BadCallback();
    error BlockExpired(uint256 currentBlock, uint256 maxBlock);
    error CoinbasePaymentFailed();
    error DirectEthRejected();
    error InvalidAmountSpec();
    error InvalidPendleMarket(address pendleMarket);
    error InvalidRecipient();
    error NothingToLiquidate();
    error UnsupportedCollateral(address collateralToken);
    error UnsupportedLoanToken(address loanToken);
    error InsufficientSwapOutput(uint256 actual, uint256 minOut);
    error InsufficientProfit(uint256 actual, uint256 minProfit);

    // ============ Events ============

    event LiquidationExecuted(
        bytes32 indexed marketId,
        address indexed borrower,
        address indexed recipient,
        address collateralToken,
        address loanToken,
        uint256 seizedCollateral,
        uint256 repaidLoanAssets,
        uint256 coinbasePaymentWei,
        uint256 profitLoanAssets
    );

    // ============ Constants (Ethereum Mainnet) ============

    address public constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address public constant SUSDAT = 0xD166337499E176bbC38a1FBd113Ab144e5bd2Df7;
    address public constant USDAT = 0x23238f20b894f29041f48D88eE91131C395Aaa71;
    address public constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address public constant USDT = 0xdAC17F958D2ee523a2206206994597C13D831ec7;
    address public constant AUSD = 0x00000000eFE302BEAA2b3e6e1b18d08D69a9012a;
    address public constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;

    address public constant PENDLE_ROUTER_V4 = 0x888888888889758F76e7103c6CbF23ABbF58F946;
    address public constant PENDLE_MARKET_FACTORY = 0x6d247b1c044fA1E22e6B04fA9F71Baf99EB29A9f;
    address public constant CURVE_SUSDAT_USDC = 0x04710a7B238386Da58EfAd8b65E150e5E17AA522;
    address public constant CURVE_USDAT_USDC = 0xF4d0CF32908b2C7f1021339c43Df0F77f06896d7;
    address public constant CURVE_3POOL = 0xbEbc44782C7dB0a1A60Cb6fe97d0b483032FF1C7;
    address public constant UNISWAP_ROUTER = 0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45;

    uint24 public constant UNI_USDC_AUSD_FEE = 100; // 0.01%
    uint24 public constant UNI_USDC_WETH_FEE = 500; // 0.05%

    // ============ Execution Guard ============

    uint256 private transient locked;
    bytes32 private transient expectedCallbackHash;

    struct LiquidationParams {
        bytes32 marketId;
        address borrower;
        address pendleMarket;        // address(0) for spot sUSDat; Pendle market address for PT-sUSDat / PT-USDat
        uint256 seizedAssets;        // Set exactly one of seizedAssets or repaidShares (clamped on-chain!)
        uint256 repaidShares;
        uint256 minUnderlyingOut;    // Min sUSDat/USDat from Pendle Router (0 for spot sUSDat)
        uint256 minUsdcOut;          // Min USDC from Curve CryptoPool / StableSwapNG
        uint256 minLoanOut;          // Min final loanToken (after optional coinbase tip)
        uint256 minProfit;           // Min net profit in loanToken
        uint256 coinbasePaymentWei;  // Optional MEV builder ETH tip (0 = zero extra gas)
        uint256 maxUsdcForCoinbase;  // Max USDC spent for coinbasePaymentWei
        uint256 maxBlock;            // Block deadline (0 = no deadline)
        address recipient;           // Profit receiver
    }

    struct CallbackPayload {
        address collateralToken;
        address underlyingToken;     // SUSDAT or USDAT
        address pendleMarket;        // address(0) if spot sUSDat
        address pendleYt;            // YT token for post-maturity redeemPyToToken
        address loanToken;
        uint256 minUnderlyingOut;
        uint256 minUsdcOut;
        uint256 minLoanOut;
        uint256 minProfit;
        uint256 coinbasePaymentWei;
        uint256 maxUsdcForCoinbase;
        uint256 startingCollateralBalance;
        uint256 startingLoanBalance;
    }

    /// @dev Accept ETH exclusively from WETH.withdraw() during coinbase tip payouts.
    receive() external payable {
        if (msg.sender != WETH) revert DirectEthRejected();
    }

    /// @notice Execute a zero-inventory atomic liquidation on any supported Ethereum Saturn Morpho market.
    function liquidate(LiquidationParams calldata params)
        external
        returns (uint256 seizedCollateral, uint256 repaidAssets, uint256 profit)
    {
        if (locked != 0 || expectedCallbackHash != bytes32(0)) revert ActiveExecution();
        locked = 1;
        if (params.recipient == address(0) || params.recipient == address(this)) {
            revert InvalidRecipient();
        }
        if (params.maxBlock != 0 && block.number > params.maxBlock) {
            revert BlockExpired(block.number, params.maxBlock);
        }
        if (
            (params.seizedAssets == 0) == (params.repaidShares == 0)
                || params.seizedAssets == type(uint256).max || params.repaidShares == type(uint256).max
        ) {
            revert InvalidAmountSpec();
        }

        IMorpho.MarketParams memory mp = IMorpho(MORPHO).idToMarketParams(params.marketId);
        if (mp.loanToken != USDC && mp.loanToken != USDT && mp.loanToken != AUSD) {
            revert UnsupportedLoanToken(mp.loanToken);
        }

        // Resolve collateral type (spot sUSDat vs verified Pendle PT-sUSDat / PT-USDat market)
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

        (uint256 clampedSeized, uint256 clampedRepaid, uint256 scaleNum, uint256 scaleDen) = _clampOrder(params, mp);
        uint256 startingLoanBal = IERC20(mp.loanToken).balanceOf(address(this));
        bytes memory encoded =
            _encodeCallback(params, mp, underlyingToken, pendleYt, scaleNum, scaleDen, startingLoanBal);
        expectedCallbackHash = keccak256(encoded);

        (seizedCollateral, repaidAssets) = IMorpho(MORPHO).liquidate(
            mp,
            params.borrower,
            clampedSeized,
            clampedRepaid,
            encoded
        );

        if (expectedCallbackHash != bytes32(0)) revert BadCallback();

        profit = IERC20(mp.loanToken).balanceOf(address(this)) - startingLoanBal;
        if (profit < params.minProfit) revert InsufficientProfit(profit, params.minProfit);

        if (profit != 0) {
            mp.loanToken.safeTransfer(params.recipient, profit);
        }

        emit LiquidationExecuted(
            params.marketId,
            params.borrower,
            params.recipient,
            mp.collateralToken,
            mp.loanToken,
            seizedCollateral,
            repaidAssets,
            params.coinbasePaymentWei,
            profit
        );
        locked = 0;
    }

    function _encodeCallback(
        LiquidationParams calldata params,
        IMorpho.MarketParams memory mp,
        address underlyingToken,
        address pendleYt,
        uint256 scaleNum,
        uint256 scaleDen,
        uint256 startingLoanBal
    ) internal view returns (bytes memory) {
        uint256 effMinLoanOut = params.minLoanOut;
        if (scaleNum < scaleDen) {
            if (params.coinbasePaymentWei != 0) {
                uint256 scaledGross = ((params.minLoanOut + params.maxUsdcForCoinbase) * scaleNum) / scaleDen;
                if (params.minLoanOut != 0 && scaledGross <= params.maxUsdcForCoinbase) {
                    revert InsufficientSwapOutput(scaledGross, params.maxUsdcForCoinbase + 1);
                }
                effMinLoanOut = scaledGross > params.maxUsdcForCoinbase ? scaledGross - params.maxUsdcForCoinbase : 0;
            } else {
                effMinLoanOut = (params.minLoanOut * scaleNum) / scaleDen;
            }
        }
        CallbackPayload memory payload = CallbackPayload({
            collateralToken: mp.collateralToken,
            underlyingToken: underlyingToken,
            pendleMarket: params.pendleMarket,
            pendleYt: pendleYt,
            loanToken: mp.loanToken,
            minUnderlyingOut: scaleNum < scaleDen ? (params.minUnderlyingOut * scaleNum) / scaleDen : params.minUnderlyingOut,
            minUsdcOut: scaleNum < scaleDen ? (params.minUsdcOut * scaleNum) / scaleDen : params.minUsdcOut,
            minLoanOut: effMinLoanOut,
            // Keep `minProfit` unscaled as an absolute gas/profit floor so a tiny front-run residual
            // can never truncate the profit check toward 0 and execute at a net gas loss.
            minProfit: params.minProfit,
            coinbasePaymentWei: params.coinbasePaymentWei,
            maxUsdcForCoinbase: params.maxUsdcForCoinbase,
            startingCollateralBalance: IERC20(mp.collateralToken).balanceOf(address(this)),
            startingLoanBalance: startingLoanBal
        });
        return abi.encode(payload);
    }

    /// @dev On-chain chunk clamping + SML-L1 debt-aware clamping: prevents reverts when a partial
    ///      front-run trims borrower collateral OR debt while preserving proportional slippage guards.
    function _clampOrder(LiquidationParams calldata params, IMorpho.MarketParams memory mp)
        internal
        returns (uint256 clampedSeized, uint256 clampedRepaid, uint256 scaleNum, uint256 scaleDen)
    {
        (, uint128 liveBorrowShares, uint128 liveCollateral) =
            IMorpho(MORPHO).position(params.marketId, params.borrower);
        if (liveBorrowShares == 0 || liveCollateral == 0) revert NothingToLiquidate();

        clampedSeized = params.seizedAssets > liveCollateral ? liveCollateral : params.seizedAssets;
        clampedRepaid = params.repaidShares > liveBorrowShares ? liveBorrowShares : params.repaidShares;
        scaleNum = params.seizedAssets != 0 ? clampedSeized : clampedRepaid;
        scaleDen = params.seizedAssets != 0 ? params.seizedAssets : params.repaidShares;

        IMorpho(MORPHO).accrueInterest(mp);
        (,, uint128 totBorrowAssets, uint128 totBorrowShares,,) = IMorpho(MORPHO).market(params.marketId);
        uint256 oraclePx = IMorphoOracle(mp.oracle).price();
        uint256 lifDenom = 1e18 - ((0.3e18 * (1e18 - mp.lltv)) / 1e18);
        uint256 lif = 1e36 / lifDenom;
        if (lif > 1.15e18) lif = 1.15e18;
        uint256 shareDenom = uint256(totBorrowShares) + 1e6;

        if (clampedSeized != 0) {
            uint256 maxDebtAssets = (uint256(liveBorrowShares) * (uint256(totBorrowAssets) + 1)) / shareDenom;
            uint256 maxSeizable = oraclePx != 0 ? (((maxDebtAssets * lif) / 1e18) * 1e36) / oraclePx : clampedSeized;
            if (maxSeizable == 0) revert NothingToLiquidate();
            if (clampedSeized > maxSeizable && maxSeizable < liveCollateral) {
                // Match Morpho Blue's repaidShares->toAssetsUp rounding so switching to repaidShares never underflows collateral
                uint256 maxDebtUp =
                    ((uint256(liveBorrowShares) * (uint256(totBorrowAssets) + 1)) + shareDenom - 1) / shareDenom;
                uint256 maxSeizableUp =
                    oraclePx != 0 ? (((maxDebtUp * lif) / 1e18) * 1e36) / oraclePx : clampedSeized;
                if (maxSeizableUp <= liveCollateral) {
                    clampedSeized = 0;
                    clampedRepaid = liveBorrowShares;
                } else {
                    clampedSeized = maxSeizable;
                }
                scaleNum = maxSeizable;
            }
        } else if (clampedRepaid != 0 && oraclePx != 0) {
            // SML-L1/L2: Match Morpho Blue's toAssetsUp rounding & guard against scaleNum == 0 dust zeroing slippage floors
            uint256 estDebtAssets =
                ((clampedRepaid * (uint256(totBorrowAssets) + 1)) + shareDenom - 1) / shareDenom;
            uint256 estSeized = (((estDebtAssets * lif) / 1e18) * 1e36) / oraclePx;
            if (estSeized > liveCollateral) {
                scaleNum = (clampedRepaid * liveCollateral) / estSeized;
                if (scaleNum == 0) revert NothingToLiquidate();
                clampedSeized = liveCollateral;
                clampedRepaid = 0;
            }
        }
    }

    /// @notice Morpho Blue liquidation callback. Converts seized sUSDat / PT-sUSDat / PT-USDat into loanToken.
    function onMorphoLiquidate(uint256 repaidAssets, bytes calldata data) external {
        if (msg.sender != MORPHO || expectedCallbackHash == bytes32(0) || keccak256(data) != expectedCallbackHash) {
            revert BadCallback();
        }
        expectedCallbackHash = bytes32(0);

        CallbackPayload memory payload = abi.decode(data, (CallbackPayload));

        // 1. If Pendle PT collateral, unwind PT -> underlying via Pendle Router v4
        //    Pre-maturity: swapExactPtForToken(); Post-maturity: redeemPyToToken() (1:1 PY redemption)
        uint256 underlyingAmount;
        if (payload.pendleMarket != address(0)) {
            uint256 seizedPt =
                IERC20(payload.collateralToken).balanceOf(address(this)) - payload.startingCollateralBalance;
            payload.collateralToken.safeApprove(PENDLE_ROUTER_V4, seizedPt);

            IPendleRouterV4.TokenOutput memory output = IPendleRouterV4.TokenOutput({
                tokenOut: payload.underlyingToken,
                minTokenOut: payload.minUnderlyingOut,
                tokenRedeemSy: payload.underlyingToken,
                pendleSwap: address(0),
                swapData: IPendleRouterV4.SwapData({
                    swapType: IPendleRouterV4.SwapType.NONE,
                    extRouter: address(0),
                    extCalldata: bytes(""),
                    needScale: false
                })
            });

            // SML-L1: Measure exact underlyingToken balance delta around Pendle Router v4 instead of trusting
            // SY.redeem() return value (blocks malicious custom SY on Pendle's permissionless factory from sweeping residual balances)
            uint256 underlyingBefore = IERC20(payload.underlyingToken).balanceOf(address(this));
            if (IPendleMarket(payload.pendleMarket).isExpired()) {
                IPendleRouterV4(PENDLE_ROUTER_V4).redeemPyToToken(
                    address(this),
                    payload.pendleYt,
                    seizedPt,
                    output
                );
            } else {
                IPendleRouterV4.LimitOrderData memory emptyLimit;
                IPendleRouterV4(PENDLE_ROUTER_V4).swapExactPtForToken(
                    address(this),
                    payload.pendleMarket,
                    seizedPt,
                    output,
                    emptyLimit
                );
            }
            underlyingAmount = IERC20(payload.underlyingToken).balanceOf(address(this)) - underlyingBefore;
            if (underlyingAmount < payload.minUnderlyingOut) {
                revert InsufficientSwapOutput(underlyingAmount, payload.minUnderlyingOut);
            }
        } else {
            underlyingAmount = IERC20(SUSDAT).balanceOf(address(this)) - payload.startingCollateralBalance;
        }

        // 2. Swap underlying (sUSDat or USDat) -> USDC on Curve
        uint256 usdcBefore = IERC20(USDC).balanceOf(address(this));
        if (payload.underlyingToken == SUSDAT) {
            SUSDAT.safeApprove(CURVE_SUSDAT_USDC, underlyingAmount);
            ICurveCryptoPool(CURVE_SUSDAT_USDC).exchange(1, 0, underlyingAmount, payload.minUsdcOut);
        } else {
            USDAT.safeApprove(CURVE_USDAT_USDC, underlyingAmount);
            ICurveStablePool(CURVE_USDAT_USDC).exchange(1, 0, underlyingAmount, payload.minUsdcOut);
        }
        uint256 usdcOut = IERC20(USDC).balanceOf(address(this)) - usdcBefore;
        if (usdcOut < payload.minUsdcOut) {
            revert InsufficientSwapOutput(usdcOut, payload.minUsdcOut);
        }

        // 3. Optional MEV builder ETH tip (zero gas overhead when coinbasePaymentWei == 0)
        uint256 usdcRemaining = usdcOut;
        if (payload.coinbasePaymentWei != 0) {
            USDC.safeApprove(UNISWAP_ROUTER, payload.maxUsdcForCoinbase);
            uint256 usdcSpent = IUniswapSwapRouter02(UNISWAP_ROUTER).exactOutputSingle(
                IUniswapSwapRouter02.ExactOutputSingleParams({
                    tokenIn: USDC,
                    tokenOut: WETH,
                    fee: UNI_USDC_WETH_FEE,
                    recipient: address(this),
                    amountOut: payload.coinbasePaymentWei,
                    amountInMaximum: payload.maxUsdcForCoinbase,
                    sqrtPriceLimitX96: 0
                })
            );
            USDC.safeApprove(UNISWAP_ROUTER, 0);
            if (usdcSpent > usdcRemaining) revert InsufficientProfit(0, payload.minProfit);
            usdcRemaining -= usdcSpent;
            IWETH(WETH).withdraw(payload.coinbasePaymentWei);
            (bool paid,) = block.coinbase.call{value: payload.coinbasePaymentWei}("");
            if (!paid) revert CoinbasePaymentFailed();
        }

        // 4. Convert remaining USDC -> loanToken when market debt is USDT or AUSD
        uint256 loanReceived = usdcRemaining;
        if (payload.loanToken == USDT) {
            uint256 usdtBefore = IERC20(USDT).balanceOf(address(this));
            USDC.safeApprove(CURVE_3POOL, usdcRemaining);
            ICurve3Pool(CURVE_3POOL).exchange(1, 2, usdcRemaining, payload.minLoanOut);
            loanReceived = IERC20(USDT).balanceOf(address(this)) - usdtBefore;
        } else if (payload.loanToken == AUSD) {
            USDC.safeApprove(UNISWAP_ROUTER, usdcRemaining);
            loanReceived = IUniswapSwapRouter02(UNISWAP_ROUTER).exactInputSingle(
                IUniswapSwapRouter02.ExactInputSingleParams({
                    tokenIn: USDC,
                    tokenOut: AUSD,
                    fee: UNI_USDC_AUSD_FEE,
                    recipient: address(this),
                    amountIn: usdcRemaining,
                    amountOutMinimum: payload.minLoanOut,
                    sqrtPriceLimitX96: 0
                })
            );
        }

        if (loanReceived < payload.minLoanOut) {
            revert InsufficientSwapOutput(loanReceived, payload.minLoanOut);
        }

        uint256 requiredBalance = payload.startingLoanBalance + repaidAssets + payload.minProfit;
        uint256 currentBalance = IERC20(payload.loanToken).balanceOf(address(this));
        if (currentBalance < requiredBalance) {
            uint256 net = currentBalance > payload.startingLoanBalance + repaidAssets
                ? currentBalance - payload.startingLoanBalance - repaidAssets
                : 0;
            revert InsufficientProfit(net, payload.minProfit);
        }

        // 5. Approve Morpho to pull exact repayment amount
        payload.loanToken.safeApprove(MORPHO, repaidAssets);
    }

    /// @notice Read-only Curve quote helper for spot sUSDat -> USDC.
    function quoteSusdatToUsdc(uint256 susdatAmount) external view returns (uint256) {
        return ICurveCryptoPool(CURVE_SUSDAT_USDC).get_dy(1, 0, susdatAmount);
    }
}
