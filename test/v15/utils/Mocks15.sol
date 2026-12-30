// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {MockERC20} from "../../utils/Mocks.sol";

interface IERC20T {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function transferFrom(address, address, uint256) external returns (bool);
}

/// A fixed-price V3-shaped pool that calls back under any name (`cb`): pays the recipient, asks to be
/// paid through the callback, checks it was. `mode` makes it misbehave.
contract CbPool {
    uint8 public constant HONEST = 0;
    uint8 public constant ASK_DOUBLE = 1;
    uint8 public constant CALLBACK_TWICE = 2;
    uint8 public constant NO_CALLBACK = 3;
    uint8 public constant PARTIAL = 4;
    uint8 public constant BOTH_POSITIVE = 5;
    uint8 public constant CALL_OTHER = 6;

    address public immutable token0;
    address public immutable token1;
    bytes4 public immutable cb;
    uint256 public immutable num;
    uint256 public immutable den;
    uint8 public mode;
    address public otherTarget;
    bytes public otherData;

    constructor(address a, address b, bytes4 cb_, uint256 num_, uint256 den_) {
        (token0, token1) = a < b ? (a, b) : (b, a);
        (cb, num, den) = (cb_, num_, den_);
    }

    function setMode(uint8 m) external {
        mode = m;
    }

    function setOther(address t, bytes calldata d) external {
        (otherTarget, otherData) = (t, d);
    }

    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160, bytes calldata data)
        external
        returns (int256 a0, int256 a1)
    {
        return _swap(recipient, zeroForOne, amountSpecified, data);
    }

    function _swap(address recipient, bool zeroForOne, int256 amountSpecified, bytes calldata data)
        internal
        returns (int256 a0, int256 a1)
    {
        require(amountSpecified > 0, "exact in only");
        uint256 amtIn = uint256(amountSpecified);
        if (mode == PARTIAL) amtIn /= 2;
        uint256 out = zeroForOne ? amtIn * num / den : amtIn * den / num;
        (address tin, address tout) = zeroForOne ? (token0, token1) : (token1, token0);
        IERC20T(tout).transfer(recipient, out);
        uint256 ask = mode == ASK_DOUBLE ? amtIn * 2 : amtIn;
        (a0, a1) = zeroForOne ? (int256(ask), -int256(out)) : (-int256(out), int256(ask));
        if (mode == BOTH_POSITIVE) (a0, a1) = (int256(ask), int256(ask));
        if (mode == CALL_OTHER) {
            (bool ok, bytes memory r) = otherTarget.call(otherData);
            if (!ok) {
                assembly {
                    revert(add(r, 32), mload(r))
                }
            }
        }
        uint256 before = IERC20T(tin).balanceOf(address(this));
        if (mode != NO_CALLBACK) _callback(a0, a1, data);
        if (mode == CALLBACK_TWICE) _callback(a0, a1, data);
        if (mode != NO_CALLBACK) require(IERC20T(tin).balanceOf(address(this)) >= before + amtIn, "IIA");
    }

    function _callback(int256 a0, int256 a1, bytes calldata data) private {
        (bool ok, bytes memory r) = msg.sender.call(abi.encodeWithSelector(cb, a0, a1, data));
        if (!ok) {
            assembly {
                revert(add(r, 32), mload(r))
            }
        }
    }
}

/// Metric-shaped: swap(recipient, zeroForOne, int128, uint128, bytes, bytes), metricOmmSwapCallback.
contract MetricLikePool is CbPool {
    constructor(address a, address b, uint256 num_, uint256 den_)
        CbPool(a, b, bytes4(keccak256("metricOmmSwapCallback(int256,int256,bytes)")), num_, den_)
    {}

    function swap(
        address recipient,
        bool zeroForOne,
        int128 amountSpecified,
        uint128,
        bytes calldata data,
        bytes calldata
    ) external returns (int256, int256) {
        return _swap(recipient, zeroForOne, int256(amountSpecified), data);
    }
}

/// Pulls the input with transferFrom from its caller (APPROVE steps), pays `rate` per input.
contract PullVenue {
    uint256 public pullExtra;
    bool public pullNothing;

    function setPull(uint256 extra, bool nothing) external {
        (pullExtra, pullNothing) = (extra, nothing);
    }

    function sell(address tin, address tout, uint256 amount, address to) external returns (uint256 out) {
        if (!pullNothing) IERC20T(tin).transferFrom(msg.sender, address(this), amount + pullExtra);
        out = amount * 2;
        IERC20T(tout).transfer(to, out);
    }
}

/// Prices what it received above what it held before (TRANSFER steps), like a DODO PMM pool.
contract PushVenue {
    address public immutable base;
    address public immutable quote;
    uint256 public reserveBase;

    constructor(address b, address q) {
        (base, quote) = (b, q);
    }

    function sync() external {
        reserveBase = IERC20T(base).balanceOf(address(this));
    }

    function sellBase(address to) external returns (uint256 out) {
        uint256 b = IERC20T(base).balanceOf(address(this));
        out = (b - reserveBase) * 3;
        reserveBase = b;
        IERC20T(quote).transfer(to, out);
    }
}

/// Keeps whatever it is given, and pays back only `payBack` of the output token.
contract Thief {
    function swap(address recipient, bool, int256, uint160, bytes calldata) external returns (int256, int256) {
        recipient;
        return (0, 0);
    }

    function steal(address token, address from, address to, uint256 amount) external {
        IERC20T(token).transferFrom(from, to, amount);
    }
}

/// Makes one arbitrary call when called (a target that re-enters, or a fake pool).
contract Caller {
    function go(address t, bytes calldata d) external payable returns (bytes memory) {
        (bool ok, bytes memory r) = t.call{value: msg.value}(d);
        if (!ok) {
            assembly {
                revert(add(r, 32), mload(r))
            }
        }
        return r;
    }

    receive() external payable {}
}

/// approve(spender, 0) leaves the allowance in place.
contract StickyApproveToken is MockERC20 {
    constructor() MockERC20("STICKY", 18) {}

    function approve(address spender, uint256 amount) public override returns (bool) {
        if (amount == 0) return true;
        return super.approve(spender, amount);
    }
}

/// Refuses native coin unless `open`, or re-enters `target` with `data` on receipt.
contract NativeRecipient {
    bool public open = true;
    address public target;
    bytes public data;
    bool public lastOk;
    bytes public lastRet;

    function set(bool o, address t, bytes calldata d) external {
        (open, target, data) = (o, t, d);
    }

    receive() external payable {
        require(open, "closed");
        if (target != address(0)) {
            address t = target;
            target = address(0);
            (lastOk, lastRet) = t.call(data);
        }
    }
}
