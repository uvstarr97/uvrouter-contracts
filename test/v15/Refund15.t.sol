// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {UvRouter15} from "../../src/v15/UvRouter15.sol";
import {UvExecutor15} from "../../src/v15/UvExecutor15.sol";
import {Local15} from "./utils/Local15.sol";
import {Route15} from "./utils/Route15.sol";
import {MockERC20} from "../utils/Mocks.sol";

/// Returns half the input to the router and forgets to list it.
contract Forgetful {
    address public immutable ROUTER;

    constructor(address r) {
        ROUTER = r;
    }

    function run(address tin, address tout, bytes calldata) external payable returns (address[] memory l) {
        MockERC20(tin).transfer(msg.sender, MockERC20(tin).balanceOf(address(this)) / 2);
        MockERC20(tout).transfer(msg.sender, 1500e6);
        return l;
    }
}

contract NoZeroToken is MockERC20 {
    constructor() MockERC20("NZ", 18) {}

    function transfer(address to, uint256 a) public override returns (bool) {
        require(a != 0, "zero");
        return super.transfer(to, a);
    }
}

contract Refund15Test is Local15 {
    function _minFee() internal pure override returns (uint256) {
        return 0;
    }

    function setUp() public {
        setUpWorld();
    }

    function test_unlisted_input_refund_reaches_the_payer() public {
        Forgetful f = new Forgetful(address(router));
        deal(address(usd), address(f), 1500e6);
        uint256 w = weth.balanceOf(user);
        swapAs(
            user, address(weth), 1e18, UvRouter15.SwapParams(address(usd), 1500e6, user, false, 0, address(f), "", 0)
        );
        assertEq(weth.balanceOf(address(router)), 0, "input left in the router");
        assertEq(w - weth.balanceOf(user), 0.5e18, "payer got the refund");
    }

    function test_one_wei_does_not_block_a_token_that_refuses_zero() public {
        NoZeroToken nz = new NoZeroToken();
        nz.mint(address(router), 1);
        UvExecutor15.Step[] memory s =
            Route15.one(Route15.v3(address(v3WethUsd), address(weth), address(usd), 10_000, address(router)));
        s[0].tokenOut = address(nz);
        swapAs(user, address(weth), 1e18, params(address(usd), 1, s));
        assertEq(nz.balanceOf(feeTo), 1);
    }
}
