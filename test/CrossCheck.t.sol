// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ISignatureTransfer} from "permit2/src/interfaces/ISignatureTransfer.sol";
import {UvRouter} from "../src/UvRouter.sol";
import {Local} from "./utils/Local.sol";

/// An off-chain Rust transaction builder (not in this repo) and Solidity agree on the Permit2 digest and the calldata for one fixture.
/// The constants below are asserted by BOTH test suites.
contract CrossCheckTest is Local {
    bytes32 constant DIGEST = 0x080cc5e7e119155b62a940bb7a6a3abf1175dfe5b6efdcdfed4eff868e21d16e;
    bytes32 constant CALLDATA_HASH = 0x769fd8efd27490b9ddc359ac1b585337806c24ab4de8b38ca74ece1343401576;
    /// keccak256 of `swapWithAllowance(USDT, 1000e18, p, 1_800_000_000)` (v1.1).
    bytes32 constant ALLOWANCE_HASH = 0x37931603435d8fb8c4341674a6c549aff567fff408b9f99df72b65dbf8a675b3;

    address constant CANONICAL_PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address constant FIXTURE_ROUTER = 0x00000000000000000000000000000000000cA11E;
    address constant USDT = 0x55d398326f99059fF775485246999027B3197955;
    address constant WBNB = 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c;
    address constant CAKE = 0x0E09FaBB73Bd3Ade0a17ECC321fD13a19e81cE82;

    function _fixture()
        internal
        pure
        returns (ISignatureTransfer.PermitTransferFrom memory permit, address owner, UvRouter.SwapParams memory p)
    {
        permit = ISignatureTransfer.PermitTransferFrom({
            permitted: ISignatureTransfer.TokenPermissions({token: USDT, amount: 1_000 ether}),
            nonce: 42,
            deadline: 1_800_000_000
        });
        owner = 0x1111111111111111111111111111111111111111;
        p.tokenOut = CAKE;
        p.minOut = 123_456_789;
        p.recipient = 0x2222222222222222222222222222222222222222;
        p.feeBps = 5;
        p.hops = new UvRouter.Hop[](2);
        p.hops[0] = UvRouter.Hop({kind: 1, venue: 0, fee: 100, tokenOut: WBNB});
        p.hops[1] = UvRouter.Hop({kind: 0, venue: 0, fee: 0, tokenOut: CAKE});
    }

    function test_crossCheck_digestAndCalldata() public {
        vm.chainId(56);
        deployCodeTo("Permit2.sol:Permit2", CANONICAL_PERMIT2);
        (ISignatureTransfer.PermitTransferFrom memory permit, address owner, UvRouter.SwapParams memory p) = _fixture();
        bytes32 tokenPermissions =
            keccak256(abi.encode(TOKEN_PERMISSIONS_TYPEHASH, permit.permitted.token, permit.permitted.amount));
        bytes32 structHash = keccak256(
            abi.encode(
                permitWitnessTypehash(router),
                tokenPermissions,
                FIXTURE_ROUTER,
                permit.nonce,
                permit.deadline,
                router.witnessHash(p)
            )
        );
        bytes32 digest = keccak256(
            abi.encodePacked("\x19\x01", ISignatureTransfer(CANONICAL_PERMIT2).DOMAIN_SEPARATOR(), structHash)
        );
        assertEq(digest, DIGEST, "digest");

        bytes memory sig = new bytes(65);
        for (uint256 i; i < 65; ++i) {
            sig[i] = 0x11;
        }
        bytes32 h = keccak256(abi.encodeCall(UvRouter.swapWithPermit2, (permit, owner, p, sig)));
        assertEq(h, CALLDATA_HASH, "calldata");
        h = keccak256(
            abi.encodeCall(
                UvRouter.swapWithAllowance, (permit.permitted.token, permit.permitted.amount, p, permit.deadline)
            )
        );
        assertEq(h, ALLOWANCE_HASH, "swapWithAllowance calldata");
    }
}
