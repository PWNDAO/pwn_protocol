// End-to-end rehearsal of every PWN v1.3 flow on an anvil MAINNET fork. Doubles as worked examples.
//   anvil --fork-url <ethereum RPC>            # in another terminal
//   npm i viem@2 && node scripts/rehearsal.ts  # Node >= 22.18 runs .ts directly; needs "type": "module"
// Covers: Elastic Chainlink offer (off-chain sig) -> accept -> accrue -> repay (auto-claim);
// Simple request (on-chain makeProposal) -> accept -> LOAN transfer -> extension -> repay -> claim;
// multiproposal (one sig, shared nonce); List proposal merkle proof; Elastic request; Dutch auction; default -> claim;
// expected reverts (zero lender spec hash, Expired, AcceptorIsProposer); refinance by a new lender with callerSpec.revokeNonce;
// refinance where the new lender already holds the LOAN (original lender: net only; not original: full amount + claimLOAN).
import {
  createPublicClient, createTestClient, createWalletClient, http, parseAbi, parseUnits, maxUint256,
  parseEventLogs, zeroHash, zeroAddress, type Address, type Hex,
} from 'viem'
import { mainnet } from 'viem/chains'
import { privateKeyToAccount, generatePrivateKey } from 'viem/accounts'
import {
  PWN, DENOMINATION, Category, proposalContract, proposalTypedData, proposalHash, encodeProposalData,
  proposalAbi, simpleLoanAbi, revokedNonceAbi, utilizedCreditAbi, lenderSpecHash, extensionTypedData,
  merkleTree, collateralIdLeaf, multiproposalTypedData, baseDefaults, randomNonce, configAbi,
} from './pwn-v1.3.ts'

const RPC = process.env.RPC ?? 'http://127.0.0.1:8545'
const chain = { ...mainnet, rpcUrls: { default: { http: [RPC] } } }
const pub = createPublicClient({ chain, transport: http(RPC) })
const test = createTestClient({ chain, mode: 'anvil', transport: http(RPC) })
const lender = privateKeyToAccount(generatePrivateKey()) // fresh keys: anvil default accounts are EIP-7702-delegated on mainnet
const borrower = privateKeyToAccount(generatePrivateKey())
const third = privateKeyToAccount(generatePrivateKey())
const wallet = (a: typeof lender) => createWalletClient({ account: a, chain, transport: http(RPC) })
const L = wallet(lender), B = wallet(borrower), T = wallet(third)

const USDC: Address = '0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48'
const WETH: Address = '0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2'
const erc20 = parseAbi([
  'function approve(address,uint256) returns (bool)', 'function balanceOf(address) view returns (uint256)',
  'function deposit() payable',
])
const loanTokenAbi = parseAbi(['function ownerOf(uint256) view returns (address)', 'function transferFrom(address,address,uint256)'])
const ecAbi = parseAbi(['function getCollateralAmount(address,uint256,address,address[],bool[],uint256) view returns (uint256)'])

const chainId = 1
const ok = (c: boolean, m: string) => { if (!c) throw new Error('ASSERT: ' + m); console.log('  ✓', m) }
async function send(w: ReturnType<typeof wallet>, req: any) {
  const { request } = await pub.simulateContract({ ...req, account: w.account })
  const hash = await w.writeContract(request)
  const r = await pub.waitForTransactionReceipt({ hash })
  if (r.status !== 'success') throw new Error('tx failed')
  return r
}
const bal = (t: Address, a: Address) => pub.readContract({ address: t, abi: erc20, functionName: 'balanceOf', args: [a] })
const now = async () => Number((await pub.getBlock()).timestamp)
const nonceSpace = (a: Address) => pub.readContract({ address: PWN.revokedNonce, abi: revokedNonceAbi, functionName: 'currentNonceSpace', args: [a] })
const loanIdFrom = (r: any) => (parseEventLogs({ abi: simpleLoanAbi, logs: r.logs, eventName: 'LOANCreated' })[0] as any).args.loanId as bigint
const getLoan = (id: bigint) => pub.readContract({ address: PWN.simpleLoan, abi: simpleLoanAbi, functionName: 'getLOAN', args: [id] })
const noCaller = { refinancingLoanId: 0n, revokeNonce: false, nonce: 0n }

// Fork-only: write USDC balance directly (FiatToken balances mapping lives in slot 9).
async function setUsdc(a: Address, amount: bigint) {
  const { keccak256, encodeAbiParameters, parseAbiParameters, toHex } = await import('viem')
  const slot = keccak256(encodeAbiParameters(parseAbiParameters('address,uint256'), [a, 9n]))
  await test.setStorageAt({ address: USDC, index: slot, value: toHex(amount, { size: 32 }) })
}

async function main() {
  for (const a of [lender, borrower, third]) await test.setBalance({ address: a.address, value: parseUnits('100', 18) })
  await setUsdc(lender.address, parseUnits('100000', 6))
  await setUsdc(borrower.address, parseUnits('1000', 6))
  await send(B, { address: WETH, abi: erc20, functionName: 'deposit', value: parseUnits('20', 18) })
  // approvals go to the LOAN CONTRACT (it is the vault), never to proposal contracts
  await send(L, { address: USDC, abi: erc20, functionName: 'approve', args: [PWN.simpleLoan, maxUint256] })
  await send(B, { address: WETH, abi: erc20, functionName: 'approve', args: [PWN.simpleLoan, maxUint256] })
  await send(B, { address: USDC, abi: erc20, functionName: 'approve', args: [PWN.simpleLoan, maxUint256] })

  /* 1. Elastic Chainlink OFFER, signed off-chain by lender, accepted by borrower */
  console.log('1. elastic chainlink offer (off-chain signature)')
  const ecp = proposalContract('elasticChainlink', chainId)
  const t0 = await now()
  const ec = {
    ...baseDefaults(lender.address, await nonceSpace(lender.address)),
    collateralCategory: Category.ERC20, collateralAddress: WETH, collateralId: 0n,
    creditAddress: USDC,
    feedIntermediaryDenominations: [DENOMINATION.USD], feedInvertFlags: [false, true], // USDC->USD, then USD->ETH via inverted ETH/USD
    loanToValue: 7000n, minCreditAmount: parseUnits('100', 6),
    availableCreditLimit: parseUnits('5000', 6), utilizedCreditId: zeroHash,
    accruingInterestAPR: 1200, durationOrDate: 30 * 86400, expiration: t0 + 7 * 86400,
    proposerSpecHash: lenderSpecHash(lender.address), isOffer: true,
  }
  const h = proposalHash('elasticChainlink', chainId, ec)
  const onchain = await pub.readContract({ address: ecp, abi: proposalAbi('elasticChainlink'), functionName: 'getProposalHash', args: [ec as any] })
  ok(h === onchain, `local hash == getProposalHash (${h.slice(0, 10)}…)`)
  const sig = await L.signTypedData(proposalTypedData('elasticChainlink', chainId, ec) as any)
  const creditAmount = parseUnits('1000', 6)
  const quote = await pub.readContract({ address: ecp, abi: ecAbi, functionName: 'getCollateralAmount', args: [USDC, creditAmount, WETH, [DENOMINATION.USD], [false, true], 7000n] })
  const quoteDirect = await pub.readContract({ address: ecp, abi: ecAbi, functionName: 'getCollateralAmount', args: [USDC, creditAmount, WETH, [], [false], 7000n] })
  console.log('  collateral quote via USD:', quote, 'direct USDC/ETH:', quoteDirect)
  const wethBefore = await bal(WETH, borrower.address)
  const r1 = await send(B, {
    address: PWN.simpleLoan, abi: simpleLoanAbi, functionName: 'createLOAN',
    args: [{ proposalContract: ecp, proposalData: encodeProposalData('elasticChainlink', ec, { creditAmount }), proposalInclusionProof: [], signature: sig },
      { sourceOfFunds: lender.address }, noCaller, '0x'],
  })
  const id1 = loanIdFrom(r1)
  ok(wethBefore - (await bal(WETH, borrower.address)) === quote, `collateral pulled == quote; loanId ${id1}`)
  const used = await pub.readContract({ address: PWN.utilizedCredit, abi: utilizedCreditAbi, functionName: 'utilizedCredit', args: [lender.address, zeroHash] })
  ok(used >= creditAmount, `utilized credit tracked (${used})`)
  const nonceStill = await pub.readContract({ address: PWN.revokedNonce, abi: revokedNonceAbi, functionName: 'isNonceUsable', args: [lender.address, ec.nonceSpace, ec.nonce] })
  ok(nonceStill, 'multi-use proposal keeps nonce usable')

  // repay after ~5 days: interest accrues per minute
  await test.increaseTime({ seconds: 5 * 86400 }); await test.mine({ blocks: 1 })
  const due = await pub.readContract({ address: PWN.simpleLoan, abi: simpleLoanAbi, functionName: 'loanRepaymentAmount', args: [id1] })
  const expected = creditAmount + creditAmount * 1200n * ((5n * 86400n + 12n) / 60n) / (100n * 525600n * 100n)
  console.log('  repayment due', due, 'expected ~', expected)
  const lBefore = await bal(USDC, lender.address)
  await test.setNextBlockTimestamp({ timestamp: BigInt(await now() + 12) })
  await send(B, { address: PWN.simpleLoan, abi: simpleLoanAbi, functionName: 'repayLOAN', args: [id1] })
  const got = (await bal(USDC, lender.address)) - lBefore
  ok(got >= due, `original lender auto-received ${got} on repay (no claim needed)`)
  ok((await getLoan(id1))[0] === 0, 'loan deleted (status 0) after auto-claim')

  /* 2. Simple REQUEST made on-chain by borrower, accepted by lender; LOAN transferred; claim */
  console.log('2. simple request (on-chain makeProposal) + transfer LOAN + claim')
  const t1 = await now()
  const sp = {
    ...baseDefaults(borrower.address, await nonceSpace(borrower.address)),
    collateralCategory: Category.ERC20, collateralAddress: WETH, collateralId: 0n, collateralAmount: parseUnits('1', 18),
    creditAddress: USDC, creditAmount: parseUnits('500', 6),
    fixedInterestAmount: parseUnits('5', 6), accruingInterestAPR: 0, durationOrDate: 7 * 86400, expiration: t1 + 86400,
    proposerSpecHash: zeroHash, isOffer: false,
  }
  const r2m = await send(B, { address: PWN.simpleProposal, abi: proposalAbi('simple'), functionName: 'makeProposal', args: [sp as any] })
  const made = parseEventLogs({ abi: proposalAbi('simple'), logs: r2m.logs, eventName: 'ProposalMade' })[0] as any
  ok(made.args.proposalHash === proposalHash('simple', chainId, sp), 'ProposalMade hash == local hash')
  const r2 = await send(L, {
    address: PWN.simpleLoan, abi: simpleLoanAbi, functionName: 'createLOAN',
    args: [{ proposalContract: PWN.simpleProposal, proposalData: encodeProposalData('simple', sp), proposalInclusionProof: [], signature: '0x' },
      { sourceOfFunds: lender.address }, noCaller, '0x'],
  })
  const id2 = loanIdFrom(r2)
  const revoked = !(await pub.readContract({ address: PWN.revokedNonce, abi: revokedNonceAbi, functionName: 'isNonceUsable', args: [borrower.address, sp.nonceSpace, sp.nonce] }))
  ok(revoked, `single-use proposal nonce revoked; loanId ${id2}`)
  await send(L, { address: PWN.loanToken, abi: loanTokenAbi, functionName: 'transferFrom', args: [lender.address, third.address, id2] })

  /* 3. Extension: borrower signs, LOAN owner (third) executes */
  console.log('3. extension proposal signed by borrower, executed by LOAN owner')
  const ext = {
    loanId: id2, compensationAddress: USDC, compensationAmount: parseUnits('2', 6), duration: 3 * 86400,
    expiration: (await now()) + 86400, proposer: borrower.address, nonceSpace: await nonceSpace(borrower.address), nonce: randomNonce(),
  }
  const extSig = await B.signTypedData(extensionTypedData(chainId, ext) as any)
  const extHashOnchain = await pub.readContract({ address: PWN.simpleLoan, abi: simpleLoanAbi, functionName: 'getExtensionHash', args: [ext as any] })
  const { hashTypedData } = await import('viem')
  ok(extHashOnchain === hashTypedData(extensionTypedData(chainId, ext) as any), 'local extension hash == getExtensionHash')
  const defBefore = (await getLoan(id2))[2]
  const tBefore = await bal(USDC, third.address)
  await test.setBalance({ address: third.address, value: parseUnits('10', 18) })
  await send(T, { address: PWN.simpleLoan, abi: simpleLoanAbi, functionName: 'extendLOAN', args: [ext as any, extSig] })
  ok((await getLoan(id2))[2] === defBefore + 3 * 86400, 'default timestamp extended by 3 days')
  ok((await bal(USDC, third.address)) - tBefore === parseUnits('2', 6), 'compensation paid by borrower to LOAN owner')

  await send(B, { address: PWN.simpleLoan, abi: simpleLoanAbi, functionName: 'repayLOAN', args: [id2] })
  ok((await getLoan(id2))[0] === 3, 'repaid loan held by non-original lender waits in status 3')
  const before3 = await bal(USDC, third.address)
  await send(T, { address: PWN.simpleLoan, abi: simpleLoanAbi, functionName: 'claimLOAN', args: [id2] })
  ok((await bal(USDC, third.address)) - before3 === parseUnits('505', 6), 'LOAN owner claimed principal + fixed interest')

  /* 4. Multiproposal: lender signs one merkle root over two offers; borrower accepts #2 */
  console.log('4. multiproposal (one signature, many proposals)')
  const t2 = await now()
  const shared = randomNonce() // same nonce => accepting one revokes the other
  const mk = (amt: string) => ({
    ...baseDefaults(lender.address, 0n), nonce: shared,
    collateralCategory: Category.ERC20, collateralAddress: WETH, collateralId: 0n, collateralAmount: parseUnits('1', 18),
    creditAddress: USDC, creditAmount: parseUnits(amt, 6), accruingInterestAPR: 500, durationOrDate: 14 * 86400,
    expiration: t2 + 86400, proposerSpecHash: lenderSpecHash(lender.address), isOffer: true,
  })
  const offers = [mk('300'), mk('400')]
  const tree = merkleTree(offers.map((o) => proposalHash('simple', chainId, o)))
  const msig = await L.signTypedData(multiproposalTypedData(tree.root) as any)
  const r4 = await send(B, {
    address: PWN.simpleLoan, abi: simpleLoanAbi, functionName: 'createLOAN',
    args: [{ proposalContract: PWN.simpleProposal, proposalData: encodeProposalData('simple', offers[1]), proposalInclusionProof: tree.proof(1), signature: msig },
      { sourceOfFunds: lender.address }, noCaller, '0x'],
  })
  ok(loanIdFrom(r4) > 0n, 'accepted offer #2 from multiproposal')
  const sim = await pub.simulateContract({
    account: borrower, address: PWN.simpleLoan, abi: simpleLoanAbi, functionName: 'createLOAN',
    args: [{ proposalContract: PWN.simpleProposal, proposalData: encodeProposalData('simple', offers[0]), proposalInclusionProof: tree.proof(0), signature: msig },
      { sourceOfFunds: lender.address }, noCaller, '0x'],
  }).then(() => 'passed', (e) => (e.cause?.data?.errorName ?? e.shortMessage))
  ok(sim !== 'passed', `sibling offer with shared nonce now rejected (${sim.split('\n')[0]})`)

  /* 5. List proposal with merkle whitelist (ERC20 id 0 used to exercise the proof) */
  console.log('5. list proposal (collateral id whitelist)')
  const ids = [0n, 1n, 2n, 3n, 4n]
  const idTree = merkleTree(ids.map(collateralIdLeaf))
  const lp = {
    ...baseDefaults(lender.address, 0n),
    collateralCategory: Category.ERC20, collateralAddress: WETH, collateralIdsWhitelistMerkleRoot: idTree.root, collateralAmount: parseUnits('0.5', 18),
    creditAddress: USDC, creditAmount: parseUnits('100', 6), accruingInterestAPR: 300, durationOrDate: 86400 * 3,
    expiration: (await now()) + 3600, proposerSpecHash: lenderSpecHash(lender.address), isOffer: true,
  }
  ok(proposalHash('list', chainId, lp) === await pub.readContract({ address: PWN.listProposal, abi: proposalAbi('list'), functionName: 'getProposalHash', args: [lp as any] }), 'list hash matches')
  const lsig = await L.signTypedData(proposalTypedData('list', chainId, lp) as any)
  const r5 = await send(B, {
    address: PWN.simpleLoan, abi: simpleLoanAbi, functionName: 'createLOAN',
    args: [{ proposalContract: PWN.listProposal, proposalData: encodeProposalData('list', lp, { collateralId: 0n, merkleInclusionProof: idTree.proof(0) }), proposalInclusionProof: [], signature: lsig },
      { sourceOfFunds: lender.address }, noCaller, '0x'],
  })
  ok(loanIdFrom(r5) > 0n, 'list proposal accepted with merkle proof')

  /* 6. Elastic (fixed ratio) request, on-chain; lender chooses credit amount */
  console.log('6. elastic request (fixed credit-per-collateral ratio)')
  const ep = {
    ...baseDefaults(borrower.address, await nonceSpace(borrower.address)),
    collateralCategory: Category.ERC20, collateralAddress: WETH, collateralId: 0n, creditAddress: USDC,
    // 1500 USDC per 1 WETH: creditPerCollateralUnit = creditUnits * 1e38 / collateralUnits
    creditPerCollateralUnit: parseUnits('1500', 6) * 10n ** 38n / parseUnits('1', 18),
    minCreditAmount: parseUnits('150', 6), accruingInterestAPR: 800, durationOrDate: 86400 * 10,
    expiration: (await now()) + 3600, proposerSpecHash: zeroHash, isOffer: false,
  }
  ok(proposalHash('elastic', chainId, ep) === await pub.readContract({ address: PWN.elasticProposal, abi: proposalAbi('elastic'), functionName: 'getProposalHash', args: [ep as any] }), 'elastic hash matches')
  await send(B, { address: PWN.elasticProposal, abi: proposalAbi('elastic'), functionName: 'makeProposal', args: [ep as any] })
  const wb = await bal(WETH, borrower.address)
  await send(L, {
    address: PWN.simpleLoan, abi: simpleLoanAbi, functionName: 'createLOAN',
    args: [{ proposalContract: PWN.elasticProposal, proposalData: encodeProposalData('elastic', ep, { creditAmount: parseUnits('300', 6) }), proposalInclusionProof: [], signature: '0x' },
      { sourceOfFunds: lender.address }, noCaller, '0x'],
  })
  ok(wb - (await bal(WETH, borrower.address)) === parseUnits('0.2', 18), 'collateral = 300 USDC / 1500 = 0.2 WETH')

  /* 7. Dutch auction offer: credit grows from min to max over auctionDuration */
  console.log('7. dutch auction offer')
  const start = await now()
  const dp = {
    ...baseDefaults(lender.address, 0n),
    collateralCategory: Category.ERC20, collateralAddress: WETH, collateralId: 0n, collateralAmount: parseUnits('1', 18),
    creditAddress: USDC, minCreditAmount: parseUnits('1000', 6), maxCreditAmount: parseUnits('2000', 6),
    accruingInterestAPR: 1000, durationOrDate: 86400 * 30, auctionStart: start, auctionDuration: 600,
    proposerSpecHash: lenderSpecHash(lender.address), isOffer: true,
  }
  ok(proposalHash('dutchAuction', chainId, dp) === await pub.readContract({ address: PWN.dutchAuctionProposal, abi: proposalAbi('dutchAuction'), functionName: 'getProposalHash', args: [dp as any] }), 'dutch auction hash matches')
  const dsig = await L.signTypedData(proposalTypedData('dutchAuction', chainId, dp) as any)
  await test.setNextBlockTimestamp({ timestamp: BigInt(start + 300) }); await test.mine({ blocks: 1 }) // minute 5 of 10 -> 1500 USDC
  const ub = await bal(USDC, borrower.address)
  await send(B, {
    address: PWN.simpleLoan, abi: simpleLoanAbi, functionName: 'createLOAN',
    args: [{ proposalContract: PWN.dutchAuctionProposal, proposalData: encodeProposalData('dutchAuction', dp, { intendedCreditAmount: parseUnits('1450', 6), slippage: parseUnits('100', 6) }), proposalInclusionProof: [], signature: dsig },
      { sourceOfFunds: lender.address }, noCaller, '0x'],
  })
  ok((await bal(USDC, borrower.address)) - ub === parseUnits('1500', 6), 'borrower received auction amount 1500 USDC')

  /* 8. Default + claim collateral */
  console.log('8. default and collateral claim')
  const idDef = loanIdFrom(r5)
  await test.increaseTime({ seconds: 4 * 86400 }); await test.mine({ blocks: 1 })
  ok((await getLoan(idDef))[0] === 4, 'status 4 (defaulted) after defaultTimestamp')
  const lw = await bal(WETH, lender.address)
  await send(L, { address: PWN.simpleLoan, abi: simpleLoanAbi, functionName: 'claimLOAN', args: [idDef] })
  ok((await bal(WETH, lender.address)) - lw === parseUnits('0.5', 18), 'lender claimed collateral of defaulted loan')

  /* Helpers for sections 9-11: Simple offers of 1 WETH collateral with a fixed 5 USDC interest (debt stays constant) */
  const simpleOffer = async (from: Address, o: Record<string, unknown> = {}) => ({
    ...baseDefaults(from, await nonceSpace(from)),
    collateralCategory: Category.ERC20, collateralAddress: WETH, collateralId: 0n, collateralAmount: parseUnits('1', 18),
    creditAddress: USDC, creditAmount: parseUnits('500', 6), fixedInterestAmount: parseUnits('5', 6),
    accruingInterestAPR: 0, durationOrDate: 14 * 86400, expiration: (await now()) + 86400,
    proposerSpecHash: lenderSpecHash(from), isOffer: true, ...o,
  })
  const signSimple = (w: ReturnType<typeof wallet>, p: any) => w.signTypedData(proposalTypedData('simple', chainId, p) as any)
  const acceptSimple = (p: any, signature: Hex, caller: typeof noCaller = noCaller) => ({
    address: PWN.simpleLoan, abi: simpleLoanAbi, functionName: 'createLOAN',
    args: [{ proposalContract: PWN.simpleProposal, proposalData: encodeProposalData('simple', p), proposalInclusionProof: [], signature },
      { sourceOfFunds: p.proposer }, caller, '0x'],
  })
  const revertOf = (w: ReturnType<typeof wallet>, req: any) => pub.simulateContract({ ...req, account: w.account })
    .then(() => 'passed', (e: any) => (e.cause?.data?.errorName ?? e.shortMessage) as string)
  const fee = BigInt(await pub.readContract({ address: PWN.config, abi: configAbi, functionName: 'fee' }))
  const feeOf = (amount: bigint) => amount * fee / 10_000n // mulDiv(amount, fee, 1e4), rounds down
  await setUsdc(third.address, parseUnits('100000', 6))
  await send(T, { address: USDC, abi: erc20, functionName: 'approve', args: [PWN.simpleLoan, maxUint256] })

  /* 9. Reverts an agent should expect */
  console.log('9. expected reverts')
  const zeroSpec = await simpleOffer(lender.address, { proposerSpecHash: zeroHash })
  ok(await revertOf(B, acceptSimple(zeroSpec, await signSimple(L, zeroSpec))) === 'InvalidLenderSpecHash', 'offer with zero proposerSpecHash: InvalidLenderSpecHash')
  const expired = await simpleOffer(lender.address, { expiration: (await now()) - 1 })
  ok(await revertOf(B, acceptSimple(expired, await signSimple(L, expired))) === 'Expired', 'expired offer: Expired')
  const own = await simpleOffer(lender.address)
  ok(await revertOf(L, acceptSimple(own, await signSimple(L, own))) === 'AcceptorIsProposer', 'lender accepting own offer: AcceptorIsProposer')

  /* 10. Refinance by a new lender; borrower also revokes one of its own nonces via callerSpec */
  console.log('10. refinance by a new lender (+ callerSpec.revokeNonce)')
  const debt = parseUnits('505', 6)
  const oA = await simpleOffer(lender.address)
  const idA = loanIdFrom(await send(B, acceptSimple(oA, await signSimple(L, oA))))
  const newCredit = parseUnits('800', 6)
  const oA2 = await simpleOffer(third.address, { creditAmount: newCredit, refinancingLoanId: idA }) // names the loan it refinances
  const bNs = await nonceSpace(borrower.address)
  const bNonce = randomNonce()
  const [lA, bA, wA] = [await bal(USDC, lender.address), await bal(USDC, borrower.address), await bal(WETH, borrower.address)]
  await send(B, acceptSimple(oA2, await signSimple(T, oA2), { refinancingLoanId: idA, revokeNonce: true, nonce: bNonce }))
  ok((await bal(USDC, lender.address)) - lA === debt, 'original lender (LOAN holder) auto-paid the old debt')
  ok((await bal(USDC, borrower.address)) - bA === newCredit - feeOf(newCredit) - debt, 'surplus (credit - fee - old debt) went to the borrower')
  ok((await bal(WETH, borrower.address)) === wA, 'collateral stayed in the vault')
  ok((await getLoan(idA))[0] === 0, 'old loan deleted (status 0)')
  ok(!(await pub.readContract({ address: PWN.revokedNonce, abi: revokedNonceAbi, functionName: 'isNonceUsable', args: [borrower.address, bNs, bNonce] })), 'callerSpec.revokeNonce revoked the borrower nonce')

  /* 11. Refinance where the new lender already holds the LOAN */
  console.log('11. refinance by the current LOAN holder')
  // 11a: holder is the ORIGINAL lender with the same sourceOfFunds: only fee + surplus leave the lender.
  const oB = await simpleOffer(lender.address)
  const idB = loanIdFrom(await send(B, acceptSimple(oB, await signSimple(L, oB))))
  const oB2 = await simpleOffer(lender.address, { creditAmount: newCredit }) // offer with refinancingLoanId 0 may refinance any loan
  const lB = await bal(USDC, lender.address)
  const rB2 = await send(B, acceptSimple(oB2, await signSimple(L, oB2), { ...noCaller, refinancingLoanId: idB }))
  const idB2 = loanIdFrom(rB2)
  ok(lB - (await bal(USDC, lender.address)) === newCredit - debt, 'original lender paid only credit - old debt (fee + surplus)')
  ok((await getLoan(idB))[0] === 0, 'old loan deleted (status 0)')
  // 11b: holder is NOT the original lender: the full credit amount moves and the old loan must be claimed.
  await send(L, { address: PWN.loanToken, abi: loanTokenAbi, functionName: 'transferFrom', args: [lender.address, third.address, idB2] })
  const debtB2 = newCredit + parseUnits('5', 6)
  const bigCredit = parseUnits('1000', 6)
  const oB3 = await simpleOffer(third.address, { creditAmount: bigCredit, refinancingLoanId: idB2 })
  const tB = await bal(USDC, third.address)
  await send(B, acceptSimple(oB3, await signSimple(T, oB3), { ...noCaller, refinancingLoanId: idB2 }))
  ok(tB - (await bal(USDC, third.address)) === bigCredit, 'holder that is not the original lender paid the full credit amount')
  ok((await getLoan(idB2))[0] === 3, 'old loan waits in status 3 (LoanNotAutoclaimable caught)')
  const tB2 = await bal(USDC, third.address)
  await send(T, { address: PWN.simpleLoan, abi: simpleLoanAbi, functionName: 'claimLOAN', args: [idB2] })
  ok((await bal(USDC, third.address)) - tB2 === debtB2, 'holder claimed the old debt with claimLOAN')

  console.log('ALL OK')
}
main().catch((e) => { console.error(e); process.exit(1) })
