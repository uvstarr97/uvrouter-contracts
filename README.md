# uvrouter contracts

Solidity contracts behind the uvstack swap router.

- **UvRouter15** and **UvExecutor15** (1.5.0, `src/v15/`): as 1.4.0, but each
  swap names the executor that makes its calls, and the fee is set in parts
  per million. See [UvRouter 1.5.0](#uvrouter-150) below.
- **UvRouter14** and **UvExecutor14** (1.4.0, `src/v14/`): exact-input swaps
  over any route the off-chain router builds. UvRouter14 holds the approvals
  and Permit2 signatures, takes the fee and checks `minOut`. UvExecutor14
  makes the route's calls with the tokens the router sends it, and holds no
  approval and no balance between swaps. The uvstack router API uses this
  version by default.
- **UvRouter** 1.2.0 with **UvPriceFloorEnforcer** and **UvSpendCapEnforcer**
  (`src/`): a fixed-venue router and two MetaMask Delegation Framework
  caveats. See [UvRouter 1.2.0](#uvrouter-120) below.

## Deployments

Base (chain 8453).

| Contract | Address |
|---|---|
| UvRouter15 1.5.0 | [`0xa4Ec931E88157463898A583EA95769B5AFc3Cffe`](https://basescan.org/address/0xa4Ec931E88157463898A583EA95769B5AFc3Cffe) |
| UvExecutor15 | [`0x0fbA1c2cd717552b4A33BBeB45fB2f7B63baA895`](https://basescan.org/address/0x0fbA1c2cd717552b4A33BBeB45fB2f7B63baA895) |
| UvRouter14 1.4.0 | [`0xD955857b142066118F8cFad7d4e6D9669b80570B`](https://basescan.org/address/0xD955857b142066118F8cFad7d4e6D9669b80570B#code) |
| UvExecutor14 | [`0xa548F2B92Ee28ffBdA0cEc63322611Ea79927684`](https://basescan.org/address/0xa548F2B92Ee28ffBdA0cEc63322611Ea79927684#code) |
| UvRouter 1.2.0 | [`0x0Dc5Cf7AeD22AC4D0D03eC4f28227A1BCC571261`](https://basescan.org/address/0x0Dc5Cf7AeD22AC4D0D03eC4f28227A1BCC571261#code) |
| UvPriceFloorEnforcer | [`0x98ac73737236Ccf0ED7fFcc9cc351e784E5D8cE5`](https://basescan.org/address/0x98ac73737236Ccf0ED7fFcc9cc351e784E5D8cE5#code) |
| UvSpendCapEnforcer | [`0x6C805c7A51e975b7dBE5eAacEb51Bd3192334b6D`](https://basescan.org/address/0x6C805c7A51e975b7dBE5eAacEb51Bd3192334b6D#code) |

UvRouter15 and UvExecutor15 were deployed on 2026-12-30 from
`0x12Ca91ba0943945843A2773A8a34cc9cCd6d7f4e`, which is also the router's
owner and fee recipient. The minimum fee is 0 and the maximum 1%. Both are
verified on Sourcify and their bytecode is identical to `src/v15/` built with
the settings below.

UvRouter14 and UvExecutor14 were deployed on 2026-12-19 from
`0x12Ca91ba0943945843A2773A8a34cc9cCd6d7f4e`, which is also the router's
owner and fee recipient. `MIN_FEE_BPS` is 5. Both are verified on Sourcify and
their bytecode is identical to `src/v14/` built with the settings below.

| | Runtime codehash |
|---|---|
| UvRouter15 | `0x7fa8e47a6afc2a7d09b8dbf7f4465691df87bfb646dbfd5aa77033d4ff9f68e6` |
| UvExecutor15 | `0xf5701cd520b5e9a8c27c9ea8398a45ff1f757bcfcac971ddab1cc2bb15e6c937` |
| UvRouter14 | `0x948f984dfe6a3326cdb58cda6bb81729bb33032b4f9b298d305c910c83c8e246` |
| UvExecutor14 | `0xe890fa4a25989a3741d3fbf795433da56f338886ea77ae75564526b78f55cc15` |

The 1.2.0 contracts were deployed on 2026-11-28 from
`0x2C3CB874A04deAdbb312430c53d3be0e94d4D252`; their constructor arguments
are in `script/BaseConfig.sol`. BNB Chain runs an older UvRouter 1.1.0 at
`0x8e625Bc6786F8DdA4DbC23bDeA0B9Ab7c625B893`, built from an earlier version
of this code.

## Build and test

Requires Foundry with solc 0.8.38 available.

```sh
./setup.sh && forge build && forge test
```

`setup.sh` downloads pinned forge-std, Permit2 and solmate tarballs into
`lib/` and checks their sha256. Run a plain `forge build` before any filtered
`forge test --match-*`: the tests deploy the real Permit2 from its build
artifact.

Fork tests are skipped unless an RPC URL is set. Most run at a pinned block,
so they need an endpoint that serves historical state.

```sh
BASE_RPC=https://mainnet.base.org forge test         # ForkBase15, ForkGrants15, ForkBase14, ForkGrants14, ForkDeployedBase14, ForkBase, ForkSpendCap, ForkDeployedBase
BSC_RPC=https://bsc-rpc.publicnode.com forge test    # ForkBsc, ForkAllowance, ReviewBFork, AuditAFork
```

`BASE15_BLOCK` moves `ForkBase15` and `ForkGrants15` to another block,
`BASE14_BLOCK` moves `ForkBase14` and `ForkGrants14`, and
`BASE14_DEPLOYED_BLOCK` moves `ForkDeployedBase14` (0 means the head).

Build settings that matter for bytecode: solc 0.8.38, legacy pipeline (no
via-IR), optimizer 1,000,000 runs, EVM `cancun`, `bytecode_hash = "none"`.

## Check the 1.5 deployment yourself

`CheckDeployed15` in `script/v15/Deploy15.s.sol` sends nothing. It reads the
settings of both contracts, checks that the deployer created them at the
given nonce, and compares their runtime code with a build of this source.

```sh
forge build
ROUTER=0xa4Ec931E88157463898A583EA95769B5AFc3Cffe \
EXECUTOR=0x0fbA1c2cd717552b4A33BBeB45fB2f7B63baA895 \
FEE_RECIPIENT=0x12Ca91ba0943945843A2773A8a34cc9cCd6d7f4e \
OWNER=0x12Ca91ba0943945843A2773A8a34cc9cCd6d7f4e \
MIN_FEE_PPM=0 SIGNER=0x12Ca91ba0943945843A2773A8a34cc9cCd6d7f4e NONCE=31 \
forge script script/v15/Deploy15.s.sol:CheckDeployed15 --rpc-url https://mainnet.base.org
```

`FEE_RECIPIENT` and `OWNER` must be the current values, as for 1.4 below.

## Check the 1.4 deployment yourself

`CheckDeployed14` in `script/v14/Deploy14.s.sol` sends nothing. It reads
back the version, Permit2, wrapped native token, fee range, owner, fee
recipient, pause state, timelock and the router/executor binding. It then
builds both contracts from this source at their deployed addresses, with the
deployed constructor arguments, and compares the runtime codehashes.

```sh
forge build
ROUTER=0xD955857b142066118F8cFad7d4e6D9669b80570B \
FEE_RECIPIENT=0x12Ca91ba0943945843A2773A8a34cc9cCd6d7f4e \
OWNER=0x12Ca91ba0943945843A2773A8a34cc9cCd6d7f4e \
forge script script/v14/Deploy14.s.sol:CheckDeployed14 --rpc-url https://mainnet.base.org
```

`FEE_RECIPIENT` and `OWNER` must be the current values; read them with
`cast call <router> "feeRecipient()(address)"` and `"owner()(address)"`.

## UvRouter 1.5.0

Steps, payment kinds, refused targets and selectors, refunds and owner rights
are those of 1.4.0, described below. What differs:

- A swap has an `executor` and a `route` instead of a list of steps. For
  UvExecutor15, `route` is `abi.encode(Step[])`. The router calls an executor
  only as `ROUTER()` and `run`, and refuses it if `ROUTER()` is another
  address.
- **Integrators:** accept only the UvExecutor15 address published here, and
  always read an address together with its chain. Anyone can write an
  executor. A bad one can keep the whole input and return only `minOut`.
- On the Permit2 path the signature covers the executor and the route. The
  route is signed as one `bytes` value, so a wallet cannot show its steps.
- `feePpm` replaces `feeBps`: parts per million, 100 = 1 bp, from 0 to 10,000
  (1%). With a fee of 0 no fee transfer is made.
- As in 1.4.0, the fee applies to the output the router delivers. Output that
  a caller's own steps send elsewhere pays no fee.

[SECURITY.md](SECURITY.md) covers 1.4.0 and 1.2.0.

## UvRouter14 and UvExecutor14

A swap is a list of up to 16 steps. Each step names a target contract, the
token it spends, an amount (exact, or a share of what the executor holds when
the step runs), how the target is paid, and the calldata. Venue knowledge
(pools, fees, hooks, splits) lives in the calldata the off-chain router
builds, not in the contracts.

- Input comes from a Permit2 witness signature (`swapWithPermit2`), from
  native ETH sent with the call (`swapNative`), or from an ERC-20 approval
  spent only by the caller's own transaction (`swapWithAllowance`, which pulls
  from `msg.sender` only). Permit2 is refused as `tokenIn`.
- On the Permit2 path, the witness signs every swap parameter and every
  step field as a typed EIP-712 `Step[]`. The signature is single use and
  bound to this router.
- The router never makes a call a swap's parameters choose. It calls only
  Permit2, the executor, the wrapped native token, the recipient (native
  payout) and, on the swap's tokens, `balanceOf`, `transfer` and
  `transferFrom` from `msg.sender`.
- The executor runs only for its router. It refuses the router, itself,
  Permit2, the ERC-1820 registry and addresses without code as targets, and
  refuses calldata that would move others' tokens or grant its own
  (`transferFrom`, `approve`, `permit`, operator and multicall selectors,
  among others). Approvals it gives a target last for one call and must be
  back at 0 after it. Callbacks are accepted only from the step's target,
  once, for at most the step's amount.
- The router takes `feeBps` (at least `MIN_FEE_BPS` = 5, at most 100) of the
  output it delivers, rounded up, then checks `minOut` against the
  recipient's balance change across that delivery. Unswapped input is
  refunded to the payer without a fee; other leftovers pay the fee.
- Router and executor hold nothing between transactions. Each has a
  transient lock.

### Owner

The router has an owner. The owner can:

- pause new swaps, at once (nothing can be frozen: the contract holds no
  funds);
- change the fee recipient or transfer ownership, each queued for 48 hours
  and executable within 14 days after that; ownership transfer is two-step;
- renounce ownership (not while paused).

The owner cannot change the fee range, the executor, Permit2 or the wrapped
native token, and cannot move anyone's tokens. The executor has no owner.

### Limits

- The fee applies to the output the router delivers. Routes from the
  uvstack router API deliver the whole output through the router. A caller
  who writes their own steps can send output elsewhere; that output pays no
  fee.
- The contract cannot tell a fair `minOut` from an unfair one. Whoever
  builds the transaction chooses the steps and `minOut`, and the signer has
  to check them. The Permit2 witness signs the step calldata as a hash, so
  a wallet cannot show what the calls do; check a route by simulating it.
- `minOut` is the protection against a hostile step. No selector list can
  name every way a token grants allowances; a grant left on the executor can
  only take what the executor holds during a later swap, within that swap's
  `minOut`.
- Tokens sent to the router or the executor outside a swap go to the next
  swap that names them.

The threat model is in [SECURITY.md](SECURITY.md).

## UvRouter 1.2.0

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

### Check the 1.2.0 deployment yourself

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

### Trust model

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

### Limits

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

Internal reviews only; no external audit.

- UvRouter14 and UvExecutor14: [reviews/uvrouter-1.4.0.md](reviews/uvrouter-1.4.0.md).
- The Base 1.2.0 contracts: [reviews/base-1.2.0.md](reviews/base-1.2.0.md).
- Four earlier review rounds of UvRouter on BNB Chain, summarised in
  [SECURITY.md](SECURITY.md#reviews).

## License

MIT
