// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ISignatureTransfer} from "permit2/src/interfaces/ISignatureTransfer.sol";
import {UvRouter} from "../src/UvRouter.sol";
import {Local} from "./utils/Local.sol";
import {MiniV3Pool} from "./utils/Mocks.sol";

/// Random sequences of honest swaps (relayed by anyone), native swaps,
/// approve-and-call swaps (v1.1), attacks that replay or mutate another
/// user's signature, and third parties trying to spend a standing approval.
contract Handler is Local {
    UvRouter public r;
    uint256 public attackSuccesses;
    uint256 public honestSwaps;
    uint256 public attacks;
    /// A spent by the user's own action: its signature, or its own
    /// swapWithAllowance call.
    mapping(address => uint256) public signedAndExecuted;
    uint256 public allowanceSwaps;
    uint256 public thirdPartyTries;
    mapping(address => uint256) public nonce;
    address public relayer;
    /// Honest swaps whose fee (on the output) was not exactly the signed
    /// rate of the output, or was above MAX_FEE_BPS.
    uint256 public feeMismatches;

    constructor() {
        setUp();
        r = router;
        // Both users leave an unlimited approval to the router standing.
        vm.prank(alice);
        A.approve(address(r), type(uint256).max);
        vm.prank(bob);
        A.approve(address(r), type(uint256).max);
    }

    function _user(uint256 seed) internal view returns (uint256 key, address who) {
        key = seed % 2 == 0 ? aliceKey : bobKey;
        who = vm.addr(key);
    }

    function tokenList() external view returns (address[5] memory) {
        return [address(A), address(B), address(C), address(weth), address(tax)];
    }

    function users() external view returns (address, address) {
        return (alice, bob);
    }

    function tokenA() external view returns (address) {
        return address(A);
    }

    function _params(uint256 seed, address recipient) internal view returns (UvRouter.SwapParams memory p) {
        uint256 k = seed % 9;
        if (k == 0) p = params1(v2Hop(address(B)), 1, recipient);
        else if (k == 1) p = params1(v3Hop(0, 500, address(B)), 1, recipient);
        else if (k == 2) p = params2(v2Hop(address(B)), v3Hop(1, 3000, address(C)), 1, recipient);
        else if (k == 3) p = params2(v3Hop(0, 500, address(B)), v2Hop(address(C)), 1, recipient);
        else if (k == 4) {
            p = params1(v2Hop(address(weth)), 1, recipient);
            p.unwrapNative = true;
        } else if (k == 5) {
            p = params1(aeroHop(false, address(B)), 1, recipient);
        } else if (k == 6) {
            p = params2(aeroHop(true, address(B)), clHop(10, address(C)), 1, recipient);
        } else if (k == 7) {
            p = params2(clHop(100, address(B)), aeroHop(false, address(weth)), 1, recipient);
            p.unwrapNative = true;
        } else {
            p = params2(aeroHop(false, address(B)), v2Hop(address(C)), 1, recipient);
        }
    }

    function honestSwap(
        uint256 userSeed,
        uint256 amount,
        uint256 routeSeed,
        uint256 callerSeed,
        bool toOther,
        uint256 feeBps
    ) external {
        (uint256 key, address who) = _user(userSeed);
        amount = bound(amount, 1e9, 1e21);
        address recipient = toOther ? eve : who;
        UvRouter.SwapParams memory p = _params(routeSeed, recipient);
        p.feeBps = bound(feeBps, 0, MAX_FEE);
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(A), amount, nonce[who]++);
        bytes memory sig = sign(key, r, permit, p);
        address caller = callerSeed % 3 == 0 ? eve : (callerSeed % 3 == 1 ? who : address(this));
        uint256 before = A.balanceOf(who);
        uint256 feeBefore = Bal(p.tokenOut).balanceOf(feeTo);
        vm.prank(caller);
        try r.swapWithPermit2(permit, who, p, sig) returns (uint256 got) {
            signedAndExecuted[who] += before - A.balanceOf(who);
            honestSwaps++;
            // `got` is what arrived (net); the output was got + fee.
            uint256 fee = Bal(p.tokenOut).balanceOf(feeTo) - feeBefore;
            if (fee != (got + fee) * p.feeBps / 10_000 || fee * 10_000 > (got + fee) * r.MAX_FEE_BPS()) {
                feeMismatches++;
            }
        } catch {}
    }

    /// The user calls swapWithAllowance itself, with its standing approval.
    function allowanceSwap(uint256 userSeed, uint256 amount, uint256 routeSeed, bool toOther, uint256 feeBps)
        external
    {
        (, address who) = _user(userSeed);
        amount = bound(amount, 1e9, 1e21);
        UvRouter.SwapParams memory p = _params(routeSeed, toOther ? eve : who);
        p.feeBps = bound(feeBps, 0, MAX_FEE);
        uint256 before = A.balanceOf(who);
        uint256 feeBefore = Bal(p.tokenOut).balanceOf(feeTo);
        vm.prank(who);
        try r.swapWithAllowance(address(A), amount, p, block.timestamp) returns (uint256 got) {
            uint256 spent = before - A.balanceOf(who);
            signedAndExecuted[who] += spent;
            if (spent != amount) feeMismatches++; // the pull is exact (no partial fills here)
            allowanceSwaps++;
            uint256 fee = Bal(p.tokenOut).balanceOf(feeTo) - feeBefore;
            if (fee != (got + fee) * p.feeBps / 10_000 || fee * 10_000 > (got + fee) * r.MAX_FEE_BPS()) {
                feeMismatches++;
            }
        } catch {}
    }

    /// Eve (or a contract) calls swapWithAllowance while alice and bob have
    /// unlimited approvals standing: any token, amount, route and recipient.
    /// Sometimes she holds A herself.
    function allowanceThirdParty(uint256 amount, uint256 routeSeed, bool funded, bool viaContract, uint256 feeBps)
        external
    {
        amount = bound(amount, 1, 1e22);
        address caller = viaContract ? address(this) : eve;
        if (funded) {
            A.mint(caller, amount);
            vm.prank(caller);
            A.approve(address(r), amount);
        }
        UvRouter.SwapParams memory p = _params(routeSeed, eve);
        p.feeBps = bound(feeBps, 0, MAX_FEE);
        thirdPartyTries++;
        vm.prank(caller);
        try r.swapWithAllowance(address(A), amount, p, block.timestamp) {} catch {}
    }

    function nativeSwap(uint256 amount, uint256 routeSeed) external {
        amount = bound(amount, 1e9, 1e20);
        vm.deal(eve, amount);
        uint256 k = routeSeed % 3;
        UvRouter.SwapParams memory p = k == 0
            ? params1(v2Hop(address(A)), 1, eve)
            : k == 1 ? params1(v3Hop(0, 2500, address(B)), 1, eve) : params1(aeroHop(false, address(B)), 1, eve);
        vm.prank(eve);
        try r.swapNative{value: amount}(p, block.timestamp) {} catch {}
    }

    /// Eve takes a victim's valid signature and changes one thing.
    function attack(uint256 victimSeed, uint256 amount, uint256 routeSeed, uint8 mutation) external {
        (uint256 key, address victim) = _user(victimSeed);
        amount = bound(amount, 1e9, 1e21);
        UvRouter.SwapParams memory p = _params(routeSeed, victim);
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(A), amount, nonce[victim]);
        bytes memory sig = sign(key, r, permit, p);
        address owner = victim;
        mutation %= 8;
        if (mutation == 0) p.recipient = eve;
        else if (mutation == 1) p.minOut = p.minOut + 1;
        else if (mutation == 2) p = _params(routeSeed + 1, victim);
        else if (mutation == 3) permit.permitted.amount = amount + 1;
        else if (mutation == 4) owner = victim == alice ? bob : alice;
        else if (mutation == 5) permit.nonce = nonce[victim] + 1;
        else if (mutation == 6) permit.deadline = permit.deadline + 1;
        else p.feeBps = p.feeBps == 0 ? 1 : p.feeBps - 1; // the fee
        attacks++;
        vm.prank(eve);
        try r.swapWithPermit2(permit, owner, p, sig) {
            attackSuccesses++;
        } catch {}
    }
}

contract InvariantTest is Local {
    Handler internal handler;
    uint256 internal constant START = 1e25;

    function setUp() public override {
        handler = new Handler();
        targetContract(address(handler));
        bytes4[] memory selectors = new bytes4[](5);
        selectors[0] = Handler.honestSwap.selector;
        selectors[1] = Handler.nativeSwap.selector;
        selectors[2] = Handler.attack.selector;
        selectors[3] = Handler.allowanceSwap.selector;
        selectors[4] = Handler.allowanceThirdParty.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
    }

    /// The router holds nothing between transactions, in any token or BNB.
    function invariant_routerHoldsNothing() public view {
        UvRouter r = handler.r();
        address[5] memory tokens = handler.tokenList();
        for (uint256 i; i < tokens.length; ++i) {
            assertEq(Bal(tokens[i]).balanceOf(address(r)), 0);
        }
        assertEq(address(r).balance, 0);
    }

    /// No mutated or misattributed signature ever executes.
    function invariant_noAttackSucceeds() public view {
        assertEq(handler.attackSuccesses(), 0);
    }

    /// A user's tokens leave only through swaps that user signed or called
    /// itself, never through a third party's call against its standing
    /// approval.
    function invariant_onlyOwnSignaturesSpend() public view {
        (address a, address b) = handler.users();
        assertEq(START - Bal(handler.tokenA()).balanceOf(a), handler.signedAndExecuted(a));
        assertEq(START - Bal(handler.tokenA()).balanceOf(b), handler.signedAndExecuted(b));
    }

    /// Every executed swap paid exactly the fee its payer signed or passed,
    /// and an allowance swap pulled exactly amountIn.
    function invariant_feeIsExactlyTheSignedRate() public view {
        assertEq(handler.feeMismatches(), 0);
    }

    function afterInvariant() external view {
        // Make sure the campaign actually did something.
        assertGt(handler.honestSwaps() + handler.attacks(), 0);
        assertGt(handler.allowanceSwaps() + handler.thirdPartyTries(), 0);
    }
}

interface Bal {
    function balanceOf(address) external view returns (uint256);
}
