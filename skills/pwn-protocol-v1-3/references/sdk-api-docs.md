# PWN SDK, backend API and public docs: status for v1.3

## `PWNDAO/pwn-sdks` (TypeScript)

This section was reviewed at commit `eb3a0a3` (2025-07-13), matching the npm release `0.0.2-rc.15` of every package. The repo calls itself "Beta". Check `npm view @pwndao/v1-core version`; if a newer release exists, re-check the gaps listed below.

| npm package | Purpose |
|---|---|
| `@pwndao/sdk-core` | Chain enum, the v1.3 address map (`CHAIN_TO_ADDRESSES_MAP`), token models, `User` / `UserWithNonceManager` |
| `@pwndao/v1-core` | Proposal models (Elastic, ChainLink), factories, `makeProposal(s)`, `acceptProposals`, approvals helper, Chainlink feed routing, Safe signing, and wagmi-generated ABIs and actions for every v1.3 contract (`src/generated.ts`) |
| `@pwndao/api-sdk` | Orval-generated fetch client for `https://api.pwn.xyz` |
| `@pwndao/sdk-v1-react`, `@pwndao/sdk-v1-vue` | TanStack Query hooks and Vue composables |

- The README's names `@pwndao/core`, `@pwndao/api` and `@pwndao/v1-sdk-react` do **not** exist on npm.
- Peer dependencies: viem ^2.29, @wagmi/core ^2.17, @safe-global protocol-kit and api-kit. ESM only.

**What the SDK does correctly for v1.3:**
- All v1.3 addresses, and the per-chain Elastic Chainlink addresses. Sonic (146) is missing.
- The EIP-712 domains and field order for **Elastic** (`"1.1"`) and **Elastic Chainlink** (`"1.0"`).
- Multiproposals: OZ `SimpleMerkleTree` over proposal hashes, domain `{ name: "PWNMultiproposal" }`.
- The `createLOAN` encoding: `{ proposalContract, proposalData, proposalInclusionProof, signature }`, `{ sourceOfFunds }`, `{ refinancingLoanId: 0n, revokeNonce: false, nonce: 0n }`, `"0x"`.

**What it does not do (treat it as reference code, not a complete client):**
- **Simple, List and Dutch Auction are not implemented.** `makeProposal` throws "Not implemented", there is no `ProposalType.List`, and it has no domains for those types. Use `scripts/pwn-v1.3.ts`.
- Hard-coded values: `collateralId 0` (ERC-20 only), `allowedAcceptor 0`, `fixedInterestAmount 0`, `refinancingLoanId 0`. No NFT collateral, no refinancing.
- No repay, claim or loan helpers in the published package. A `repayLoan` exists only on the unmerged `loan-actions` branch. Use the generated `writePwnSimpleLoanRepayLoan` / `ClaimLoan` / `ExtendLoan`; they carry no address, so pass `address`.
- Hashing is done with an RPC `getProposalHash` call, and `encodeProposalData` is also an RPC call.
- `RevokedNonceContract.getAllNonRevokedNonces` keeps the nonces where `isNonceUsable === false`, which looks inverted relative to the contract. Don't rely on SDK revocation; call `PWNRevokedNonce` directly.
- `createOnChainProposal` stores the **tx hash** in `proposal.hash`, not the proposal hash.
- The collateral approval for accepting an offer is sized from `availableCreditLimit`, not from the amount being accepted, so it approves too much.
- Prices, nonce reservation, multiproposal proofs and persistence all depend on the PWN backend.

**Useful SDK snippets.**

Accept, which returns `{to, data}[]` with approvals first:

```ts
import { acceptProposals, ChainLinkProposalContract } from '@pwndao/v1-core'
const calls = await acceptProposals(
  [{ proposalToAccept: proposal, acceptor: me, creditAmount, creditAsset: proposal.creditAsset }],
  me, { proposalContract: new ChainLinkProposalContract(wagmiConfig) })
// send sequentially, or batched with EIP-5792 sendCalls
```

Generated actions:

```ts
import { writePwnSimpleLoanRepayLoan, readPwnSimpleLoanLoanRepaymentAmount } from '@pwndao/v1-core'
import { getPwnSimpleLoanAddress } from '@pwndao/sdk-core'
await writePwnSimpleLoanRepayLoan(wagmiConfig, { address: getPwnSimpleLoanAddress(chainId), chainId, args: [loanId] }) // approve first
```

The SDK's off-chain payload to the backend, and its strategy (`thesis`) flow, follow PWN app conventions: snake_case fields, big numbers as strings, `type` = `"pwn_contracts.v1_3simpleloanelasticchainlinkproposal"` and similar. See `packages/v1-core/src/utils/utils.ts` `encodeProposalForBackend`.

## PWN backend API

The PWN app and the SDK use `https://api.pwn.xyz`. It is unauthenticated for reads and **not a documented public API**. It can be unavailable, so treat it as optional and verify everything it returns on-chain.

| Method | Path | Use |
|---|---|---|
| GET | `/api/v2/pwn_contracts/proposals/?chains=&statuses=&isOffer=&collateralAsset=&creditAsset=&userAddress=&limit=&offset=` | List off-chain and on-chain proposals. Statuses: 1 open, 0 dead, 2 running, 3 paid, 4 defaulted, -1 revoked, -2 expired, -3 accepted, -4 unacceptable |
| GET | `/api/v2/pwn_contracts/proposal/{id}` | One proposal (includes `signature`, `multiproposal_merkle_root`) |
| GET | `/api/v2/pwn_contracts/all-proposal-hashes-for-root/{root}/` | Leaves needed to build a multiproposal inclusion proof |
| GET | `/api/v2/pwn_contracts/loan/{chainId}/{loanToken}/{loanId}/` | Loan detail |
| GET | `/api/v2/pwn_contracts/free-user-nonce/{chainId}/{revokedNonce}/{user}/` | Nonce suggestion (the app reserves nonces here) |
| POST | `/api/v2/pwn_contracts/proposal/`, `/api/v2/pwn_contracts/create-proposal-batch` | Publish signed off-chain proposals so they appear in the PWN app |
| GET | `/api/v1/asset/price/{chainId}/{address}/{tokenId}` | USD price (app pricing, not used on-chain) |

**Agents:** publishing an off-chain proposal to this API makes it visible to PWN app users. That is an outward-facing action, so confirm it with the human. The trustless alternative is an on-chain `makeProposal`.

## Docs vs v1.3

- docs.pwn.xyz (user docs) and dev-docs.pwn.xyz (developer docs) are Docusaurus sites. Their sources are in `PWNDAO/pwndao-docs` and `PWNDAO/pwndao-dev-docs`.
- They are useful for concepts, but they **mix protocol versions**. Prefer the Solidity source in this repo when they disagree.

| Docs say | v1.3 reality |
|---|---|
| `CallerSpec.permitData`, `repayLOAN(loanId, permitData)`, `extendLOAN(ext, sig, permitData)`, `_tryPermit` (v1.2) | **No permits.** `CallerSpec {refinancingLoanId, revokeNonce, nonce}`, `repayLOAN(uint256)`, `extendLOAN(ext, sig)`. Approve first. |
| `acceptorController` / `acceptorControllerData` on every proposal, World ID (v1.4) | `address allowedAcceptor` (0 = anyone). Simple has **no** ProposalValues. |
| Elastic uses `minCollateralAmount` / `MinCollateralAmountNotSet` | `minCreditAmount` / `MinCreditAmountNotSet`, plus `ZeroCreditPerCollateralUnit` |
| Proposal struct tables (missing `utilizedCreditId`, etc.) | Use the typehash strings in [proposal-types.md](proposal-types.md) |
| No EIP-712 domain names or versions given | See [proposal-types.md](proposal-types.md). The versions differ per contract. |
| "Max 2 intermediary denominations" (code comment) | `MAX_INTERMEDIARY_DENOMINATIONS = 4` |
| `durationOrDate >= block.timestamp` | strictly `>` |
| Chains list includes Cronos | The v1.3 README lists 14 chains without Cronos (chain 25 has a partial deployment and no Chainlink) |
| FAQ: "no fees" | `PWNConfig.fee()` is live and governable (max 10%). Always read it. |
| Pool hooks: Compound V3 and Aave V3 (dev docs), plus Morpho and Euler (user docs) | Adapters: Aave, Compound and ERC-4626 in `PWNDAO/pwn_contracts_periphery`. Check `config.getPoolAdapter(pool)` per chain. |
