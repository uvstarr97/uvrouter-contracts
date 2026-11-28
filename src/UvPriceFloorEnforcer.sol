// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {UvRouter} from "./UvRouter.sol";

/// @title UvPriceFloorEnforcer
/// @notice MetaMask Delegation Framework v1.3.0 caveat enforcer. The execution must be one
///         UvRouter.swapWithAllowance call to a listed recipient whose minOut is worth at least
///         (1 - toleranceBps) of amountIn at Chainlink prices.
/// @dev UvRouter checks minOut on the recipient's balance after its fee and token taxes, so the
///      floor applies to what is actually received. Terms: abi.encode(Terms); every feed quotes
///      in one common unit (USD), each token listed once, tokenIn and tokenOut both listed.
contract UvPriceFloorEnforcer {
    struct TokenFeed {
        address token;
        address feed;
        /// Oldest acceptable updatedAt, in seconds before now (feed heartbeat plus a margin).
        uint32 maxAge;
    }

    struct Terms {
        address router;
        uint16 toleranceBps;
        TokenFeed[] tokens;
        address[] recipients;
    }

    /// @notice Chainlink L2 sequencer uptime feed; address(0) on chains without one.
    address public immutable SEQUENCER_FEED;
    /// @notice Seconds after the sequencer comes back during which prices are refused.
    uint256 public immutable GRACE_PERIOD;
    /// @notice Highest token decimals plus feed decimals accepted.
    uint256 public constant MAX_DECIMALS = 54;
    uint256 public constant MAX_TOLERANCE_BPS = 500;
    uint256 public constant MAX_AGE = 2 days;

    error BadMode();
    error BadExecution();
    error BadTerms();
    error TokenNotListed(address token);
    error BadPrice(address feed);
    error StalePrice(address feed, uint256 updatedAt);
    error SequencerDown();
    error BelowFloor(uint256 minOut, uint256 amountIn);
    error BadRecipient(address recipient);

    constructor(address sequencerFeed, uint256 gracePeriod) {
        SEQUENCER_FEED = sequencerFeed;
        GRACE_PERIOD = gracePeriod;
    }

    function beforeAllHook(bytes calldata, bytes calldata, bytes32, bytes calldata, bytes32, address, address)
        external
        pure
    {}

    /// @param mode ERC-7579 mode: single call, default (reverting) exec type only.
    /// @param execution abi.encodePacked(target, value, callData), DF's single-call encoding.
    function beforeHook(
        bytes calldata terms,
        bytes calldata,
        bytes32 mode,
        bytes calldata execution,
        bytes32,
        address,
        address
    ) external view {
        if (mode[0] != 0x00 || mode[1] != 0x00) revert BadMode();
        Terms memory t = _decode(terms);

        if (execution.length < 56) revert BadExecution();
        address target = address(bytes20(execution[:20]));
        uint256 value = uint256(bytes32(execution[20:52]));
        if (target != t.router || value != 0 || bytes4(execution[52:56]) != UvRouter.swapWithAllowance.selector) {
            revert BadExecution();
        }
        (address tokenIn, uint256 amountIn, UvRouter.SwapParams memory p,) =
            abi.decode(execution[56:], (address, uint256, UvRouter.SwapParams, uint256));
        _checkRecipient(t.recipients, p.recipient);

        (uint256 outValue, uint256 inValue) = _values(t, tokenIn, p.tokenOut);
        // Overflow reverts, which refuses the swap.
        if (p.minOut * outValue * 10_000 < amountIn * inValue * (10_000 - t.toleranceBps)) {
            revert BelowFloor(p.minOut, amountIn);
        }
    }

    function afterHook(bytes calldata, bytes calldata, bytes32, bytes calldata, bytes32, address, address)
        external
        pure
    {}

    function afterAllHook(bytes calldata, bytes calldata, bytes32, bytes calldata, bytes32, address, address)
        external
        pure
    {}

    /// @notice The floor `beforeHook` enforces for selling `amountIn` of `tokenIn` for `tokenOut`, rounded up.
    function floor(bytes calldata terms, address tokenIn, address tokenOut, uint256 amountIn)
        external
        view
        returns (uint256)
    {
        Terms memory t = _decode(terms);
        (uint256 outValue, uint256 inValue) = _values(t, tokenIn, tokenOut);
        uint256 num = amountIn * inValue * (10_000 - t.toleranceBps);
        uint256 den = outValue * 10_000;
        return (num + den - 1) / den;
    }

    function _decode(bytes calldata terms) private pure returns (Terms memory t) {
        t = abi.decode(terms, (Terms));
        if (t.router == address(0) || t.toleranceBps > MAX_TOLERANCE_BPS || t.recipients.length == 0) {
            revert BadTerms();
        }
        TokenFeed[] memory l = t.tokens;
        for (uint256 i; i < l.length; ++i) {
            if (l[i].maxAge > MAX_AGE) revert BadTerms();
            for (uint256 j; j < i; ++j) {
                if (l[j].token == l[i].token) revert BadTerms();
            }
        }
    }

    function _checkRecipient(address[] memory list, address recipient) private pure {
        for (uint256 i; i < list.length; ++i) {
            if (list[i] == recipient) return;
        }
        revert BadRecipient(recipient);
    }

    /// @dev Prices of one base unit of each token, in a common unit: the answer
    ///      times 10 ** (the other side's token + feed decimals minus this side's, when positive).
    function _values(Terms memory t, address tokenIn, address tokenOut)
        private
        view
        returns (uint256 outValue, uint256 inValue)
    {
        _checkSequencer();
        (uint256 pIn, uint256 dIn) = _price(t.tokens, tokenIn);
        (uint256 pOut, uint256 dOut) = _price(t.tokens, tokenOut);
        (outValue, inValue) = dIn >= dOut ? (pOut * 10 ** (dIn - dOut), pIn) : (pOut, pIn * 10 ** (dOut - dIn));
    }

    /// @return price The feed's answer.
    /// @return decimals Token decimals plus feed decimals.
    function _price(TokenFeed[] memory list, address token) private view returns (uint256 price, uint256 decimals) {
        for (uint256 i; i < list.length; ++i) {
            if (list[i].token != token) continue;
            address feed = list[i].feed;
            (, int256 answer,, uint256 updatedAt,) = IAggregatorV3(feed).latestRoundData();
            if (answer <= 0) revert BadPrice(feed);
            // forge-lint: disable-next-line(block-timestamp)
            if (updatedAt == 0 || updatedAt > block.timestamp || block.timestamp - updatedAt > list[i].maxAge) {
                revert StalePrice(feed, updatedAt);
            }
            decimals = uint256(IERC20Decimals(token).decimals()) + IAggregatorV3(feed).decimals();
            if (decimals > MAX_DECIMALS) revert BadPrice(feed);
            // forge-lint: disable-next-line(unsafe-typecast) answer > 0 checked above
            return (uint256(answer), decimals);
        }
        revert TokenNotListed(token);
    }

    function _checkSequencer() private view {
        if (SEQUENCER_FEED == address(0)) return;
        (, int256 answer, uint256 startedAt,,) = IAggregatorV3(SEQUENCER_FEED).latestRoundData();
        // forge-lint: disable-next-line(block-timestamp)
        if (answer != 0 || startedAt == 0 || block.timestamp - startedAt <= GRACE_PERIOD) revert SequencerDown();
    }
}

interface IAggregatorV3 {
    function decimals() external view returns (uint8);
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

interface IERC20Decimals {
    function decimals() external view returns (uint8);
}
