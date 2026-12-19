// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {UvRouter} from "../src/UvRouter.sol";
import {UvPriceFloorEnforcer} from "../src/UvPriceFloorEnforcer.sol";
import {UvSpendCapEnforcer} from "../src/UvSpendCapEnforcer.sol";

/// @notice UvRouter and UvPriceFloorEnforcer constructor arguments for Base
///         (chain 8453). Every address, init-code hash and decimals value was
///         read from Base on 2026-11-27; each venue is proven by a real swap in
///         test/ForkBase.t.sol.
library BaseConfig {
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address internal constant WETH = 0x4200000000000000000000000000000000000006;
    address internal constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913; // 6 decimals
    address internal constant CBBTC = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf; // 8 decimals
    address internal constant USDBC = 0xd9aAEc86B65D86f6A7B5B1b0c42FFA531710b6CA; // 6 decimals
    address internal constant DAI = 0x50c5725949A6F0c72E6C4a641F24049A917DB0Cb; // 18 decimals

    uint256 internal constant MAX_FEE_BPS = 50;
    /// @notice Same Ledger EOA as BscConfig.FEE_RECIPIENT.
    address internal constant FEE_RECIPIENT = 0x2C3CB874A04deAdbb312430c53d3be0e94d4D252;

    /// @notice Chainlink on Base (description, decimals 8; heartbeat seen on chain).
    address internal constant ETH_USD = 0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70; // 1200 s
    address internal constant USDC_USD = 0x7e860098F58bBFC8648a4311b374B1D669a2bc6B; // 86400 s
    address internal constant CBBTC_USD = 0x07DA0E54543a844a80ABE69c8A12F22B3aA59f9D; // 1200 s
    /// @notice Chainlink L2 sequencer uptime feed; answer 0 = up.
    address internal constant SEQUENCER_UPTIME = 0xBCF85224fc0756B9Fa45aA7892530B47e10b6433;
    uint256 internal constant SEQUENCER_GRACE = 3600;

    function v2Venues() internal pure returns (UvRouter.V2Venue[] memory v) {
        v = new UvRouter.V2Venue[](2);
        // 0: Uniswap V2 (router 0x4752ba5D... factory()), 0.3%.
        v[0] = UvRouter.V2Venue({
            factory: 0x8909Dc15e40173Ff4699343b6eB8132c65e18eC6,
            initCodeHash: 0x96e8ac4277198ff8b6f785478aa9a39f403cb768dd02cbee326c3e7da348845f,
            feeBps: 30
        });
        // 1: SushiSwap V2 (router 0x6BDED42c... factory()), 0.3%.
        v[1] = UvRouter.V2Venue({
            factory: 0x71524B4f93c58fcbF659783284E38825f0622859,
            initCodeHash: 0xe18a34eb0e04b04f7a0ac29a6e80748dca96319b42c54d679cb821dca90c6303,
            feeBps: 30
        });
    }

    /// @notice Same order as BscConfig: PancakeSwap V3 first, then Uniswap V3.
    function v3Venues() internal pure returns (UvRouter.V3Venue[] memory v) {
        v = new UvRouter.V3Venue[](2);
        // 0: PancakeSwap V3 PoolDeployer (factory 0x0BFbCF9f... poolDeployer()).
        v[0] = UvRouter.V3Venue({
            deployer: 0x41ff9AA7e16B8B1a8a8dc4f0eFacd93D02d071c9,
            initCodeHash: 0x6ce8eb472fa82df5469c6ab6d485f17c3ad13c8cd7af59b3d4a8026c5ce0f7e2
        });
        // 1: Uniswap V3 factory.
        v[1] = UvRouter.V3Venue({
            deployer: 0x33128a8fC17869897dcE68Ed026d694621f6FDfD,
            initCodeHash: 0xe34f199b19b2b4f47f68442619d555527d244f78a3297ea89325f843f87b8b54
        });
    }

    function aeroVenues() internal pure returns (UvRouter.AeroVenue[] memory v) {
        v = new UvRouter.AeroVenue[](1);
        // 0: Aerodrome PoolFactory; clone of implementation() 0xA4e46b4f...D6d7.
        v[0] = UvRouter.AeroVenue({
            factory: 0x420DD381b31aEf6683db6B902084cB0FFECe40Da,
            initCodeHash: 0x6f178972b07752b522a4da1c5b71af6524e8b0bd6027ccb29e5312b0e5bcdc3c
        });
    }

    /// @notice Slipstream CL factories; each hash is that of a clone of its poolImplementation().
    function clVenues() internal pure returns (UvRouter.V3Venue[] memory v) {
        v = new UvRouter.V3Venue[](3);
        // 0: Aerodrome Slipstream, implementation 0xeC8E5342...5831.
        v[0] = UvRouter.V3Venue({
            deployer: 0x5e7BB104d84c7CB9B682AaC2F3d509f5F406809A,
            initCodeHash: 0xffb9af9ea6d9e39da47392ecc7055277b9915b8bfc9f83f105821b7791a6ae30
        });
        // 1: Aerodrome Slipstream 2 (dynamic fee module), implementation 0xc7708985...b665.
        v[1] = UvRouter.V3Venue({
            deployer: 0xf8f2eB4940CFE7d13603DDDD87f123820Fc061Ef,
            initCodeHash: 0x280c936e3b6ea93b298f009706b8938823a03421b225ef9f81250beba561f05c
        });
        // 2: Aerodrome Slipstream 3 (custom fee module), implementation 0x942e97a4...5A16.
        v[2] = UvRouter.V3Venue({
            deployer: 0xaDe65c38CD4849aDBA595a4323a8C7DdfE89716a,
            initCodeHash: 0xe524afc4d53c767ee9df4e3b4e1937f621368ef156aeffac97f1518b2b556f9d
        });
    }

    /// @notice Per-swap input caps, about $10k each at ETH $1,670 and BTC $60,000 (2026-11-27).
    function caps() internal pure returns (address[] memory tokens, uint256[] memory amounts) {
        tokens = new address[](5);
        amounts = new uint256[](5);
        (tokens[0], amounts[0]) = (WETH, 6 ether);
        (tokens[1], amounts[1]) = (USDC, 10_000e6);
        (tokens[2], amounts[2]) = (CBBTC, 0.16e8);
        (tokens[3], amounts[3]) = (USDBC, 10_000e6);
        (tokens[4], amounts[4]) = (DAI, 10_000 ether);
    }

    uint256 internal constant OTHER_TOKEN_CAP = 0;

    string internal constant VERSION = "1.2.0";

    function deploy(address feeRecipient) internal returns (UvRouter) {
        (address[] memory t, uint256[] memory c) = caps();
        return new UvRouter(
            PERMIT2,
            WETH,
            MAX_FEE_BPS,
            feeRecipient,
            v2Venues(),
            v3Venues(),
            t,
            c,
            OTHER_TOKEN_CAP,
            aeroVenues(),
            clVenues()
        );
    }

    /// @notice The floor-eligible tokens with their own USD feed and maxAge = heartbeat + 1800 s.
    ///         DAI (about $5k of Base liquidity) and USDbC (no own feed) are left out.
    function floorTokens() internal pure returns (UvPriceFloorEnforcer.TokenFeed[] memory l) {
        l = new UvPriceFloorEnforcer.TokenFeed[](3);
        l[0] = UvPriceFloorEnforcer.TokenFeed(WETH, ETH_USD, 1200 + 1800);
        l[1] = UvPriceFloorEnforcer.TokenFeed(USDC, USDC_USD, 86_400 + 1800);
        l[2] = UvPriceFloorEnforcer.TokenFeed(CBBTC, CBBTC_USD, 1200 + 1800);
    }

    function deployEnforcer() internal returns (UvPriceFloorEnforcer) {
        return new UvPriceFloorEnforcer(SEQUENCER_UPTIME, SEQUENCER_GRACE);
    }

    function checkEnforcer(UvPriceFloorEnforcer e) internal view {
        require(e.SEQUENCER_FEED() == SEQUENCER_UPTIME && e.GRACE_PERIOD() == SEQUENCER_GRACE, "enforcer");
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
        require(keccak256(bytes(r.VERSION())) == keccak256(bytes(VERSION)), "version");
        require(address(r.PERMIT2()) == PERMIT2 && address(r.WNATIVE()) == WETH, "permit2/wnative");
        require(r.MAX_FEE_BPS() == MAX_FEE_BPS && r.FEE_RECIPIENT() == feeRecipient, "fee");
        require(MAX_FEE_BPS <= r.FEE_BPS_CEILING(), "fee ceiling");
        require(r.WITNESS_TYPEHASH() == keccak256(bytes(r.WITNESS_TYPE())), "witness");
        require(r.OTHER_TOKEN_CAP() == OTHER_TOKEN_CAP, "other cap");
        UvRouter.V2Venue[] memory v2 = v2Venues();
        UvRouter.V3Venue[] memory v3 = v3Venues();
        UvRouter.AeroVenue[] memory ae = aeroVenues();
        UvRouter.V3Venue[] memory cl = clVenues();
        (uint256 n2, uint256 n3) = r.venueCounts();
        (uint256 na, uint256 nc) = r.aeroClVenueCounts();
        require(n2 == v2.length && n3 == v3.length && na == ae.length && nc == cl.length, "venue counts");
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
        for (uint256 i; i < na; ++i) {
            UvRouter.AeroVenue memory v = r.aeroVenue(i);
            require(v.factory == ae[i].factory && v.initCodeHash == ae[i].initCodeHash, "aero");
        }
        for (uint256 i; i < nc; ++i) {
            UvRouter.V3Venue memory v = r.clVenue(i);
            require(v.deployer == cl[i].deployer && v.initCodeHash == cl[i].initCodeHash, "cl");
        }
        (address[] memory t, uint256[] memory c) = caps();
        for (uint256 i; i < t.length; ++i) {
            require(r.inputCap(t[i]) == c[i], "cap");
        }
    }
}
