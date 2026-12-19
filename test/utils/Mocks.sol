// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ERC20} from "solmate/src/tokens/ERC20.sol";

/// Plain mintable ERC-20.
contract MockERC20 is ERC20 {
    constructor(string memory n, uint8 d) ERC20(n, n, d) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// ERC-20 that burns `taxBps` of every transfer (sender pays it).
contract TaxToken is MockERC20 {
    uint256 public immutable taxBps;

    constructor(uint256 bps) MockERC20("TAX", 18) {
        taxBps = bps;
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        uint256 tax = amount * taxBps / 10_000;
        balanceOf[msg.sender] -= amount;
        unchecked {
            balanceOf[to] += amount - tax;
            totalSupply -= tax;
        }
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - amount;
        uint256 tax = amount * taxBps / 10_000;
        balanceOf[from] -= amount;
        unchecked {
            balanceOf[to] += amount - tax;
            totalSupply -= tax;
        }
        return true;
    }
}

/// ERC-20 that returns nothing from transfer (USDT on Ethereum style).
contract NoReturnToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    uint8 public constant decimals = 18;

    function mint(address to, uint256 a) external {
        balanceOf[to] += a;
    }

    function approve(address s, uint256 a) external {
        allowance[msg.sender][s] = a;
    }

    function transfer(address to, uint256 a) external {
        balanceOf[msg.sender] -= a;
        balanceOf[to] += a;
    }

    function transferFrom(address f, address to, uint256 a) external {
        if (allowance[f][msg.sender] != type(uint256).max) allowance[f][msg.sender] -= a;
        balanceOf[f] -= a;
        balanceOf[to] += a;
    }
}

/// ERC-20 that calls an arbitrary hook on every transfer to `hookOn`
/// (used to try re-entering the router from inside a swap).
contract HookToken is MockERC20 {
    address public hookTarget;
    bytes public hookData;
    /// Fire only on a transfer sent by this address (0: any).
    address public trigger;
    bool public hookResult;
    bytes public hookReturn;

    constructor() MockERC20("HOOK", 18) {}

    function setHook(address target, bytes calldata data, address onlyFrom) external {
        hookTarget = target;
        hookData = data;
        trigger = onlyFrom;
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        _hook();
        return super.transfer(to, amount);
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        _hook();
        return super.transferFrom(from, to, amount);
    }

    function _hook() internal {
        if (hookTarget != address(0) && (trigger == address(0) || trigger == msg.sender)) {
            address t = hookTarget;
            hookTarget = address(0); // once
            (hookResult, hookReturn) = t.call(hookData);
        }
    }
}

/// Minimal WETH9.
contract MockWETH is MockERC20 {
    constructor() MockERC20("WBNB", 18) {}

    function deposit() external payable {
        _mint(msg.sender, msg.value);
    }

    function withdraw(uint256 a) external {
        _burn(msg.sender, a);
        (bool ok,) = msg.sender.call{value: a}("");
        require(ok, "withdraw");
    }

    receive() external payable {
        _mint(msg.sender, msg.value);
    }
}

// -------------------------------------------------------------------------
// Mini UniswapV2: same swap/K-check semantics as the real pair (25 bps fee).
// -------------------------------------------------------------------------

interface IERC20Min {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
}

contract MiniV2Pair {
    address public immutable factory;
    address public token0;
    address public token1;
    uint112 private r0;
    uint112 private r1;
    uint256 public constant FEE_BPS = 25;

    constructor() {
        factory = msg.sender;
    }

    function initialize(address t0, address t1) external {
        require(msg.sender == factory);
        (token0, token1) = (t0, t1);
    }

    function getReserves() external view returns (uint112, uint112, uint32) {
        return (r0, r1, 0);
    }

    function sync() public {
        r0 = uint112(IERC20Min(token0).balanceOf(address(this)));
        r1 = uint112(IERC20Min(token1).balanceOf(address(this)));
    }

    function swap(uint256 o0, uint256 o1, address to, bytes calldata) external {
        require(o0 > 0 || o1 > 0, "out");
        require(o0 < r0 && o1 < r1, "liq");
        if (o0 > 0) _send(token0, to, o0);
        if (o1 > 0) _send(token1, to, o1);
        uint256 b0 = IERC20Min(token0).balanceOf(address(this));
        uint256 b1 = IERC20Min(token1).balanceOf(address(this));
        uint256 in0 = b0 > r0 - o0 ? b0 - (r0 - o0) : 0;
        uint256 in1 = b1 > r1 - o1 ? b1 - (r1 - o1) : 0;
        require(in0 > 0 || in1 > 0, "in");
        uint256 a0 = b0 * 10_000 - in0 * FEE_BPS;
        uint256 a1 = b1 * 10_000 - in1 * FEE_BPS;
        require(a0 * a1 >= uint256(r0) * r1 * 1e8, "K");
        sync();
    }

    function _send(address t, address to, uint256 a) private {
        (bool ok, bytes memory r) = t.call(abi.encodeCall(IERC20Min.transfer, (to, a)));
        require(ok && (r.length == 0 || abi.decode(r, (bool))), "send");
    }
}

contract MiniV2Factory {
    bytes32 public constant INIT_CODE_HASH = keccak256(type(MiniV2Pair).creationCode);
    mapping(address => mapping(address => address)) public getPair;

    function createPair(address a, address b) external returns (address pair) {
        (address t0, address t1) = a < b ? (a, b) : (b, a);
        pair = address(new MiniV2Pair{salt: keccak256(abi.encodePacked(t0, t1))}());
        MiniV2Pair(pair).initialize(t0, t1);
        getPair[t0][t1] = pair;
        getPair[t1][t0] = pair;
    }
}

// -------------------------------------------------------------------------
// Mini V3: a fixed-price pool deployed like Uniswap/Pancake V3 (CREATE2 with
// salt keccak(abi.encode(t0, t1, fee)), parameters read back from the
// deployer). It pays the recipient first, then calls back, then checks it was
// paid, exactly like the real pool. `mode` makes it misbehave on purpose.
// -------------------------------------------------------------------------

interface IV3Callback {
    function pancakeV3SwapCallback(int256, int256, bytes calldata) external;
    function uniswapV3SwapCallback(int256, int256, bytes calldata) external;
}

contract MiniV3Pool {
    // Modes.
    uint8 public constant HONEST = 0;
    uint8 public constant ASK_DOUBLE = 1; // asks to be paid twice the amount
    uint8 public constant CALLBACK_TWICE = 2; // calls the callback twice
    uint8 public constant NO_CALLBACK = 3; // pays out without asking to be paid
    uint8 public constant PARTIAL = 4; // fills only half (price limit hit)

    address public immutable token0;
    address public immutable token1;
    uint24 public immutable fee;
    bool public immutable pancake;
    /// token1 per token0, as num/den.
    uint256 public immutable num;
    uint256 public immutable den;
    uint8 public mode;

    constructor() {
        (token0, token1, fee, pancake, num, den) = MiniV3Deployer(msg.sender).params();
    }

    function setMode(uint8 m) external {
        mode = m;
    }

    /// Initialized and in range.
    function slot0() external pure returns (uint160, int24, uint16, uint16, uint16, uint8, bool) {
        return (uint160(1 << 96), 0, 0, 0, 0, 0, true);
    }

    function liquidity() external pure returns (uint128) {
        return 1;
    }

    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160, bytes calldata data)
        external
        returns (int256 a0, int256 a1)
    {
        require(amountSpecified > 0, "exact in only");
        uint256 amtIn = uint256(amountSpecified);
        if (mode == PARTIAL) amtIn /= 2;
        uint256 out = zeroForOne ? amtIn * num / den : amtIn * den / num;
        (address tin, address tout) = zeroForOne ? (token0, token1) : (token1, token0);
        IERC20Min(tout).transfer(recipient, out);
        uint256 ask = mode == ASK_DOUBLE ? amtIn * 2 : amtIn;
        (a0, a1) = zeroForOne ? (int256(ask), -int256(out)) : (-int256(out), int256(ask));
        uint256 before = IERC20Min(tin).balanceOf(address(this));
        if (mode != NO_CALLBACK) _callback(a0, a1, data);
        if (mode == CALLBACK_TWICE) _callback(a0, a1, data);
        if (mode != NO_CALLBACK) require(IERC20Min(tin).balanceOf(address(this)) >= before + amtIn, "IIA");
    }

    function _callback(int256 a0, int256 a1, bytes calldata data) private {
        if (pancake) IV3Callback(msg.sender).pancakeV3SwapCallback(a0, a1, data);
        else IV3Callback(msg.sender).uniswapV3SwapCallback(a0, a1, data);
    }
}

contract MiniV3Deployer {
    bytes32 public constant INIT_CODE_HASH = keccak256(type(MiniV3Pool).creationCode);
    bool public immutable pancake;
    address private p0;
    address private p1;
    uint24 private pfee;
    uint256 private pnum;
    uint256 private pden;

    constructor(bool isPancake) {
        pancake = isPancake;
    }

    function params() external view returns (address, address, uint24, bool, uint256, uint256) {
        return (p0, p1, pfee, pancake, pnum, pden);
    }

    /// Price: `num/den` of token1 per token0 (t0 < t1 after sorting a, b).
    function deploy(address a, address b, uint24 fee, uint256 num, uint256 den) external returns (address pool) {
        (address t0, address t1) = a < b ? (a, b) : (b, a);
        (p0, p1, pfee, pnum, pden) = (t0, t1, fee, num, den);
        pool = address(new MiniV3Pool{salt: keccak256(abi.encode(t0, t1, fee))}());
        delete p0;
    }
}

// -------------------------------------------------------------------------
// Aerodrome classic and Slipstream CL, deployed as EIP-1167 clones of
// one implementation (CREATE2 salt as on Base). The Aerodrome pool prices
// itself (getAmountOut) and checks K on its balances like the real one; its
// stable curve is constant-sum here (the real x3y+xy3 is proven on the fork).
// -------------------------------------------------------------------------

library Clone {
    function code(address impl) internal pure returns (bytes memory) {
        return abi.encodePacked(hex"3d602d80600a3d3981f3363d3d373d3d3d363d73", impl, hex"5af43d82803e903d91602b57fd5bf3");
    }

    function deploy(address impl, bytes32 salt) internal returns (address a) {
        bytes memory c = code(impl);
        assembly {
            a := create2(0, add(c, 0x20), mload(c), salt)
        }
        require(a != address(0), "clone");
    }
}

contract MiniAeroPool {
    address public factory;
    address public token0;
    address public token1;
    bool public stable;
    uint256 private r0;
    uint256 private r1;
    /// getAmountOut returns this much more than the curve allows.
    uint256 public lie;

    function initialize(address t0, address t1, bool s) external {
        require(factory == address(0));
        (factory, token0, token1, stable) = (msg.sender, t0, t1, s);
    }

    function setLie(uint256 l) external {
        lie = l;
    }

    function getReserves() external view returns (uint256, uint256, uint256) {
        return (r0, r1, 0);
    }

    function sync() public {
        r0 = IERC20Min(token0).balanceOf(address(this));
        r1 = IERC20Min(token1).balanceOf(address(this));
    }

    function getAmountOut(uint256 amountIn, address tokenIn) public view returns (uint256) {
        amountIn -= amountIn * MiniAeroFactory(factory).getFee(address(this), stable) / 10_000;
        (uint256 rIn, uint256 rOut) = tokenIn == token0 ? (r0, r1) : (r1, r0);
        uint256 out = stable ? amountIn : amountIn * rOut / (rIn + amountIn);
        return out + lie;
    }

    function swap(uint256 o0, uint256 o1, address to, bytes calldata) external {
        require(o0 > 0 || o1 > 0, "out");
        require(o0 < r0 && o1 < r1, "liq");
        if (o0 > 0) IERC20Min(token0).transfer(to, o0);
        if (o1 > 0) IERC20Min(token1).transfer(to, o1);
        uint256 b0 = IERC20Min(token0).balanceOf(address(this));
        uint256 b1 = IERC20Min(token1).balanceOf(address(this));
        uint256 in0 = b0 > r0 - o0 ? b0 - (r0 - o0) : 0;
        uint256 in1 = b1 > r1 - o1 ? b1 - (r1 - o1) : 0;
        require(in0 > 0 || in1 > 0, "in");
        uint256 fee = MiniAeroFactory(factory).getFee(address(this), stable);
        uint256 a0 = b0 - in0 * fee / 10_000;
        uint256 a1 = b1 - in1 * fee / 10_000;
        if (stable) require(a0 + a1 >= r0 + r1, "K");
        else require(a0 * a1 >= r0 * r1, "K");
        sync();
    }
}

contract MiniAeroFactory {
    address public immutable implementation = address(new MiniAeroPool());
    bytes32 public immutable INIT_CODE_HASH = keccak256(Clone.code(implementation));

    function getFee(address, bool s) external pure returns (uint256) {
        return s ? 5 : 30;
    }

    function createPool(address a, address b, bool s) external returns (address pool) {
        (address t0, address t1) = a < b ? (a, b) : (b, a);
        pool = Clone.deploy(implementation, keccak256(abi.encodePacked(t0, t1, s)));
        MiniAeroPool(pool).initialize(t0, t1, s);
    }
}

/// Slipstream-shaped CL pool: fixed price, uniswapV3SwapCallback, MiniV3Pool's modes.
contract MiniCLPool {
    address public factory;
    address public token0;
    address public token1;
    int24 public tickSpacing;
    uint256 public num;
    uint256 public den;
    uint8 public mode;

    function initialize(address t0, address t1, int24 ts, uint256 n, uint256 d) external {
        require(factory == address(0));
        (factory, token0, token1, tickSpacing, num, den) = (msg.sender, t0, t1, ts, n, d);
    }

    function setMode(uint8 m) external {
        mode = m;
    }

    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160, bytes calldata data)
        external
        returns (int256 a0, int256 a1)
    {
        require(amountSpecified > 0, "exact in only");
        uint256 amtIn = uint256(amountSpecified);
        if (mode == 4) amtIn /= 2;
        uint256 out = zeroForOne ? amtIn * num / den : amtIn * den / num;
        (address tin, address tout) = zeroForOne ? (token0, token1) : (token1, token0);
        IERC20Min(tout).transfer(recipient, out);
        uint256 ask = mode == 1 ? amtIn * 2 : amtIn;
        (a0, a1) = zeroForOne ? (int256(ask), -int256(out)) : (-int256(out), int256(ask));
        uint256 before = IERC20Min(tin).balanceOf(address(this));
        if (mode != 3) IV3Callback(msg.sender).uniswapV3SwapCallback(a0, a1, data);
        if (mode == 2) IV3Callback(msg.sender).uniswapV3SwapCallback(a0, a1, data);
        if (mode != 3) require(IERC20Min(tin).balanceOf(address(this)) >= before + amtIn, "IIA");
    }
}

contract MiniCLFactory {
    address public immutable poolImplementation = address(new MiniCLPool());
    bytes32 public immutable INIT_CODE_HASH = keccak256(Clone.code(poolImplementation));

    /// Price: `num/den` of token1 per token0.
    function createPool(address a, address b, int24 ts, uint256 num, uint256 den) external returns (address pool) {
        (address t0, address t1) = a < b ? (a, b) : (b, a);
        pool = Clone.deploy(poolImplementation, keccak256(abi.encode(t0, t1, ts)));
        MiniCLPool(pool).initialize(t0, t1, ts, num, den);
    }
}

/// Chainlink AggregatorV3 stand-in.
contract MockFeed {
    uint8 public decimals;
    int256 public answer;
    uint256 public startedAt;
    uint256 public updatedAt;

    constructor(uint8 d, int256 a) {
        decimals = d;
        set(a, block.timestamp);
    }

    function set(int256 a, uint256 at) public {
        (answer, updatedAt) = (a, at);
    }

    function setStartedAt(uint256 s) external {
        startedAt = s;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, answer, startedAt, updatedAt, 1);
    }
}
