// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {VmSafe} from "forge-std/Vm.sol";
import {ISignatureTransfer} from "permit2/src/interfaces/ISignatureTransfer.sol";
import {UvRouter14} from "../../src/v14/UvRouter14.sol";
import {UvExecutor14} from "../../src/v14/UvExecutor14.sol";
import {UvRouter15} from "../../src/v15/UvRouter15.sol";
import {UvExecutor15} from "../../src/v15/UvExecutor15.sol";
import {HookToken, MockERC20} from "../utils/Mocks.sol";
import {Local15} from "./utils/Local15.sol";
import {Route15} from "./utils/Route15.sol";

interface IPermit2A {
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
    function transferFrom(address from, address to, uint160 amount, address token) external;
}

/// Claims the router as its own, keeps what it is sent but for `back`, pays `pay` of the output from its own stock,
/// and makes any calls it was told to at each moment it has control.
contract RogueExecutor {
    address public immutable ROUTER;
    uint256 public pay;
    uint256 public back;
    bool public burn;
    address[] list;
    address[] to;
    bytes[] data;
    uint256 public fired;
    uint256 public landed;
    uint256 public locked;

    constructor(address router) {
        ROUTER = router;
    }

    function set(uint256 pay_, uint256 back_, address[] calldata list_) external {
        (pay, back, list) = (pay_, back_, list_);
    }

    function setBurn() external {
        burn = true;
    }

    function add(address t, bytes calldata d) external {
        to.push(t);
        data.push(d);
    }

    function run(address tokenIn, address tokenOut, bytes calldata) external payable returns (address[] memory) {
        while (burn) {}
        fire();
        if (back != 0) {
            if (msg.value != 0) {
                (bool ok,) = tokenIn.call{value: msg.value}(abi.encodeWithSignature("deposit()"));
                require(ok);
            }
            MockERC20(tokenIn).transfer(ROUTER, back);
        }
        if (pay != 0) MockERC20(tokenOut).transfer(ROUTER, pay);
        fire();
        return list;
    }

    function fire() public {
        for (uint256 i; i < to.length; ++i) {
            (bool ok, bytes memory r) = to[i].call(data[i]);
            if (bytes4(r) == UvRouter15.Reentrancy.selector) ++locked;
            ++fired;
            if (ok) ++landed;
        }
    }

    /// Named as a token in its own list, it gets control once more.
    function balanceOf(address) external pure returns (uint256) {
        return 2;
    }

    function transfer(address, uint256) external returns (bool) {
        fire();
        return true;
    }

    receive() external payable {}
}

/// The same as steps of a 1.4 swap.
contract RogueVenue {
    function pay(address token, address to, uint256 amount) external {
        MockERC20(token).transfer(to, amount);
    }
}

/// What a rogue executor can take, compared with rogue steps on 1.4.
contract RogueExecutor15Test is Local15 {
    UvRouter14 r14;
    UvExecutor14 e14;
    RogueVenue venue;
    RogueExecutor rogue;
    address victim = makeAddr("victim");

    function _minFee() internal pure override returns (uint256) {
        return 0;
    }

    function setUp() public {
        setUpWorld();
        address at = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        e14 = new UvExecutor14(at, address(weth), permit2);
        r14 = new UvRouter14(permit2, address(e14), feeTo, owner, 5);
        venue = new RogueVenue();
        rogue = new RogueExecutor(address(router));
        address[2] memory a = [address(venue), address(rogue)];
        for (uint256 i; i < 2; ++i) {
            deal(address(usd), a[i], 1_000_000e6);
            vm.deal(address(this), 1_000 ether);
            weth.deposit{value: 100 ether}();
            weth.transfer(a[i], 100e18);
        }
        vm.startPrank(user);
        usd.approve(address(r14), type(uint256).max);
        weth.approve(address(r14), type(uint256).max);
        vm.stopPrank();
        deal(address(usd), victim, 1_000_000e6);
        deal(address(weth), victim, 100e18);
        vm.startPrank(victim);
        usd.approve(address(router), type(uint256).max);
        weth.approve(address(router), type(uint256).max);
        usd.approve(permit2, type(uint256).max);
        weth.approve(permit2, type(uint256).max);
        IPermit2A(permit2).approve(address(usd), address(router), type(uint160).max, type(uint48).max);
        vm.stopPrank();
    }

    struct Case {
        uint8 entry; // 0 allowance, 1 Permit2, 2 native
        address tin;
        address tout;
        uint256 amount;
        uint256 pay;
        uint256 minOut;
        uint256 backBps;
        bool unwrap;
    }

    function _wealth(address token) internal view returns (uint256) {
        return MockERC20(token).balanceOf(user) + (token == address(weth) ? user.balance : 0);
    }

    function _p15(Case memory c) internal returns (UvRouter15.SwapParams memory) {
        address[] memory l = new address[](1);
        l[0] = c.tin;
        rogue.set(c.pay, c.amount * c.backBps / 10_000, l);
        return UvRouter15.SwapParams(c.tout, c.minOut, user, c.unwrap, 500, address(rogue), "", bytes32(0));
    }

    function _p14(Case memory c) internal view returns (UvRouter14.SwapParams memory) {
        UvExecutor14.Step[] memory s = new UvExecutor14.Step[](2);
        s[0] = UvExecutor14.Step(address(venue), c.tin, address(0), 10_000 - c.backBps, 1, true, 0, "");
        s[1] = UvExecutor14.Step(
            address(venue),
            address(0),
            c.tout,
            0,
            0,
            false,
            0,
            abi.encodeCall(RogueVenue.pay, (c.tout, address(r14), c.pay))
        );
        return UvRouter14.SwapParams(c.tout, c.minOut, user, c.unwrap, 5, s, bytes32(0));
    }

    function _sig14(ISignatureTransfer.PermitTransferFrom memory permit, UvRouter14.SwapParams memory p)
        internal
        view
        returns (bytes memory)
    {
        bytes32 th = keccak256(
            abi.encodePacked(
                "PermitWitnessTransferFrom(TokenPermissions permitted,address spender,uint256 nonce,uint256 deadline,",
                r14.WITNESS_TYPE_STRING()
            )
        );
        bytes32 tp = keccak256(abi.encode(TOKEN_PERMISSIONS_TYPEHASH, permit.permitted.token, permit.permitted.amount));
        bytes32 sh = keccak256(abi.encode(th, tp, address(r14), permit.nonce, permit.deadline, r14.witnessHash(p)));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(
            userKey, keccak256(abi.encodePacked("\x19\x01", ISignatureTransfer(permit2).DOMAIN_SEPARATOR(), sh))
        );
        return abi.encodePacked(r, s, v);
    }

    /// Runs it on one version; returns what the user lost of the input and got of the output.
    function _steal(bool v15, Case memory c) public returns (uint256 lost, uint256 got) {
        require(msg.sender == address(this));
        (uint256 i0, uint256 o0) = (_wealth(c.tin), _wealth(c.tout));
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(c.tin, c.amount, v15 ? 1 : 2);
        if (v15) {
            UvRouter15.SwapParams memory p = _p15(c);
            if (c.entry == 1) {
                router.swapWithPermit2(permit, user, p, sign(userKey, permit, p));
            } else {
                vm.prank(user);
                if (c.entry == 0) router.swapWithAllowance(c.tin, c.amount, p, block.timestamp);
                else router.swapNative{value: c.amount}(p, block.timestamp);
            }
        } else {
            UvRouter14.SwapParams memory p = _p14(c);
            if (c.entry == 1) {
                r14.swapWithPermit2(permit, user, p, _sig14(permit, p));
            } else {
                vm.prank(user);
                if (c.entry == 0) r14.swapWithAllowance(c.tin, c.amount, p, block.timestamp);
                else r14.swapNative{value: c.amount}(p, block.timestamp);
            }
        }
        (lost, got) = (i0 - _wealth(c.tin), _wealth(c.tout) - o0);
    }

    function _compare(Case memory c) internal {
        uint256 snap = vm.snapshotState();
        (uint256 lost14, uint256 got14) = this._steal(false, c);
        vm.revertToState(snap);
        (uint256 lost15, uint256 got15) = this._steal(true, c);
        assertEq(lost15, lost14, "input lost, 1.5 against 1.4");
        assertEq(got15, got14, "output got, 1.5 against 1.4");
        assertEq(lost15, c.amount - c.amount * c.backBps / 10_000, "input lost");
        assertGe(got15, c.minOut, "minOut");
        assertClean();
        // One unit less than the signed minimum: both refuse, nothing is lost.
        vm.revertToState(snap);
        c.pay -= 1;
        vm.expectRevert();
        this._steal(false, c);
        vm.expectRevert();
        this._steal(true, c);
        vm.revertToState(snap);
    }

    /// Whole input, or half of it, in all three entries, paid out as a token, as WETH and as native coin:
    /// the rogue executor takes exactly what rogue steps take on 1.4, and minOut holds in both.
    function test_loss_equal_to_14_in_every_entry() public {
        uint256[2] memory back = [uint256(0), 5_000];
        for (uint256 i; i < 2; ++i) {
            for (uint8 entry; entry < 2; ++entry) {
                uint256 g = 0.9e18;
                Case memory c = Case(entry, address(usd), address(weth), 3000e6, g, g - feeOf(g), back[i], false);
                _compare(c);
                c.pay = g;
                c.unwrap = true;
                _compare(c);
                g = 2900e6;
                _compare(Case(entry, address(weth), address(usd), 1e18, g, g - feeOf(g), back[i], false));
            }
            uint256 h = 2900e6;
            _compare(Case(2, address(weth), address(usd), 1e18, h, h - feeOf(h), back[i], false));
        }
    }

    /// A careless minimum gives away the same on both.
    function test_loss_equal_with_minOut_1() public {
        for (uint8 entry; entry < 3; ++entry) {
            _compare(Case(entry, address(weth), address(usd), 1e18, 2, 1, 0, false));
        }
    }

    function testFuzz_loss_is_bounded(uint8 entry, uint96 amount, uint64 pay, uint64 minOut, uint16 backBps) public {
        Case memory c = Case(
            uint8(bound(entry, 0, 2)),
            address(weth),
            address(usd),
            bound(amount, 1, 400e18),
            bound(pay, 0, 1_000_000e6),
            bound(minOut, 1, 1_000_000e6),
            bound(backBps, 0, 10_000),
            false
        );
        (uint256 vu, uint256 vw) = (usd.balanceOf(victim), weth.balanceOf(victim));
        (uint256 u, uint256 w) = (usd.balanceOf(user), _wealth(address(weth)));
        try this._steal(true, c) returns (uint256 lost, uint256 got) {
            assertLe(lost, c.amount);
            assertGe(got, c.minOut);
        } catch {
            assertLt(c.pay - feeOf(c.pay), c.minOut);
            assertEq(usd.balanceOf(user), u);
            assertEq(_wealth(address(weth)), w);
        }
        assertEq(usd.balanceOf(victim), vu);
        assertEq(weth.balanceOf(victim), vw);
    }

    /// Calls the executor makes in its own name; each must fail wherever it is made.
    function _arm() internal returns (uint256 n) {
        bytes memory none;
        UvRouter15.SwapParams memory p =
            UvRouter15.SwapParams(address(usd), 1, address(venue), false, 0, address(rogue), "", bytes32(0));
        address r = address(router);
        rogue.add(r, abi.encodeCall(UvRouter15.swapWithAllowance, (address(weth), 1, p, block.timestamp)));
        rogue.add(r, abi.encodeCall(UvRouter15.swapNative, (p, block.timestamp)));
        rogue.add(r, abi.encodeCall(UvRouter15.swapWithPermit2, (permitFor(address(usd), 1e6, 9), victim, p, none)));
        rogue.add(r, abi.encodeCall(UvRouter15.setPaused, (true)));
        rogue.add(r, abi.encodeCall(UvRouter15.queueChange, (0, address(rogue))));
        rogue.add(r, abi.encodeCall(UvRouter15.executeChange, (0, address(rogue))));
        rogue.add(r, abi.encodeCall(UvRouter15.acceptOwnership, ()));
        rogue.add(r, abi.encodeCall(UvRouter15.clearPendingOwner, ()));
        rogue.add(r, abi.encodeCall(UvRouter15.renounceOwnership, ()));
        address[3] memory from = [victim, user, r];
        address[2] memory tok = [address(usd), address(weth)];
        for (uint256 i; i < 3; ++i) {
            for (uint256 j; j < 2; ++j) {
                rogue.add(tok[j], abi.encodeWithSelector(0x23b872dd, from[i], address(rogue), 1));
                rogue.add(permit2, abi.encodeCall(IPermit2A.transferFrom, (from[i], address(rogue), 1, tok[j])));
            }
        }
        rogue.add(address(exec), abi.encodeCall(UvExecutor15.run, (address(usd), address(weth), none)));
        rogue.add(address(exec), abi.encodeCall(UvExecutor15.unlockCallback, (none)));
        rogue.add(
            address(exec),
            abi.encodeWithSignature("uniswapV3SwapCallback(int256,int256,bytes)", int256(1), int256(0), none)
        );
        return 24;
    }

    /// Before it pays, while the router holds its output, and again as a "token" of its own list.
    function test_no_call_of_its_own_lands() public {
        uint256 n = _arm();
        address[] memory l = new address[](2);
        (l[0], l[1]) = (address(rogue), address(rogue));
        rogue.set(2900e6, 0, l);
        uint256 u = usd.balanceOf(user);
        (uint256 vu, uint256 vw) = (usd.balanceOf(victim), weth.balanceOf(victim));
        UvRouter15.SwapParams memory p = UvRouter15.SwapParams(
            address(usd), 2900e6 - feeOf(2900e6), user, false, 500, address(rogue), "", bytes32(0)
        );
        swapAs(user, address(weth), 1e18, p);
        assertEq(rogue.fired(), 6 * n);
        vm.prank(user);
        router.swapNative{value: 1 ether}(p, block.timestamp);
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(weth), 1e18, 1);
        router.swapWithPermit2(permit, user, p, sign(userKey, permit, p));
        assertEq(rogue.fired(), 18 * n);
        assertEq(rogue.locked(), 18 * 3, "every swap entry stopped by the lock");
        assertEq(rogue.landed(), 0, "a call landed");
        assertEq(usd.balanceOf(user) - u, 3 * (2900e6 - feeOf(2900e6)));
        assertEq(usd.balanceOf(victim), vu);
        assertEq(weth.balanceOf(victim), vw);
        assertEq(router.owner(), owner);
        assertFalse(router.paused());
        assertClean();
    }

    /// A token that hands it control during the pull, the fee transfer and the delivery.
    function test_no_call_lands_from_a_token_hook() public {
        uint256 n = _arm();
        HookToken h = new HookToken();
        h.mint(user, 100e18);
        h.mint(address(rogue), 100e18);
        vm.prank(user);
        h.approve(address(router), type(uint256).max);
        rogue.add(address(h), abi.encodeWithSelector(0x23b872dd, user, address(rogue), 1));
        rogue.add(address(h), abi.encodeWithSelector(0x23b872dd, address(router), address(rogue), 1));
        n += 2;
        address[] memory l = new address[](0);
        // As input: control during transferFrom, before the executor has anything.
        rogue.set(100e6, 0, l);
        h.setHook(address(rogue), abi.encodeCall(RogueExecutor.fire, ()), address(router));
        UvRouter15.SwapParams memory p =
            UvRouter15.SwapParams(address(usd), 100e6, user, false, 0, address(rogue), "", bytes32(0));
        swapAs(user, address(h), 1e18, p);
        assertEq(rogue.fired(), 3 * n);
        // As output: control while the router holds all of it, at the fee transfer and at the delivery.
        p.tokenOut = address(h);
        for (uint256 fee; fee <= 500; fee += 500) {
            rogue.set(1e18, 0, l);
            h.setHook(address(rogue), abi.encodeCall(RogueExecutor.fire, ()), address(router));
            p.feePpm = fee;
            p.minOut = 1e18 - (fee == 0 ? 0 : feeOf(1e18));
            uint256 b = h.balanceOf(user);
            swapAs(user, address(weth), 1e18, p);
            assertEq(h.balanceOf(user) - b, p.minOut);
        }
        assertEq(rogue.fired(), 9 * n);
        assertEq(rogue.locked(), 9 * 3, "every swap entry stopped by the lock");
        assertEq(rogue.landed(), 0, "a call landed");
        assertEq(h.balanceOf(address(router)), 0);
    }

    /// Repeats, tokens the router never saw and a long list change nothing; one without code reverts.
    function test_returned_list() public {
        UvRouter15.SwapParams memory p =
            UvRouter15.SwapParams(address(usd), 2900e6, user, false, 0, address(rogue), "", bytes32(0));
        address[] memory l = new address[](300);
        for (uint256 i; i < 300; ++i) {
            l[i] = i % 3 == 0 ? address(weth) : i % 3 == 1 ? address(usd) : address(tokA);
        }
        rogue.set(2900e6, 0.5e18, l);
        (uint256 u, uint256 w) = (usd.balanceOf(user), weth.balanceOf(user));
        swapAs(user, address(weth), 1e18, p);
        assertEq(usd.balanceOf(user) - u, 2900e6);
        assertEq(w - weth.balanceOf(user), 0.5e18);
        assertClean();
        l = new address[](1);
        l[0] = makeAddr("eoa");
        rogue.set(2900e6, 0, l);
        vm.expectRevert();
        swapAs(user, address(weth), 1e18, p);
    }

    /// Unspent input comes back whether or not the executor lists it, without a fee and once.
    function test_input_refunded_listed_or_not() public {
        for (uint256 listed; listed < 3; ++listed) {
            address[] memory l = new address[](listed);
            for (uint256 i; i < listed; ++i) {
                l[i] = address(weth);
            }
            rogue.set(2900e6, 0.5e18, l);
            UvRouter15.SwapParams memory p =
                UvRouter15.SwapParams(address(usd), 2800e6, user, false, 500, address(rogue), "", bytes32(0));
            (uint256 w, uint256 f) = (weth.balanceOf(user), weth.balanceOf(feeTo));
            swapAs(user, address(weth), 1e18, p);
            assertEq(w - weth.balanceOf(user), 0.5e18);
            assertEq(weth.balanceOf(feeTo), f);
            assertClean();
        }
    }

    /// Any other token left out of the list stays in the router and goes to the next swap into it: lost to
    /// the payer as if the executor had kept it, never worth more than the input.
    function test_other_token_left_in_the_router() public {
        weth.mint(address(router), 0.5e18);
        UvRouter15.SwapParams memory p = params(
            address(weth),
            1,
            Route15.one(Route15.v3(address(v3WethUsd), address(usd), address(weth), 10_000, address(router)))
        );
        p.feePpm = 0;
        assertEq(swapAs(user, address(usd), 3000e6, p), 1.5e18);
        assertClean();
    }

    /// Anything that does not answer ROUTER() with this router is refused before a token moves.
    function test_only_own_executors_can_be_named() public {
        UvRouter15 other = new UvRouter15(permit2, address(weth), feeTo, owner, 0);
        address[9] memory bad = [
            address(0),
            makeAddr("eoa"),
            address(usd),
            address(weth),
            permit2,
            address(router),
            address(e14),
            address(new UvExecutor15(address(other), address(weth), permit2)),
            address(new RogueExecutor(address(other)))
        ];
        vm.expectCall(address(weth), abi.encodeWithSelector(0x23b872dd), 0);
        vm.expectCall(address(weth), abi.encodeWithSignature("deposit()"), 0);
        UvRouter15.SwapParams memory p = params(
            address(usd),
            1,
            Route15.one(Route15.v3(address(v3WethUsd), address(weth), address(usd), 10_000, address(router)))
        );
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(weth), 1e18, 1);
        for (uint256 i; i < bad.length; ++i) {
            p.executor = bad[i];
            bytes memory sig = sign(userKey, permit, p);
            if (i > 5) vm.expectRevert(UvRouter15.BadExecutor.selector);
            else vm.expectRevert();
            swapAs(user, address(weth), 1e18, p);
            vm.expectRevert();
            router.swapWithPermit2(permit, user, p, sig);
            vm.prank(user);
            vm.expectRevert();
            router.swapNative{value: 1 ether}(p, block.timestamp);
        }
        p.executor = address(rogue);
        p.recipient = address(rogue);
        vm.expectRevert(UvRouter15.BadRecipient.selector);
        swapAs(user, address(weth), 1e18, p);
    }

    /// Every call the router makes in a rogue swap: `ROUTER` and `run` on the executor, and on tokens
    /// only balanceOf, transfer, and transferFrom from the caller.
    function test_calls_the_router_makes() public {
        address[] memory l = new address[](2);
        (l[0], l[1]) = (address(weth), address(tokA));
        rogue.set(2900e6, 0.5e18, l);
        UvRouter15.SwapParams memory p =
            UvRouter15.SwapParams(address(usd), 1, user, false, 500, address(rogue), hex"23b872dd", bytes32(0));
        vm.startStateDiffRecording();
        swapAs(user, address(weth), 1e18, p);
        VmSafe.AccountAccess[] memory a = vm.stopAndReturnStateDiff();
        uint256 runs;
        uint256 pulls;
        for (uint256 i; i < a.length; ++i) {
            if (a[i].accessor != address(router)) continue;
            if (a[i].kind != CALL && a[i].kind != STATIC) continue;
            bytes4 s = bytes4(a[i].data);
            if (a[i].account == address(rogue)) {
                assertTrue(s == bytes4(0x32fe7b26) || s == bytes4(0x2c19ced6), "executor call");
                if (s == bytes4(0x2c19ced6)) ++runs;
            } else if (s == bytes4(0x23b872dd)) {
                (address from, address to) = abi.decode(_args(a[i].data), (address, address));
                assertEq(from, user);
                assertEq(to, address(rogue));
                ++pulls;
            } else {
                assertTrue(s == bytes4(0x70a08231) || s == bytes4(0xa9059cbb), "token call");
            }
        }
        assertEq(runs, 1);
        assertEq(pulls, 1);
    }

    VmSafe.AccountAccessKind constant CALL = VmSafe.AccountAccessKind.Call;
    VmSafe.AccountAccessKind constant STATIC = VmSafe.AccountAccessKind.StaticCall;

    function _args(bytes memory d) internal pure returns (bytes memory r) {
        r = new bytes(d.length - 4);
        for (uint256 i; i < r.length; ++i) {
            r[i] = d[i + 4];
        }
    }

    /// One that burns all gas costs the caller gas and nothing else.
    function test_gas_burner() public {
        rogue.setBurn();
        UvRouter15.SwapParams memory p =
            UvRouter15.SwapParams(address(usd), 1, user, false, 0, address(rogue), "", bytes32(0));
        uint256 w = weth.balanceOf(user);
        vm.prank(user);
        (bool ok,) = address(router).call{gas: 1_000_000}(
            abi.encodeCall(UvRouter15.swapWithAllowance, (address(weth), 1e18, p, block.timestamp))
        );
        assertFalse(ok);
        assertEq(weth.balanceOf(user), w);
    }
}
