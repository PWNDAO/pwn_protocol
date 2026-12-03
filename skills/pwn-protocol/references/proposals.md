# Proposals in PWN v1.5

Source: `src/core/loan/PWNProposalManager.sol`, `src/core/loan/PWNLoan.sol`, `src/periphery/product/*.sol`.

## Lifecycle

```
proposer                                         acceptor
────────                                         ────────
build Proposal struct (product-specific)
   │
   ├─ on-chain:  PWNLoan.makeProposalAcceptable(product, abi.encode(proposal))
   │             → isProposalAcceptable[proposer][hash] = true
   │             → event ProposalAcceptable(hash, proposer, product, proposalBytes)
   │
   └─ off-chain: sign hash = PWNLoan.hashProposal(product, abi.encode(proposal)) and hand out (proposal, signature)

approve funding token to PWNLoan                 approve its side to PWNLoan
(lender: credit; borrower: collateral)           │
                                                 PWNLoan.create(
                                                   ProposalSpec{proposer, product, abi.encode(proposal, acceptorValues), proof[], signature},
                                                   LenderSpec{...}, BorrowerSpec{...}, extra)
```

What `create` does, in order:
1. Reverts `AcceptorIsProposer` if `msg.sender == proposer`.
2. Mints the LOAN token to itself and locks the loan id against reentrancy.
3. Computes `hashProposal(product, proposalData)` and checks either `isProposalAcceptable[proposer][hash]` or the signature (EOA ECDSA, 64 or 65 bytes, or EIP-1271 for contracts).
4. Calls `product.acceptProposal(loanId, acceptor, proposer, proposalData)`. The product checks the loan contract and hub tag, `allowedAcceptor`, `expiration`, its own parameter bounds, `minCreditAmount`, and that the nonce is usable. It then computes the collateral amount (Chainlink), consumes the nonce (limit 0) or utilizes credit (limit > 0), and stores per-loan module data.
5. Transfers the LOAN token to the lender and checks `proposerSpecHash` against the proposer's spec.
6. Validates the assets, stores the loan, emits `LOANCreated`, and reverts `DefaultedOnCreation` if the product already considers the loan defaulted.
7. Settles: runs the lender create hook (if any), sends the fee to the fee collector, sends `principal - fee` from the lender to the borrower, runs the borrower create hook (if any), then **pulls the collateral from the borrower last**.

## Hashing

```
proposalHash = keccak256(0x1901 ‖ domainSeparator ‖ product.hashProposalTypedData(abi.encode(proposal)))
domainSeparator = keccak256(abi.encode(
    keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract,bytes32 salt)"),
    keccak256(name), keccak256(version), chainId, productAddress))         // ← no salt value encoded
(name, version) = product.nameAndVersion()   // e.g. ("PWN Installments Product", "1.5")
structHash = keccak256(PROPOSAL_TYPEHASH ‖ abi.encode(proposal with dynamic arrays replaced by keccak256(abi.encodePacked(array))))
```

Always get the hash from the chain (`PWNLoan.hashProposal(product, data)`) instead of recomputing it. `data` may be either `abi.encode(proposal)` or `abi.encode(proposal, acceptorValues)`: the product decodes only the leading `Proposal`, so both give the same hash.

### Off-chain signatures

The domain typehash includes `bytes32 salt`, but no salt is encoded, so it is **not** a standard EIP-712 domain. `eth_signTypedData_v4`, viem `signTypedData` and wallet typed-data prompts all compute a different digest, and the signature fails with `InvalidSignature`. To sign off-chain:

```bash
HASH=$(cast call $LOAN "hashProposal(address,bytes)(bytes32)" $PRODUCT $(cast abi-encode "f(<ProposalTuple>)" "<tuple>"))
SIG=$(cast wallet sign --no-hash $HASH --account agent)   # raw-digest ECDSA, EOAs only
```

`scripts/pwn.sh sign doc.json` does this and stores `.signature` in the document. Many hardware wallets refuse to sign raw digests. Contract wallets would need EIP-1271 over this digest. In both cases, use on-chain proposals instead.

## On-chain proposals (preferred)

| Action | Call |
|---|---|
| Publish | `PWNLoan.makeProposalAcceptable(address product, bytes proposalData)` (`msg.sender` becomes the proposer) |
| Retract one | `PWNLoan.makeProposalUnacceptable(bytes32 hash)` |
| Is published? | `PWNLoan.isProposalAcceptable(address proposer, bytes32 hash) → bool` |
| Discover | event `ProposalAcceptable(bytes32 indexed proposalHash, address indexed proposer, address indexed proposalModule, bytes proposal)`; `proposal` is `abi.encode(Proposal)` |
| Retraction event | `ProposalUnacceptable(bytes32 indexed proposalHash)` (no proposer topic; confirm with `isProposalAcceptable`) |

An on-chain proposal is still subject to `expiration`, nonce validity and credit limits. Publishing only replaces the signature.

### Multiproposals

Publish many proposals with one root: build an OpenZeppelin `MerkleProof`-compatible tree (sorted-pair keccak) whose leaves are proposal hashes, then call `PWNLoan.makeMultiproposalAcceptable((bytes32 root))` on-chain, or sign `hashMultiproposal((root))` off-chain. Its domain is `EIP712Domain(string name)` with name `"PWNMultiproposal"`, which *is* standard. The acceptor passes `proposalInclusionProof` in `ProposalSpec`. The `MultiproposalAcceptable` event only carries the root, so you must distribute the leaves (the proposals) yourself. That makes multiproposals less discoverable than single on-chain proposals.

## Nonces and credit limits

- Every proposal carries `(nonceSpace, nonce)`. It is usable only if `nonceSpace == currentNonceSpace(proposer)` and the nonce isn't revoked (`PWNRevokedNonce.isNonceUsable(owner, space, nonce)`).
- `availableCreditLimit == 0`: the nonce is revoked on the first acceptance (single use). To give several alternative proposals the same nonce, make them mutually exclusive: accepting one kills the rest.
- `availableCreditLimit > 0`: the nonce is **not** consumed. Each acceptance adds its principal to `utilizedCredit[proposer][utilizedCreditId]`, which reverts with `AvailableCreditLimitExceeded` past the limit. Proposals that share a `utilizedCreditId` share the budget. For example, one 50k USDC budget can be spread across several collateral types.
- Revoke: `revokeNonce(nonce)` (current space), `revokeNonce(space, nonce)`, `revokeNonces(uint256[])`, or `revokeNonceSpace()` (everything outstanding).

## Specs and hooks

`LenderSpec{createHook, createHookData, repaymentHook, repaymentHookData}` and `BorrowerSpec{createHook, createHookData}`. All-zero specs hash to `bytes32(0)` (`getLenderSpecHash` / `getBorrowerSpecHash`). Only the **proposer's** spec is checked, against `proposal.proposerSpecHash`. The acceptor may pass any spec for its own side.

Hook contracts in `src/periphery/hook/`:
- lender: Aave, Compound and ERC-4626 sourcing (principal is withdrawn on create, repayments are supplied back), and direct repayment (pushes repayments straight to the lender instead of the vault);
- borrower: refinance (repays an existing loan from the new principal).

None are deployed in `deployments/protocol/v1.5.json`, so for an ordinary lender every repayment waits in `PWNLoan` for `claimRepayment`. The exception is `PWNCrowdsourceLenderVault`, which implements the hook interfaces itself and commits to itself as create and repayment hook in its offer's `proposerSpecHash`, so repayments on its loans go straight to the vault. A LOAN holder can set or clear its own repayment hook later with `updateLenderRepaymentHook(loanId, hook, data)`. The hook is keyed by `(holder, loanId)` and is not inherited when the LOAN token is transferred.

## Raw `cast` recipes (Installments, no script)

```bash
LOAN=0xc58791ec351349a82036aE712976109C10e34217
PRODUCT=0xE24D470DfDA38Ace1E154f55997DF34859892970   # mainnet installments
T='(address,address,address[],bool[],uint256,uint256,uint256,uint256,uint256,uint256,bytes32,uint256,uint256,uint256,bytes32,bool,address,address)'
#   collateral, credit, feedIntermediaries, feedInvertFlags, loanToValue, interestAPR, postponement, duration,
#   minCreditAmount, availableCreditLimit, utilizedCreditId, nonceSpace, nonce, expiration,
#   proposerSpecHash, isProposerLender, allowedAcceptor, loanContract
Z32=0x0000000000000000000000000000000000000000000000000000000000000000
P="(0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2,0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48,[],[false],5000,1000,604800,2592000,100000000,0,$Z32,0,42,$EXPIRATION,$Z32,true,0x0000000000000000000000000000000000000000,$LOAN)"

# publish (as lender)
cast send $LOAN "makeProposalAcceptable(address,bytes)" $PRODUCT $(cast abi-encode "f($T)" "$P") --account lender
cast send 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48 "approve(address,uint256)" $LOAN 1000000000 --account lender

# quote collateral for 1000 USDC
cast call $PRODUCT "getCollateralAmount(address,uint256,address,address[],bool[],uint256)(uint256)" \
  0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48 1000000000 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2 "[]" "[false]" 5000

# accept (as borrower), after approving WETH to $LOAN
DATA=$(cast abi-encode "f($T,(uint256))" "$P" "(1000000000)")
cast send $LOAN "create((address,address,bytes,bytes32[],bytes),(address,bytes,address,bytes),(address,bytes),bytes)" \
  "($LENDER,$PRODUCT,$DATA,[],0x)" "(0x0000000000000000000000000000000000000000,0x,0x0000000000000000000000000000000000000000,0x)" \
  "(0x0000000000000000000000000000000000000000,0x)" 0x --account borrower
```

Useful views: `getLOAN(id)`, `getLOANStatus(id)`, `getLOANDebt(id)`, `loanToken().ownerOf(id)`, `product.loanData(loanContract, id)`.

Events on `PWNLoan`: `LOANCreated(uint256 indexed loanId, bytes32 indexed proposalHash, address indexed product, Terms, LenderSpec, BorrowerSpec, bytes extra)`, `LOANRepaid(loanId, amount, newPrincipal)`, `LOANRepaymentClaimed(loanId, amount)`, `LOANLiquidated(loanId, liquidator, amount)`.
