// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ISignatureTransfer} from "permit2/src/interfaces/ISignatureTransfer.sol";
import {UvRouter15} from "../../src/v15/UvRouter15.sol";
import {UvExecutor15} from "../../src/v15/UvExecutor15.sol";
import {Local15} from "./utils/Local15.sol";
import {Route15} from "./utils/Route15.sol";

abstract contract Fee15Base is Local15 {
    function setUp() public {
        setUpWorld();
    }

    function _p(uint256 ppm) internal view returns (UvRouter15.SwapParams memory p) {
        p = params(
            address(usd),
            1,
            Route15.one(Route15.v3(address(v3WethUsd), address(weth), address(usd), 10_000, address(router)))
        );
        p.feePpm = ppm;
    }

    function _ceil(uint256 out, uint256 ppm) internal pure returns (uint256) {
        return out * ppm == 0 ? 0 : (out * ppm - 1) / 1_000_000 + 1;
    }
}

/// The fee in parts per million with a minimum of 0: free swaps, tiny fees, rounding, refunds.
contract Fee15Test is Fee15Base {
    function _minFee() internal pure override returns (uint256) {
        return 0;
    }

    /// At 0 the fee recipient is not touched at all: a token that refuses it does not matter.
    function test_zero_fee_makes_no_transfer() public {
        assertEq(router.MIN_FEE_PPM(), 0);
        vm.expectCall(address(usd), abi.encodeWithSelector(usd.transfer.selector, feeTo), 0);
        vm.expectCall(address(weth), abi.encodeWithSelector(weth.transfer.selector, feeTo), 0);
        assertEq(swapAs(user, address(weth), 1e18, _p(0)), 3000e6);
        vm.prank(user);
        assertEq(router.swapNative{value: 1 ether}(_p(0), block.timestamp), 3000e6);
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(weth), 1e18, 1);
        assertEq(router.swapWithPermit2(permit, user, _p(0), sign(userKey, permit, _p(0))), 3000e6);
        // A leftover intermediate goes back whole.
        UvExecutor15.Step[] memory s = Route15.two(
            Route15.v3(address(solv3AWeth), address(tokA), address(weth), 10_000, address(exec)),
            Route15.v3(address(v3WethUsd), address(weth), address(usd), 4000, address(router))
        );
        UvRouter15.SwapParams memory p = params(address(usd), 1, s);
        p.feePpm = 0;
        uint256 b = weth.balanceOf(user);
        swapAs(user, address(tokA), 1500e18, p);
        assertEq(weth.balanceOf(user) - b, 0.6e18);
        assertClean();
    }

    /// 1 ppm (0.01 bp), 20 ppm (0.2 bp), 500 (5 bp), 10,000 (1%).
    function test_rates() public {
        uint256[4] memory ppm = [uint256(1), 20, 500, 10_000];
        uint256[4] memory fee = [uint256(3_000), 60_000, 1_500_000, 30_000_000];
        for (uint256 i; i < 4; ++i) {
            uint256 b = usd.balanceOf(feeTo);
            assertEq(swapAs(user, address(weth), 1e18, _p(ppm[i])), 3000e6 - fee[i]);
            assertEq(usd.balanceOf(feeTo) - b, fee[i]);
        }
        vm.expectRevert(abi.encodeWithSelector(UvRouter15.FeeOutOfRange.selector, 10_001));
        swapAs(user, address(weth), 1e18, _p(10_001));
    }

    /// Any fee above 0 takes at least one unit; an output of one unit then leaves nothing to deliver.
    function test_rounds_up_on_dust() public {
        uint256 b = usd.balanceOf(feeTo);
        assertEq(swapAs(user, address(weth), 1e12, _p(1)), 3000 - 1);
        assertEq(usd.balanceOf(feeTo) - b, 1);
        uint256 oneUnit = uint256(1e18) / 3000e6 + 1;
        vm.expectRevert(abi.encodeWithSelector(UvRouter15.TooLittleReceived.selector, 0, 1));
        swapAs(user, address(weth), oneUnit, _p(1));
        assertEq(swapAs(user, address(weth), oneUnit, _p(0)), 1);
    }

    function testFuzz_fee_any_rate(uint16 ppm, uint96 amount) public {
        uint256 f = bound(ppm, 0, 10_000);
        uint256 a = bound(amount, 1e12, 400e18);
        uint256 out = a * 3000e6 / 1e18;
        uint256 fb = usd.balanceOf(feeTo);
        uint256 got = swapAs(user, address(weth), a, _p(f));
        assertEq(usd.balanceOf(feeTo) - fb, _ceil(out, f));
        assertEq(got, out - _ceil(out, f));
        assertClean();
    }
}

/// A small minimum: 20 ppm = 0.2 bp.
contract FeeSmallMin15Test is Fee15Base {
    function _minFee() internal pure override returns (uint256) {
        return 20;
    }

    function test_small_minimum() public {
        assertEq(router.MIN_FEE_PPM(), 20);
        uint256[2] memory low = [uint256(0), 19];
        for (uint256 i; i < 2; ++i) {
            vm.expectRevert(abi.encodeWithSelector(UvRouter15.FeeOutOfRange.selector, low[i]));
            swapAs(user, address(weth), 1e18, _p(low[i]));
        }
        assertEq(swapAs(user, address(weth), 1e18, _p(20)), 3000e6 - 60_000);
    }
}
