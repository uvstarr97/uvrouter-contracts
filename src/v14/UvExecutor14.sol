// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

/// @title UvExecutor14
/// @notice Makes the calls of a UvRouter14 swap with the tokens the router sent it.
/// @dev Only ROUTER may call `run`. Holds no approval and, outside `run`, no balance: every token a
///      step names is sent to ROUTER at the end of `run`. Checks no price: the router does.
contract UvExecutor14 {
    /// @notice One call of the route.
    /// @dev `amount`: exact, or with `share` a share in bps of what this contract holds of `tokenIn`
    ///      (`tokenIn` 0: native coin) when the step runs. `patch` != 0: the byte offset in `data` of a
    ///      32-byte word overwritten with that amount. `pay` says how `target` gets the amount:
    ///        NONE      nothing is moved; a native `tokenIn` is sent as the call's value
    ///        TRANSFER  `tokenIn` transferred to `target` before the call (no call when `data` is empty)
    ///        APPROVE   `target` approved for the amount during the call, then 0
    ///        CALLBACK  `target` may call back once with (int256, int256, bytes) and be paid the positive
    ///                  delta in `tokenIn`, at most the amount
    ///        LOCK      `data` = selector | abi.encode(bytes lock); `target` may call back once with
    ///                  `unlockCallback(lock)` or `lockAcquired(lock)` (see `Lock`)
    ///        PAIR      constant-product pair: `data` = abi.encode(address to, uint256 feePpm); the amount
    ///                  is transferred to `target` (none when it is 0: already there) and the output of
    ///                  what the pair holds above its reserve is asked with `swap`
    ///        PAIR_QUOTED  as PAIR, `data` = abi.encode(address to), output from the pair's
    ///                  `getAmountOut(amountIn, tokenIn)`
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

    /// @notice A swap inside a singleton's lock (Uniswap V4 PoolManager, PancakeSwap Infinity Vault),
    ///         paid first. Currency 0 is the native coin.
    /// @dev The caller is synced on `currencyIn` and paid the step's amount, `settle()` returns what it
    ///      credited, `swapData` gets minus that at byte `patch` and is called on `swapTarget`; the
    ///      first return word is the BalanceDelta. The output and any unswapped input are taken; the
    ///      output goes to `to`, wrapped when native.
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
    /// @notice ERC-1820 registry (same address on every chain); refused so no step can name a manager
    ///         or interface implementer for this contract.
    address public constant ERC1820 = 0x1820a4B7618BdE71Dce8cdc73aAB6C95905faD24;

    bool private transient _locked;
    /// @dev The only address whose callback is honoured, set before its step and cleared on first use.
    address private transient _cbCaller;
    uint8 private transient _cbKind;
    address private transient _cbToken;
    uint256 private transient _cbMax;
    bytes32 private transient _cbHash;

    error NotRouter();
    error Reentrancy();
    error BadConfig();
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

    /// @notice Runs `steps`, then sends ROUTER all this contract holds of `tokenIn`, `tokenOut` and every
    ///         step's tokens (native coin wrapped first).
    /// @return tokens The tokens swept, without repeats; the router refunds from the same list.
    function run(address tokenIn, address tokenOut, Step[] calldata steps)
        external
        returns (address[] memory tokens)
    {
        if (msg.sender != ROUTER) revert NotRouter();
        if (_locked) revert Reentrancy();
        _locked = true;
        uint256 n = steps.length;
        if (n == 0 || n > MAX_STEPS) revert BadStep(0);
        for (uint256 i; i < n; ++i) {
            _step(i, steps[i]);
        }
        tokens = _sweepAll(tokenIn, tokenOut, steps);
        _locked = false;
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
        // forge-lint: disable-next-line(unsafe-typecast) the first four bytes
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
            _approve(token, target, 0);
            if (IERC20(token).allowance(address(this), target) != 0) revert AllowanceLeft(i);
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

    /// @dev Prices what the pair holds above its reserve, so a token taxed on transfer trades what arrived.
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

    /// @notice V3-style swap callback under any name (Uniswap V3 and its forks, Algebra, Slipstream,
    ///         Solidly V3, ...): (int256 amount0Delta, int256 amount1Delta, bytes).
    fallback() external {
        _claim(CALLBACK);
        if (msg.data.length < 68) revert BadCallbackAmount();
        int256 a0 = int256(uint256(bytes32(msg.data[4:36])));
        int256 a1 = int256(uint256(bytes32(msg.data[36:68])));
        int256 owed = a0 > 0 ? a0 : a1;
        // forge-lint: disable-next-line(unsafe-typecast) owed > 0 checked first
        if (owed <= 0 || uint256(owed) > _cbMax) revert BadCallbackAmount();
        // forge-lint: disable-next-line(unsafe-typecast) owed > 0
        _transfer(_cbToken, msg.sender, uint256(owed));
    }

    /// @notice Uniswap V4 unlock callback.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        _lockCallback(data);
        return "";
    }

    /// @notice PancakeSwap Infinity lock callback.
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
        // forge-lint: disable-next-line(unsafe-typecast) paid <= int128 max
        int256 leftIn = int256(paid) + dIn;
        if (leftIn < 0 || dOut <= 0) revert BadCallbackAmount();
        // forge-lint: disable-next-line(unsafe-typecast) leftIn >= 0 checked above
        if (leftIn > 0) _take(l.currencyIn, token, address(this), uint256(leftIn));
        // forge-lint: disable-next-line(unsafe-typecast) dOut > 0 checked above
        _take(l.currencyOut, address(WNATIVE), l.to, uint256(uint128(dOut)));
    }

    /// @dev Pays the caller (the vault) `amount` of `token` in `currencyIn`; returns what it credited.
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

    /// @dev Swaps `paid` exact in; returns the input and output deltas.
    function _lockSwap(Lock memory l, uint256 paid) private returns (int128 dIn, int128 dOut) {
        bytes memory swapData = l.swapData;
        uint256 off = l.patch;
        if (off < 4 || off + 32 > swapData.length) revert BadCallbackAmount();
        _checkTarget(l.swapTarget);
        // forge-lint: disable-next-line(unsafe-typecast) the first four bytes, length checked above
        _checkSelector(bytes4(swapData));
        // forge-lint: disable-next-line(unsafe-typecast) paid <= int128 max checked by the caller
        int256 spec = -int256(paid);
        assembly ("memory-safe") {
            mstore(add(add(swapData, 0x20), off), spec)
        }
        bytes memory ret = _call(l.swapTarget, 0, swapData);
        if (ret.length < 32) revert BadCallbackAmount();
        int256 delta = abi.decode(ret, (int256));
        // forge-lint: disable-next-line(unsafe-typecast) BalanceDelta packs two int128s
        int128 d0 = int128(delta >> 128);
        // forge-lint: disable-next-line(unsafe-typecast) low half
        int128 d1 = int128(delta);
        (dIn, dOut) = l.currencyIn < l.currencyOut ? (d0, d1) : (d1, d0);
    }

    /// @dev A native currency is taken here and wrapped before it is forwarded.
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

    /// @dev Calls that move others' tokens or grant this contract's are never made. The list cannot
    ///      name every grant a token may offer; what a grant left behind can take is what this
    ///      contract holds during a later swap, which that swap's minOut bounds.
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

    /// @dev Native coin only during `run` (unwrapping, a singleton's take, a venue paying native).
    receive() external payable {
        if (!_locked) revert NativeRefused();
    }

    /// @dev The first two words of getReserves(): uint112 on V2 pairs, uint256 on Solidly pools.
    function _reserves(address pair) private view returns (uint256 r0, uint256 r1) {
        (bool ok, bytes memory ret) = pair.staticcall(abi.encodeWithSelector(0x0902f1ac));
        if (!ok || ret.length < 64) revert BadTarget(pair);
        (r0, r1) = abi.decode(ret, (uint256, uint256));
    }

    /// @dev Tolerates tokens that return nothing.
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

/// @dev Common to Uniswap V4's PoolManager and PancakeSwap Infinity's Vault.
interface IVault {
    function sync(address currency) external;
    function settle() external payable returns (uint256 paid);
    function take(address currency, address to, uint256 amount) external;
}
