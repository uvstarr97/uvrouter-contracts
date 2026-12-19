// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

// Minimal stand-ins for Uniswap V4's PoolManager and PancakeSwap Infinity's
// Vault + CL / Bin pool managers: flash accounting (per-locker currency
// deltas that must net to zero before unlock returns), sync / settle / take,
// fixed-price pools keyed by the hash of their full PoolKey, native currency
// as address(0). `mode` makes a pool misbehave like a hostile hook would.
// The real contracts are exercised by the fork tests.

interface IERC20M {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
}

interface IUnlockCb {
    function unlockCallback(bytes calldata) external returns (bytes memory);
}

interface ILockCb {
    function lockAcquired(bytes calldata) external returns (bytes memory);
}

/// Flash accounting shared by both mocks.
abstract contract MiniAccounting {
    // Pool modes.
    uint8 public constant HONEST = 0;
    uint8 public constant OVERCHARGE = 1; // a hook takes 10% more input than specified
    uint8 public constant PARTIAL = 2; // consumes half the input (price limit / hook)
    uint8 public constant NO_OUTPUT = 3; // returns zero output
    uint8 public constant HOOK_CALL = 4; // calls `hookTarget` with `hookData` mid-swap, bubbling a revert
    uint8 public constant OWE_OUTPUT = 5; // a hook makes the swapper owe the output currency

    address public locker;
    address internal synced;
    uint256 internal syncedReserve;
    bool internal isSynced;
    mapping(address who => mapping(address currency => int256)) public delta;
    uint256 public nonzero;

    struct Pool {
        uint256 num; // token1 per token0 = num / den
        uint256 den;
        uint8 mode;
        bool exists;
    }

    mapping(bytes32 id => Pool) public pools;
    address public hookTarget;
    bytes public hookData;

    receive() external payable {}

    function setHookCall(address t, bytes calldata d) external {
        hookTarget = t;
        hookData = d;
    }

    function _bal(address c) internal view returns (uint256) {
        return c == address(0) ? address(this).balance : IERC20M(c).balanceOf(address(this));
    }

    function _account(address who, address c, int256 d) internal {
        if (d == 0) return;
        int256 before = delta[who][c];
        int256 next = before + d;
        if (before == 0) nonzero++;
        else if (next == 0) nonzero--;
        delta[who][c] = next;
    }

    function sync(address c) external {
        require(locker != address(0), "locked");
        synced = c;
        isSynced = true;
        syncedReserve = c == address(0) ? 0 : _bal(c);
    }

    function settle() external payable returns (uint256 paid) {
        require(locker != address(0), "locked");
        if (!isSynced || synced == address(0)) {
            paid = msg.value;
            _account(msg.sender, address(0), int256(paid));
        } else {
            require(msg.value == 0, "native");
            paid = _bal(synced) - syncedReserve;
            _account(msg.sender, synced, int256(paid));
        }
        isSynced = false;
    }

    function take(address c, address to, uint256 amount) external {
        require(locker != address(0), "locked");
        _account(msg.sender, c, -int256(amount));
        if (c == address(0)) {
            (bool ok,) = to.call{value: amount}("");
            require(ok, "native take");
        } else {
            IERC20M(c).transfer(to, amount);
        }
    }

    /// Exact input only (amountSpecified < 0). Returns the caller's delta packed like BalanceDelta.
    function _swap(bytes32 id, address c0, address c1, bool zeroForOne, int256 amountSpecified)
        internal
        returns (int256 packed)
    {
        require(locker != address(0), "locked");
        Pool memory p = pools[id];
        require(p.exists, "not initialized");
        require(amountSpecified < 0, "exact in only");
        uint256 amtIn = uint256(-amountSpecified);
        if (p.mode == PARTIAL) amtIn /= 2;
        uint256 out = zeroForOne ? amtIn * p.num / p.den : amtIn * p.den / p.num;
        if (p.mode == NO_OUTPUT) out = 0;
        uint256 charged = p.mode == OVERCHARGE ? amtIn * 11 / 10 : amtIn;
        if (p.mode == HOOK_CALL) {
            (bool ok, bytes memory ret) = hookTarget.call(hookData);
            if (!ok) {
                assembly {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
        int256 dIn = -int256(charged);
        int256 dOut = p.mode == OWE_OUTPUT ? -int256(out) : int256(out);
        (int256 d0, int256 d1) = zeroForOne ? (dIn, dOut) : (dOut, dIn);
        _account(msg.sender, c0, d0);
        _account(msg.sender, c1, d1);
        packed = int256((uint256(int256(int128(d0))) << 128) | uint256(uint128(int128(d1))));
    }

    function _runLocked(address caller, bytes calldata data, bool v4) internal returns (bytes memory r) {
        require(locker == address(0), "already unlocked");
        locker = caller;
        r = v4 ? IUnlockCb(caller).unlockCallback(data) : ILockCb(caller).lockAcquired(data);
        require(nonzero == 0, "CurrencyNotSettled");
        locker = address(0);
    }
}

contract MiniPoolManager is MiniAccounting {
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

    function idOf(PoolKey memory k) public pure returns (bytes32) {
        return keccak256(abi.encode(k));
    }

    function init(PoolKey memory k, uint256 num, uint256 den, uint8 mode) external {
        require(k.currency0 < k.currency1, "order");
        pools[idOf(k)] = Pool(num, den, mode, true);
    }

    function setMode(PoolKey memory k, uint8 mode) external {
        pools[idOf(k)].mode = mode;
    }

    function unlock(bytes calldata data) external returns (bytes memory) {
        return _runLocked(msg.sender, data, true);
    }

    function swap(PoolKey memory k, SwapParams memory p, bytes calldata) external returns (int256) {
        return _swap(idOf(k), k.currency0, k.currency1, p.zeroForOne, p.amountSpecified);
    }
}

contract MiniInfVault is MiniAccounting {
    mapping(address => bool) public isManager;

    function register(address m) external {
        isManager[m] = true;
    }

    function lock(bytes calldata data) external returns (bytes memory) {
        return _runLocked(msg.sender, data, false);
    }

    function init(bytes32 id, uint256 num, uint256 den, uint8 mode) external {
        pools[id] = Pool(num, den, mode, true);
    }

    function setMode(bytes32 id, uint8 mode) external {
        pools[id].mode = mode;
    }

    /// Called by a pool manager on behalf of the locker (the settler).
    function swapFor(address settler, bytes32 id, address c0, address c1, bool zeroForOne, int256 amountSpecified)
        external
        returns (int256 packed)
    {
        require(isManager[msg.sender], "not a manager");
        address real = msg.sender;
        // Account to the settler: temporarily act as if the settler called.
        packed = _swapAs(settler, id, c0, c1, zeroForOne, amountSpecified);
        real;
    }

    function _swapAs(address settler, bytes32 id, address c0, address c1, bool z, int256 a) private returns (int256 r) {
        require(locker == settler, "settler is not the locker");
        Pool memory p = pools[id];
        require(p.exists, "not initialized");
        require(a < 0, "exact in only");
        uint256 amtIn = uint256(-a);
        if (p.mode == PARTIAL) amtIn /= 2;
        uint256 out = z ? amtIn * p.num / p.den : amtIn * p.den / p.num;
        if (p.mode == NO_OUTPUT) out = 0;
        uint256 charged = p.mode == OVERCHARGE ? amtIn * 11 / 10 : amtIn;
        int256 dIn = -int256(charged);
        int256 dOut = p.mode == OWE_OUTPUT ? -int256(out) : int256(out);
        (int256 d0, int256 d1) = z ? (dIn, dOut) : (dOut, dIn);
        _account(settler, c0, d0);
        _account(settler, c1, d1);
        r = int256((uint256(int256(int128(d0))) << 128) | uint256(uint128(int128(d1))));
    }
}

struct InfPoolKey {
    address currency0;
    address currency1;
    address hooks;
    address poolManager;
    uint24 fee;
    bytes32 parameters;
}

contract MiniInfCLManager {
    struct SwapParams {
        bool zeroForOne;
        int256 amountSpecified;
        uint160 sqrtPriceLimitX96;
    }

    MiniInfVault public immutable vault;

    constructor(MiniInfVault v) {
        vault = v;
    }

    function idOf(InfPoolKey memory k) public pure returns (bytes32) {
        return keccak256(abi.encode(k));
    }

    function swap(InfPoolKey memory k, SwapParams memory p, bytes calldata) external returns (int256) {
        require(k.poolManager == address(this), "manager");
        return vault.swapFor(msg.sender, idOf(k), k.currency0, k.currency1, p.zeroForOne, p.amountSpecified);
    }
}

contract MiniInfBinManager {
    MiniInfVault public immutable vault;

    constructor(MiniInfVault v) {
        vault = v;
    }

    function idOf(InfPoolKey memory k) public pure returns (bytes32) {
        return keccak256(abi.encode(k));
    }

    function swap(InfPoolKey memory k, bool swapForY, int128 amountSpecified, bytes calldata) external returns (int256) {
        require(k.poolManager == address(this), "manager");
        return vault.swapFor(msg.sender, idOf(k), k.currency0, k.currency1, swapForY, amountSpecified);
    }
}

/// A hook that registers a bitmap (Infinity reads it into `parameters`).
contract MiniInfHook {
    uint16 public immutable bitmap;

    constructor(uint16 b) {
        bitmap = b;
    }

    function getHooksRegistrationBitmap() external view returns (uint16) {
        return bitmap;
    }
}
