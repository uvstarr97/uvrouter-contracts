// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {UvRouter14} from "../../src/v14/UvRouter14.sol";
import {UvExecutor14} from "../../src/v14/UvExecutor14.sol";
import {Config14} from "../../script/v14/Deploy14.s.sol";
import {Route14} from "./utils/Route14.sol";

interface IERC20D {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
}

/// The deployed Base UvRouter14 and UvExecutor14, on a Base fork.
///   BASE_RPC=https://mainnet.base.org forge test --match-contract ForkDeployedBase14 -vv
/// BASE14_DEPLOYED_BLOCK picks the fork block (0: the head).
contract ForkDeployedBase14Test is Test {
    UvRouter14 constant ROUTER = UvRouter14(payable(0xD955857b142066118F8cFad7d4e6D9669b80570B));
    address constant EXECUTOR = 0xa548F2B92Ee28ffBdA0cEc63322611Ea79927684;
    address constant OWNER = 0x12Ca91ba0943945843A2773A8a34cc9cCd6d7f4e;
    bytes32 constant ROUTER_CODEHASH = 0x948f984dfe6a3326cdb58cda6bb81729bb33032b4f9b298d305c910c83c8e246;
    bytes32 constant EXECUTOR_CODEHASH = 0xe890fa4a25989a3741d3fbf795433da56f338886ea77ae75564526b78f55cc15;
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant WETH = 0x4200000000000000000000000000000000000006;
    address constant UNI_V3 = 0xd0b53D9277642d899DF5C87A3966A349A798F224; // USDC/WETH 0.05%

    address user = makeAddr("user");

    function setUp() public {
        string memory url = vm.envOr("BASE_RPC", string(""));
        if (bytes(url).length == 0) {
            vm.skip(true);
            return;
        }
        uint256 blk = vm.envOr("BASE14_DEPLOYED_BLOCK", uint256(72_618_000));
        if (blk == 0) vm.createSelectFork(url);
        else vm.createSelectFork(url, blk);
    }

    function test_deployed_values_and_code() public {
        assertEq(address(ROUTER.EXECUTOR()), EXECUTOR);
        assertEq(address(ROUTER).codehash, ROUTER_CODEHASH);
        assertEq(EXECUTOR.codehash, EXECUTOR_CODEHASH);
        Config14.check(ROUTER, ROUTER.feeRecipient(), ROUTER.owner());
        if (block.number == 72_618_000) {
            assertEq(ROUTER.owner(), OWNER);
            assertEq(ROUTER.feeRecipient(), OWNER);
        }
        Config14.checkCode(ROUTER);
    }

    function test_deployed_swap_pays_fee_and_leaves_nothing() public {
        if (ROUTER.paused()) return vm.skip(true);
        address feeTo = ROUTER.feeRecipient();
        uint256 feeBps = ROUTER.MIN_FEE_BPS();
        deal(WETH, user, 1e18);
        vm.startPrank(user);
        IERC20D(WETH).approve(address(ROUTER), 1e18);
        UvRouter14.SwapParams memory p = UvRouter14.SwapParams(
            USDC, 1, user, false, feeBps, Route14.one(Route14.v3(UNI_V3, WETH, USDC, 10_000, address(ROUTER))), bytes32(0)
        );
        uint256 feeBefore = IERC20D(USDC).balanceOf(feeTo);
        uint256 got = ROUTER.swapWithAllowance(WETH, 1e18, p, block.timestamp);
        vm.stopPrank();
        uint256 fee = IERC20D(USDC).balanceOf(feeTo) - feeBefore;
        assertEq(IERC20D(USDC).balanceOf(user), got);
        assertEq(fee, ((got + fee) * feeBps + 9_999) / 10_000);
        assertGt(got, 0);
        assertEq(IERC20D(USDC).balanceOf(address(ROUTER)), 0);
        assertEq(IERC20D(USDC).balanceOf(EXECUTOR), 0);
        assertEq(IERC20D(WETH).balanceOf(address(ROUTER)), 0);
        assertEq(IERC20D(WETH).balanceOf(EXECUTOR), 0);
    }
}
