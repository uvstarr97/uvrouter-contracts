// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {UvRouter} from "../src/UvRouter.sol";
import {UvSpendCapEnforcer} from "../src/UvSpendCapEnforcer.sol";

/// @notice UvRouter constructor arguments for BSC (chain 56).
library BscConfig {
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address internal constant WBNB = 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c;
    address internal constant USDT = 0x55d398326f99059fF775485246999027B3197955;
    address internal constant USDC = 0x8AC76a51cc950d9822D68b83fE1Ad97B32Cd580d;
    address internal constant BUSD = 0xe9e7CEA3DedcA5984780Bafc599bD69ADd087D56;
    address internal constant ETH = 0x2170Ed0880ac9A755fd29B2688956BD959F933F8;
    address internal constant BTCB = 0x7130d2A12B9BCbFAe4f2634d864A1Ee1Ce3Ead9c;
    address internal constant CAKE = 0x0E09FaBB73Bd3Ade0a17ECC321fD13a19e81cE82;

    /// @notice Highest per-swap fee in bps, at most UvRouter.FEE_BPS_CEILING.
    uint256 internal constant MAX_FEE_BPS = 50;
    /// @notice Fee recipient, a Ledger EOA. Immutable after deploy, so a constant, not an env var.
    address internal constant FEE_RECIPIENT = 0x2C3CB874A04deAdbb312430c53d3be0e94d4D252;

    /// @notice V2 venues by index. feeBps is the pair's own swap fee.
    function v2Venues() internal pure returns (UvRouter.V2Venue[] memory v) {
        v = new UvRouter.V2Venue[](2);
        // 0: PancakeSwap V2, factory 0xcA143Ce3..., 0.25%.
        v[0] = UvRouter.V2Venue({
            factory: 0xcA143Ce32Fe78f1f7019d7d551a6402fC5350c73,
            initCodeHash: 0x00fb7f630766e6a796048ea87d01acd3068e8ff67d078148a3fa3f4a84f69bd5,
            feeBps: 25
        });
        // 1: Uniswap V2 on BSC, factory 0x8909Dc15..., 0.3%.
        v[1] = UvRouter.V2Venue({
            factory: 0x8909Dc15e40173Ff4699343b6eB8132c65e18eC6,
            initCodeHash: 0x96e8ac4277198ff8b6f785478aa9a39f403cb768dd02cbee326c3e7da348845f,
            feeBps: 30
        });
    }

    /// @notice V3 venues by index (the CREATE2 deployer of their pools).
    function v3Venues() internal pure returns (UvRouter.V3Venue[] memory v) {
        v = new UvRouter.V3Venue[](2);
        // 0: PancakeSwap V3. Pools come from its PoolDeployer, not the
        //    factory (0x0BFbCF9fa4f9C56B0F40a671Ad40E0805A091865).
        v[0] = UvRouter.V3Venue({
            deployer: 0x41ff9AA7e16B8B1a8a8dc4f0eFacd93D02d071c9,
            initCodeHash: 0x6ce8eb472fa82df5469c6ab6d485f17c3ad13c8cd7af59b3d4a8026c5ce0f7e2
        });
        // 1: Uniswap V3 on BSC. The factory deploys its pools.
        v[1] = UvRouter.V3Venue({
            deployer: 0xdB1d10011AD0Ff90774D0C6Bb92e5C5c8b4461F7,
            initCodeHash: 0xe34f199b19b2b4f47f68442619d555527d244f78a3297ea89325f843f87b8b54
        });
    }

    /// @notice Per-swap input caps, about $10k each. Other input tokens are refused.
    function caps() internal pure returns (address[] memory tokens, uint256[] memory amounts) {
        tokens = new address[](7);
        amounts = new uint256[](7);
        (tokens[0], amounts[0]) = (WBNB, 15 ether); // 18 decimals
        (tokens[1], amounts[1]) = (USDT, 10_000 ether); // BSC USDT has 18 decimals
        (tokens[2], amounts[2]) = (USDC, 10_000 ether); // BSC USDC has 18 decimals
        (tokens[3], amounts[3]) = (BUSD, 10_000 ether);
        (tokens[4], amounts[4]) = (ETH, 3 ether);
        (tokens[5], amounts[5]) = (BTCB, 0.1 ether);
        (tokens[6], amounts[6]) = (CAKE, 4_000 ether);
    }

    uint256 internal constant OTHER_TOKEN_CAP = 0;

    string internal constant VERSION = "1.2.0";
    /// @notice The v1.0 deployment. It keeps working.
    address internal constant V1_0 = 0xa46da08C0B5D542cED512e5F9f2561F8eBb36f58;

    function deploy(address feeRecipient) internal returns (UvRouter) {
        (address[] memory t, uint256[] memory c) = caps();
        return new UvRouter(
            PERMIT2,
            WBNB,
            MAX_FEE_BPS,
            feeRecipient,
            v2Venues(),
            v3Venues(),
            t,
            c,
            OTHER_TOKEN_CAP,
            new UvRouter.AeroVenue[](0),
            new UvRouter.V3Venue[](0)
        );
    }

    function deploySpendCap() internal returns (UvSpendCapEnforcer) {
        return new UvSpendCapEnforcer();
    }

    /// @notice It has no constructor arguments or immutables, so its code must equal this build's exactly.
    function checkSpendCap(UvSpendCapEnforcer e) internal view {
        require(keccak256(address(e).code) == keccak256(type(UvSpendCapEnforcer).runtimeCode), "spend cap code");
    }

    /// @notice Reverts unless `r` is VERSION with this file's immutables, venues and caps.
    function check(UvRouter r, address feeRecipient) internal view {
        require(keccak256(bytes(version(r))) == keccak256(bytes(VERSION)), "version");
        checkConfig(r, feeRecipient);
        (uint256 aero, uint256 cl) = r.aeroClVenueCounts();
        require(aero == 0 && cl == 0, "no Aerodrome/Slipstream on BSC");
    }

    /// @notice The contract's VERSION, or "1.0.0" when it has no getter.
    function version(UvRouter r) internal view returns (string memory) {
        (bool ok, bytes memory ret) = address(r).staticcall(abi.encodeWithSignature("VERSION()"));
        return ok && ret.length >= 64 ? abi.decode(ret, (string)) : "1.0.0";
    }

    /// @notice Every immutable, V2/V3 venue and cap, for any version.
    function checkConfig(UvRouter r, address feeRecipient) internal view {
        require(address(r.PERMIT2()) == PERMIT2 && address(r.WNATIVE()) == WBNB, "permit2/wnative");
        require(r.MAX_FEE_BPS() == MAX_FEE_BPS && r.FEE_RECIPIENT() == feeRecipient, "fee");
        require(MAX_FEE_BPS <= r.FEE_BPS_CEILING(), "fee ceiling");
        require(r.WITNESS_TYPEHASH() == keccak256(bytes(r.WITNESS_TYPE())), "witness");
        require(r.OTHER_TOKEN_CAP() == OTHER_TOKEN_CAP, "other cap");
        UvRouter.V2Venue[] memory v2 = v2Venues();
        UvRouter.V3Venue[] memory v3 = v3Venues();
        (uint256 n2, uint256 n3) = r.venueCounts();
        require(n2 == v2.length && n3 == v3.length, "venue counts");
        for (uint256 i; i < n2; ++i) {
            UvRouter.V2Venue memory v = r.v2Venue(i);
            require(
                v.factory == v2[i].factory && v.initCodeHash == v2[i].initCodeHash && v.feeBps == v2[i].feeBps, "v2"
            );
        }
        for (uint256 i; i < n3; ++i) {
            UvRouter.V3Venue memory v = r.v3Venue(i);
            require(v.deployer == v3[i].deployer && v.initCodeHash == v3[i].initCodeHash, "v3");
        }
        (address[] memory t, uint256[] memory c) = caps();
        for (uint256 i; i < t.length; ++i) {
            require(r.inputCap(t[i]) == c[i], "cap");
        }
    }
}
