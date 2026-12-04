// PWN protocol v1.3 helpers for viem (TypeScript, no other dependencies).
// Self-contained: copy into a project that has `viem@2` installed.
// Every helper mirrors the Solidity in PWNDAO/pwn_protocol (branch master, VERSION "1.3").
import {
  type Address,
  type Hex,
  encodeAbiParameters,
  encodePacked,
  hashTypedData,
  keccak256,
  parseAbi,
  parseAbiParameters,
  toHex,
  zeroAddress,
  zeroHash,
} from 'viem'

/* ------------------------------------------------------------------ */
/*  Addresses                                                          */
/* ------------------------------------------------------------------ */

// Same address on every chain in V1_3_CHAINS (see assets/deployments.json).
export const PWN = {
  hub: '0x37807A2F031b3B44081F4b21500E5D70EbaDAdd5',
  config: '0xd52a2898d61636bB3eEF0d145f05352FF543bdCC',
  loanToken: '0x4440C069272cC34b80C7B11bEE657D0349Ba9C23',
  revokedNonce: '0x972204fF33348ee6889B2d0A3967dB67d7b08e4c',
  utilizedCredit: '0x8E6F44DEa3c11d69C63655BDEcbA25Fa986BCE9D',
  categoryRegistry: '0xbB2168d5546A94AE2DA9254e63D88F7f137B2534',
  simpleLoan: '0x719A69d0dc67bd3Aa7648D4694081B3c87952797',
  simpleProposal: '0xe624E7D33baC728bE2bdB606Da0018B6E05A84D9',
  listProposal: '0x7160Ec33788Df9AFb8AAEe777e7Ae21151B51eDd',
  elasticProposal: '0xeC6390D4B22FFfD22E5C5FDB56DaF653C3Cd0626',
  dutchAuctionProposal: '0x1b1394F436cAeaE139131E9bca6f5d5A2A7e1369',
} as const satisfies Record<string, Address>

// Chains where the shared loan and proposal addresses above are deployed (from assets/deployments.json).
// Cronos 25 is outside the README's chain list: verify on-chain before using it.
// Unichain Sepolia 1301 has no loan or proposal contracts.
export const V1_3_CHAINS: readonly number[] = [1, 10, 25, 56, 100, 130, 137, 146, 480, 8453, 42161, 42220, 57073, 59144, 11155111]

// Elastic Chainlink proposal has per-chain constructor args, so per-chain addresses.
// Chains missing here (Cronos 25, Unichain 130, World Chain 480, Ink 57073) have no deployment.
export const ELASTIC_CHAINLINK_PROPOSAL: Record<number, Address> = {
  1: '0xBA58E16BE93dAdcBB74a194bDfD9E5933b24016B',
  10: '0xC267A16836D475561b37e7166ABeB92d876C8A3c',
  56: '0x79E1D066131C93610475C9AAEe3De861A8Cd2B71',
  100: '0x1719591db6AD58643aD4804eF8C2f2E51768C30E',
  137: '0x5A8164910e995781C154fb092653752cE6BCDCA7',
  146: '0xc2bCAFB3bf06FCeb54ae1f3902d6EEe020a4478B',
  8453: '0xB6E4B8Ba8E26ac8d4979a8227DAda26bD3Ac9A10',
  42161: '0xc566994F7c9D65C58a8f0C16F91b00Da6aE32BB6',
  42220: '0x53fb85416cAeEE7f4d142F88685e2094f6E9E985',
  59144: '0x8E9955B34606f601491c14d5cc8247F5E0477ff1',
  11155111: '0xC46170F43b97faE1A8B507d6fdDaFfBb7527D61B',
}

// Chainlink denomination pseudo-addresses used in `feedIntermediaryDenominations`.
export const DENOMINATION = {
  ETH: '0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE',
  BTC: '0xbBbBBBBbbBBBbbbBbbBbbbbBBbBbbbbBbBbbBBbB',
  USD: '0x0000000000000000000000000000000000000348',
} as const satisfies Record<string, Address>

export const Category = { ERC20: 0, ERC721: 1, ERC1155: 2, CryptoKitties: 3 } as const

/* ------------------------------------------------------------------ */
/*  Proposal structs (field order == Solidity == EIP-712 type)         */
/* ------------------------------------------------------------------ */

type Base = {
  collateralCategory: number
  collateralAddress: Address
  checkCollateralStateFingerprint: boolean
  collateralStateFingerprint: Hex
  creditAddress: Address
  availableCreditLimit: bigint
  utilizedCreditId: Hex
  fixedInterestAmount: bigint
  accruingInterestAPR: number // 2 decimals: 1000 = 10.00 %
  durationOrDate: number // seconds if <= 1e9, else unix timestamp of loan end
  allowedAcceptor: Address
  proposer: Address
  proposerSpecHash: Hex
  isOffer: boolean
  refinancingLoanId: bigint
  nonceSpace: bigint
  nonce: bigint
  loanContract: Address
}
export type SimpleProposal = Base & { collateralId: bigint; collateralAmount: bigint; creditAmount: bigint; expiration: number }
export type ListProposal = Base & { collateralIdsWhitelistMerkleRoot: Hex; collateralAmount: bigint; creditAmount: bigint; expiration: number }
export type ElasticProposal = Base & { collateralId: bigint; creditPerCollateralUnit: bigint; minCreditAmount: bigint; expiration: number }
export type ElasticChainlinkProposal = Base & {
  collateralId: bigint
  feedIntermediaryDenominations: Address[]
  feedInvertFlags: boolean[]
  loanToValue: bigint // 4 decimals: 7500 = 75 %
  minCreditAmount: bigint
  expiration: number
}
export type DutchAuctionProposal = Base & {
  collateralId: bigint
  collateralAmount: bigint
  minCreditAmount: bigint
  maxCreditAmount: bigint
  auctionStart: number
  auctionDuration: number
}

const HEAD = 'uint8 collateralCategory,address collateralAddress'
const FP = 'bool checkCollateralStateFingerprint,bytes32 collateralStateFingerprint,address creditAddress'
const LIMIT = 'uint256 availableCreditLimit,bytes32 utilizedCreditId,uint256 fixedInterestAmount,uint24 accruingInterestAPR,uint32 durationOrDate'
const TAIL = 'address allowedAcceptor,address proposer,bytes32 proposerSpecHash,bool isOffer,uint256 refinancingLoanId,uint256 nonceSpace,uint256 nonce,address loanContract'

// Solidity struct bodies, used for EIP-712 types and ABI encoding.
const STRUCT = {
  simple: `${HEAD},uint256 collateralId,uint256 collateralAmount,${FP},uint256 creditAmount,${LIMIT},uint40 expiration,${TAIL}`,
  list: `${HEAD},bytes32 collateralIdsWhitelistMerkleRoot,uint256 collateralAmount,${FP},uint256 creditAmount,${LIMIT},uint40 expiration,${TAIL}`,
  elastic: `${HEAD},uint256 collateralId,${FP},uint256 creditPerCollateralUnit,uint256 minCreditAmount,${LIMIT},uint40 expiration,${TAIL}`,
  elasticChainlink: `${HEAD},uint256 collateralId,${FP},address[] feedIntermediaryDenominations,bool[] feedInvertFlags,uint256 loanToValue,uint256 minCreditAmount,${LIMIT},uint40 expiration,${TAIL}`,
  dutchAuction: `${HEAD},uint256 collateralId,uint256 collateralAmount,${FP},uint256 minCreditAmount,uint256 maxCreditAmount,${LIMIT},uint40 auctionStart,uint40 auctionDuration,${TAIL}`,
} as const

// Acceptor-supplied values appended to proposalData (Simple has none).
const VALUES = {
  list: 'uint256 collateralId,bytes32[] merkleInclusionProof',
  elastic: 'uint256 creditAmount',
  elasticChainlink: 'uint256 creditAmount',
  dutchAuction: 'uint256 intendedCreditAmount,uint256 slippage',
} as const

export type ProposalKind = keyof typeof STRUCT

// EIP-712 domain name/version per proposal contract (version != loan VERSION for some!).
export const DOMAIN: Record<ProposalKind, { name: string; version: string }> = {
  simple: { name: 'PWNSimpleLoanSimpleProposal', version: '1.3' },
  list: { name: 'PWNSimpleLoanListProposal', version: '1.3' },
  elastic: { name: 'PWNSimpleLoanElasticProposal', version: '1.1' },
  elasticChainlink: { name: 'PWNSimpleLoanElasticChainlinkProposal', version: '1.0' },
  dutchAuction: { name: 'PWNSimpleLoanDutchAuctionProposal', version: '1.1' },
}

export function proposalContract(kind: ProposalKind, chainId: number): Address {
  if (!V1_3_CHAINS.includes(chainId)) throw new Error(`PWN v1.3 loan and proposal contracts are not deployed on chain ${chainId}`)
  switch (kind) {
    case 'simple': return PWN.simpleProposal
    case 'list': return PWN.listProposal
    case 'elastic': return PWN.elasticProposal
    case 'dutchAuction': return PWN.dutchAuctionProposal
    case 'elasticChainlink': {
      const a = ELASTIC_CHAINLINK_PROPOSAL[chainId]
      if (!a) throw new Error(`Elastic Chainlink proposal not deployed on chain ${chainId}`)
      return a
    }
  }
}

function fields(body: string) {
  return body.split(',').map((f) => {
    const [type, name] = f.trim().split(' ')
    return { name, type }
  })
}

/** EIP-712 typed data for signing an off-chain proposal (works with any wallet's eth_signTypedData_v4). */
export function proposalTypedData(kind: ProposalKind, chainId: number, proposal: Record<string, unknown>) {
  return {
    domain: { ...DOMAIN[kind], chainId, verifyingContract: proposalContract(kind, chainId) },
    types: { Proposal: fields(STRUCT[kind]) },
    primaryType: 'Proposal' as const,
    message: proposal,
  }
}

/** Proposal hash == `getProposalHash(proposal)` on the proposal contract == the EIP-712 digest that is signed. */
export function proposalHash(kind: ProposalKind, chainId: number, proposal: Record<string, unknown>): Hex {
  return hashTypedData(proposalTypedData(kind, chainId, proposal) as any)
}

/** `proposalData` for createLOAN: abi.encode(proposal) for simple, abi.encode(proposal, values) otherwise. */
export function encodeProposalData(kind: ProposalKind, proposal: Record<string, unknown>, values?: Record<string, unknown>): Hex {
  const p = parseAbiParameters(`(${STRUCT[kind]})`)
  if (kind === 'simple') return encodeAbiParameters(p, [proposal] as any)
  if (!values) throw new Error(`${kind} proposal needs acceptor values`)
  const v = parseAbiParameters(`(${STRUCT[kind]}),(${VALUES[kind as Exclude<ProposalKind, 'simple'>]})`)
  return encodeAbiParameters(v, [proposal, values] as any)
}

/** ABI for `makeProposal(Proposal)` (on-chain proposal) of a given proposal contract. */
export function proposalAbi(kind: ProposalKind) {
  return [...parseAbi([
    `struct Proposal { ${STRUCT[kind].replaceAll(',', '; ')}; }`,
    'function makeProposal(Proposal proposal) returns (bytes32 proposalHash)',
    'function getProposalHash(Proposal proposal) view returns (bytes32)',
    'function proposalsMade(bytes32) view returns (bool)',
    'function revokeNonce(uint256 nonceSpace, uint256 nonce)',
    'event ProposalMade(bytes32 indexed proposalHash, address indexed proposer, Proposal proposal)',
  ]), ...pwnErrorsAbi]
}

/** Every custom error in v1.3 (loan, proposals, nonce, credit, vault, Chainlink, MultiToken, signature checker). Merge into any ABI so viem decodes reverts. */
export const pwnErrorsAbi = parseAbi([
  'error AcceptorIsProposer(address addr)',
  'error AddressMissingHubTag(address addr, bytes32 tag)',
  'error AuctionDurationNotInFullMinutes(uint256 current)',
  'error AuctionNotInProgress(uint256 currentTimestamp, uint256 auctionStart)',
  'error AvailableCreditLimitExceeded(address owner, bytes32 id, uint256 utilized, uint256 limit)',
  'error CallerIsNotStatedProposer(address addr)',
  'error CallerMissingHubTag(bytes32 tag)',
  'error CallerNotAllowedAcceptor(address current, address allowed)',
  'error CallerNotLoanContract(address caller, address loanContract)',
  'error CallerNotLOANTokenHolder()',
  'error CallerNotVault()',
  'error ChainlinkFeedPriceTooOld(address feed, uint256 updatedAt)',
  'error ChainlinkFeedReturnedNegativePrice(address feed, int256 price, uint256 updatedAt)',
  'error ChainlinkInvalidInputLenghts()',
  'error CollateralIdNotWhitelisted(uint256 id)',
  'error DefaultDateInPast(uint32 defaultDate, uint32 current)',
  'error Expired(uint256 current, uint256 expiration)',
  'error GracePeriodNotOver(uint256 timeSinceUp, uint256 gracePeriod)',
  'error IncompleteTransfer()',
  'error InsufficientCreditAmount(uint256 current, uint256 limit)',
  'error InterestAPROutOfBounds(uint256 current, uint256 limit)',
  'error IntermediaryDenominationsOutOfBounds(uint256 current, uint256 limit)',
  'error InvalidAuctionDuration(uint256 current, uint256 limit)',
  'error InvalidCollateralStateFingerprint(bytes32 current, bytes32 proposed)',
  'error InvalidComputerContract(address computer, address asset)',
  'error InvalidCreditAmountRange(uint256 minCreditAmount, uint256 maxCreditAmount)',
  'error InvalidCreditAmount(uint256 auctionCreditAmount, uint256 intendedCreditAmount, uint256 slippage)',
  'error InvalidDuration(uint256 current, uint256 limit)',
  'error InvalidExtensionCaller()',
  'error InvalidExtensionDuration(uint256 duration, uint256 limit)',
  'error InvalidExtensionSigner(address allowed, address current)',
  'error InvalidFeeValue(uint256 fee, uint256 limit)',
  'error InvalidInputData()',
  'error InvalidLenderSpecHash(bytes32 current, bytes32 expected)',
  'error InvalidLoanContractCaller()',
  'error InvalidMultiTokenAsset(uint8 category, address addr, uint256 id, uint256 amount)',
  'error InvalidRefinancingLoanId(uint256 refinancingLoanId)',
  'error InvalidSignature(address signer, bytes32 digest)',
  'error InvalidSignatureLength(uint256 length)',
  'error InvalidSourceOfFunds(address sourceOfFunds)',
  'error L2SequencerDown()',
  'error LoanDefaulted(uint40 timestap)',
  'error LoanNotAutoclaimable()',
  'error LoanNotRepaid()',
  'error LoanNotRunning()',
  'error LoanRepaid()',
  'error LoanRunning()',
  'error MinCreditAmountNotSet()',
  'error MissingStateFingerprintComputer()',
  'error NonceAlreadyRevoked(address addr, uint256 nonceSpace, uint256 nonce)',
  'error NonceNotUsable(address addr, uint256 nonceSpace, uint256 nonce)',
  'error NonExistingLoan()',
  'error RefinanceBorrowerMismatch(address currentBorrower, address newBorrower)',
  'error RefinanceCollateralMismatch()',
  'error RefinanceCreditMismatch()',
  'error ReservedCategoryValue()',
  'error UnsupportedCategory(uint8 categoryValue)',
  'error UnsupportedTransferFunction()',
  'error VaultTransferSameSourceAndDestination(address addr)',
  'error ZeroCreditPerCollateralUnit()',
  'error ZeroFeeCollector()',
  'error ZeroLoanContract()',
])

/* ------------------------------------------------------------------ */
/*  Loan contract                                                      */
/* ------------------------------------------------------------------ */

export const simpleLoanAbi = [...parseAbi([
  'struct ProposalSpec { address proposalContract; bytes proposalData; bytes32[] proposalInclusionProof; bytes signature; }',
  'struct LenderSpec { address sourceOfFunds; }',
  'struct CallerSpec { uint256 refinancingLoanId; bool revokeNonce; uint256 nonce; }',
  'struct Asset { uint8 category; address assetAddress; uint256 id; uint256 amount; }',
  'struct Terms { address lender; address borrower; uint32 duration; Asset collateral; Asset credit; uint256 fixedInterestAmount; uint24 accruingInterestAPR; bytes32 lenderSpecHash; bytes32 borrowerSpecHash; }',
  'struct ExtensionProposal { uint256 loanId; address compensationAddress; uint256 compensationAmount; uint40 duration; uint40 expiration; address proposer; uint256 nonceSpace; uint256 nonce; }',
  'function createLOAN(ProposalSpec proposalSpec, LenderSpec lenderSpec, CallerSpec callerSpec, bytes extra) returns (uint256 loanId)',
  'function repayLOAN(uint256 loanId)',
  'function claimLOAN(uint256 loanId)',
  'function loanRepaymentAmount(uint256 loanId) view returns (uint256)',
  'function getLOAN(uint256 loanId) view returns (uint8 status, uint40 startTimestamp, uint40 defaultTimestamp, address borrower, address originalLender, address loanOwner, uint24 accruingInterestAPR, uint256 fixedInterestAmount, Asset credit, Asset collateral, address originalSourceOfFunds, uint256 repaymentAmount)',
  'function getLenderSpecHash(LenderSpec lenderSpec) pure returns (bytes32)',
  'function makeExtensionProposal(ExtensionProposal extension)',
  'function extendLOAN(ExtensionProposal extension, bytes signature)',
  'function getExtensionHash(ExtensionProposal extension) view returns (bytes32)',
  'function extensionProposalsMade(bytes32) view returns (bool)',
  'event LOANCreated(uint256 indexed loanId, bytes32 indexed proposalHash, address indexed proposalContract, uint256 refinancingLoanId, Terms terms, LenderSpec lenderSpec, bytes extra)',
  'event LOANPaidBack(uint256 indexed loanId)',
  'event LOANClaimed(uint256 indexed loanId, bool indexed defaulted)',
  'event LOANExtended(uint256 indexed loanId, uint40 originalDefaultTimestamp, uint40 extendedDefaultTimestamp)',
  'event ExtensionProposalMade(bytes32 indexed extensionHash, address indexed proposer, ExtensionProposal proposal)',
]), ...pwnErrorsAbi]

export const revokedNonceAbi = parseAbi([
  'function currentNonceSpace(address owner) view returns (uint256)',
  'function isNonceUsable(address owner, uint256 nonceSpace, uint256 nonce) view returns (bool)',
  'function isNonceRevoked(address owner, uint256 nonceSpace, uint256 nonce) view returns (bool)',
  'function revokeNonce(uint256 nonce)',
  'function revokeNonces(uint256[] nonces)',
  'function revokeNonce(uint256 nonceSpace, uint256 nonce)',
  'function revokeNonceSpace() returns (uint256)',
  'event NonceRevoked(address indexed owner, uint256 indexed nonceSpace, uint256 indexed nonce)',
  'event NonceSpaceRevoked(address indexed owner, uint256 indexed nonceSpace)',
])

export const utilizedCreditAbi = parseAbi([
  'function utilizedCredit(address owner, bytes32 id) view returns (uint256)',
])

export const configAbi = parseAbi([
  'function fee() view returns (uint16)',
  'function feeCollector() view returns (address)',
])

/** keccak256(abi.encode(LenderSpec)). An OFFER must carry this as proposerSpecHash, otherwise a borrower cannot accept it. */
export function lenderSpecHash(sourceOfFunds: Address): Hex {
  return keccak256(encodeAbiParameters(parseAbiParameters('(address)'), [[sourceOfFunds]]))
}

/** Extension proposal typed data (domain: PWNSimpleLoan / 1.3 / simpleLoan address). */
export function extensionTypedData(chainId: number, extension: Record<string, unknown>) {
  return {
    domain: { name: 'PWNSimpleLoan', version: '1.3', chainId, verifyingContract: PWN.simpleLoan },
    types: {
      ExtensionProposal: fields('uint256 loanId,address compensationAddress,uint256 compensationAmount,uint40 duration,uint40 expiration,address proposer,uint256 nonceSpace,uint256 nonce'),
    },
    primaryType: 'ExtensionProposal' as const,
    message: extension,
  }
}

/* ------------------------------------------------------------------ */
/*  Merkle helpers (OpenZeppelin MerkleProof: sorted-pair keccak)      */
/* ------------------------------------------------------------------ */

const hashPair = (a: Hex, b: Hex): Hex =>
  BigInt(a) < BigInt(b) ? keccak256(encodePacked(['bytes32', 'bytes32'], [a, b])) : keccak256(encodePacked(['bytes32', 'bytes32'], [b, a]))

/** Build a sorted-pair merkle tree over 32-byte leaves. Returns root and a proof getter. */
export function merkleTree(leaves: Hex[]) {
  if (leaves.length === 0) throw new Error('no leaves')
  const layers: Hex[][] = [leaves]
  while (layers[layers.length - 1].length > 1) {
    const prev = layers[layers.length - 1]
    const next: Hex[] = []
    for (let i = 0; i < prev.length; i += 2) next.push(i + 1 < prev.length ? hashPair(prev[i], prev[i + 1]) : prev[i])
    layers.push(next)
  }
  return {
    root: layers[layers.length - 1][0],
    proof(index: number): Hex[] {
      const out: Hex[] = []
      for (let l = 0; l < layers.length - 1; l++) {
        const sib = index ^ 1
        if (sib < layers[l].length) out.push(layers[l][sib])
        index >>= 1
      }
      return out
    },
  }
}

/** List proposal leaf: keccak256(abi.encodePacked(uint256 id)) — single hash, NOT OZ StandardMerkleTree's double hash. */
export const collateralIdLeaf = (id: bigint): Hex => keccak256(encodePacked(['uint256'], [id]))

/** Multiproposal: sign one root covering many proposal hashes (leaf = proposal hash itself). */
export function multiproposalTypedData(merkleRoot: Hex) {
  return {
    domain: { name: 'PWNMultiproposal' }, // name only: no version, chainId or verifyingContract
    types: { Multiproposal: [{ name: 'multiproposalMerkleRoot', type: 'bytes32' }] },
    primaryType: 'Multiproposal' as const,
    message: { multiproposalMerkleRoot: merkleRoot },
  }
}

/* ------------------------------------------------------------------ */
/*  Defaults                                                           */
/* ------------------------------------------------------------------ */

/** Random 256-bit nonce. Reuse one nonce across proposals to make them mutually exclusive (accepting one revokes all). */
export const randomNonce = (): bigint => BigInt(toHex(crypto.getRandomValues(new Uint8Array(32))))

/** Fields every proposal needs; spread and override. */
export function baseDefaults(proposer: Address, nonceSpace: bigint) {
  return {
    checkCollateralStateFingerprint: false,
    collateralStateFingerprint: zeroHash,
    availableCreditLimit: 0n, // 0 = single use (nonce revoked on accept)
    utilizedCreditId: zeroHash,
    fixedInterestAmount: 0n,
    allowedAcceptor: zeroAddress,
    proposer,
    refinancingLoanId: 0n,
    nonceSpace,
    nonce: randomNonce(), // any unused uint256 in the current nonce space
    loanContract: PWN.simpleLoan,
  }
}
