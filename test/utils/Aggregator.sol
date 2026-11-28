// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {UvRouter} from "../../src/UvRouter.sol";

interface IERC20A {
    function balanceOf(address) external view returns (uint256);
    function allowance(address, address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
    function transferFrom(address, address, uint256) external returns (bool);
}

/// An integrator contract shaped like LI.FI's diamond: it pulls the user's
/// tokens into itself, approves the source for the exact amount, calls it,
/// and hands back what the source did not use.
contract Aggregator {
    function swapVia(UvRouter r, address tokenIn, uint256 amount, UvRouter.SwapParams calldata p, uint256 deadline)
        external
        returns (uint256 received, uint256 gas)
    {
        IERC20A(tokenIn).transferFrom(msg.sender, address(this), amount);
        _approve(tokenIn, address(r), amount);
        uint256 g = gasleft();
        received = r.swapWithAllowance(tokenIn, amount, p, deadline);
        gas = g - gasleft();
        require(IERC20A(tokenIn).allowance(address(this), address(r)) == 0, "allowance left");
        uint256 left = IERC20A(tokenIn).balanceOf(address(this));
        if (left > 0) IERC20A(tokenIn).transfer(msg.sender, left);
    }

    /// USDT-style tokens may return nothing; ignore the return value.
    function _approve(address token, address spender, uint256 amount) private {
        (bool ok,) = token.call(abi.encodeCall(IERC20A.approve, (spender, amount)));
        require(ok, "approve");
    }
}
