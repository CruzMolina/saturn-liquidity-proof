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

interface ICurveCryptoPool {
    function exchange(uint256 i, uint256 j, uint256 dx, uint256 minDy)
        external
        returns (uint256);
    function get_dy(uint256 i, uint256 j, uint256 dx) external view returns (uint256);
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

    function safeResetApprove(address token, address spender, uint256 amount) internal {
        // Reset to 0 first for non-standard tokens such as USDT.
        (bool ok0, bytes memory res0) =
            token.call(abi.encodeCall(IERC20.approve, (spender, 0)));
        if (!ok0 || (res0.length != 0 && !abi.decode(res0, (bool)))) {
            revert TokenCallFailed(token, IERC20.approve.selector);
        }
        if (amount != 0) {
            (bool ok1, bytes memory res1) =
                token.call(abi.encodeCall(IERC20.approve, (spender, amount)));
            if (!ok1 || (res1.length != 0 && !abi.decode(res1, (bool)))) {
                revert TokenCallFailed(token, IERC20.approve.selector);
            }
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
/// @notice Permissionless, zero-inventory Curve-routed multi-market Morpho Blue liquidator for
///         Saturn sUSDat collateral markets (USDC, USDT, AUSD).
/// @dev Uses Morpho's native `onMorphoLiquidate` callback (zero flash-loan fee) to seize sUSDat,
///      swap sUSDat -> USDC via Curve CryptoPool, optionally pay a `block.coinbase` MEV builder tip
///      (via Uniswap v3 USDC -> WETH + unwrap), optionally hop USDC -> USDT (Curve 3pool) or
///      USDC -> AUSD (Uniswap v3 1bp), repay Morpho atomically, and transfer net profit to `recipient`.
contract SaturnMorphoLiquidator {
    using SafeERC20 for address;

    // ============ Errors ============

    error ActiveExecution();
    error BadCallback();
    error BlockExpired(uint256 currentBlock, uint256 maxBlock);
    error CoinbasePaymentFailed();
    error InvalidAmountSpec();
    error InvalidRecipient();
    error UnsupportedCollateral(address collateralToken);
    error UnsupportedLoanToken(address loanToken);
    error InsufficientSwapOutput(uint256 actual, uint256 minOut);
    error InsufficientProfit(uint256 actual, uint256 minProfit);

    // ============ Events ============

    event LiquidationExecuted(
        bytes32 indexed marketId,
        address indexed borrower,
        address indexed recipient,
        address loanToken,
        uint256 seizedSusdat,
        uint256 repaidLoanAssets,
        uint256 coinbasePaymentWei,
        uint256 profitLoanAssets
    );

    // ============ Constants (Ethereum Mainnet) ============

    address public constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address public constant SUSDAT = 0xD166337499E176bbC38a1FBd113Ab144e5bd2Df7;
    address public constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address public constant USDT = 0xdAC17F958D2ee523a2206206994597C13D831ec7;
    address public constant AUSD = 0x00000000eFE302BEAA2b3e6e1b18d08D69a9012a;
    address public constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;

    address public constant CURVE_SUSDAT_USDC = 0x04710a7B238386Da58EfAd8b65E150e5E17AA522;
    address public constant CURVE_3POOL = 0xbEbc44782C7dB0a1A60Cb6fe97d0b483032FF1C7;
    address public constant UNISWAP_ROUTER = 0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45;

    uint24 public constant UNI_USDC_AUSD_FEE = 100; // 0.01%
    uint24 public constant UNI_USDC_WETH_FEE = 500; // 0.05%

    // ============ Execution Guard ============

    bytes32 private expectedCallbackHash;

    struct LiquidationParams {
        bytes32 marketId;
        address borrower;
        uint256 seizedAssets;        // Set exactly one of seizedAssets or repaidShares
        uint256 repaidShares;
        uint256 minUsdcOut;          // Slippage guard on Curve sUSDat -> USDC
        uint256 minLoanOut;          // Slippage guard on final loan token output (after coinbase tip)
        uint256 minProfit;           // Minimum net profit in loan token
        uint256 coinbasePaymentWei;  // Optional MEV builder ETH tip paid to block.coinbase (0 = none)
        uint256 maxUsdcForCoinbase;  // Max USDC spent to acquire coinbasePaymentWei
        uint256 maxBlock;            // Block deadline (0 = no deadline)
        address recipient;           // Profit receiver
    }

    struct CallbackPayload {
        address loanToken;
        uint256 minUsdcOut;
        uint256 minLoanOut;
        uint256 minProfit;
        uint256 coinbasePaymentWei;
        uint256 maxUsdcForCoinbase;
        uint256 startingLoanBalance;
    }

    receive() external payable {}

    /// @notice Execute a zero-inventory atomic liquidation on any supported Saturn sUSDat Morpho market.
    function liquidate(LiquidationParams calldata params)
        external
        returns (uint256 seizedSusdat, uint256 repaidAssets, uint256 profit)
    {
        if (expectedCallbackHash != bytes32(0)) revert ActiveExecution();
        if (params.recipient == address(0) || params.recipient == address(this)) {
            revert InvalidRecipient();
        }
        if (params.maxBlock != 0 && block.number > params.maxBlock) {
            revert BlockExpired(block.number, params.maxBlock);
        }
        if ((params.seizedAssets == 0) == (params.repaidShares == 0)) {
            revert InvalidAmountSpec();
        }

        IMorpho.MarketParams memory mp = IMorpho(MORPHO).idToMarketParams(params.marketId);
        if (mp.collateralToken != SUSDAT) revert UnsupportedCollateral(mp.collateralToken);
        if (mp.loanToken != USDC && mp.loanToken != USDT && mp.loanToken != AUSD) {
            revert UnsupportedLoanToken(mp.loanToken);
        }

        uint256 startingLoanBal = IERC20(mp.loanToken).balanceOf(address(this));
        CallbackPayload memory payload = CallbackPayload({
            loanToken: mp.loanToken,
            minUsdcOut: params.minUsdcOut,
            minLoanOut: params.minLoanOut,
            minProfit: params.minProfit,
            coinbasePaymentWei: params.coinbasePaymentWei,
            maxUsdcForCoinbase: params.maxUsdcForCoinbase,
            startingLoanBalance: startingLoanBal
        });
        bytes memory encoded = abi.encode(payload);
        expectedCallbackHash = keccak256(encoded);

        (seizedSusdat, repaidAssets) = IMorpho(MORPHO).liquidate(
            mp,
            params.borrower,
            params.seizedAssets,
            params.repaidShares,
            encoded
        );

        expectedCallbackHash = bytes32(0);

        uint256 endingLoanBal = IERC20(mp.loanToken).balanceOf(address(this));
        profit = endingLoanBal - startingLoanBal;
        if (profit < params.minProfit) revert InsufficientProfit(profit, params.minProfit);

        if (profit != 0) {
            mp.loanToken.safeTransfer(params.recipient, profit);
        }

        emit LiquidationExecuted(
            params.marketId,
            params.borrower,
            params.recipient,
            mp.loanToken,
            seizedSusdat,
            repaidAssets,
            params.coinbasePaymentWei,
            profit
        );
    }

    /// @notice Morpho Blue liquidation callback. Swaps seized sUSDat into loan token and approves repayment.
    function onMorphoLiquidate(uint256 repaidAssets, bytes calldata data) external {
        if (msg.sender != MORPHO || expectedCallbackHash == bytes32(0) || keccak256(data) != expectedCallbackHash) {
            revert BadCallback();
        }

        CallbackPayload memory payload = abi.decode(data, (CallbackPayload));

        // 1. Swap seized sUSDat -> USDC on Curve CryptoPool (coin 1 = sUSDat, coin 0 = USDC)
        uint256 seized = IERC20(SUSDAT).balanceOf(address(this));
        SUSDAT.safeResetApprove(CURVE_SUSDAT_USDC, seized);
        uint256 usdcBefore = IERC20(USDC).balanceOf(address(this));
        ICurveCryptoPool(CURVE_SUSDAT_USDC).exchange(1, 0, seized, payload.minUsdcOut);
        uint256 usdcOut = IERC20(USDC).balanceOf(address(this)) - usdcBefore;
        if (usdcOut < payload.minUsdcOut) {
            revert InsufficientSwapOutput(usdcOut, payload.minUsdcOut);
        }

        // 2. Optional MEV builder ETH tip to block.coinbase (for Flashbots / MEV-Share bundles)
        uint256 usdcRemaining = usdcOut;
        if (payload.coinbasePaymentWei != 0) {
            USDC.safeResetApprove(UNISWAP_ROUTER, payload.maxUsdcForCoinbase);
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
            USDC.safeResetApprove(UNISWAP_ROUTER, 0);
            usdcRemaining -= usdcSpent;
            IWETH(WETH).withdraw(payload.coinbasePaymentWei);
            (bool paid,) = block.coinbase.call{value: payload.coinbasePaymentWei}("");
            if (!paid) revert CoinbasePaymentFailed();
        }

        // 3. Convert remaining USDC -> loanToken when market debt is USDT or AUSD
        uint256 loanReceived = usdcRemaining;
        if (payload.loanToken == USDT) {
            uint256 usdtBefore = IERC20(USDT).balanceOf(address(this));
            USDC.safeResetApprove(CURVE_3POOL, usdcRemaining);
            // 3pool indices: 0 = DAI, 1 = USDC, 2 = USDT
            ICurve3Pool(CURVE_3POOL).exchange(1, 2, usdcRemaining, payload.minLoanOut);
            loanReceived = IERC20(USDT).balanceOf(address(this)) - usdtBefore;
        } else if (payload.loanToken == AUSD) {
            USDC.safeResetApprove(UNISWAP_ROUTER, usdcRemaining);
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

        // 4. Approve Morpho to pull exact repayment amount
        payload.loanToken.safeResetApprove(MORPHO, repaidAssets);
    }

    /// @notice Read-only Curve quote helper for off-chain bots and curator checks.
    function quoteSusdatToUsdc(uint256 susdatAmount) external view returns (uint256) {
        return ICurveCryptoPool(CURVE_SUSDAT_USDC).get_dy(1, 0, susdatAmount);
    }
}
