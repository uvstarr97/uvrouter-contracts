// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {UvRouter15} from "../../src/v15/UvRouter15.sol";
import {UvExecutor15} from "../../src/v15/UvExecutor15.sol";
import {MockERC20} from "../utils/Mocks.sol";
import {Local15} from "./utils/Local15.sol";
import {Route15} from "./utils/Route15.sol";
import {CbPool} from "./utils/Mocks15.sol";

/// ERC-20 with extra grant functions: two the executor refuses, one it cannot know.
contract LegacyToken is MockERC20 {
    constructor() MockERC20("LEG", 18) {}

    function increaseApproval(address spender, uint256 added) external returns (bool) {
        allowance[msg.sender][spender] += added;
        return true;
    }

    function grant(address spender, uint256 added) external returns (bool) {
        allowance[msg.sender][spender] += added;
        return true;
    }

    function multicall(bytes[] calldata data) external returns (bytes[] memory r) {
        r = new bytes[](data.length);
        for (uint256 i; i < data.length; ++i) {
            (bool ok, bytes memory ret) = address(this).delegatecall(data[i]);
            require(ok, "multicall");
            r[i] = ret;
        }
    }
}

interface IERC1271 {
    function isValidSignature(bytes32, bytes calldata) external view returns (bytes4);
}

/// What the executor bounds and what it cannot: fee scope, grants, stray balances.
contract Bounds15Test is Local15 {
    address attacker = makeAddr("attacker");
    address victim = makeAddr("victim");
    LegacyToken leg;

    function setUp() public {
        setUpWorld();
        leg = new LegacyToken();
        deal(address(weth), attacker, 10e18);
        vm.prank(attacker);
        weth.approve(address(router), type(uint256).max);
    }

    function _swap(address who, address tin, uint256 amount, UvRouter15.SwapParams memory p)
        internal
        returns (uint256)
    {
        vm.prank(who);
        return router.swapWithAllowance(tin, amount, p, block.timestamp);
    }

    /// Output a step sends past the router pays no fee.
    function test_fee_only_on_output_the_router_delivers() public {
        UvExecutor15.Step memory around = Route15.v3(address(v3WethUsd), address(weth), address(usd), 9_999, attacker);
        UvExecutor15.Step memory dust =
            Route15.v3(address(v3WethUsd), address(weth), address(usd), 10_000, address(router));
        UvRouter15.SwapParams memory p = UvRouter15.SwapParams(
            address(usd), 1, attacker, false, FEE, address(exec), abi.encode(Route15.two(around, dust)), bytes32(0)
        );
        uint256 f0 = usd.balanceOf(feeTo);
        _swap(attacker, address(weth), 1e18, p);
        uint256 fee = usd.balanceOf(feeTo) - f0;
        // 3000 USD out: the full-route fee would be 1.5 USD; the fee paid is 0.00015 USD.
        assertGt(usd.balanceOf(attacker), 3000e6 - feeOf(3000e6) / 5000 - 1);
        assertLe(fee, feeOf(3000e6) / 5000 + 1);
        assertClean();
    }

    function test_increaseApproval_refused() public {
        UvExecutor15.Step memory grant = Route15.call(
            address(leg),
            address(0),
            address(0),
            0,
            false,
            0,
            0,
            abi.encodeCall(LegacyToken.increaseApproval, (attacker, type(uint128).max))
        );
        UvExecutor15.Step memory sw =
            Route15.v3(address(v3WethUsd), address(weth), address(usd), 10_000, address(router));
        UvRouter15.SwapParams memory p = UvRouter15.SwapParams(
            address(usd), 1, attacker, false, FEE, address(exec), abi.encode(Route15.two(grant, sw)), bytes32(0)
        );
        vm.expectRevert(abi.encodeWithSelector(UvExecutor15.BadSelector.selector, bytes4(0xd73dd623)));
        _swap(attacker, address(weth), 1e18, p);
        assertEq(leg.allowance(address(exec), attacker), 0);
    }

    /// A self-delegatecall multicall would wrap approve.
    function test_multicall_wrapped_approve_refused() public {
        bytes[] memory inner = new bytes[](1);
        inner[0] = abi.encodeWithSelector(0x095ea7b3, attacker, type(uint256).max);
        UvExecutor15.Step memory grant = Route15.call(
            address(leg), address(0), address(0), 0, false, 0, 0, abi.encodeCall(LegacyToken.multicall, (inner))
        );
        UvExecutor15.Step memory sw =
            Route15.v3(address(v3WethUsd), address(weth), address(usd), 10_000, address(router));
        UvRouter15.SwapParams memory p = UvRouter15.SwapParams(
            address(usd), 1, attacker, false, FEE, address(exec), abi.encode(Route15.two(grant, sw)), bytes32(0)
        );
        vm.expectRevert(abi.encodeWithSelector(UvExecutor15.BadSelector.selector, bytes4(0xac9650d8)));
        _swap(attacker, address(weth), 1e18, p);
        assertEq(leg.allowance(address(exec), attacker), 0);
    }

    /// A grant function no list can name leaves an allowance from the executor. A hostile hop in a
    /// later route can then take what the executor holds of that token mid-route; that swap's minOut
    /// bounds the loss.
    function test_unknown_grant_bounded_by_minOut() public {
        CbPool honest = _cb(address(leg), address(usd), UNI_CB, 2e6, 1e18);
        CbPool hostile = _cb(address(leg), address(usd), UNI_CB, 2e6, 1e18);
        // Attacker's own earlier swap: grant the hostile pool an allowance from the executor.
        UvExecutor15.Step memory grant = Route15.call(
            address(leg),
            address(0),
            address(0),
            0,
            false,
            0,
            0,
            abi.encodeCall(LegacyToken.grant, (address(hostile), type(uint128).max))
        );
        UvExecutor15.Step memory sw =
            Route15.v3(address(v3WethUsd), address(weth), address(usd), 10_000, address(router));
        _swap(
            attacker,
            address(weth),
            1e18,
            UvRouter15.SwapParams(
                address(usd), 1, attacker, false, FEE, address(exec), abi.encode(Route15.two(grant, sw)), bytes32(0)
            )
        );

        // Victim sells 1000 LEG: 10% via the hostile pool, the rest via an honest pool, minOut 1% under quote.
        leg.mint(victim, 1000e18);
        vm.prank(victim);
        leg.approve(address(router), type(uint256).max);
        uint256 steal = 5e18; // 0.5% of the input
        hostile.setMode(6);
        hostile.setOther(address(leg), abi.encodeWithSelector(0x23b872dd, address(exec), attacker, steal));
        UvExecutor15.Step[] memory s = Route15.two(
            Route15.v3(address(hostile), address(leg), address(usd), 1_000, address(router)),
            Route15.v3(address(honest), address(leg), address(usd), 10_000, address(router))
        );
        uint256 quote = 2000e6;
        uint256 minOut = (quote - feeOf(quote)) * 99 / 100;
        uint256 got = _swap(
            victim,
            address(leg),
            1000e18,
            UvRouter15.SwapParams(address(usd), minOut, victim, false, FEE, address(exec), abi.encode(s), bytes32(0))
        );
        assertEq(leg.balanceOf(attacker), steal, "attacker took executor-held input");
        assertGe(got, minOut);
        assertLt(got, quote - feeOf(quote));

        // The same route with a tight minOut reverts.
        leg.mint(victim, 1000e18);
        minOut = (quote - feeOf(quote)) * 9_999 / 10_000;
        vm.expectRevert();
        _swap(
            victim,
            address(leg),
            1000e18,
            UvRouter15.SwapParams(address(usd), minOut, victim, false, FEE, address(exec), abi.encode(s), bytes32(0))
        );
    }

    /// unwrapNative with recipient = WNATIVE: WNATIVE's own balance does not change across the
    /// delivery (withdraw then re-deposit), so minOut reverts it; nothing strands in the router.
    function test_unwrap_to_wnative_reverts() public {
        UvExecutor15.Step memory s =
            Route15.v3(address(v3WethUsd), address(usd), address(weth), 10_000, address(router));
        UvRouter15.SwapParams memory p = UvRouter15.SwapParams(
            address(weth), 1, address(weth), true, FEE, address(exec), abi.encode(Route15.one(s)), bytes32(0)
        );
        vm.expectRevert(abi.encodeWithSelector(UvRouter15.TooLittleReceived.selector, 0, 1));
        _swap(user, address(usd), 3000e6, p);
    }

    /// Stray tokens in the executor go fee-free to whoever names them as tokenIn next.
    function test_stray_executor_balance_refunded_as_input() public {
        deal(address(usd), address(exec), 500e6);
        deal(address(usd), attacker, 1e6);
        vm.prank(attacker);
        usd.approve(address(router), type(uint256).max);
        UvExecutor15.Step memory s = Route15.v3(address(v3WethUsd), address(usd), address(weth), 1, address(router));
        uint256 u0 = usd.balanceOf(attacker);
        _swap(
            attacker,
            address(usd),
            1e6,
            UvRouter15.SwapParams(
                address(weth), 1, attacker, false, FEE, address(exec), abi.encode(Route15.one(s)), bytes32(0)
            )
        );
        assertGt(usd.balanceOf(attacker), u0 + 499e6, "stray balance refunded to the caller, no fee");
        assertClean();
    }

    /// ERC-1271 through the executor's fallback is refused (a USDC-style permit with a contract
    /// signature cannot grant the executor's tokens), armed or not.
    function test_executor_not_erc1271() public {
        (bool ok,) = address(exec).staticcall(abi.encodeCall(IERC1271.isValidSignature, (bytes32(0), "")));
        assertFalse(ok);
    }

    function test_recipient_executor_and_router_refused() public {
        UvExecutor15.Step memory s =
            Route15.v3(address(v3WethUsd), address(weth), address(usd), 10_000, address(router));
        UvRouter15.SwapParams memory p = UvRouter15.SwapParams(
            address(usd), 1, address(exec), false, FEE, address(exec), abi.encode(Route15.one(s)), bytes32(0)
        );
        vm.expectRevert(UvRouter15.BadRecipient.selector);
        _swap(attacker, address(weth), 1e18, p);
        p.recipient = address(router);
        vm.expectRevert(UvRouter15.BadRecipient.selector);
        _swap(attacker, address(weth), 1e18, p);
    }
}
