// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {UvRouter} from "./UvRouter.sol";

/// @title UvSpendCapEnforcer
/// @notice MetaMask Delegation Framework v1.3.0 caveat enforcer. The execution must be one
///         UvRouter.swapWithAllowance call, and amountIn summed over all redemptions of one
///         delegation stays at or under the signed per-token cap, whatever allowance UvRouter has.
/// @dev Terms: abi.encode(Terms), each token once, each cap > 0. `spent` is keyed by msg.sender
///      (the DelegationManager) and the delegation hash, so no other caller can move it.
contract UvSpendCapEnforcer {
    struct TokenCap {
        address token;
        uint256 cap;
    }

    struct Terms {
        address router;
        TokenCap[] caps;
    }

    /// @notice amountIn of `token` sold so far through delegation `delegationHash` redeemed at `delegationManager`.
    mapping(address delegationManager => mapping(bytes32 delegationHash => mapping(address token => uint256))) public
        spent;

    event Spent(
        address indexed delegationManager,
        bytes32 indexed delegationHash,
        address indexed token,
        address delegator,
        uint256 amount,
        uint256 total
    );

    error BadMode();
    error BadExecution();
    error BadTerms();
    error TokenNotListed(address token);
    error OverCap(address token, uint256 total, uint256 cap);

    function beforeAllHook(bytes calldata, bytes calldata, bytes32, bytes calldata, bytes32, address, address)
        external
        pure
    {}

    /// @param mode ERC-7579 mode: single call, default (reverting) exec type only.
    /// @param execution abi.encodePacked(target, value, callData), DF's single-call encoding.
    function beforeHook(
        bytes calldata terms,
        bytes calldata,
        bytes32 mode,
        bytes calldata execution,
        bytes32 delegationHash,
        address delegator,
        address
    ) external {
        if (mode[0] != 0x00 || mode[1] != 0x00) revert BadMode();
        Terms memory t = _decode(terms);

        // target (20) + value (32) + selector (4) + tokenIn and amountIn (64)
        if (execution.length < 120) revert BadExecution();
        address target = address(bytes20(execution[:20]));
        uint256 value = uint256(bytes32(execution[20:52]));
        if (target != t.router || value != 0 || bytes4(execution[52:56]) != UvRouter.swapWithAllowance.selector) {
            revert BadExecution();
        }
        // Both are static head words at fixed offsets, the ones UvRouter reads;
        // abi.decode refuses an address with dirty high bits, as UvRouter does.
        (address tokenIn, uint256 amountIn) = abi.decode(execution[56:120], (address, uint256));

        uint256 cap = _cap(t.caps, tokenIn);
        uint256 total = spent[msg.sender][delegationHash][tokenIn] + amountIn;
        if (total > cap) revert OverCap(tokenIn, total, cap);
        spent[msg.sender][delegationHash][tokenIn] = total;
        emit Spent(msg.sender, delegationHash, tokenIn, delegator, amountIn, total);
    }

    function afterHook(bytes calldata, bytes calldata, bytes32, bytes calldata, bytes32, address, address)
        external
        pure
    {}

    function afterAllHook(bytes calldata, bytes calldata, bytes32, bytes calldata, bytes32, address, address)
        external
        pure
    {}

    /// @dev Bounds the O(n^2) duplicate check run on every redemption.
    uint256 public constant MAX_TOKENS = 16;

    function _decode(bytes calldata terms) private pure returns (Terms memory t) {
        t = abi.decode(terms, (Terms));
        TokenCap[] memory l = t.caps;
        if (t.router == address(0) || l.length == 0 || l.length > MAX_TOKENS) revert BadTerms();
        for (uint256 i; i < l.length; ++i) {
            if (l[i].cap == 0) revert BadTerms();
            for (uint256 j; j < i; ++j) {
                if (l[j].token == l[i].token) revert BadTerms();
            }
        }
    }

    function _cap(TokenCap[] memory l, address token) private pure returns (uint256) {
        for (uint256 i; i < l.length; ++i) {
            if (l[i].token == token) return l[i].cap;
        }
        revert TokenNotListed(token);
    }
}
