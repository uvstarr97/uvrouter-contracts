// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {UvExecutor15} from "../../../src/v15/UvExecutor15.sol";

interface IV3Swap {
    function swap(
        address recipient,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 sqrtPriceLimitX96,
        bytes calldata data
    ) external returns (int256, int256);
}

interface IMetricSwap {
    function swap(
        address recipient,
        bool zeroForOne,
        int128 amountSpecified,
        uint128 priceLimitX64,
        bytes calldata callbackData,
        bytes calldata extensionData
    ) external returns (int256, int256);
}

interface IV4 {
    struct PoolKey {
        address currency0;
        address currency1;
        uint24 fee;
        int24 tickSpacing;
        address hooks;
    }

    struct SwapParams {
        bool zeroForOne;
        int256 amountSpecified;
        uint160 sqrtPriceLimitX96;
    }

    function unlock(bytes calldata data) external returns (bytes memory);
    function swap(PoolKey memory key, SwapParams memory params, bytes calldata hookData) external returns (int256);
}

interface IInf {
    struct PoolKey {
        address currency0;
        address currency1;
        address hooks;
        address poolManager;
        uint24 fee;
        bytes32 parameters;
    }

    struct SwapParams {
        bool zeroForOne;
        int256 amountSpecified;
        uint160 sqrtPriceLimitX96;
    }

    function lock(bytes calldata data) external returns (bytes memory);
    function swap(PoolKey memory key, SwapParams memory params, bytes calldata hookData) external returns (int256);
}

interface IInfBin {
    function swap(IInf.PoolKey memory key, bool swapForY, int128 amountSpecified, bytes calldata hookData)
        external
        returns (int256);
}

interface IWNative {
    function withdraw(uint256) external;
    function deposit() external payable;
}

/// Executor steps for each pool shape, as the off-chain encoder lays them out.
library Route15 {
    uint160 internal constant MIN_SQRT_PLUS_1 = 4295128740;
    uint160 internal constant MAX_SQRT_MINUS_1 = 1461446703485210103287273052203988822378723970341;
    uint16 internal constant ALL = 10_000;

    function _s(
        address target,
        address tin,
        address tout,
        uint256 amount,
        bool share,
        uint8 pay,
        uint16 patch,
        bytes memory data
    ) private pure returns (UvExecutor15.Step memory) {
        return UvExecutor15.Step(target, tin, tout, amount, pay, share, patch, data);
    }

    /// Constant-product pair, fee in parts per million.
    function v2(address pair, address tin, address tout, uint256 shareBps, uint256 feePpm, address to)
        internal
        pure
        returns (UvExecutor15.Step memory)
    {
        return _s(pair, tin, tout, shareBps, true, 5, 0, abi.encode(to, feePpm));
    }

    /// The input is already in the pair.
    function v2Prepaid(address pair, address tin, address tout, uint256 feePpm, address to)
        internal
        pure
        returns (UvExecutor15.Step memory)
    {
        return _s(pair, tin, tout, 0, false, 5, 0, abi.encode(to, feePpm));
    }

    /// Solidly / Aerodrome pool: the pool prices itself.
    function solidly(address pair, address tin, address tout, uint256 shareBps, address to)
        internal
        pure
        returns (UvExecutor15.Step memory)
    {
        return _s(pair, tin, tout, shareBps, true, 6, 0, abi.encode(to));
    }

    function solidlyPrepaid(address pair, address tin, address tout, address to)
        internal
        pure
        returns (UvExecutor15.Step memory)
    {
        return _s(pair, tin, tout, 0, false, 6, 0, abi.encode(to));
    }

    /// Uniswap V3 and every pool with its swap(): PancakeSwap V3, Slipstream, Algebra, Solidly V3.
    function v3(address pool, address tin, address tout, uint256 shareBps, address to)
        internal
        pure
        returns (UvExecutor15.Step memory)
    {
        bool z = tin < tout;
        bytes memory d =
            abi.encodeCall(IV3Swap.swap, (to, z, int256(0), z ? MIN_SQRT_PLUS_1 : MAX_SQRT_MINUS_1, bytes("")));
        return _s(pool, tin, tout, shareBps, true, 3, 68, d);
    }

    /// Metric OMM: swap(recipient, zeroForOne, int128 amount, uint128 limitX64, bytes, bytes).
    function metric(address pool, address tin, address tout, bool zeroForOne, uint256 shareBps, address to)
        internal
        pure
        returns (UvExecutor15.Step memory)
    {
        bytes memory d = abi.encodeCall(
            IMetricSwap.swap, (to, zeroForOne, int128(0), zeroForOne ? 0 : type(uint128).max, bytes(""), bytes(""))
        );
        return _s(pool, tin, tout, shareBps, true, 3, 68, d);
    }

    function v4Key(address tin, address tout, uint24 fee, int24 ts, address hooks, bool native, address wnative)
        internal
        pure
        returns (IV4.PoolKey memory k, address cIn, address cOut)
    {
        cIn = native && tin == wnative ? address(0) : tin;
        cOut = native && tout == wnative ? address(0) : tout;
        (address c0, address c1) = cIn < cOut ? (cIn, cOut) : (cOut, cIn);
        k = IV4.PoolKey(c0, c1, fee, ts, hooks);
    }

    /// Uniswap V4: unlock, pay, swap exact in, take. A token not in the key is its native currency.
    function v4(address manager, IV4.PoolKey memory k, address tin, address tout, uint256 shareBps, address to)
        internal
        pure
        returns (UvExecutor15.Step memory)
    {
        address cIn = tin == k.currency0 || tin == k.currency1 ? tin : address(0);
        address cOut = tout == k.currency0 || tout == k.currency1 ? tout : address(0);
        bool z = cIn < cOut;
        bytes memory swapData = abi.encodeCall(
            IV4.swap, (k, IV4.SwapParams(z, int256(0), z ? MIN_SQRT_PLUS_1 : MAX_SQRT_MINUS_1), bytes(""))
        );
        bytes memory lock = abi.encode(UvExecutor15.Lock(cIn, cOut, to, manager, 196, swapData));
        return _s(manager, tin, tout, shareBps, true, 4, 0, abi.encodeCall(IV4.unlock, (lock)));
    }

    /// PancakeSwap Infinity CL (`bin` false) or Bin. A token not in the key is its native currency.
    function inf(
        address vault,
        IInf.PoolKey memory k,
        address tin,
        address tout,
        uint256 shareBps,
        bool bin,
        address to
    ) internal pure returns (UvExecutor15.Step memory) {
        address cIn = tin == k.currency0 || tin == k.currency1 ? tin : address(0);
        address cOut = tout == k.currency0 || tout == k.currency1 ? tout : address(0);
        bool z = cIn < cOut;
        bytes memory swapData = bin
            ? abi.encodeCall(IInfBin.swap, (k, z, int128(0), bytes("")))
            : abi.encodeCall(
                IInf.swap, (k, IInf.SwapParams(z, int256(0), z ? MIN_SQRT_PLUS_1 : MAX_SQRT_MINUS_1), bytes(""))
            );
        bytes memory lock = abi.encode(UvExecutor15.Lock(cIn, cOut, to, k.poolManager, 228, swapData));
        return _s(vault, tin, tout, shareBps, true, 4, 0, abi.encodeCall(IInf.lock, (lock)));
    }

    function unwrap(address wnative, uint256 shareBps) internal pure returns (UvExecutor15.Step memory) {
        return _s(wnative, wnative, address(0), shareBps, true, 0, 4, abi.encodeCall(IWNative.withdraw, (0)));
    }

    function wrap(address wnative, uint256 shareBps) internal pure returns (UvExecutor15.Step memory) {
        return _s(wnative, address(0), wnative, shareBps, true, 0, 0, abi.encodeCall(IWNative.deposit, ()));
    }

    function call(
        address target,
        address tin,
        address tout,
        uint256 amount,
        bool share,
        uint8 pay,
        uint16 patch,
        bytes memory data
    ) internal pure returns (UvExecutor15.Step memory) {
        return _s(target, tin, tout, amount, share, pay, patch, data);
    }

    function one(UvExecutor15.Step memory a) internal pure returns (UvExecutor15.Step[] memory s) {
        s = new UvExecutor15.Step[](1);
        s[0] = a;
    }

    function two(UvExecutor15.Step memory a, UvExecutor15.Step memory b)
        internal
        pure
        returns (UvExecutor15.Step[] memory s)
    {
        s = new UvExecutor15.Step[](2);
        (s[0], s[1]) = (a, b);
    }

    function three(UvExecutor15.Step memory a, UvExecutor15.Step memory b, UvExecutor15.Step memory c)
        internal
        pure
        returns (UvExecutor15.Step[] memory s)
    {
        s = new UvExecutor15.Step[](3);
        (s[0], s[1], s[2]) = (a, b, c);
    }
}
