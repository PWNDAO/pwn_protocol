#!/usr/bin/env bash
# Pure-Foundry rehearsal on an anvil MAINNET fork (needs cast, jq, openssl): lender signs a Simple offer
# (EIP-712 via `cast wallet sign --data`), borrower accepts with `cast send createLOAN`.
#   anvil --fork-url <ethereum RPC> &   RPC=http://127.0.0.1:8545 scripts/cast-flow.sh
# Fresh keys and anvil_set* cheats are fork-only. On a real chain use --account/--ledger, never raw keys.
set -euo pipefail
TYPED=$(mktemp); trap 'rm -f "$TYPED"' EXIT
R=${RPC:-http://127.0.0.1:8545}
SP=0xe624E7D33baC728bE2bdB606Da0018B6E05A84D9      # PWNSimpleLoanSimpleProposal
LOAN=0x719A69d0dc67bd3Aa7648D4694081B3c87952797    # PWNSimpleLoan (also the vault)
NONCES=0x972204fF33348ee6889B2d0A3967dB67d7b08e4c  # PWNRevokedNonce
WETH=0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2; USDC=0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48
Z32=0x0000000000000000000000000000000000000000000000000000000000000000
Z20=0x0000000000000000000000000000000000000000
CHAIN=$(cast chain-id --rpc-url $R)

LK=$(cast wallet new --json | jq -r '.[0].private_key'); LENDER=$(cast wallet address $LK)
BK=$(cast wallet new --json | jq -r '.[0].private_key'); BORROWER=$(cast wallet address $BK)
for a in $LENDER $BORROWER; do cast rpc anvil_setBalance $a 0x56BC75E2D63100000 --rpc-url $R >/dev/null; done
cast rpc anvil_setStorageAt $USDC $(cast index address $LENDER 9) $(cast to-uint256 1000000000) --rpc-url $R >/dev/null # 1000 USDC

# --- lender builds the offer ---------------------------------------------------------------
NS=$(cast call $NONCES "currentNonceSpace(address)(uint256)" $LENDER --rpc-url $R)
SPEC=$(cast keccak $(cast abi-encode "f(address)" $LENDER))          # lenderSpecHash = keccak256(abi.encode(sourceOfFunds))
EXP=$(( $(cast block latest -f timestamp --rpc-url $R) + 86400 ))
NONCE=$(cast to-dec 0x$(openssl rand -hex 32))
PROPOSAL_T='(uint8,address,uint256,uint256,bool,bytes32,address,uint256,uint256,bytes32,uint256,uint24,uint32,uint40,address,address,bytes32,bool,uint256,uint256,uint256,address)'
#            cat  coll   id      amount  fp?  fp      credit  amount  limit  ucId   fixed  apr    dur    exp    allowed proposer spec isOffer refi nonceSpace nonce loanContract
P="(0,$WETH,0,1000000000000000000,false,$Z32,$USDC,500000000,0,$Z32,0,1000,604800,$EXP,$Z20,$LENDER,$SPEC,true,0,$NS,$NONCE,$LOAN)"

HASH=$(cast call $SP "getProposalHash($PROPOSAL_T)(bytes32)" "$P" --rpc-url $R)
cat > $TYPED <<EOF
{"types":{"EIP712Domain":[{"name":"name","type":"string"},{"name":"version","type":"string"},{"name":"chainId","type":"uint256"},{"name":"verifyingContract","type":"address"}],
"Proposal":[{"name":"collateralCategory","type":"uint8"},{"name":"collateralAddress","type":"address"},{"name":"collateralId","type":"uint256"},{"name":"collateralAmount","type":"uint256"},{"name":"checkCollateralStateFingerprint","type":"bool"},{"name":"collateralStateFingerprint","type":"bytes32"},{"name":"creditAddress","type":"address"},{"name":"creditAmount","type":"uint256"},{"name":"availableCreditLimit","type":"uint256"},{"name":"utilizedCreditId","type":"bytes32"},{"name":"fixedInterestAmount","type":"uint256"},{"name":"accruingInterestAPR","type":"uint24"},{"name":"durationOrDate","type":"uint32"},{"name":"expiration","type":"uint40"},{"name":"allowedAcceptor","type":"address"},{"name":"proposer","type":"address"},{"name":"proposerSpecHash","type":"bytes32"},{"name":"isOffer","type":"bool"},{"name":"refinancingLoanId","type":"uint256"},{"name":"nonceSpace","type":"uint256"},{"name":"nonce","type":"uint256"},{"name":"loanContract","type":"address"}]},
"primaryType":"Proposal",
"domain":{"name":"PWNSimpleLoanSimpleProposal","version":"1.3","chainId":$CHAIN,"verifyingContract":"$SP"},
"message":{"collateralCategory":0,"collateralAddress":"$WETH","collateralId":"0","collateralAmount":"1000000000000000000","checkCollateralStateFingerprint":false,"collateralStateFingerprint":"$Z32","creditAddress":"$USDC","creditAmount":"500000000","availableCreditLimit":"0","utilizedCreditId":"$Z32","fixedInterestAmount":"0","accruingInterestAPR":1000,"durationOrDate":604800,"expiration":$EXP,"allowedAcceptor":"$Z20","proposer":"$LENDER","proposerSpecHash":"$SPEC","isOffer":true,"refinancingLoanId":"0","nonceSpace":"$NS","nonce":"$NONCE","loanContract":"$LOAN"}}
EOF
SIG=$(cast wallet sign --private-key $LK --data --from-file $TYPED)
SIG_RAW=$(cast wallet sign --private-key $LK --no-hash $HASH)
[ "$SIG" = "$SIG_RAW" ] || { echo "typed-data signature != raw digest signature" >&2; exit 1; }
echo "typed-data signature == raw digest signature"
cast send $USDC "approve(address,uint256)" $LOAN 500000000 --private-key $LK --rpc-url $R >/dev/null

# --- borrower accepts -----------------------------------------------------------------------
PD=$(cast abi-encode "f($PROPOSAL_T)" "$P")                          # == encodeProposalData(proposal)
cast send $WETH "deposit()" --value 1ether --private-key $BK --rpc-url $R >/dev/null
cast send $WETH "approve(address,uint256)" $LOAN 1000000000000000000 --private-key $BK --rpc-url $R >/dev/null
STATUS=$(cast send $LOAN "createLOAN((address,bytes,bytes32[],bytes),(address),(uint256,bool,uint256),bytes)" \
  "($SP,$PD,[],$SIG)" "($LENDER)" "(0,false,0)" 0x --private-key $BK --rpc-url $R --json | jq -r .status)
echo "createLOAN status: $STATUS; borrower USDC: $(cast call $USDC 'balanceOf(address)(uint256)' $BORROWER --rpc-url $R)"
