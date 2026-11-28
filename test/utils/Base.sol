// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {ISignatureTransfer} from "permit2/src/interfaces/ISignatureTransfer.sol";
import {UvRouter} from "../../src/UvRouter.sol";

/// Permit2 signing helpers shared by the unit, fork and invariant tests.
abstract contract PermitSigner is Test {
    /// The per-swap fee the helpers below sign (the API's default today).
    uint256 internal constant FEE_BPS = 5;
    /// The deployments' MAX_FEE_BPS (BscConfig.MAX_FEE_BPS).
    uint256 internal constant MAX_FEE = 50;
    bytes32 internal constant TOKEN_PERMISSIONS_TYPEHASH = keccak256("TokenPermissions(address token,uint256 amount)");

    function permitWitnessTypehash(UvRouter r) internal view returns (bytes32) {
        return keccak256(
            abi.encodePacked(
                "PermitWitnessTransferFrom(TokenPermissions permitted,address spender,uint256 nonce,uint256 deadline,",
                r.WITNESS_TYPE_STRING()
            )
        );
    }

    function permitDigest(
        UvRouter r,
        ISignatureTransfer.PermitTransferFrom memory permit,
        UvRouter.SwapParams memory p
    ) internal view returns (bytes32) {
        bytes32 tokenPermissions =
            keccak256(abi.encode(TOKEN_PERMISSIONS_TYPEHASH, permit.permitted.token, permit.permitted.amount));
        bytes32 structHash = keccak256(
            abi.encode(
                permitWitnessTypehash(r), tokenPermissions, address(r), permit.nonce, permit.deadline, r.witnessHash(p)
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", r.PERMIT2().DOMAIN_SEPARATOR(), structHash));
    }

    function sign(
        uint256 key,
        UvRouter r,
        ISignatureTransfer.PermitTransferFrom memory permit,
        UvRouter.SwapParams memory p
    ) internal view returns (bytes memory) {
        (uint8 v, bytes32 rr, bytes32 s) = vm.sign(key, permitDigest(r, permit, p));
        return abi.encodePacked(rr, s, v);
    }

    function permitFor(address token, uint256 amount, uint256 nonce)
        internal
        view
        returns (ISignatureTransfer.PermitTransferFrom memory)
    {
        return ISignatureTransfer.PermitTransferFrom({
            permitted: ISignatureTransfer.TokenPermissions({token: token, amount: amount}),
            nonce: nonce,
            deadline: block.timestamp + 600
        });
    }

    function noAero() internal pure returns (UvRouter.AeroVenue[] memory) {
        return new UvRouter.AeroVenue[](0);
    }

    function noCl() internal pure returns (UvRouter.V3Venue[] memory) {
        return new UvRouter.V3Venue[](0);
    }

    function hop(uint8 kind, uint8 venue, uint24 fee, address tokenOut) internal pure returns (UvRouter.Hop memory) {
        return UvRouter.Hop({kind: kind, venue: venue, fee: fee, tokenOut: tokenOut});
    }

    function params1(UvRouter.Hop memory h, uint256 minOut, address recipient)
        internal
        pure
        returns (UvRouter.SwapParams memory p)
    {
        p.hops = new UvRouter.Hop[](1);
        p.hops[0] = h;
        p.tokenOut = h.tokenOut;
        p.minOut = minOut;
        p.recipient = recipient;
        p.feeBps = FEE_BPS;
    }

    function params2(UvRouter.Hop memory h0, UvRouter.Hop memory h1, uint256 minOut, address recipient)
        internal
        pure
        returns (UvRouter.SwapParams memory p)
    {
        p.hops = new UvRouter.Hop[](2);
        p.hops[0] = h0;
        p.hops[1] = h1;
        p.tokenOut = h1.tokenOut;
        p.minOut = minOut;
        p.recipient = recipient;
        p.feeBps = FEE_BPS;
    }
}
