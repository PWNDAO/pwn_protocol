# PWN v1.3 custom errors

Generated from the compiled v1.3 ABIs (`src/` and `lib/MultiToken`).
- `simpleLoanAbi` and `proposalAbi(kind)` in `scripts/pwn-v1.3.ts` include all of them, so viem decodes reverts by name.
- With cast: `cast decode-error <revert data> --sig "<Error(types)>"`, or look the selector up below.
- Reverts raised inside the proposal contract or the Chainlink library bubble up unchanged through `createLOAN`.
- String reverts: `Feed not found` comes from the Chainlink feed registry (the pair is not registered). `SafeERC20: ...` / `ERC20: ...` mean a missing approval or balance.

| Selector | Error | Typical cause / fix |
|---|---|---|
| `0x4d56343a` | `AcceptorIsProposer(address addr)` | You tried to accept your own proposal. Use a different account. |
| `0x1725d64a` | `AddressMissingHubTag(address addr, bytes32 tag)` | The `proposalContract` (or the proposal's `loanContract`) is not an active PWN contract. Wrong address, or a deprecated version. |
| `0xcba6bbe0` | `AuctionDurationNotInFullMinutes(uint256 current)` | Dutch: `auctionDuration % 60 != 0`. |
| `0x7eb6cbd9` | `AuctionNotInProgress(uint256 currentTimestamp, uint256 auctionStart)` | Dutch: `now < auctionStart`. |
| `0x366bb281` | `AvailableCreditLimitExceeded(address owner, bytes32 id, uint256 utilized, uint256 limit)` | Multi-use proposal: `utilizedCredit + creditAmount > availableCreditLimit`. Accept a smaller amount, or the proposal is used up. |
| `0x8a210018` | `CallerIsNotStatedProposer(address addr)` | `makeProposal` sent from an address other than `proposal.proposer`. |
| `0xf8932b2d` | `CallerMissingHubTag(bytes32 tag)` | Internal access control (Hub/LOAN token). An end user should never hit it. |
| `0xc0eb92aa` | `CallerNotAllowedAcceptor(address current, address allowed)` | `allowedAcceptor` is set to someone else. |
| `0xa4ce7f29` | `CallerNotLoanContract(address caller, address loanContract)` | `acceptProposal` was called directly, or `proposal.loanContract` is not the `PWNSimpleLoan` you called. |
| `0x54147b02` | `CallerNotLOANTokenHolder()` | `claimLOAN` from an address that does not hold the LOAN token. |
| `0xedd7338f` | `CallerNotVault()` | Internal (`tryClaimRepaidLOAN`). |
| `0xf6b4f42e` | `ChainlinkFeedPriceTooOld(address feed, uint256 updatedAt)` | A feed on the path was not updated within 1 day (also happens after warping a fork). |
| `0xdb2ca651` | `ChainlinkFeedReturnedNegativePrice(address feed, int256 price, uint256 updatedAt)` | A feed answered < 0. |
| `0x36cb02c7` | `ChainlinkInvalidInputLenghts()` | `feedInvertFlags.length != feedIntermediaryDenominations.length + 1`. |
| `0x54eb3324` | `CollateralIdNotWhitelisted(uint256 id)` | List: wrong id or wrong proof. Leaf = `keccak256(abi.encodePacked(id))`, sorted-pair tree. |
| `0xe5084aed` | `DefaultDateInPast(uint32 defaultDate, uint32 current)` | `durationOrDate` is a timestamp (> 1e9) that has already passed. |
| `0xaa2fd925` | `Expired(uint256 current, uint256 expiration)` | Proposal or extension `expiration <= now`, or the Dutch auction window is over. |
| `0xf52960e8` | `GracePeriodNotOver(uint256 timeSinceUp, uint256 gracePeriod)` | L2 sequencer came back up 10 minutes ago or less. |
| `0x8bff8a7a` | `IncompleteTransfer()` | The balance change did not match the amount: fee-on-transfer or rebasing token. |
| `0xd0b75397` | `InsufficientCreditAmount(uint256 current, uint256 limit)` | Elastic/Chainlink: `creditAmount < minCreditAmount`. |
| `0xfb8adc50` | `InterestAPROutOfBounds(uint256 current, uint256 limit)` | `accruingInterestAPR > 16e6`. |
| `0x4aa6900e` | `IntermediaryDenominationsOutOfBounds(uint256 current, uint256 limit)` | More than 4 intermediary denominations. |
| `0xe860e0dd` | `InvalidAuctionDuration(uint256 current, uint256 limit)` | Dutch: `auctionDuration < 60`. |
| `0x3840fc01` | `InvalidCollateralStateFingerprint(bytes32 current, bytes32 proposed)` | The collateral NFT state changed since the proposal was made. |
| `0xe12aeae7` | `InvalidComputerContract(address computer, address asset)` | Config admin only. |
| `0xdd218870` | `InvalidCreditAmountRange(uint256 minCreditAmount, uint256 maxCreditAmount)` | Dutch: `maxCreditAmount <= minCreditAmount`. |
| `0xfacf997b` | `InvalidCreditAmount(uint256 auctionCreditAmount, uint256 intendedCreditAmount, uint256 slippage)` | Dutch: the auction amount at execution is outside the acceptor's `[intended, intended±slippage]` window. Re-read and widen the slippage. |
| `0x387a058b` | `InvalidDuration(uint256 current, uint256 limit)` | Loan duration < 10 minutes (also when a `durationOrDate` timestamp is less than 10 minutes away). |
| `0x9d29f3a9` | `InvalidExtensionCaller()` | `extendLOAN` caller is neither the borrower nor the LOAN holder. |
| `0x342d5662` | `InvalidExtensionDuration(uint256 duration, uint256 limit)` | Extension `duration` is outside 1–90 days. |
| `0x03e2f438` | `InvalidExtensionSigner(address allowed, address current)` | Extension proposer is the caller's own side; the counterparty must be the proposer. Also thrown by `makeExtensionProposal` when `msg.sender != proposer`. |
| `0xf6696bd5` | `InvalidFeeValue(uint256 fee, uint256 limit)` | Config admin only. |
| `0x7016bd9b` | `InvalidInputData()` | Hub admin only. |
| `0x6311eada` | `InvalidLenderSpecHash(bytes32 current, bytes32 expected)` | The offer's `proposerSpecHash` != `keccak256(abi.encode(lenderSpec.sourceOfFunds))`. Usually an offer published with `0x0`: it can never be accepted, so ask the lender to republish. Otherwise pass the right `sourceOfFunds`. |
| `0xe8ed1892` | `InvalidLoanContractCaller()` | Internal (LOAN token mint/burn). |
| `0x0642c7c2` | `InvalidMultiTokenAsset(uint8 category, address addr, uint256 id, uint256 amount)` | Asset fails MultiToken validation: wrong category for the token, ERC20 with id != 0, ERC721 with amount != 0, or not a contract. |
| `0xf496df2e` | `InvalidRefinancingLoanId(uint256 refinancingLoanId)` | The proposal's `refinancingLoanId` does not fit: non-zero on a fresh loan, or a mismatch on a refinance (only offers with 0 can refinance any loan). |
| `0x0e96aab8` | `InvalidSignature(address signer, bytes32 digest)` | Signature does not recover to `proposer`: wrong domain, version, chainId, verifyingContract or field order, or the proposer has code (Safe / EIP-7702) and `isValidSignature` rejected it.  |
| `0x2c33b568` | `InvalidSignatureLength(uint256 length)` | EOA signature is not 64 or 65 bytes. Typical case: `signature: 0x` for a proposal that was never made on-chain, or whose struct differs from what was passed to `makeProposal` (any field change gives a new hash that is not in `proposalsMade`). Recompute the hash and check `proposalsMade(hash)`. |
| `0x5f2a4d86` | `InvalidSourceOfFunds(address sourceOfFunds)` | `sourceOfFunds` is neither the lender nor a pool with a registered adapter. |
| `0xfe6001e8` | `L2SequencerDown()` | L2 sequencer uptime feed reports down. |
| `0x1e3cd615` | `LoanDefaulted(uint40 timestap)` | `repayLOAN` or refinance at or after `defaultTimestamp`. |
| `0x499174ef` | `LoanNotAutoclaimable()` | Internal: the LOAN holder is not the original lender (caught; the loan waits for a claim). |
| `0x00b7b97e` | `LoanNotRepaid()` | Internal. |
| `0x31fe4d5d` | `LoanNotRunning()` | Repay or refinance a loan that is not in status 2 (already repaid, awaiting claim). |
| `0x1062e18f` | `LoanRepaid()` | `extendLOAN` on a repaid loan (status 3). |
| `0x8e80f958` | `LoanRunning()` | `claimLOAN` before default on a running loan. |
| `0xde191c82` | `MinCreditAmountNotSet()` | Elastic/Chainlink proposal with `minCreditAmount == 0`: the proposal is unusable. |
| `0xf3c09363` | `MissingStateFingerprintComputer()` | `checkCollateralStateFingerprint` on an asset with neither ERC-5646 nor a registered computer. |
| `0xea3651f8` | `NonceAlreadyRevoked(address addr, uint256 nonceSpace, uint256 nonce)` | Revoking a nonce twice (also via `callerSpec.revokeNonce`). |
| `0x4211860a` | `NonceNotUsable(address addr, uint256 nonceSpace, uint256 nonce)` | The proposal (or extension) nonce is revoked: accepted single-use, cancelled, sibling accepted, or the nonce space was bumped. |
| `0x35cee395` | `NonExistingLoan()` | Loan id never existed or is already closed (status 0). |
| `0xd4b919f7` | `RefinanceBorrowerMismatch(address currentBorrower, address newBorrower)` | The new terms' borrower is not the original borrower. |
| `0x5d6ec6dc` | `RefinanceCollateralMismatch()` | The new collateral is not exactly identical (category, address, id, amount). |
| `0xbf0c18c2` | `RefinanceCreditMismatch()` | Different credit token, or a zero amount, on refinance. |
| `0xb598690b` | `ReservedCategoryValue()` | Category registry admin. |
| `0xb251f346` | `UnsupportedCategory(uint8 categoryValue)` | Category value > 3. |
| `0x82a1dea1` | `UnsupportedTransferFunction()` | Tokens sent to `PWNSimpleLoan` directly (it only accepts its own pulls). |
| `0xbb773373` | `VaultTransferSameSourceAndDestination(address addr)` | Transfer whose source equals its destination, e.g. borrower == lender via a pool, or a loan whose borrower is `PWNSimpleLoan`. |
| `0xb6414539` | `ZeroCreditPerCollateralUnit()` | Elastic: `creditPerCollateralUnit == 0`. |
| `0xbf67d0ce` | `ZeroFeeCollector()` | Config admin only. |
| `0xa9fcf0f5` | `ZeroLoanContract()` | Internal (LOAN token). |

**Most common when accepting:**
- `InvalidSignature` (wrong domain or version: Elastic is "1.1", Chainlink "1.0", Dutch "1.1", Simple and List "1.3");
- `InvalidLenderSpecHash` (offer published with a zero `proposerSpecHash`);
- `NonceNotUsable`;
- `Expired`;
- `AvailableCreditLimitExceeded`;
- an ERC20 allowance/balance revert from the counterparty: they moved funds or reduced their approval.
