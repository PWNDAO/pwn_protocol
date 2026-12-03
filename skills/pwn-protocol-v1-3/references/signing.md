# Hashing, signing, publishing and discovering proposals

## The proposal hash

For every proposal type:

```
proposalHash = keccak256(0x1901 ‖ DOMAIN_SEPARATOR ‖ keccak256(PROPOSAL_TYPEHASH ‖ encodeData(proposal)))
```

- This is the standard EIP-712 digest. The domain and typehash per type are in [proposal-types.md](proposal-types.md).
- The same value is:
  - what `getProposalHash(proposal)` returns;
  - the key in `proposalsMade`;
  - the `proposalHash` in `ProposalMade` and `LOANCreated`;
  - what an EOA signs.
- The rehearsal checked that viem's `hashTypedData` matches the on-chain `getProposalHash` for all five types, the extension proposal and the multiproposal.

Compute it in any of three ways:

- **viem**:
  - `proposalHash(kind, chainId, proposal)` from `scripts/pwn-v1.3.ts`;
  - or `hashTypedData(proposalTypedData(kind, chainId, proposal))`.
- **On-chain**: `cast call <proposalContract> "getProposalHash(<tuple types>)(bytes32)" "<tuple>"`. A complete Simple example is in `scripts/cast-flow.sh`.
- **ethers v6**: `TypedDataEncoder.hash(domain, { Proposal: fields }, proposal)` with the same domain and fields.

## Off-chain signatures

```ts
const typed = proposalTypedData('elasticChainlink', chainId, proposal)  // { domain, types: { Proposal }, primaryType, message }
const signature = await walletClient.signTypedData(typed)               // eth_signTypedData_v4
```

**Wallet JSON**: `types` includes `EIP712Domain` with the fields `name, version, chainId, verifyingContract`.
- Numbers may be strings.
- Arrays (Elastic Chainlink) are plain JSON arrays.
- Foundry signs the same JSON with `cast wallet sign --data --from-file typed.json` (add `--account`/`--ledger`).
- On an EOA, signing the raw digest with `cast wallet sign --no-hash <proposalHash>` gives the identical signature. Prefer typed data, so that hardware wallets show the fields.

**Accepted signature formats** (`PWNSignatureChecker`):

| Signer | Format |
|---|---|
| EOA (no code) | 65-byte `r‖s‖v`, or 64-byte EIP-2098 compact. Any other length reverts with `InvalidSignatureLength`. |
| Address **with code** (Safe, smart account, **EIP-7702-delegated EOA**) | `IERC1271(proposer).isValidSignature(hash, signature)` must return `0x1626ba7e`. The signature bytes are whatever that account expects and may be empty. |

**EIP-7702 delegated EOAs**: `signer.code.length > 0` routes the check to EIP-1271.
- If the delegate does not implement `isValidSignature` in a way that accepts the owner's ECDSA signature over the raw hash, acceptance fails with `InvalidSignature`.
- Before publishing, check with `eth_call isValidSignature(hash, sig)` on the proposer, or use an on-chain proposal instead.
- Mainnet-fork trap: anvil's default dev accounts are 7702-delegated on mainnet.

**Safe wallets**: either use `makeProposal` from the Safe (simplest), or produce a Safe EIP-1271 signature over `proposalHash`.

## On-chain proposals

```ts
await walletClient.writeContract({ address: proposalContractAddr, abi: proposalAbi(kind), functionName: 'makeProposal', args: [proposal] })
```

- Requires `msg.sender == proposal.proposer` (`CallerIsNotStatedProposer`).
- Sets `proposalsMade[hash] = true` and emits `ProposalMade(hash, proposer, proposal)`, so anyone can reconstruct the full struct from the log.
- Acceptors pass `signature: '0x'` and an empty proof.
- There is **no "unmake"**. To cancel, revoke the nonce (see below).
- `makeProposal` does not validate funds or terms. Approvals are still needed for acceptance to succeed.

**Why prefer on-chain for agents:**
- No relay or order book is needed.
- It works for any account type.
- Counterparties can discover it trustlessly.

**Why prefer off-chain:** it costs no gas, and it allows multiproposals (one signature, many proposals).

## Multiproposal (one signature over many proposals)

1. Compute each proposal's `proposalHash`. Proposals can be of different types and on different chains.
2. Build a sorted-pair keccak merkle tree whose **leaves are the proposal hashes themselves** (no re-hashing).
   - OpenZeppelin `SimpleMerkleTree.of(hashes)` does this, as does `merkleTree(hashes)` in `scripts/pwn-v1.3.ts`.
3. Sign:
   ```
   domain = { name: "PWNMultiproposal" }        // EIP712Domain(string name): no version/chainId/verifyingContract
   types  = { Multiproposal: [{ name: "multiproposalMerkleRoot", type: "bytes32" }] }
   message = { multiproposalMerkleRoot: root }
   ```
4. The acceptor passes the leaf's struct as `proposalData`, the merkle proof as `proposalSpec.proposalInclusionProof`, and the root signature as `signature`.

- A non-empty proof always means multiproposal mode. On-chain `proposalsMade` is ignored in that mode.
- Every proposal still has its own nonce and credit rules. Give them a **shared nonce** to make them mutually exclusive: for example, "lend 1000 USDC against WETH, *or* against WBTC".
- Because the domain has no chainId, a multiproposal signature is valid on every chain where a leaf proposal's own domain matches. Each leaf still commits to its chain through its own proposal hash.

## Nonces, nonce spaces and credit limits

- `PWNRevokedNonce` keeps `nonceSpace[owner]`, which starts at 0, and `revoked[owner][space][nonce]`. A proposal is usable only if its `nonceSpace == currentNonceSpace(proposer)` and its nonce is not revoked.
- **Cancelling:**

  | Scope | Call (on `PWNRevokedNonce`) |
  |---|---|
  | One proposal | `revokeNonce(uint256 nonce)` (current space) or `revokeNonce(uint256 nonceSpace, uint256 nonce)`. Every proposal contract also exposes `revokeNonce(nonceSpace, nonce)`. |
  | Many nonces | `revokeNonces(uint256[] nonces)` |
  | Everything | `revokeNonceSpace()`: increments the space and kills every outstanding proposal and extension proposal of that address |

  Revoking an already-revoked nonce reverts with `NonceAlreadyRevoked`.
- **Single use** (`availableCreditLimit == 0`): accepting revokes the nonce, which also kills every other proposal and extension of the same proposer that uses that nonce.
- **Multi use** (`> 0`):
  - Each accept adds its credit to `utilizedCredit(proposer, utilizedCreditId)` and reverts if the total would exceed this proposal's `availableCreditLimit`.
  - The nonce stays usable, so **revoke it explicitly when done**.
  - Used credit is never decreased.
- **Do not sign with a future nonce space.** The proposal would be dead until the space catches up, and it would then come alive unexpectedly.

## Discovering proposals

- **On-chain proposals:** index `ProposalMade` on each proposal contract. The event carries the full struct; decode it with `proposalAbi(kind)`. Public RPCs often cap `eth_getLogs` ranges, so use recent block windows or an indexer, such as the self-deployed subgraph from `pwn-sdks` (see [sdk-api-docs.md](sdk-api-docs.md)).
- **Off-chain proposals:** there is no on-chain registry. The PWN app stores them in its backend (`api.pwn.xyz`); see [sdk-api-docs.md](sdk-api-docs.md#pwn-backend-api). The backend is unofficial and may be unavailable, so check that it responds before relying on it. Otherwise the counterparty must send you `{proposal, signature, proof?}` directly.
- **Liveness check** before relying on any proposal:
  - `now < expiration` (Dutch: the auction window);
  - `isNonceUsable`;
  - remaining credit = `availableCreditLimit - utilizedCredit`;
  - the proposer's balance and allowance on `PWNSimpleLoan` cover the amount;
  - for Chainlink, a fresh quote;
  - finally, simulate `createLOAN` with `eth_call` from your address.
