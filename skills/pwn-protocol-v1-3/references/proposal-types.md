# Proposal types (v1.3)

All five proposal contracts share the same base checks; see [protocol.md](protocol.md#createloan-step-by-step). They differ in how they derive the collateral and credit amounts and in what the acceptor must supply.

**Use the typehash strings below.** Field order matters for EIP-712 and for ABI encoding. The structs in the public docs are from other versions.

## Shared fields

| Field | Type | Meaning |
|---|---|---|
| `collateralCategory` | uint8 | 0 ERC20, 1 ERC721, 2 ERC1155, 3 CryptoKitties |
| `collateralAddress` | address | Collateral token |
| `checkCollateralStateFingerprint`, `collateralStateFingerprint` | bool, bytes32 | Pin the NFT's state (ERC-5646, or a computer registered in Config). Usually `false` / `0x0`. Useful when the collateral is itself a LOAN token or a Uniswap V3 position. |
| `creditAddress` | address | ERC-20 that is lent |
| `availableCreditLimit` | uint256 | `0` = single use: the nonce is revoked on accept. `> 0` = multi-use up to this total credit. |
| `utilizedCreditId` | bytes32 | Bucket for `availableCreditLimit`, keyed per proposer. Proposals sharing an id share the used amount, which lets several proposals draw on one budget. |
| `fixedInterestAmount` | uint256 | Interest in credit base units, owed regardless of time |
| `accruingInterestAPR` | uint24 | APR with **2 decimals** (`1000` = 10%), accrued per minute |
| `durationOrDate` | uint32 | `≤ 1e9`: loan duration in seconds. `> 1e9`: unix timestamp the loan defaults at; it must be in the future when accepted. |
| `expiration` | uint40 | The proposal can be accepted while `now < expiration` (Dutch Auction has none; see below) |
| `allowedAcceptor` | address | `0x0` = anyone, otherwise only this address can accept |
| `proposer` | address | Signer, or `msg.sender` of `makeProposal` |
| `proposerSpecHash` | bytes32 | **Offers:** `keccak256(abi.encode(address sourceOfFunds))`, which is mandatory. **Requests:** `0x0`. |
| `isOffer` | bool | `true`: the proposer lends. `false`: the proposer borrows. |
| `refinancingLoanId` | uint256 | `0` for normal proposals. A non-zero value restricts the proposal to refinancing that loan. An **offer** with 0 may also refinance any loan. |
| `nonceSpace` | uint256 | Must equal `PWNRevokedNonce.currentNonceSpace(proposer)` at accept time |
| `nonce` | uint256 | Any value. Reuse one nonce across proposals to make them mutually exclusive. |
| `loanContract` | address | `PWNSimpleLoan` (`0x719A69d0dc67bd3Aa7648D4694081B3c87952797`) |

EIP-712 domain for a proposal: `EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)`, where `verifyingContract` is **that proposal contract's address on that chain**.

---

## Simple: `PWNSimpleLoanSimpleProposal`

- Domain: `name "PWNSimpleLoanSimpleProposal"`, `version "1.3"`.
- Address: `0xe624E7D33baC728bE2bdB606Da0018B6E05A84D9`.

```
Proposal(uint8 collateralCategory,address collateralAddress,uint256 collateralId,uint256 collateralAmount,bool checkCollateralStateFingerprint,bytes32 collateralStateFingerprint,address creditAddress,uint256 creditAmount,uint256 availableCreditLimit,bytes32 utilizedCreditId,uint256 fixedInterestAmount,uint24 accruingInterestAPR,uint32 durationOrDate,uint40 expiration,address allowedAcceptor,address proposer,bytes32 proposerSpecHash,bool isOffer,uint256 refinancingLoanId,uint256 nonceSpace,uint256 nonce,address loanContract)
```

- **Acceptor values:** none. `proposalData = abi.encode(Proposal)`.
- **Terms:** collateral = `{category, address, collateralId, collateralAmount}`; credit = `creditAmount`.
- With `availableCreditLimit > 0` the same exact deal can be accepted repeatedly, each time using `creditAmount`, until the limit is reached. This works for fungible collateral.
- This is the only type that is practical for refinancing, because the collateral is identical.

## List: `PWNSimpleLoanListProposal`

- Domain: `name "PWNSimpleLoanListProposal"`, `version "1.3"`.
- Address: `0x7160Ec33788Df9AFb8AAEe777e7Ae21151B51eDd`.

```
Proposal(uint8 collateralCategory,address collateralAddress,bytes32 collateralIdsWhitelistMerkleRoot,uint256 collateralAmount,bool checkCollateralStateFingerprint,bytes32 collateralStateFingerprint,address creditAddress,uint256 creditAmount,uint256 availableCreditLimit,bytes32 utilizedCreditId,uint256 fixedInterestAmount,uint24 accruingInterestAPR,uint32 durationOrDate,uint40 expiration,address allowedAcceptor,address proposer,bytes32 proposerSpecHash,bool isOffer,uint256 refinancingLoanId,uint256 nonceSpace,uint256 nonce,address loanContract)
```

- **Acceptor values:** `ProposalValues { uint256 collateralId; bytes32[] merkleInclusionProof; }`. `proposalData = abi.encode(Proposal, ProposalValues)`.
- **Whitelist root:**
  - `collateralIdsWhitelistMerkleRoot == 0x0`: any id of the collection is accepted (a collection offer). Pass an empty proof.
  - Otherwise each leaf is `keccak256(abi.encodePacked(uint256 id))`, and the tree hashes sorted pairs (OpenZeppelin `MerkleProof.verify`). A single-element tree has `root = leaf` and an empty proof.
  - **Do not** use `@openzeppelin/merkle-tree` `StandardMerkleTree`: its leaves are double-hashed `abi.encode`. Use `SimpleMerkleTree` with pre-hashed leaves, or `merkleTree(ids.map(collateralIdLeaf))` from `scripts/pwn-v1.3.ts`.
- **Typical use:** the lender offers N credit for any one NFT from a set. Combine it with `availableCreditLimit = k * creditAmount` so k NFTs can be financed.
- Error: `CollateralIdNotWhitelisted(id)`.

## Elastic: `PWNSimpleLoanElasticProposal`

- Domain: `name "PWNSimpleLoanElasticProposal"`, `version "1.1"`.
- Address: `0xeC6390D4B22FFfD22E5C5FDB56DaF653C3Cd0626`.

```
Proposal(uint8 collateralCategory,address collateralAddress,uint256 collateralId,bool checkCollateralStateFingerprint,bytes32 collateralStateFingerprint,address creditAddress,uint256 creditPerCollateralUnit,uint256 minCreditAmount,uint256 availableCreditLimit,bytes32 utilizedCreditId,uint256 fixedInterestAmount,uint24 accruingInterestAPR,uint32 durationOrDate,uint40 expiration,address allowedAcceptor,address proposer,bytes32 proposerSpecHash,bool isOffer,uint256 refinancingLoanId,uint256 nonceSpace,uint256 nonce,address loanContract)
```

- **Acceptor values:** `ProposalValues { uint256 creditAmount; }`.
- **Rules:**
  - `minCreditAmount > 0` is required (`MinCreditAmountNotSet`).
  - `creditAmount >= minCreditAmount` (`InsufficientCreditAmount`).
  - `creditPerCollateralUnit != 0` (`ZeroCreditPerCollateralUnit`).
- **Collateral:** `collateralAmount = floor(creditAmount * 1e38 / creditPerCollateralUnit)`.
- **Setting the ratio:** `creditPerCollateralUnit = creditBaseUnits * 1e38 / collateralBaseUnits`. Example: 1500 USDC per 1 WETH is `1500e6 * 1e38 / 1e18 = 1.5e29`.
- **On-chain helper:** `getCollateralAmount(creditAmount, creditPerCollateralUnit)`.
- **Typical use:** a lender "pool" offer with `availableCreditLimit = total`. Many borrowers draw any size `>= minCreditAmount`.

## Elastic Chainlink: `PWNSimpleLoanElasticChainlinkProposal`

- Domain: `name "PWNSimpleLoanElasticChainlinkProposal"`, `version "1.0"`.
- Address is **per chain**: see `assets/deployments.json` key `simpleLoanElasticChainlinkProposal`. It is not deployed on 130, 480 or 57073.

```
Proposal(uint8 collateralCategory,address collateralAddress,uint256 collateralId,bool checkCollateralStateFingerprint,bytes32 collateralStateFingerprint,address creditAddress,address[] feedIntermediaryDenominations,bool[] feedInvertFlags,uint256 loanToValue,uint256 minCreditAmount,uint256 availableCreditLimit,bytes32 utilizedCreditId,uint256 fixedInterestAmount,uint24 accruingInterestAPR,uint32 durationOrDate,uint40 expiration,address allowedAcceptor,address proposer,bytes32 proposerSpecHash,bool isOffer,uint256 refinancingLoanId,uint256 nonceSpace,uint256 nonce,address loanContract)
```

- **Acceptor values:** `ProposalValues { uint256 creditAmount; }`.
- **Rules:** `minCreditAmount > 0` and `creditAmount >= minCreditAmount`.
- **Collateral:** `collateral = creditAmount × price(credit in collateral) / (loanToValue / 1e4)`, decimal-adjusted, with the price read from Chainlink at acceptance. Details are in [chainlink.md](chainlink.md).
- **Arrays in EIP-712:** the contract hashes `keccak256(abi.encodePacked(address[]))` and `keccak256(abi.encodePacked(bool[]))`. Packed arrays pad each element to 32 bytes, which is exactly the EIP-712 array encoding, so standard `eth_signTypedData_v4` works. Verified on a fork.
- **On-chain quote:** `getCollateralAmount(creditAddress, creditAmount, collateralAddress, feedIntermediaryDenominations, feedInvertFlags, loanToValue)`. Use it before accepting, and add slippage to the collateral approval.

## Dutch Auction: `PWNSimpleLoanDutchAuctionProposal`

- Domain: `name "PWNSimpleLoanDutchAuctionProposal"`, `version "1.1"`.
- Address: `0x1b1394F436cAeaE139131E9bca6f5d5A2A7e1369`.

```
Proposal(uint8 collateralCategory,address collateralAddress,uint256 collateralId,uint256 collateralAmount,bool checkCollateralStateFingerprint,bytes32 collateralStateFingerprint,address creditAddress,uint256 minCreditAmount,uint256 maxCreditAmount,uint256 availableCreditLimit,bytes32 utilizedCreditId,uint256 fixedInterestAmount,uint24 accruingInterestAPR,uint32 durationOrDate,uint40 auctionStart,uint40 auctionDuration,address allowedAcceptor,address proposer,bytes32 proposerSpecHash,bool isOffer,uint256 refinancingLoanId,uint256 nonceSpace,uint256 nonce,address loanContract)
```

- There is **no `expiration` field**. The proposal is acceptable during `[auctionStart, auctionStart + auctionDuration + 60)`; after that it reverts with `Expired`, and before `auctionStart` with `AuctionNotInProgress`.
- **Rules:**
  - `auctionDuration >= 60` and `auctionDuration % 60 == 0` (`InvalidAuctionDuration`, `AuctionDurationNotInFullMinutes`).
  - `maxCreditAmount > minCreditAmount` (`InvalidCreditAmountRange`).
- **Price path:**

  ```
  delta  = (max - min) * floor((now - auctionStart) / 60) / (auctionDuration / 60)
  credit = isOffer ? min + delta : max - delta
  ```

  - An offer's credit rises from min to max: the lender raises their bid until a borrower takes it.
  - A request's credit falls from max to min: the borrower lowers the amount asked until a lender funds it.
  - The final value holds for one extra minute.
- **Acceptor values:** `ProposalValues { uint256 intendedCreditAmount; uint256 slippage; }`. At execution the auction amount must be:
  - offer: in `[intended, intended + slippage]`;
  - request: in `[intended - slippage, intended]`;
  - otherwise `InvalidCreditAmount(auction, intended, slippage)`.
- **On-chain helper:** `getCreditAmount(proposal, timestamp)`. Compute it for the expected inclusion time and choose the slippage to cover a minute or two.
- `collateralAmount` is fixed.

---

## Picking values

| Goal | Settings |
|---|---|
| One-shot offer | `availableCreditLimit 0`, random nonce |
| Offer reusable up to X | `availableCreditLimit X`, a fresh random `utilizedCreditId` (e.g. `keccak256(proposer, salt)`) |
| "Either this or that" (e.g. USDC **or** USDT credit) | Same nonce, `availableCreditLimit 0` on both. Accepting one revokes the nonce. |
| Shared budget across several multi-use offers | Same `utilizedCreditId` and the same `availableCreditLimit` on each |
| Private deal | `allowedAcceptor = counterparty` |
| Fixed maturity date | `durationOrDate = unixTimestamp` (> 1e9) |
| Zero-interest loan | `fixedInterestAmount 0`, `accruingInterestAPR 0` (allowed) |
