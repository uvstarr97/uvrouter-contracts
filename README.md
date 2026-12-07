# uvrouter contracts

Three immutable Solidity contracts:

- **UvRouter** runs one exact-input swap along a path of up to 4 AMM pools
  (Uniswap V2-style pairs, Uniswap/PancakeSwap V3, Aerodrome classic,
  Aerodrome Slipstream). Input comes from a Permit2 witness signature, from
  native ETH sent with the call, or from an ERC-20 approval spent only by the
  caller's own transaction. It takes a fee from the output at the rate the
  payer signed, checks `minOut` against what the recipient actually received,
  and refunds anything it did not use.
- **UvPriceFloorEnforcer** is a MetaMask Delegation Framework v1.3.0 caveat.
  It lets a delegate call `UvRouter.swapWithAllowance` only when `minOut` is
  at or above a Chainlink-derived floor (less a signed tolerance), and only
  to recipients listed in the terms.
- **UvSpendCapEnforcer** is a caveat for the same framework. It caps the total
  `amountIn` of each listed token sold through one delegation over its
  lifetime, whatever allowance the delegator has given the router.

## Deployments

Base (chain 8453), deployed 2026-11-28 from
`0x2C3CB874A04deAdbb312430c53d3be0e94d4D252`. All three are verified on
Sourcify (full match) and the bytecode is identical to this source.

| Contract | Address |
|---|---|
| UvRouter 1.2.0 | [`0x0Dc5Cf7AeD22AC4D0D03eC4f28227A1BCC571261`](https://basescan.org/address/0x0Dc5Cf7AeD22AC4D0D03eC4f28227A1BCC571261#code) |
| UvPriceFloorEnforcer | [`0x98ac73737236Ccf0ED7fFcc9cc351e784E5D8cE5`](https://basescan.org/address/0x98ac73737236Ccf0ED7fFcc9cc351e784E5D8cE5#code) |
| UvSpendCapEnforcer | [`0x6C805c7A51e975b7dBE5eAacEb51Bd3192334b6D`](https://basescan.org/address/0x6C805c7A51e975b7dBE5eAacEb51Bd3192334b6D#code) |

Constructor arguments (venues, init-code hashes, caps, feeds) are in
`script/BaseConfig.sol`. BNB Chain runs an older UvRouter 1.1.0 at
`0x8e625Bc6786F8DdA4DbC23bDeA0B9Ab7c625B893`, built from an earlier version of
this code.

## Build and test

Requires Foundry with solc 0.8.38 available.

```sh
./setup.sh && forge test
```

`setup.sh` downloads pinned forge-std, Permit2 and solmate tarballs into
`lib/` and checks their sha256. Run a plain `forge build` before any filtered
`forge test --match-*`: the tests deploy the real Permit2 from its build
artifact.

Fork tests are skipped unless an RPC URL is set:

```sh
BASE_RPC=https://base-rpc.publicnode.com forge test   # ForkBase, ForkSpendCap
BSC_RPC=https://bsc-rpc.publicnode.com forge test     # ForkBsc, ForkAllowance, ReviewBFork, AuditAFork
```

Build settings that matter for bytecode: solc 0.8.38, legacy pipeline (no
via-IR), optimizer 1,000,000 runs, EVM `cancun`, `bytecode_hash = "none"`.

## Check a deployment yourself

`script/CheckDeployed.s.sol` is read-only. It compares every immutable,
venue and cap with `BaseConfig.sol`, and each contract's runtime code with
your local build (immutables masked).

```sh
forge build
ROUTER=0x0Dc5Cf7AeD22AC4D0D03eC4f28227A1BCC571261 \
ENFORCER=0x98ac73737236Ccf0ED7fFcc9cc351e784E5D8cE5 \
SPEND_CAP=0x6C805c7A51e975b7dBE5eAacEb51Bd3192334b6D \
forge script script/CheckDeployed.s.sol --rpc-url https://base-rpc.publicnode.com
```

## Trust model

- Immutable. No owner, admin, pause, upgrade path or setter. Every config
  value is a constructor argument.
- Hops name a venue index, never an address. Each pool address is derived
  with CREATE2 from a factory and init-code hash fixed at construction, and
  must have code. A V3/Slipstream callback pays only the pool the router is
  currently calling, once, and at most `amountIn`.
- On the Permit2 path, the witness signs every swap parameter: output token,
  `minOut`, recipient, unwrap flag, fee rate and the hop list (as a typed
  EIP-712 `Hop[]`). The signature is single use and bound to this contract.
- `swapWithAllowance` pulls only from `msg.sender`, exactly `amountIn`. A
  standing approval can be spent only by a transaction its owner sends.
- `minOut` is checked against the recipient's balance change after the fee,
  so fee-on-transfer outputs and native unwraps are measured as received.
- Per-token input caps per swap call (about $10k on Base); tokens without a
  cap are refused.
- The fee is exactly the signed `feeBps`, which must be at most the immutable
  `MAX_FEE_BPS` (50 on Base; `FEE_BPS_CEILING` is 100). Fees go to one
  immutable recipient.
- The router holds no balance between transactions. One transient lock
  covers every entry point and callback.

## Limits

- The contract cannot tell a fair `minOut` from an unfair one. Whoever
  builds the transaction chooses it, and the signer has to check it.
- The price floor is Chainlink-based. It is a bound on `minOut` relative to
  feed prices, not an execution-price oracle. A passing swap can lose up to
  the tolerance plus the gap between feed and market, and it only covers
  tokens with a USD feed in its terms.
- The spend cap is lifetime, per delegation and per token. It has no period.
  Each new delegation gets a fresh counter, so the real budget is the sum over
  live delegations.
- Both enforcers only protect delegations that include them as top-level
  caveats on the root delegation. See `SECURITY.md`.
- The fee has a ceiling and no floor: a transaction built outside the
  operator's API can sign `feeBps = 0`.

## Reviews

Four internal review rounds of UvRouter on BNB Chain, and an internal review
of the Base contracts in [reviews/base-1.2.0.md](reviews/base-1.2.0.md). No
external audit. Threat model, every external call and open questions are in
[SECURITY.md](SECURITY.md).

## License

MIT
