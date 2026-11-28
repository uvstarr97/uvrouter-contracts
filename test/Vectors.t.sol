// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ISignatureTransfer} from "permit2/src/interfaces/ISignatureTransfer.sol";
import {UvRouter} from "../src/UvRouter.sol";
import {Local} from "./utils/Local.sol";

/// forge's EIP-712 cheatcode (newer than the pinned forge-std's Vm interface).
interface VmEip712 {
    function eip712HashTypedData(string calldata jsonData) external pure returns (bytes32 digest);
}

/// Rust vs Solidity on seven cases (review B's six and the CrossCheck
/// fixture): test/vectors/ is written by the off-chain Rust transaction
/// builder (not in this repo). For each case:
///  - the typed-data JSON the API hands the wallet, hashed by forge's own
///    EIP-712 implementation, equals
///  - the digest built here from UvRouter.witnessHash and the real Permit2
///    domain, which equals the Rust digest; and
///  - the `swapWithPermit2`, `swapNative` and `swapWithAllowance` calldata
///    hashes equal Rust's.
contract VectorsTest is Local {
    address constant CANONICAL_PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address constant FIXTURE_ROUTER = 0x00000000000000000000000000000000000cA11E;
    address constant OWNER = 0x1111111111111111111111111111111111111111;
    address constant USDT = 0x55d398326f99059fF775485246999027B3197955;
    address constant WBNB = 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c;
    address constant CAKE = 0x0E09FaBB73Bd3Ade0a17ECC321fD13a19e81cE82;
    address constant ETH = 0x2170Ed0880ac9A755fd29B2688956BD959F933F8;
    address constant BTCB = 0x7130d2A12B9BCbFAe4f2634d864A1Ee1Ce3Ead9c;
    uint256 constant CASES = 7;

    function _h(uint8 k, uint8 ven, uint24 fee, address t) internal pure returns (UvRouter.Hop memory) {
        return UvRouter.Hop({kind: k, venue: ven, fee: fee, tokenOut: t});
    }

    function _case(uint256 i)
        internal
        pure
        returns (ISignatureTransfer.PermitTransferFrom memory pm, UvRouter.SwapParams memory p)
    {
        p.recipient = 0x2222222222222222222222222222222222222222;
        pm.deadline = 1_800_000_000;
        if (i == 0) {
            pm.permitted = ISignatureTransfer.TokenPermissions(USDT, 1_000 ether);
            pm.nonce = 42;
            (p.tokenOut, p.minOut, p.feeBps) = (CAKE, 123_456_789, 5);
            p.hops = new UvRouter.Hop[](2);
            p.hops[0] = _h(1, 0, 100, WBNB);
            p.hops[1] = _h(0, 0, 0, CAKE);
        } else if (i == 1) {
            pm.permitted = ISignatureTransfer.TokenPermissions(USDT, 1e21);
            pm.nonce = 1;
            (p.tokenOut, p.minOut) = (CAKE, 7); // feeBps 0
            p.hops = new UvRouter.Hop[](1);
            p.hops[0] = _h(0, 0, 0, CAKE);
        } else if (i == 2) {
            pm.permitted = ISignatureTransfer.TokenPermissions(USDT, 5);
            pm.nonce = 2;
            (p.tokenOut, p.minOut, p.unwrapNative, p.feeBps) = (WBNB, 1, true, 15);
            p.hops = new UvRouter.Hop[](1);
            p.hops[0] = _h(0, 1, 0, WBNB);
        } else if (i == 3) {
            pm.permitted = ISignatureTransfer.TokenPermissions(CAKE, 99);
            pm.nonce = 3;
            (p.tokenOut, p.minOut, p.feeBps) = (WBNB, 2, 1);
            p.hops = new UvRouter.Hop[](1);
            p.hops[0] = _h(1, 0, 100, WBNB);
        } else if (i == 4) {
            pm.permitted = ISignatureTransfer.TokenPermissions(USDT, 1234);
            pm.nonce = 4;
            (p.tokenOut, p.minOut, p.unwrapNative, p.feeBps) = (WBNB, 3, true, 30);
            p.hops = new UvRouter.Hop[](1);
            p.hops[0] = _h(1, 1, 500, WBNB);
        } else if (i == 5) {
            pm.permitted = ISignatureTransfer.TokenPermissions(USDT, 777);
            pm.nonce = 5;
            (p.tokenOut, p.minOut, p.feeBps) = (BTCB, 4, 50);
            p.hops = new UvRouter.Hop[](4);
            p.hops[0] = _h(1, 1, 3000, WBNB);
            p.hops[1] = _h(0, 1, 0, ETH);
            p.hops[2] = _h(1, 0, 2500, CAKE);
            p.hops[3] = _h(0, 0, 0, BTCB);
        } else {
            pm.permitted = ISignatureTransfer.TokenPermissions(CAKE, type(uint256).max);
            pm.nonce = type(uint256).max;
            (p.tokenOut, p.minOut, p.feeBps) = (USDT, type(uint256).max, type(uint256).max);
            p.hops = new UvRouter.Hop[](2);
            p.hops[0] = _h(1, 255, type(uint24).max, ETH);
            p.hops[1] = _h(0, 255, 0, USDT);
        }
    }

    function test_rustVectors_typedDataDigestAndCalldata() public {
        vm.chainId(56);
        deployCodeTo("Permit2.sol:Permit2", CANONICAL_PERMIT2);
        string memory digests = vm.readFile("test/vectors/digests.json");
        bytes memory sig11 = new bytes(65);
        for (uint256 j; j < 65; ++j) {
            sig11[j] = 0x11;
        }
        for (uint256 i; i < CASES; ++i) {
            (ISignatureTransfer.PermitTransferFrom memory pm, UvRouter.SwapParams memory p) = _case(i);
            string memory at = string.concat(".cases[", vm.toString(i), "]");
            bytes32 tp = keccak256(abi.encode(TOKEN_PERMISSIONS_TYPEHASH, pm.permitted.token, pm.permitted.amount));
            bytes32 sh = keccak256(
                abi.encode(permitWitnessTypehash(router), tp, FIXTURE_ROUTER, pm.nonce, pm.deadline, router.witnessHash(p))
            );
            bytes32 digest =
                keccak256(abi.encodePacked("\x19\x01", ISignatureTransfer(CANONICAL_PERMIT2).DOMAIN_SEPARATOR(), sh));
            assertEq(digest, vm.parseJsonBytes32(digests, string.concat(at, ".digest")), "Rust digest");
            string memory td = vm.readFile(string.concat("test/vectors/typed-data-", vm.toString(i), ".json"));
            assertEq(VmEip712(address(vm)).eip712HashTypedData(td), digest, "wallet JSON hashes to the contract digest");
            assertEq(
                keccak256(abi.encodeCall(UvRouter.swapWithPermit2, (pm, OWNER, p, sig11))),
                vm.parseJsonBytes32(digests, string.concat(at, ".calldataHash")),
                "permit calldata"
            );
            assertEq(
                keccak256(abi.encodeCall(UvRouter.swapNative, (p, 1_800_000_000))),
                vm.parseJsonBytes32(digests, string.concat(at, ".nativeHash")),
                "native calldata"
            );
            assertEq(
                keccak256(
                    abi.encodeCall(
                        UvRouter.swapWithAllowance, (pm.permitted.token, pm.permitted.amount, p, 1_800_000_000)
                    )
                ),
                vm.parseJsonBytes32(digests, string.concat(at, ".allowanceHash")),
                "swapWithAllowance calldata"
            );
        }
    }
}
