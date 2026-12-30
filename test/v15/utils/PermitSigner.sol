// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {ISignatureTransfer} from "permit2/src/interfaces/ISignatureTransfer.sol";
import {UvRouter15} from "../../../src/v15/UvRouter15.sol";

/// The Permit2 signature of a swap.
abstract contract PermitSigner is Test {
    function _sign(UvRouter15 router, uint256 key, ISignatureTransfer.PermitTransferFrom memory permit, bytes32 witness)
        internal
        view
        returns (bytes memory)
    {
        bytes32 th = keccak256(
            abi.encodePacked(
                "PermitWitnessTransferFrom(TokenPermissions permitted,address spender,uint256 nonce,uint256 deadline,",
                router.WITNESS_TYPE_STRING()
            )
        );
        bytes32 tp = keccak256(
            abi.encode(
                keccak256("TokenPermissions(address token,uint256 amount)"),
                permit.permitted.token,
                permit.permitted.amount
            )
        );
        bytes32 sh = keccak256(abi.encode(th, tp, address(router), permit.nonce, permit.deadline, witness));
        bytes32 ds = ISignatureTransfer(address(router.PERMIT2())).DOMAIN_SEPARATOR();
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, keccak256(abi.encodePacked("\x19\x01", ds, sh)));
        return abi.encodePacked(r, s, v);
    }
}
