// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {UvRouter} from "../src/UvRouter.sol";
import {UvPriceFloorEnforcer} from "../src/UvPriceFloorEnforcer.sol";
import {Local} from "./utils/Local.sol";
import {MockERC20, MockFeed} from "./utils/Mocks.sol";

/// An agent with alice's delegation picks any amount, route (thin pools
/// included), minOut and recipient; prices move and age between calls.
contract FloorHandler is Local {
    UvPriceFloorEnforcer public enforcer;
    MockFeed public seq;
    MockFeed[3] public feeds;
    uint256 public passed;
    uint256 public refused;
    /// Swaps that got past the enforcer and UvRouter with less than the floor.
    uint256 public violations;
    uint16 public constant TOL = 100;
    /// The fuzzer does not carry block.timestamp between calls; each call sets it.
    uint256 public now_ = 1_800_000_000;

    modifier clock() {
        vm.warp(now_);
        _;
    }

    constructor() {
        setUp();
        vm.warp(now_);
        seq = new MockFeed(0, 0);
        seq.setStartedAt(block.timestamp - 2 days);
        enforcer = new UvPriceFloorEnforcer(address(seq), 3600);
        feeds = [new MockFeed(8, 2e8), new MockFeed(8, 1e8), new MockFeed(18, 1e18)];
        seedAero(address(A), address(C), false, 1e24, 1e6);
        vm.prank(alice);
        A.approve(address(router), type(uint256).max);
    }

    function terms() public view returns (bytes memory) {
        UvPriceFloorEnforcer.TokenFeed[] memory l = new UvPriceFloorEnforcer.TokenFeed[](3);
        l[0] = UvPriceFloorEnforcer.TokenFeed(address(A), address(feeds[0]), 1200);
        l[1] = UvPriceFloorEnforcer.TokenFeed(address(B), address(feeds[1]), 1200);
        l[2] = UvPriceFloorEnforcer.TokenFeed(address(C), address(feeds[2]), 1200);
        address[] memory r = new address[](2);
        (r[0], r[1]) = (alice, bob);
        return abi.encode(UvPriceFloorEnforcer.Terms({router: address(router), toleranceBps: TOL, tokens: l, recipients: r}));
    }

    function routerAddr() external view returns (address) {
        return address(router);
    }

    function tokens() external view returns (address[4] memory) {
        return [address(A), address(B), address(C), address(weth)];
    }

    function delegatedSwap(uint256 amount, uint8 route, uint256 minOut, bool toBob) external clock {
        amount = bound(amount, 1e9, 1e21);
        route %= 5;
        UvRouter.Hop memory h = route == 0
            ? v2Hop(address(B))
            : route == 1
                ? aeroHop(false, address(B))
                : route == 2 ? clHop(100, address(B)) : route == 3 ? aeroHop(false, address(C)) : v3Hop(0, 500, address(B));
        address to = toBob ? bob : alice;
        uint256 f;
        try enforcer.floor(terms(), address(A), h.tokenOut, amount) returns (uint256 x) {
            f = x;
        } catch {}
        UvRouter.SwapParams memory p = params1(h, minOut % 2 == 0 ? f + 1 : bound(minOut, 1, f * 11 / 10 + 1), to);
        bytes memory exec = abi.encodePacked(
            address(router), uint256(0), abi.encodeCall(UvRouter.swapWithAllowance, (address(A), amount, p, block.timestamp))
        );
        try enforcer.beforeHook(terms(), "", bytes32(0), exec, bytes32(0), alice, address(this)) {}
        catch {
            refused++;
            return;
        }
        uint256 before = MockERC20(h.tokenOut).balanceOf(to);
        vm.prank(alice);
        try router.swapWithAllowance(address(A), amount, p, block.timestamp) {
            passed++;
            if (MockERC20(h.tokenOut).balanceOf(to) - before < f) violations++;
        } catch {}
    }

    /// Between 0.5x and 1.5x of the starting price (A $2, B $1, C $1).
    function movePrice(uint8 which, uint256 bps) external clock {
        which %= 3;
        MockFeed feed = feeds[which];
        uint256 base = (which == 0 ? 2 : 1) * 10 ** feed.decimals();
        // forge-lint: disable-next-line(unsafe-typecast)
        feed.set(int256(base * bound(bps, 5000, 15_000) / 10_000), block.timestamp);
    }

    function age(uint256 dt) external {
        now_ += bound(dt, 0, 1500);
    }

    function sequencer(bool down) external clock {
        seq.set(down ? int256(1) : int256(0), block.timestamp);
        seq.setStartedAt(block.timestamp - (down ? 0 : 3601));
    }
}

contract PriceFloorInvariantTest is Local {
    FloorHandler internal handler;

    function setUp() public override {
        handler = new FloorHandler();
        targetContract(address(handler));
        bytes4[] memory s = new bytes4[](4);
        s[0] = FloorHandler.delegatedSwap.selector;
        s[1] = FloorHandler.movePrice.selector;
        s[2] = FloorHandler.age.selector;
        s[3] = FloorHandler.sequencer.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: s}));
    }

    /// Every swap the enforcer let through delivered at least the oracle floor.
    function invariant_noSwapBelowTheFloor() public view {
        assertEq(handler.violations(), 0);
    }

    function invariant_routerHoldsNothing() public view {
        address[4] memory t = handler.tokens();
        for (uint256 i; i < t.length; ++i) {
            assertEq(MockERC20(t[i]).balanceOf(handler.routerAddr()), 0);
        }
    }

    /// The handler reaches both outcomes (the campaign's per-run counts vary with depth).
    function test_handlerPassesAndRefuses() public {
        handler.delegatedSwap(1e18, 0, 0, false); // at the floor, deep V2 pool
        handler.delegatedSwap(1e18, 3, 1, false); // minOut 1, thin pool
        handler.delegatedSwap(1e18, 3, 0, true); // at the floor, thin pool: UvRouter refuses
        assertEq(handler.passed(), 1);
        assertEq(handler.refused(), 1);
        assertEq(handler.violations(), 0);
    }
}
