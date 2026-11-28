// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {console} from "forge-std/Test.sol";
import {UvRouter} from "../src/UvRouter.sol";
import {BscConfig} from "../script/BscConfig.sol";
import {PermitSigner} from "./utils/Base.sol";
import {Aggregator, IERC20A} from "./utils/Aggregator.sol";

interface IV2RouterA {
    function getAmountsOut(uint256, address[] calldata) external view returns (uint256[] memory);
}

interface IQuoterV2A {
    struct QuoteExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint256 amountIn;
        uint24 fee;
        uint160 sqrtPriceLimitX96;
    }

    function quoteExactInputSingle(QuoteExactInputSingleParams memory)
        external
        returns (uint256 amountOut, uint160, uint32, uint256);
}

/// v1.1 approve + swapWithAllowance on a BSC fork, called from a contract
/// the way an aggregator (LI.FI's diamond) calls a source. Skipped without
/// BSC_RPC:
///   BSC_RPC=https://bsc-rpc.publicnode.com forge test --match-contract ForkAllowance -vv
contract ForkAllowanceTest is PermitSigner {
    address constant PANCAKE_V2_ROUTER = 0x10ED43C718714eb63d5aA57B78B54704E256024E;
    address constant PANCAKE_V3_QUOTER = 0xB048Bbc1Ee6b733FFfCFb9e9CeF7375518e25997;
    address constant WBNB = BscConfig.WBNB;
    address constant USDT = BscConfig.USDT;
    address constant CAKE = BscConfig.CAKE;

    UvRouter router;
    Aggregator agg;
    address feeTo = makeAddr("feeTo");
    address user = makeAddr("uvrouter fork allowance user");
    address bystander = makeAddr("uvrouter fork bystander");

    function setUp() public {
        string memory rpc = vm.envOr("BSC_RPC", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        router = BscConfig.deploy(feeTo);
        BscConfig.check(router, feeTo);
        agg = new Aggregator();
        deal(USDT, user, 5_000 ether);
        vm.prank(user);
        IERC20A(USDT).approve(address(agg), type(uint256).max);
        // A bystander with an unlimited approval to the router and a balance.
        deal(USDT, bystander, 5_000 ether);
        vm.prank(bystander);
        IERC20A(USDT).approve(address(router), type(uint256).max);
    }

    function _net(uint256 gross) internal pure returns (uint256) {
        return gross - gross * FEE_BPS / 10_000;
    }

    function _assertEmpty() internal view {
        address[3] memory t = [WBNB, USDT, CAKE];
        for (uint256 i; i < 3; ++i) {
            assertEq(IERC20A(t[i]).balanceOf(address(router)), 0);
            assertEq(IERC20A(t[i]).balanceOf(address(agg)), 0);
        }
        assertEq(address(router).balance, 0);
        assertEq(IERC20A(USDT).balanceOf(bystander), 5_000 ether, "bystander untouched");
    }

    /// USDT -> WBNB (Pancake V3 0.01%) -> CAKE (Pancake V2) through the
    /// aggregator contract: output equals QuoterV2 then getAmountsOut, less
    /// the fee; exactly the amount leaves the user; no allowance is left.
    function test_fork_aggregator_mixedRoute() public {
        uint256 amount = 2_000 ether;
        uint256 snap = vm.snapshotState();
        (uint256 wbnb,,,) = IQuoterV2A(PANCAKE_V3_QUOTER).quoteExactInputSingle(
            IQuoterV2A.QuoteExactInputSingleParams(USDT, WBNB, amount, 100, 0)
        );
        vm.revertToState(snap);
        address[] memory path = new address[](2);
        (path[0], path[1]) = (WBNB, CAKE);
        uint256 cake = IV2RouterA(PANCAKE_V2_ROUTER).getAmountsOut(wbnb, path)[1];
        UvRouter.SwapParams memory p = params2(hop(1, 0, 100, WBNB), hop(0, 0, 0, CAKE), _net(cake), user);
        uint256 before = IERC20A(USDT).balanceOf(user);
        vm.prank(user);
        (uint256 got, uint256 gas) = agg.swapVia(router, USDT, amount, p, block.timestamp);
        console.log("gas USDT->WBNB(v3)->CAKE(v2) (swapWithAllowance):", gas);
        assertEq(got, _net(cake));
        assertEq(IERC20A(CAKE).balanceOf(user), got);
        assertEq(before - IERC20A(USDT).balanceOf(user), amount);
        _assertEmpty();
    }

    /// USDT -> BNB on Pancake V2 with unwrap, through the aggregator.
    function test_fork_aggregator_v2_unwrap() public {
        uint256 amount = 1_000 ether;
        address[] memory path = new address[](2);
        (path[0], path[1]) = (USDT, WBNB);
        uint256 expected = IV2RouterA(PANCAKE_V2_ROUTER).getAmountsOut(amount, path)[1];
        UvRouter.SwapParams memory p = params1(hop(0, 0, 0, WBNB), _net(expected), user);
        p.unwrapNative = true;
        uint256 bnb = user.balance;
        vm.prank(user);
        (uint256 got, uint256 gas) = agg.swapVia(router, USDT, amount, p, block.timestamp);
        console.log("gas USDT->BNB pancake v2 unwrap (swapWithAllowance):", gas);
        assertEq(got, _net(expected));
        assertEq(user.balance - bnb, got);
        _assertEmpty();
    }

    /// A stranger cannot use the bystander's standing approval on the real
    /// USDT: the pull is from the stranger.
    function test_fork_strangerCannotSpendBystanderApproval() public {
        UvRouter.SwapParams memory p = params1(hop(0, 0, 0, WBNB), 1, address(this));
        vm.expectRevert();
        router.swapWithAllowance(USDT, 1_000 ether, p, block.timestamp);
        assertEq(IERC20A(USDT).balanceOf(bystander), 5_000 ether);
    }
}
