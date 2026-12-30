// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

/// @title UvExecutor15
/// @notice Makes the calls of a swap for its router and sends the router its balance of every token in the route.
/// @dev Does not check prices. The router enforces the minimum output.
contract UvExecutor15 {
    /// @notice One call of a route.
    /// @param tokenIn Token spent, 0 for native coin.
    /// @param amount Exact amount, or with `share` a part of the balance of tokenIn in bps.
    /// @param pay How the target is paid:
    ///        NONE         no token transfer; a native amount is sent as value
    ///        TRANSFER     tokenIn is sent before the call; empty data means no call
    ///        APPROVE      the target is approved for the amount during the call
    ///        CALLBACK     the target calls back with (int256, int256, bytes) and is paid the positive delta
    ///        LOCK         the target calls back with unlockCallback or lockAcquired;
    ///                     data = selector | abi.encode(bytes), the bytes being abi.encode(Lock)
    ///        PAIR         constant-product pair; data = abi.encode(address to, uint256 feePpm)
    ///        PAIR_QUOTED  pair priced by its getAmountOut; data = abi.encode(address to)
    ///        With PAIR and PAIR_QUOTED, amount 0 swaps what was already sent to the pair.
    /// @param patch Byte offset in `data` of the word to replace with the amount, 0 for none.
    struct Step {
        address target;
        address tokenIn;
        address tokenOut;
        uint256 amount;
        uint8 pay;
        bool share;
        uint16 patch;
        bytes data;
    }

    /// @notice A swap in a Uniswap V4 PoolManager or a PancakeSwap Infinity Vault. Currency 0 is native coin.
    /// @param to Receives the output, wrapped if it is native coin.
    /// @param patch Byte offset in `swapData` of the word to replace with minus the amount paid.
    struct Lock {
        address currencyIn;
        address currencyOut;
        address to;
        address swapTarget;
        uint256 patch;
        bytes swapData;
    }

    uint8 public constant NONE = 0;
    uint8 public constant TRANSFER = 1;
    uint8 public constant APPROVE = 2;
    uint8 public constant CALLBACK = 3;
    uint8 public constant LOCK = 4;
    uint8 public constant PAIR = 5;
    uint8 public constant PAIR_QUOTED = 6;
    uint256 public constant MAX_STEPS = 16;
    uint256 public constant ALL = 10_000;
    uint256 public constant PPM = 1_000_000;

    address public immutable ROUTER;
    IWETH public immutable WNATIVE;
    address public immutable PERMIT2;
    /// @notice ERC-1820 registry, refused as a target.
    address public constant ERC1820 = 0x1820a4B7618BdE71Dce8cdc73aAB6C95905faD24;

    bool private transient _locked;
    address private transient _cbCaller;
    uint8 private transient _cbKind;
    address private transient _cbToken;
    uint256 private transient _cbMax;
    bytes32 private transient _cbHash;

    error NotRouter();
    error Reentrancy();
    error BadConfig();
    error BadRoute();
    error BadStep(uint256 i);
    error BadTarget(address target);
    error BadSelector(bytes4 selector);
    error NoOutput(uint256 i);
    error CallbackUnused(uint256 i);
    error AllowanceLeft(uint256 i);
    error UnauthorizedCallback();
    error BadCallbackAmount();
    error TransferFailed(address token);
    error NativeRefused();

    constructor(address router, address wnative, address permit2) {
        if (router == address(0) || wnative.code.length == 0 || permit2 == address(0)) revert BadConfig();
        ROUTER = router;
        WNATIVE = IWETH(wnative);
        PERMIT2 = permit2;
    }

    /// @notice Runs route = abi.encode(Step[]) and sends the router the balance of every token in it.
    ///         Native coin is wrapped. Only the router can call.
    /// @return tokens The tokens of the route, without repeats.
    function run(address tokenIn, address tokenOut, bytes calldata route)
        external
        payable
        returns (address[] memory tokens)
    {
        if (msg.sender != ROUTER) revert NotRouter();
        if (_locked) revert Reentrancy();
        _locked = true;
        if (msg.value != 0) WNATIVE.deposit{value: msg.value}();
        Step[] calldata steps = _steps(route);
        uint256 n = steps.length;
        if (n == 0 || n > MAX_STEPS) revert BadStep(0);
        for (uint256 i; i < n; ++i) {
            _step(i, steps[i]);
        }
        tokens = _sweepAll(tokenIn, tokenOut, steps);
        _locked = false;
    }

    function _steps(bytes calldata route) private pure returns (Step[] calldata steps) {
        if (route.length < 64 || uint256(bytes32(route[:32])) != 32) revert BadRoute();
        assembly ("memory-safe") {
            steps.length := calldataload(add(route.offset, 0x20))
            steps.offset := add(route.offset, 0x40)
        }
    }

    function _step(uint256 i, Step calldata s) private {
        uint8 pay = s.pay;
        address target = s.target;
        _checkTarget(target);
        if (pay > PAIR_QUOTED) revert BadStep(i);
        uint256 amount = _amount(i, s);
        if (pay >= PAIR) {
            if (s.patch != 0 || s.tokenIn == address(0)) revert BadStep(i);
            _pair(i, s, amount);
            return;
        }
        bytes memory data = s.data;
        if (data.length >= 4) _checkSelector(bytes4(data));
        if (s.patch != 0) {
            uint256 off = s.patch;
            if (off < 4 || off + 32 > data.length || pay == LOCK) revert BadStep(i);
            assembly ("memory-safe") {
                mstore(add(add(data, 0x20), off), amount)
            }
        }
        address token = s.tokenIn;
        if (token == address(0) && pay != NONE) revert BadStep(i);
        uint256 value;
        if (pay == NONE) {
            if (token == address(0)) value = amount;
        } else if (pay == TRANSFER) {
            _transfer(token, target, amount);
            if (data.length == 0) return;
        } else if (pay == APPROVE) {
            _approve(token, target, amount);
        } else {
            bytes32 h;
            if (pay == LOCK) {
                if (data.length < 4) revert BadStep(i);
                h = keccak256(abi.decode(s.data[4:], (bytes)));
            }
            (_cbCaller, _cbKind, _cbToken, _cbMax, _cbHash) = (target, pay, token, amount, h);
        }
        _call(target, value, data);
        if (pay == APPROVE) {
            if (IERC20(token).allowance(address(this), target) != 0) {
                _approve(token, target, 0);
                if (IERC20(token).allowance(address(this), target) != 0) revert AllowanceLeft(i);
            }
        } else if (pay == CALLBACK || pay == LOCK) {
            if (_cbCaller != address(0)) revert CallbackUnused(i);
            _cbMax = 0;
        }
    }

    function _amount(uint256 i, Step calldata s) private view returns (uint256 amount) {
        amount = s.amount;
        if (s.share) {
            if (amount == 0 || amount > ALL) revert BadStep(i);
            uint256 bal = s.tokenIn == address(0) ? address(this).balance : _balanceOf(s.tokenIn, address(this));
            amount = amount == ALL ? bal : bal * amount / ALL;
            if (amount == 0) revert BadStep(i);
        } else if (amount == 0 && s.pay != PAIR && s.pay != PAIR_QUOTED && s.tokenIn != address(0)) {
            revert BadStep(i);
        }
    }

    function _pair(uint256 i, Step calldata s, uint256 amount) private {
        address pair = s.target;
        address to;
        uint256 feePpm;
        if (s.pay == PAIR) {
            (to, feePpm) = abi.decode(s.data, (address, uint256));
            if (feePpm >= PPM) revert BadStep(i);
        } else {
            to = abi.decode(s.data, (address));
        }
        if (amount != 0) _transfer(s.tokenIn, pair, amount);
        (uint256 r0, uint256 r1) = _reserves(pair);
        bool zeroForOne = s.tokenIn < s.tokenOut;
        (uint256 rIn, uint256 rOut) = zeroForOne ? (r0, r1) : (r1, r0);
        uint256 amountIn = _balanceOf(s.tokenIn, pair) - rIn;
        uint256 out;
        if (s.pay == PAIR) {
            uint256 x = amountIn * (PPM - feePpm);
            out = x * rOut / (rIn * PPM + x);
        } else {
            out = IPairQuoted(pair).getAmountOut(amountIn, s.tokenIn);
        }
        if (out == 0) revert NoOutput(i);
        (uint256 o0, uint256 o1) = zeroForOne ? (uint256(0), out) : (out, uint256(0));
        IPair(pair).swap(o0, o1, to, "");
    }

    /// @notice Swap callback of Uniswap V3 style pools, under any function name.
    fallback() external {
        _claim(CALLBACK);
        if (msg.data.length < 68) revert BadCallbackAmount();
        int256 a0 = int256(uint256(bytes32(msg.data[4:36])));
        int256 a1 = int256(uint256(bytes32(msg.data[36:68])));
        int256 owed = a0 > 0 ? a0 : a1;
        if (owed <= 0 || uint256(owed) > _cbMax) revert BadCallbackAmount();
        _transfer(_cbToken, msg.sender, uint256(owed));
    }

    /// @notice Uniswap V4 callback.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        _lockCallback(data);
        return "";
    }

    /// @notice PancakeSwap Infinity callback.
    function lockAcquired(bytes calldata data) external returns (bytes memory) {
        _lockCallback(data);
        return "";
    }

    function _claim(uint8 kind) private {
        if (msg.sender != _cbCaller || msg.sender == address(0) || _cbKind != kind) revert UnauthorizedCallback();
        _cbCaller = address(0);
        _cbKind = 0;
    }

    function _lockCallback(bytes calldata data) private {
        _claim(LOCK);
        if (keccak256(data) != _cbHash) revert UnauthorizedCallback();
        _cbHash = 0;
        Lock memory l = abi.decode(data, (Lock));
        address token = _cbToken;
        uint256 paid = _lockPay(l.currencyIn, token, _cbMax);
        (int128 dIn, int128 dOut) = _lockSwap(l, paid);
        int256 leftIn = int256(paid) + dIn;
        if (leftIn < 0 || dOut <= 0) revert BadCallbackAmount();
        if (leftIn > 0) _take(l.currencyIn, token, address(this), uint256(leftIn));
        _take(l.currencyOut, address(WNATIVE), l.to, uint256(uint128(dOut)));
    }

    function _lockPay(address currencyIn, address token, uint256 amount) private returns (uint256 paid) {
        IVault(msg.sender).sync(currencyIn);
        if (currencyIn == address(0)) {
            if (token != address(WNATIVE)) revert BadCallbackAmount();
            WNATIVE.withdraw(amount);
            paid = IVault(msg.sender).settle{value: amount}();
        } else {
            if (token != currencyIn) revert BadCallbackAmount();
            _transfer(token, msg.sender, amount);
            paid = IVault(msg.sender).settle();
        }
        if (paid == 0 || paid > uint256(uint128(type(int128).max))) revert BadCallbackAmount();
    }

    function _lockSwap(Lock memory l, uint256 paid) private returns (int128 dIn, int128 dOut) {
        bytes memory swapData = l.swapData;
        uint256 off = l.patch;
        if (off < 4 || off + 32 > swapData.length) revert BadCallbackAmount();
        _checkTarget(l.swapTarget);
        _checkSelector(bytes4(swapData));
        int256 spec = -int256(paid);
        assembly ("memory-safe") {
            mstore(add(add(swapData, 0x20), off), spec)
        }
        bytes memory ret = _call(l.swapTarget, 0, swapData);
        if (ret.length < 32) revert BadCallbackAmount();
        int256 delta = abi.decode(ret, (int256));
        int128 d0 = int128(delta >> 128);
        int128 d1 = int128(delta);
        (dIn, dOut) = l.currencyIn < l.currencyOut ? (d0, d1) : (d1, d0);
    }

    function _take(address currency, address wrapped, address to, uint256 amount) private {
        if (currency != address(0)) {
            IVault(msg.sender).take(currency, to, amount);
            return;
        }
        IVault(msg.sender).take(address(0), address(this), amount);
        WNATIVE.deposit{value: amount}();
        if (to != address(this)) _transfer(wrapped, to, amount);
    }

    function _checkTarget(address t) private view {
        if (t == ROUTER || t == address(this) || t == PERMIT2 || t == ERC1820 || t.code.length == 0) {
            revert BadTarget(t);
        }
    }

    /// @dev Not a complete list. The router's minOut is the protection.
    function _checkSelector(bytes4 s) private pure {
        if (
            s == 0x23b872dd // transferFrom(address,address,uint256)
                || s == 0x095ea7b3 // approve(address,uint256)
                || s == 0x39509351 // increaseAllowance(address,uint256)
                || s == 0x3177029f // approveAndCall(address,uint256)
                || s == 0xcae9ca51 // approveAndCall(address,uint256,bytes)
                || s == 0xd505accf // permit(address,address,uint256,uint256,uint8,bytes32,bytes32)
                || s == 0x8fcbaf0c // permit(address,address,uint256,uint256,bool,uint8,bytes32,bytes32)
                || s == 0xa22cb465 // setApprovalForAll(address,bool)
                || s == 0x42842e0e // safeTransferFrom(address,address,uint256)
                || s == 0xb88d4fde // safeTransferFrom(address,address,uint256,bytes)
                || s == 0xf242432a // safeTransferFrom(address,address,uint256,uint256,bytes)
                || s == 0x2eb2c2d6 // safeBatchTransferFrom(address,address,uint256[],uint256[],bytes)
                || s == 0x959b8c3f // authorizeOperator(address)
                || s == 0x62ad1b83 // operatorSend(address,address,uint256,bytes,bytes)
                || s == 0xd73dd623 // increaseApproval(address,uint256)
                || s == 0x9fd5a6cf // permit(address,address,uint256,uint256,bytes)
                || s == 0x87517c45 // approve(address,address,uint160,uint48)
                || s == 0x426a8493 // approve(address,uint256,uint256)
                || s == 0x558a7297 // setOperator(address,bool)
                || s == 0xac9650d8 // multicall(bytes[])
                || s == 0x5ae401dc // multicall(uint256,bytes[])
                || s == 0x1f0464d1 // multicall(bytes32,bytes[])
                || s == 0xd2423b51 // batch(bytes[],bool)
                || s == 0x5df8122f // setManager(address,address)
                || s == 0x29965a1d // setInterfaceImplementer(address,bytes32,address)
        ) revert BadSelector(s);
    }

    function _call(address target, uint256 value, bytes memory data) private returns (bytes memory ret) {
        bool ok;
        (ok, ret) = target.call{value: value}(data);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret, 0x20), mload(ret))
            }
        }
    }

    function _sweepAll(address tokenIn, address tokenOut, Step[] calldata steps)
        private
        returns (address[] memory tokens)
    {
        uint256 n = steps.length;
        tokens = new address[](2 * n + 3);
        uint256 k;
        (tokens, k) = _add(tokens, k, tokenIn);
        (tokens, k) = _add(tokens, k, tokenOut);
        bool native = address(this).balance != 0;
        for (uint256 i; i < n; ++i) {
            Step calldata s = steps[i];
            if (s.tokenIn == address(0) || s.tokenOut == address(0)) native = true;
            (tokens, k) = _add(tokens, k, s.tokenIn);
            (tokens, k) = _add(tokens, k, s.tokenOut);
        }
        if (native) {
            uint256 b = address(this).balance;
            if (b != 0) WNATIVE.deposit{value: b}();
            (tokens, k) = _add(tokens, k, address(WNATIVE));
        }
        assembly ("memory-safe") {
            mstore(tokens, k)
        }
        for (uint256 i; i < k; ++i) {
            uint256 left = _balanceOf(tokens[i], address(this));
            if (left != 0) _transfer(tokens[i], msg.sender, left);
        }
    }

    function _add(address[] memory a, uint256 k, address t) private pure returns (address[] memory, uint256) {
        if (t == address(0)) return (a, k);
        for (uint256 j; j < k; ++j) {
            if (a[j] == t) return (a, k);
        }
        a[k] = t;
        return (a, k + 1);
    }

    receive() external payable {
        if (!_locked) revert NativeRefused();
    }

    function _reserves(address pair) private view returns (uint256 r0, uint256 r1) {
        (bool ok, bytes memory ret) = pair.staticcall(abi.encodeWithSelector(0x0902f1ac));
        if (!ok || ret.length < 64) revert BadTarget(pair);
        (r0, r1) = abi.decode(ret, (uint256, uint256));
    }

    function _transfer(address token, address to, uint256 amount) private {
        (bool ok, bytes memory ret) = token.call(abi.encodeCall(IERC20.transfer, (to, amount)));
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool))) || token.code.length == 0) {
            revert TransferFailed(token);
        }
    }

    function _approve(address token, address spender, uint256 amount) private {
        (bool ok, bytes memory ret) = token.call(abi.encodeCall(IERC20.approve, (spender, amount)));
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool))) || token.code.length == 0) {
            revert TransferFailed(token);
        }
    }

    function _balanceOf(address token, address who) private view returns (uint256) {
        return IERC20(token).balanceOf(who);
    }
}

interface IERC20 {
    function balanceOf(address) external view returns (uint256);
    function allowance(address, address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function approve(address, uint256) external returns (bool);
}

interface IWETH {
    function deposit() external payable;
    function withdraw(uint256) external;
}

interface IPair {
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
}

interface IPairQuoted {
    function getAmountOut(uint256 amountIn, address tokenIn) external view returns (uint256);
}

interface IVault {
    function sync(address currency) external;
    function settle() external payable returns (uint256 paid);
    function take(address currency, address to, uint256 amount) external;
}
