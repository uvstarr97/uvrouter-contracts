// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ISignatureTransfer} from "permit2/src/interfaces/ISignatureTransfer.sol";

/// @title UvRouter
/// @notice Exact-input swap along a path of V2/V3/Aerodrome/Slipstream pools.
/// @dev Input is pulled only via a Permit2 witness signature over every swap parameter, from
///      msg.value, or from msg.sender's allowance; never from an address in calldata. Only pools
///      derived by CREATE2 from venues fixed at construction are called. minOut is checked on the
///      recipient's balance change. Holds nothing between transactions; no owner or upgrade.
contract UvRouter {
    /// @dev feeBps set too low fails safe: the pair's K check reverts.
    struct V2Venue {
        address factory;
        bytes32 initCodeHash;
        uint16 feeBps;
    }

    /// @dev For PancakeSwap V3, `deployer` is the PoolDeployer, not the factory.
    struct V3Venue {
        address deployer;
        bytes32 initCodeHash;
    }

    /// @dev initCodeHash is that of an EIP-1167 clone of the factory's implementation().
    struct AeroVenue {
        address factory;
        bytes32 initCodeHash;
    }

    /// @dev fee: V3 tier in hundredths of a bip (500 = 0.05%), Slipstream tick spacing, else 0.
    struct Hop {
        uint8 kind;
        uint8 venue;
        uint24 fee;
        address tokenOut;
    }

    /// @dev minOut is checked on the recipient's balance change, after fee and token taxes.
    struct SwapParams {
        address tokenOut;
        uint256 minOut;
        address recipient;
        bool unwrapNative;
        uint256 feeBps;
        Hop[] hops;
    }

    string public constant VERSION = "1.2.0";

    uint8 public constant KIND_V2 = 0;
    uint8 public constant KIND_V3 = 1;
    uint8 public constant KIND_AERO_VOLATILE = 2;
    uint8 public constant KIND_AERO_STABLE = 3;
    uint8 public constant KIND_CL = 4;
    uint256 public constant MAX_HOPS = 4;
    uint256 public constant FEE_BPS_CEILING = 100;

    /// @dev EIP-712 lists referenced types alphabetically: Hop < Swap < TokenPermissions.
    string public constant HOP_TYPE = "Hop(uint8 kind,uint8 venue,uint24 fee,address tokenOut)";
    bytes32 public constant HOP_TYPEHASH = keccak256(bytes(HOP_TYPE));
    string public constant WITNESS_TYPE =
        "Swap(address tokenOut,uint256 minOut,address recipient,bool unwrapNative,uint256 feeBps,Hop[] hops)Hop(uint8 kind,uint8 venue,uint24 fee,address tokenOut)";
    bytes32 public constant WITNESS_TYPEHASH = keccak256(bytes(WITNESS_TYPE));
    /// @dev The tail Permit2 appends to its own PermitWitnessTransferFrom type.
    string public constant WITNESS_TYPE_STRING =
        "Swap witness)Hop(uint8 kind,uint8 venue,uint24 fee,address tokenOut)Swap(address tokenOut,uint256 minOut,address recipient,bool unwrapNative,uint256 feeBps,Hop[] hops)TokenPermissions(address token,uint256 amount)";

    /// @dev TickMath bounds +/- 1, i.e. no price limit on a V3 swap.
    uint160 internal constant MIN_SQRT_RATIO_PLUS_1 = 4295128740;
    uint160 internal constant MAX_SQRT_RATIO_MINUS_1 = 1461446703485210103287273052203988822378723970341;

    ISignatureTransfer public immutable PERMIT2;
    IWETH public immutable WNATIVE;
    uint256 public immutable MAX_FEE_BPS;
    address public immutable FEE_RECIPIENT;
    /// @notice Per-swap cap for input tokens not in inputCap. 0 refuses them.
    uint256 public immutable OTHER_TOKEN_CAP;

    V2Venue[] internal _v2Venues;
    V3Venue[] internal _v3Venues;
    AeroVenue[] internal _aeroVenues;
    /// @dev Slipstream CL factories; deployer = factory, salt = abi.encode(t0, t1, int24 tickSpacing).
    V3Venue[] internal _clVenues;
    /// @notice Per-swap input cap by token, in base units. 0: OTHER_TOKEN_CAP applies.
    mapping(address token => uint256) public inputCap;

    bool private transient _locked;
    /// @dev The only caller the V3 callback pays. Set before `pool.swap`, cleared by the callback.
    address private transient _expectedPool;
    address private transient _payToken;
    uint256 private transient _maxPay;

    event Swapped(
        address indexed payer,
        address indexed recipient,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 received,
        uint256 feeBps,
        uint256 fee
    );

    error Reentrancy();
    error BadConfig();
    error BadPath();
    error BadRecipient();
    error ZeroMinOut();
    error Expired();
    error OverCap(uint256 amount, uint256 cap);
    error NoPool(address pool);
    error NoOutput();
    error UnauthorizedCallback();
    error BadCallbackAmount();
    error TooLittleReceived(uint256 received, uint256 minOut);
    error TransferFailed(address token);
    error NativeTransferFailed();
    error NotWNative();
    error FeeTooHigh(uint256 feeBps, uint256 maxFeeBps);
    error BadToken();

    constructor(
        address permit2,
        address wnative,
        uint256 maxFeeBps,
        address feeRecipient,
        V2Venue[] memory v2Venues,
        V3Venue[] memory v3Venues,
        address[] memory capTokens,
        uint256[] memory caps,
        uint256 otherTokenCap,
        AeroVenue[] memory aeroVenues,
        V3Venue[] memory clVenues
    ) {
        if (permit2.code.length == 0 || wnative.code.length == 0) revert BadConfig();
        if (maxFeeBps > FEE_BPS_CEILING || (maxFeeBps > 0 && feeRecipient == address(0))) revert BadConfig();
        if (capTokens.length != caps.length) revert BadConfig();
        if (v2Venues.length > 256 || v3Venues.length > 256 || aeroVenues.length > 256 || clVenues.length > 256) {
            revert BadConfig();
        }
        PERMIT2 = ISignatureTransfer(permit2);
        WNATIVE = IWETH(wnative);
        MAX_FEE_BPS = maxFeeBps;
        FEE_RECIPIENT = feeRecipient;
        OTHER_TOKEN_CAP = otherTokenCap;
        for (uint256 i; i < v2Venues.length; ++i) {
            if (v2Venues[i].factory == address(0) || v2Venues[i].feeBps >= 10_000) revert BadConfig();
            _v2Venues.push(v2Venues[i]);
        }
        for (uint256 i; i < v3Venues.length; ++i) {
            if (v3Venues[i].deployer == address(0)) revert BadConfig();
            _v3Venues.push(v3Venues[i]);
        }
        for (uint256 i; i < aeroVenues.length; ++i) {
            if (aeroVenues[i].factory == address(0)) revert BadConfig();
            _aeroVenues.push(aeroVenues[i]);
        }
        for (uint256 i; i < clVenues.length; ++i) {
            if (clVenues[i].deployer == address(0)) revert BadConfig();
            _clVenues.push(clVenues[i]);
        }
        for (uint256 i; i < capTokens.length; ++i) {
            if (capTokens[i] == address(0) || caps[i] == 0 || inputCap[capTokens[i]] != 0) revert BadConfig();
            inputCap[capTokens[i]] = caps[i];
        }
    }

    modifier nonReentrant() {
        if (_locked) revert Reentrancy();
        _locked = true;
        _;
        _locked = false;
    }

    /// @notice Swap input that `owner` authorised with a Permit2 witness signature. Anyone may submit it.
    function swapWithPermit2(
        ISignatureTransfer.PermitTransferFrom calldata permit,
        address owner,
        SwapParams calldata p,
        bytes calldata signature
    ) external nonReentrant returns (uint256 received) {
        address tokenIn = permit.permitted.token;
        uint256 amountIn = permit.permitted.amount;
        address firstStop = _check(tokenIn, amountIn, p);
        PERMIT2.permitWitnessTransferFrom(
            permit,
            ISignatureTransfer.SignatureTransferDetails({to: firstStop, requestedAmount: amountIn}),
            owner,
            witnessHash(p),
            WITNESS_TYPE_STRING,
            signature
        );
        received = _swap(tokenIn, amountIn, p, owner);
    }

    /// @notice Swap msg.value of native coin. The caller gets any refund, as wrapped native.
    function swapNative(SwapParams calldata p, uint256 deadline)
        external
        payable
        nonReentrant
        returns (uint256 received)
    {
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp > deadline) revert Expired();
        address firstStop = _check(address(WNATIVE), msg.value, p);
        WNATIVE.deposit{value: msg.value}();
        if (firstStop != address(this)) _transfer(address(WNATIVE), firstStop, msg.value);
        received = _swap(address(WNATIVE), msg.value, p, msg.sender);
    }

    /// @notice Swap `amountIn` of `tokenIn` the caller approved to this contract. The caller gets any refund.
    /// @dev Pulls from msg.sender only, so nobody can spend another address's allowance.
    ///      Permit2 is refused as tokenIn because this contract may hold Permit2 allowances.
    function swapWithAllowance(address tokenIn, uint256 amountIn, SwapParams calldata p, uint256 deadline)
        external
        nonReentrant
        returns (uint256 received)
    {
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp > deadline) revert Expired();
        if (tokenIn == address(PERMIT2)) revert BadToken();
        address firstStop = _check(tokenIn, amountIn, p);
        _transferFrom(tokenIn, msg.sender, firstStop, amountIn);
        received = _swap(tokenIn, amountIn, p, msg.sender);
    }

    /// @notice The Permit2 witness for `p`: EIP-712 `hashStruct(Swap)`.
    function witnessHash(SwapParams calldata p) public pure returns (bytes32) {
        uint256 n = p.hops.length;
        bytes32[] memory hopHashes = new bytes32[](n);
        for (uint256 i; i < n; ++i) {
            Hop calldata h = p.hops[i];
            hopHashes[i] = keccak256(abi.encode(HOP_TYPEHASH, h.kind, h.venue, h.fee, h.tokenOut));
        }
        return keccak256(
            abi.encode(
                WITNESS_TYPEHASH,
                p.tokenOut,
                p.minOut,
                p.recipient,
                p.unwrapNative,
                p.feeBps,
                keccak256(abi.encodePacked(hopHashes))
            )
        );
    }

    /// @notice Pays a V3 pool during `pool.swap`. Only the pool being swapped on, once.
    function pancakeV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external {
        _payPool(amount0Delta, amount1Delta);
    }

    /// @notice Same as pancakeV3SwapCallback, for Uniswap V3 and Slipstream pools.
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external {
        _payPool(amount0Delta, amount1Delta);
    }

    /// @dev `_expectedPool` only ever holds a derived pool address, and only during its swap.
    function _payPool(int256 amount0Delta, int256 amount1Delta) private {
        if (msg.sender != _expectedPool || msg.sender == address(0)) revert UnauthorizedCallback();
        _expectedPool = address(0);
        int256 owed = amount0Delta > 0 ? amount0Delta : amount1Delta;
        if (owed <= 0) revert BadCallbackAmount();
        // forge-lint: disable-next-line(unsafe-typecast) owed > 0 checked above
        uint256 amount = uint256(owed);
        if (amount > _maxPay) revert BadCallbackAmount();
        _transfer(_payToken, msg.sender, amount);
    }

    /// @dev Accepts native coin only from WNATIVE, when unwrapping.
    receive() external payable {
        if (msg.sender != address(WNATIVE)) revert NotWNative();
    }

    function v2Venue(uint256 i) external view returns (V2Venue memory) {
        return _v2Venues[i];
    }

    function v3Venue(uint256 i) external view returns (V3Venue memory) {
        return _v3Venues[i];
    }

    function venueCounts() external view returns (uint256 v2, uint256 v3) {
        return (_v2Venues.length, _v3Venues.length);
    }

    function aeroVenue(uint256 i) external view returns (AeroVenue memory) {
        return _aeroVenues[i];
    }

    function clVenue(uint256 i) external view returns (V3Venue memory) {
        return _clVenues[i];
    }

    function aeroClVenueCounts() external view returns (uint256 aero, uint256 cl) {
        return (_aeroVenues.length, _clVenues.length);
    }

    /// @notice The pool `hop` uses when selling `tokenIn`.
    function poolFor(address tokenIn, Hop calldata hop) external view returns (address) {
        return _pool(tokenIn, hop);
    }

    /// @dev Checks before tokens move. Returns where the input goes first: a V2/Aerodrome first pool, else here.
    function _check(address tokenIn, uint256 amountIn, SwapParams calldata p) private view returns (address) {
        if (amountIn == 0) revert NoOutput();
        uint256 cap = inputCap[tokenIn];
        if (cap == 0) cap = OTHER_TOKEN_CAP;
        if (amountIn > cap) revert OverCap(amountIn, cap);
        if (p.minOut == 0) revert ZeroMinOut();
        if (p.feeBps > MAX_FEE_BPS) revert FeeTooHigh(p.feeBps, MAX_FEE_BPS);
        if (p.recipient == address(0) || p.recipient == address(this)) revert BadRecipient();
        uint256 n = p.hops.length;
        if (n == 0 || n > MAX_HOPS) revert BadPath();
        if (p.hops[n - 1].tokenOut != p.tokenOut) revert BadPath();
        // No return to tokenIn: leftover input was never swapped, so its refund is fee-free.
        for (uint256 i; i < n; ++i) {
            if (p.hops[i].tokenOut == tokenIn) revert BadPath();
        }
        if (p.unwrapNative && p.tokenOut != address(WNATIVE)) revert BadPath();
        return _isPair(p.hops[0].kind) ? _pool(tokenIn, p.hops[0]) : address(this);
    }

    /// @dev Each hop spends all its input: what a V2/Aerodrome pool received, or this contract's balance for V3/CL.
    function _swap(address tokenIn, uint256 amountIn, SwapParams calldata p, address payer)
        private
        returns (uint256 received)
    {
        uint256 n = p.hops.length;
        address tIn = tokenIn;
        address pool = _pool(tIn, p.hops[0]);
        for (uint256 i; i < n; ++i) {
            Hop calldata h = p.hops[i];
            address tOut = h.tokenOut;
            address nextPool = address(0);
            address to = address(this);
            if (i + 1 < n) {
                nextPool = _pool(tOut, p.hops[i + 1]);
                if (_isPair(p.hops[i + 1].kind)) to = nextPool;
            }
            if (h.kind == KIND_V2) {
                _swapV2(h.venue, pool, tIn, tOut, to);
            } else if (h.kind == KIND_AERO_VOLATILE || h.kind == KIND_AERO_STABLE) {
                _swapAero(pool, tIn, tOut, to);
            } else {
                _swapV3(pool, tIn, tOut, _balanceOf(tIn, address(this)), to);
            }
            tIn = tOut;
            pool = nextPool;
        }

        uint256 feeBps = p.feeBps;
        uint256 out = _balanceOf(p.tokenOut, address(this));
        if (out == 0) revert NoOutput();
        uint256 fee = out * feeBps / 10_000;
        if (fee > 0) _transfer(p.tokenOut, FEE_RECIPIENT, fee);
        uint256 net = out - fee;

        if (p.unwrapNative) {
            uint256 before = p.recipient.balance;
            WNATIVE.withdraw(net);
            (bool ok,) = p.recipient.call{value: net}("");
            if (!ok) revert NativeTransferFailed();
            received = p.recipient.balance - before;
        } else {
            uint256 before = _balanceOf(p.tokenOut, p.recipient);
            _transfer(p.tokenOut, p.recipient, net);
            received = _balanceOf(p.tokenOut, p.recipient) - before;
        }
        if (received < p.minOut) revert TooLittleReceived(received, p.minOut);

        // Leftovers go to the payer. An intermediate was swapped into, so it pays the fee
        // (else a last hop into a dust pool would skip it). tokenOut left here is rebasing residue.
        _refund(tokenIn, payer, 0);
        for (uint256 i; i + 1 < n; ++i) {
            address t = p.hops[i].tokenOut;
            if (t != p.tokenOut) _refund(t, payer, feeBps);
        }
        _refund(p.tokenOut, payer, 0);
        emit Swapped(payer, p.recipient, tokenIn, p.tokenOut, amountIn, received, feeBps, fee);
    }

    function _refund(address token, address payer, uint256 feeBps) private {
        uint256 left = _balanceOf(token, address(this));
        if (left == 0) return;
        uint256 fee = left * feeBps / 10_000;
        if (fee > 0) _transfer(token, FEE_RECIPIENT, fee);
        _transfer(token, payer, left - fee);
    }

    /// @dev The input is already in the pair; balance minus reserve prices a taxed token on what arrived.
    function _swapV2(uint8 venue, address pair, address tIn, address tOut, address to) private {
        uint256 feeBps = _v2Venues[venue].feeBps;
        (uint256 r0, uint256 r1,) = IUniswapV2Pair(pair).getReserves();
        bool inIs0 = tIn < tOut;
        (uint256 rIn, uint256 rOut) = inIs0 ? (r0, r1) : (r1, r0);
        uint256 amountIn = _balanceOf(tIn, pair) - rIn;
        uint256 inWithFee = amountIn * (10_000 - feeBps);
        uint256 amountOut = inWithFee * rOut / (rIn * 10_000 + inWithFee);
        if (amountOut == 0) revert NoOutput();
        (uint256 out0, uint256 out1) = inIs0 ? (uint256(0), amountOut) : (amountOut, uint256(0));
        IUniswapV2Pair(pair).swap(out0, out1, to, "");
    }

    /// @dev The pool prices itself: getAmountOut applies its factory fee and the
    ///      volatile or stable curve, and is what its own K check accepts.
    function _swapAero(address pool, address tIn, address tOut, address to) private {
        (uint256 r0, uint256 r1,) = IAeroPool(pool).getReserves();
        bool inIs0 = tIn < tOut;
        uint256 amountIn = _balanceOf(tIn, pool) - (inIs0 ? r0 : r1);
        uint256 amountOut = IAeroPool(pool).getAmountOut(amountIn, tIn);
        if (amountOut == 0) revert NoOutput();
        (uint256 out0, uint256 out1) = inIs0 ? (uint256(0), amountOut) : (amountOut, uint256(0));
        IAeroPool(pool).swap(out0, out1, to, "");
    }

    /// @dev V3 and Slipstream. Exactly `amountIn`, no price limit. Payment happens in `_payPool`.
    function _swapV3(address pool, address tIn, address tOut, uint256 amountIn, address to) private {
        if (amountIn == 0 || amountIn > uint256(type(int256).max)) revert NoOutput();
        bool zeroForOne = tIn < tOut;
        _expectedPool = pool;
        _payToken = tIn;
        _maxPay = amountIn;
        IUniswapV3Pool(pool).swap(
            // forge-lint: disable-next-line(unsafe-typecast) amountIn <= type(int256).max checked above
            to, zeroForOne, int256(amountIn), zeroForOne ? MIN_SQRT_RATIO_PLUS_1 : MAX_SQRT_RATIO_MINUS_1, ""
        );
        // A pool that never called back is not the code we expect.
        if (_expectedPool != address(0)) revert UnauthorizedCallback();
        _maxPay = 0;
    }

    /// @dev The only source of pool addresses. Reverts if no code is there.
    function _pool(address tIn, Hop calldata hop) private view returns (address pool) {
        address tOut = hop.tokenOut;
        if (tIn == tOut || tOut == address(0) || tIn == address(0)) revert BadPath();
        (address t0, address t1) = tIn < tOut ? (tIn, tOut) : (tOut, tIn);
        if (hop.kind == KIND_V2) {
            if (hop.fee != 0 || hop.venue >= _v2Venues.length) revert BadPath();
            V2Venue storage v = _v2Venues[hop.venue];
            pool = _create2(v.factory, keccak256(abi.encodePacked(t0, t1)), v.initCodeHash);
        } else if (hop.kind == KIND_V3) {
            if (hop.fee == 0 || hop.venue >= _v3Venues.length) revert BadPath();
            V3Venue storage v = _v3Venues[hop.venue];
            pool = _create2(v.deployer, keccak256(abi.encode(t0, t1, hop.fee)), v.initCodeHash);
        } else if (hop.kind == KIND_AERO_VOLATILE || hop.kind == KIND_AERO_STABLE) {
            if (hop.fee != 0 || hop.venue >= _aeroVenues.length) revert BadPath();
            AeroVenue storage v = _aeroVenues[hop.venue];
            pool = _create2(v.factory, keccak256(abi.encodePacked(t0, t1, hop.kind == KIND_AERO_STABLE)), v.initCodeHash);
        } else if (hop.kind == KIND_CL) {
            if (hop.fee == 0 || hop.fee >= 2 ** 23 || hop.venue >= _clVenues.length) revert BadPath();
            V3Venue storage v = _clVenues[hop.venue];
            // forge-lint: disable-next-line(unsafe-typecast) fee < 2**23 checked above
            pool = _create2(v.deployer, keccak256(abi.encode(t0, t1, int24(hop.fee))), v.initCodeHash);
        } else {
            revert BadPath();
        }
        if (pool.code.length == 0) revert NoPool(pool);
    }

    function _isPair(uint8 kind) private pure returns (bool) {
        return kind == KIND_V2 || kind == KIND_AERO_VOLATILE || kind == KIND_AERO_STABLE;
    }

    function _create2(address deployer, bytes32 salt, bytes32 initCodeHash) private pure returns (address) {
        // forge-lint: disable-next-line(unsafe-typecast) an address is the low 160 bits of the hash, by definition
        return address(uint160(uint256(keccak256(abi.encodePacked(hex"ff", deployer, salt, initCodeHash)))));
    }

    /// @dev ERC-20 transfer tolerating tokens that return nothing (USDT-style).
    function _transfer(address token, address to, uint256 amount) private {
        (bool ok, bytes memory ret) = token.call(abi.encodeCall(IERC20.transfer, (to, amount)));
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool))) || token.code.length == 0) {
            revert TransferFailed(token);
        }
    }

    /// @dev Only ever called with `from` = msg.sender.
    function _transferFrom(address token, address from, address to, uint256 amount) private {
        (bool ok, bytes memory ret) = token.call(abi.encodeCall(IERC20.transferFrom, (from, to, amount)));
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
    function transfer(address, uint256) external returns (bool);
    function transferFrom(address, address, uint256) external returns (bool);
}

interface IWETH {
    function deposit() external payable;
    function withdraw(uint256) external;
}

interface IUniswapV2Pair {
    function getReserves() external view returns (uint112, uint112, uint32);
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
}

/// @dev Aerodrome Pool: reserves are uint256, unlike V2's uint112.
interface IAeroPool {
    function getReserves() external view returns (uint256, uint256, uint256);
    function getAmountOut(uint256 amountIn, address tokenIn) external view returns (uint256);
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
}

interface IUniswapV3Pool {
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1);
}
