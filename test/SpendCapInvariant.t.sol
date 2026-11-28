// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {UvRouter} from "../src/UvRouter.sol";
import {UvSpendCapEnforcer} from "../src/UvSpendCapEnforcer.sol";
import {Local} from "./utils/Local.sol";
import {MockERC20} from "./utils/Mocks.sol";
import {MockManager} from "./SpendCap.t.sol";

/// An agent redeems alice's delegations in any order and size, some swaps
/// revert inside the execution, and outsiders call the hook directly.
contract SpendCapHandler is Local {
    UvSpendCapEnforcer public enforcer;
    MockManager public dm;
    bytes32[2] public hashes = [keccak256("d1"), keccak256("d2")];
    address[2] public tokens;
    uint256[2] public caps = [100 ether, 50 ether];
    uint256[2] public startBalance;
    /// Expected spent, by caller index (0 dm, 1 handler, 2 eve), hash, token.
    uint256[2][2][3] public ghost;
    uint256 public passed;
    uint256 public refused;
    uint256 public rolledBack;

    constructor() {
        setUp();
        enforcer = new UvSpendCapEnforcer();
        dm = new MockManager();
        tokens = [address(A), address(tax)];
        vm.startPrank(alice);
        A.approve(address(router), type(uint256).max);
        tax.approve(address(router), type(uint256).max);
        vm.stopPrank();
        startBalance = [A.balanceOf(alice), tax.balanceOf(alice)];
    }

    function terms() public view returns (bytes memory) {
        UvSpendCapEnforcer.TokenCap[] memory l = new UvSpendCapEnforcer.TokenCap[](2);
        l[0] = UvSpendCapEnforcer.TokenCap(tokens[0], caps[0]);
        l[1] = UvSpendCapEnforcer.TokenCap(tokens[1], caps[1]);
        return abi.encode(UvSpendCapEnforcer.Terms({router: address(router), caps: l}));
    }

    function owner() external view returns (address) {
        return alice;
    }

    function callers() external view returns (address[3] memory) {
        return [address(dm), address(this), eve];
    }

    function _exec(address tokenIn, uint256 amount, uint256 minOut) internal view returns (bytes memory) {
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), minOut, alice);
        return abi.encodePacked(
            address(router),
            uint256(0),
            abi.encodeCall(UvRouter.swapWithAllowance, (tokenIn, amount, p, block.timestamp))
        );
    }

    /// A full redemption: hook, then alice's swap. `fail` makes the swap revert after the hook.
    function redeem(uint8 h, uint8 t, uint256 amount, bool fail) external {
        (h, t) = (h % 2, t % 2);
        amount = bound(amount, 1, caps[t] * 3 / 4);
        try dm.redeem(enforcer, terms(), hashes[h], alice, _exec(tokens[t], amount, fail ? type(uint128).max : 1)) {
            ghost[0][h][t] += amount;
            passed++;
        } catch (bytes memory e) {
            // forge-lint: disable-next-line(unsafe-typecast)
            if (bytes4(e) == UvSpendCapEnforcer.OverCap.selector) refused++;
            else rolledBack++;
        }
    }

    /// The hook alone, called by someone other than the manager.
    function direct(uint8 who, uint8 h, uint8 t, uint256 amount) external {
        (who, h, t) = (who % 2 + 1, h % 2, t % 2);
        amount = bound(amount, 0, caps[t]);
        if (who == 2) vm.prank(eve);
        try enforcer.beforeHook(terms(), "", bytes32(0), _exec(tokens[t], amount, 1), hashes[h], alice, eve) {
            ghost[who][h][t] += amount;
        } catch {}
    }
}

contract SpendCapInvariantTest is Local {
    SpendCapHandler internal handler;

    function setUp() public override {
        handler = new SpendCapHandler();
        targetContract(address(handler));
        bytes4[] memory s = new bytes4[](2);
        s[0] = SpendCapHandler.redeem.selector;
        s[1] = SpendCapHandler.direct.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: s}));
    }

    /// Cumulative spent never exceeds the cap, for any caller, delegation and token.
    function invariant_spentAtMostCap() public view {
        address[3] memory c = handler.callers();
        for (uint256 i; i < 3; ++i) {
            for (uint256 h; h < 2; ++h) {
                for (uint256 t; t < 2; ++t) {
                    uint256 s = handler.enforcer().spent(c[i], handler.hashes(h), handler.tokens(t));
                    assertLe(s, handler.caps(t));
                    assertEq(s, handler.ghost(i, h, t));
                }
            }
        }
    }

    /// What actually left alice equals what the manager's counters hold:
    /// reverted swaps and direct hook calls move neither.
    function invariant_outflowEqualsCounted() public view {
        UvSpendCapEnforcer e = handler.enforcer();
        address dm = address(handler.dm());
        for (uint256 t; t < 2; ++t) {
            address token = handler.tokens(t);
            uint256 counted = e.spent(dm, handler.hashes(0), token) + e.spent(dm, handler.hashes(1), token);
            assertEq(handler.startBalance(t) - MockERC20(token).balanceOf(handler.owner()), counted);
            assertLe(counted, 2 * handler.caps(t));
        }
    }

    function test_handlerReachesEveryOutcome() public {
        handler.redeem(0, 0, 60 ether, false);
        handler.redeem(0, 0, 60 ether, false);
        handler.redeem(1, 0, 60 ether, true);
        assertEq(handler.passed(), 1);
        assertEq(handler.refused(), 1);
        assertEq(handler.rolledBack(), 1);
        invariant_spentAtMostCap();
        invariant_outflowEqualsCounted();
    }
}
