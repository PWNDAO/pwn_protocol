#!/usr/bin/env bash
# pwn.sh — command-line helper for agents interacting with PWN protocol v1.5.
#
# Requires: cast (Foundry), jq >= 1.7, bash >= 3.2. Token amounts are kept as decimal strings
# and any arithmetic on them is exact (see big_* helpers); jq never does math on amounts.
#
# Environment:
#   ETH_RPC_URL       RPC endpoint (required for anything that touches the chain).
#   PWN_SIGNER        Signer flags passed to `cast send`, `cast wallet sign` and `cast wallet address`.
#                     Prefer a keystore: "--account agent --password-file ~/.pw" (or "--ledger").
#                     "--private-key 0x..." works but puts the key on the cast command line, where
#                     other local users can read it from the process list: use it for throwaway fork
#                     keys only. "--unlocked --from 0x..." works on local forks. Flags are split on
#                     whitespace, so paths inside PWN_SIGNER must not contain spaces.
#   PWN_FROM          Optional address of the signer (skips `cast wallet address`; needed with
#                     PWN_DRY_RUN=1 when --approve has to read the current allowance).
#   PWN_DRY_RUN=1     Do not send transactions; print {to, data, description} JSON lines instead.
#                     Use this to hand transactions to a Safe, a wallet MCP, or a human.
#   PWN_DEPLOYMENTS   Path to deployments JSON (default: bundled assets/deployments.json).
#   PWN_LOAN          Override the PWNLoan address (e.g. new chain, fork with custom deployment).
#   PWN_PRODUCT_<NAME> Override a product address, e.g. PWN_PRODUCT_INSTALLMENTS=0x...
#
# Run `pwn.sh help` for the command list.

set -euo pipefail
export LC_ALL=C # byte-wise string comparison in big_cmp

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOYMENTS="${PWN_DEPLOYMENTS:-$SCRIPT_DIR/../assets/deployments.json}"

ZERO_ADDR=0x0000000000000000000000000000000000000000
ZERO_B32=0x0000000000000000000000000000000000000000000000000000000000000000
MAX_SAFE_INT=9007199254740991
MAX_UINT=115792089237316195423570985008687907853269984665640564039457584007913129639935

# PWNLoan.LOAN struct, as returned by getLOAN.
LOAN_TUPLE="(address,uint40,(uint8,address,uint256,uint256),address,uint256,uint256,uint256,address)"
EMPTY_LENDER_SPEC="($ZERO_ADDR,0x,$ZERO_ADDR,0x)"
EMPTY_BORROWER_SPEC="($ZERO_ADDR,0x)"

# ---------------------------------------------------------------------------
# Product table: the single place that knows how products differ.
# One row per supported product:
#   name | Proposal fields | AcceptorValues fields | LoanData name:type pairs
# Field order MUST match the Solidity structs. Proposal field types come from field_type().
# ---------------------------------------------------------------------------

COMMON_TAIL="minCreditAmount availableCreditLimit utilizedCreditId nonceSpace nonce expiration proposerSpecHash isProposerLender allowedAcceptor loanContract"
FEED_HEAD="collateralAddress creditAddress feedIntermediaryDenominations feedInvertFlags"
PRODUCTS="
installments|$FEED_HEAD loanToValue interestAPR postponement duration $COMMON_TAIL|creditAmount|apr:uint40 defaultTimestamp:uint40 debtLimitTangent:uint176
fixed|$FEED_HEAD acceptableLoanToValue interestAPR duration liquidationLoanToValue $COMMON_TAIL|creditAmount loanToValue|apr:uint40 loanStart:uint40 defaultTimestamp:uint40 lltv:uint16 feedData:bytes
stable|$FEED_HEAD acceptableLoanToValue interestAPR duration liquidationLoanToValue $COMMON_TAIL|creditAmount loanToValue|apr:uint40 defaultTimestamp:uint40 lltv:uint16 feedData:bytes
"
SUPPORTED_PRODUCTS="installments, fixed, stable"

product_column() { # product_column <name> <column: 1 = proposal, 2 = acceptor, 3 = loan data>
  local row
  [[ "$1" =~ ^[a-z0-9]+$ ]] && row="$(grep "^$1|" <<<"$PRODUCTS")" \
    || die "unsupported product '$1' (supported: $SUPPORTED_PRODUCTS)"
  cut -d'|' -f"$(( $2 + 1 ))" <<<"$row"
}
product_fields() { product_column "$1" 1; }
acceptor_fields() { product_column "$1" 2; }
loan_data_fields() { product_column "$1" 3; }
require_product() { product_column "$1" 1 >/dev/null; }

field_type() { # Solidity type of a Proposal / AcceptorValues field
  case "$1" in
    collateralAddress|creditAddress|allowedAcceptor|loanContract) echo address ;;
    feedIntermediaryDenominations) echo "address[]" ;;
    feedInvertFlags) echo "bool[]" ;;
    utilizedCreditId|proposerSpecHash) echo bytes32 ;;
    isProposerLender) echo bool ;;
    *) echo uint256 ;;
  esac
}

tuple_type() { # tuple_type "<field> <field> ..." -> "(type,type,...)"
  local f types=()
  for f in $1; do types+=("$(field_type "$f")"); done
  local IFS=,; echo "(${types[*]})"
}

product_types() { tuple_type "$(product_fields "$1")"; }
acceptor_types() { tuple_type "$(acceptor_fields "$1")"; }

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

die() { echo "error: $*" >&2; exit 1; }
log() { echo "$*" >&2; }
lower() { tr '[:upper:]' '[:lower:]' <<<"$1"; }
first_word() { awk '{print $1}'; } # cast prints "1000 [1e3]" for numbers
is_dry_run() { [[ "${PWN_DRY_RUN:-0}" == "1" ]]; }

need_rpc() { [[ -n "${ETH_RPC_URL:-}" ]] || die "set ETH_RPC_URL"; }

require_uint() { # require_uint <name> <value>
  [[ "$2" =~ ^[0-9]+$ ]] || die "$1 must be a non-negative integer in base units, got '$2'"
}

# --- Exact unsigned integer arithmetic on decimal strings (no bc / python needed) -------------

big_norm() { local x="${1#"${1%%[!0]*}"}"; echo "${x:-0}"; } # strip leading zeros

big_cmp() { # prints -1, 0 or 1
  local a b; a="$(big_norm "$1")"; b="$(big_norm "$2")"
  if (( ${#a} != ${#b} )); then
    if (( ${#a} < ${#b} )); then echo -1; else echo 1; fi
  elif [[ "$a" == "$b" ]]; then echo 0
  elif [[ "$a" < "$b" ]]; then echo -1
  else echo 1
  fi
}
big_ge() { [[ "$(big_cmp "$1" "$2")" != "-1" ]]; }

# Split off the lowest 9 digits of the variable named by $1 into the variable named by $2.
_big_pop_chunk() {
  local rest="${!1}" chunk
  if (( ${#rest} > 9 )); then chunk="${rest:${#rest}-9}"; rest="${rest:0:${#rest}-9}"; else chunk="$rest"; rest=""; fi
  printf -v "$1" '%s' "$rest"; printf -v "$2" '%s' "${chunk:-0}"
}

big_add() {
  local a b out="" carry=0 da db s; a="$(big_norm "$1")"; b="$(big_norm "$2")"
  while [[ -n "$a" || -n "$b" ]] || (( carry )); do
    _big_pop_chunk a da; _big_pop_chunk b db
    s=$(( 10#$da + 10#$db + carry )); carry=$(( s / 1000000000 ))
    printf -v out '%09d%s' $(( s % 1000000000 )) "$out"
  done
  big_norm "$out"
}

big_sub() { # a - b, requires a >= b
  big_ge "$1" "$2" || die "internal: big_sub underflow ($1 - $2)"
  local a b out=""; a="$(big_norm "$1")"; b="$(big_norm "$2")"
  local borrow=0 da db s
  while [[ -n "$a" ]]; do
    _big_pop_chunk a da; _big_pop_chunk b db
    s=$(( 10#$da - 10#$db - borrow ))
    if (( s < 0 )); then s=$(( s + 1000000000 )); borrow=1; else borrow=0; fi
    printf -v out '%09d%s' "$s" "$out"
  done
  big_norm "$out"
}

big_ceil_div_pow10() { # ceil(x / 10^k)
  local x k="$2" q r; x="$(big_norm "$1")"
  if (( ${#x} > k )); then q="${x:0:${#x}-k}"; r="${x:${#x}-k}"; else q=0; r="$x"; fi
  if [[ "$(big_norm "$r")" != "0" ]]; then big_add "$q" 1; else big_norm "$q"; fi
}

with_buffer() { # with_buffer <amount> <k>: amount + ceil(amount / 10^k), e.g. k=2 adds 1%, k=3 adds 0.1%
  big_add "$1" "$(big_ceil_div_pow10 "$1" "$2")"
}

# --- Chain and deployment lookups ---------------------------------------------------------------

chain_id() {
  if [[ -n "${PWN_CHAIN_ID:-}" ]]; then echo "$PWN_CHAIN_ID"; return; fi
  need_rpc; cast chain-id
}

deployment() { # deployment <jq path without leading dot>, e.g. loan or products.installments
  local cid; cid="$(chain_id)"
  jq -r --arg c "$cid" ".[\$c].$1 // empty" "$DEPLOYMENTS"
}

loan_addr() {
  if [[ -n "${PWN_LOAN:-}" ]]; then echo "$PWN_LOAN"; return; fi
  local a; a="$(deployment loan)"
  [[ -n "$a" && "$a" != "$ZERO_ADDR" ]] || die "no PWNLoan deployment for chain $(chain_id); set PWN_LOAN"
  echo "$a"
}

product_addr() { # product_addr <name>
  require_product "$1"
  local env_name; env_name="PWN_PRODUCT_$(tr '[:lower:]' '[:upper:]' <<<"$1")"
  if [[ -n "${!env_name:-}" ]]; then echo "${!env_name}"; return; fi
  local a; a="$(deployment "products.$1")"
  [[ -n "$a" && "$a" != "$ZERO_ADDR" ]] || die "product '$1' is not deployed on chain $(chain_id) (set $env_name to override)"
  echo "$a"
}

product_name_by_addr() { # reverse lookup in deployments + env overrides
  local wanted; wanted="$(lower "$1")"
  local name
  for name in $(cut -d'|' -f1 <<<"$PRODUCTS"); do
    local a; a="$(lower "$(product_addr "$name" 2>/dev/null || true)")"
    if [[ -n "$a" && "$a" == "$wanted" ]]; then echo "$name"; return; fi
  done
  echo ""
}

revoked_nonce_addr() { deployment revokedNonce; }
utilized_credit_addr() { deployment utilizedCredit; }
loan_token_addr() { deployment loanToken; }

# --- Signing and sending ----------------------------------------------------------------------

SIGNER_ARGS=()
if [[ -n "${PWN_SIGNER:-}" ]]; then read -ra SIGNER_ARGS <<<"$PWN_SIGNER"; fi

signer_addr() {
  if [[ -n "${PWN_FROM:-}" ]]; then echo "$PWN_FROM"; return; fi
  [[ -n "${PWN_SIGNER:-}" ]] || die "set PWN_SIGNER (e.g. '--account name') or PWN_FROM"
  cast wallet address "${SIGNER_ARGS[@]}"
}

now_ts() { need_rpc; cast block latest -f timestamp; }

rand_uint() { cast to-dec "0x$(od -An -N31 -tx1 /dev/urandom | tr -d ' \n')"; }
rand_b32() { echo "0x$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')"; }

# send <to> <sig> [args...]  — honours PWN_DRY_RUN; prints tx receipt JSON on stdout when sent.
send() {
  local to="$1" sig="$2"; shift 2
  if is_dry_run; then
    jq -cn --arg to "$to" --arg data "$(cast calldata "$sig" "$@")" --arg desc "$sig" \
      '{to: $to, value: "0", data: $data, description: $desc}'
    return 0
  fi
  [[ -n "${PWN_SIGNER:-}" ]] || die "set PWN_SIGNER to send transactions (or PWN_DRY_RUN=1)"
  log "-> $sig @ $to"
  cast send --json "${SIGNER_ARGS[@]}" "$to" "$sig" "$@"
}

require_success() { # require_success <receipt-json> <what>: log the tx and die if it reverted
  log "tx $(jq -r .transactionHash <<<"$1") status $(jq -r .status <<<"$1")"
  [[ "$(jq -r .status <<<"$1")" == "0x1" ]] || die "$2 reverted"
}

# send_step: like send, but for intermediate txs (approvals). Dry-run: prints the tx JSON on stdout,
# so a caller collects every tx in order. Live: logs "tx <hash> status" to stderr and fails on revert.
send_step() {
  local out; out="$(send "$@")"
  if is_dry_run; then echo "$out"; return; fi
  require_success "$out" "$2"
}

# approve_more <token> <amount>: raise the signer's allowance to PWNLoan by <amount>. Keeping the
# existing allowance matters: it may be what keeps the signer's own open proposals fillable.
approve_more() {
  local token="$1" amount="$2" owner loan current target
  owner="$(signer_addr)"; loan="$(loan_addr)"
  current="$(cast call "$token" "allowance(address,address)(uint256)" "$owner" "$loan" | first_word)"
  target="$(big_add "$current" "$amount")"
  big_ge "$MAX_UINT" "$target" || target="$MAX_UINT"
  log "allowance of $token to PWNLoan: $current -> $target (+$amount)"
  send_step "$token" "approve(address,uint256)" "$loan" "$target"
}

# --- Proposal encoding --------------------------------------------------------------------------

# Convert a proposal JSON object into a cast tuple literal, in struct field order.
proposal_tuple() { # proposal_tuple <product> <proposal-json>
  local fields; fields="$(product_fields "$1")"
  jq -r --arg fields "$fields" --argjson max "$MAX_SAFE_INT" '
    def lit:
      if type == "array" then "[" + (map(lit) | join(",")) + "]"
      elif type == "boolean" then (if . then "true" else "false" end)
      elif type == "number" then
        (if . > $max then error("big number given as JSON number; quote it as a string") else tostring end)
      elif type == "null" then error("missing field")
      else tostring end;
    . as $proposal
    | ($fields | split(" ")) as $f
    | "(" + ($f | map(. as $k | (if ($proposal | has($k)) then $proposal[$k] else error("missing field: " + $k) end) | lit) | join(",")) + ")"
  ' <<<"$2"
}

acceptor_tuple() { # acceptor_tuple <product> <creditAmount> <loanToValue>
  jq -rn --arg fields "$(acceptor_fields "$1")" --arg credit "$2" --arg ltv "$3" '
    {creditAmount: $credit, loanToValue: $ltv} as $v
    | "(" + ($fields | split(" ") | map($v[.]) | join(",")) + ")"'
}

encode_proposal() { # abi.encode(Proposal) — what makeProposalAcceptable / hashProposal take
  cast abi-encode "f($(product_types "$1"))" "$(proposal_tuple "$1" "$2")"
}

encode_proposal_data() { # abi.encode(Proposal, AcceptorValues) — what create() takes
  cast abi-encode "f($(product_types "$1"),$(acceptor_types "$1"))" "$(proposal_tuple "$1" "$2")" "$3"
}

# Decode abi.encode(Proposal) bytes into a JSON object with named fields (numbers as strings).
decode_proposal() { # decode_proposal <product> <hex>
  local fields; fields="$(product_fields "$1")"
  cast abi-decode --json "f()($(product_types "$1"))" "$2" | jq --arg fields "$fields" '
    def norm: if type == "number" then tostring elif type == "array" then map(norm) else . end;
    .[0] as $v | ($fields | split(" ")) as $f
    | reduce range(0; $f | length) as $i ({}; .[$f[$i]] = ($v[$i] | norm))
  '
}

proposal_hash() { # proposal_hash <product> <proposal-json>
  cast call "$(loan_addr)" "hashProposal(address,bytes)(bytes32)" "$(product_addr "$1")" "$(encode_proposal "$1" "$2")"
}

default_ltv() { jq -r '.loanToValue // .acceptableLoanToValue' <<<"$1"; }

# collateral_quote <product-address> <proposal-json> <creditAmount> <loanToValue>
# The collateral the product would lock right now (Chainlink-priced). Prints cast output ("N [Ne..]").
collateral_quote() {
  cast call "$1" "getCollateralAmount(address,uint256,address,address[],bool[],uint256)(uint256)" \
    "$(jq -r .creditAddress <<<"$2")" "$3" "$(jq -r .collateralAddress <<<"$2")" \
    "[$(jq -r '.feedIntermediaryDenominations | join(",")' <<<"$2")]" \
    "[$(jq -r '.feedInvertFlags | map(tostring) | join(",")' <<<"$2")]" "$4"
}

# proposal_state <proposer> <hash> <proposal-json> <now>: prints "<onChainAcceptable> <expired> <nonceUsable>"
proposal_state() {
  local acceptable expired=false usable
  acceptable="$(cast call "$(loan_addr)" "isProposalAcceptable(address,bytes32)(bool)" "$1" "$2")"
  big_ge "$4" "$(jq -r .expiration <<<"$3")" && expired=true
  usable="$(cast call "$(revoked_nonce_addr)" "isNonceUsable(address,uint256,uint256)(bool)" "$1" \
    "$(jq -r .nonceSpace <<<"$3")" "$(jq -r .nonce <<<"$3")")"
  echo "$acceptable $expired $usable"
}

# --- Proposer specs (hooks) ---------------------------------------------------------------------
# A document may carry .proposerSpec: {createHook, createHookData, repaymentHook, repaymentHookData}
# for a lender proposer, {createHook, createHookData} for a borrower proposer. Missing = empty spec.

spec_tuple() { # spec_tuple <isProposerLender> <spec-json|null>
  jq -r --arg lender "$1" --arg z "$ZERO_ADDR" '
    (. // {}) as $s
    | if $lender == "true"
      then "(\($s.createHook // $z),\($s.createHookData // "0x"),\($s.repaymentHook // $z),\($s.repaymentHookData // "0x"))"
      else "(\($s.createHook // $z),\($s.createHookData // "0x"))" end' <<<"$2"
}

spec_hash() { # spec_hash <isProposerLender> <spec-json|null>
  local tuple; tuple="$(spec_tuple "$1" "$2")"
  if [[ "$tuple" == "$EMPTY_LENDER_SPEC" || "$tuple" == "$EMPTY_BORROWER_SPEC" ]]; then echo "$ZERO_B32"; return; fi
  if [[ "$1" == "true" ]]; then
    cast call "$(loan_addr)" "getLenderSpecHash((address,bytes,address,bytes))(bytes32)" "$tuple"
  else
    cast call "$(loan_addr)" "getBorrowerSpecHash((address,bytes))(bytes32)" "$tuple"
  fi
}

# guess_proposer_spec <proposer> <proposal-json>: prints a spec matching proposal.proposerSpecHash, or null.
# Besides the empty spec, it only tries hooks that point at the proposer itself with empty data, which
# is what PWNCrowdsourceLenderVault uses for its offer.
guess_proposer_spec() {
  local expected is_lender candidate
  expected="$(jq -r .proposerSpecHash <<<"$2")"; is_lender="$(jq -r .isProposerLender <<<"$2")"
  if [[ "$expected" == "$ZERO_B32" ]]; then echo null; return; fi
  candidate="$(jq -cn --arg who "$1" --arg lender "$is_lender" '
    {createHook: $who, createHookData: "0x"} + (if $lender == "true" then {repaymentHook: $who, repaymentHookData: "0x"} else {} end)')"
  if [[ "$(lower "$(spec_hash "$is_lender" "$candidate")")" == "$(lower "$expected")" ]]; then echo "$candidate"; else echo null; fi
}

# --- Documents ----------------------------------------------------------------------------------

read_doc() { # read a proposal document from a file or '-' (stdin)
  local src="${1:--}"
  if [[ "$src" == "-" ]]; then cat; else cat "$src"; fi
}

# load_doc <file|->: sets the caller's locals doc, product, proposer, proposal and product_address.
load_doc() {
  doc="$(read_doc "$1")"
  product="$(jq -r '.product // empty' <<<"$doc")"
  require_product "$product"
  proposer="$(jq -r .proposer <<<"$doc")"
  proposal="$(jq .proposal <<<"$doc")"
  product_address="$(product_addr "$product")"
}

# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------

cmd_addresses() {
  local cid="${1:-}"
  [[ -n "$cid" ]] || cid="$(chain_id)"
  jq --arg c "$cid" '.[$c] // error("no v1.5 deployment for chain " + $c)' "$DEPLOYMENTS"
}

# Fill defaults into a proposal document and compute its hash.
# Document shape: {"product": "installments", "proposal": {...partial...}}
cmd_build() {
  local doc; doc="$(read_doc "${1:--}")"
  local product; product="$(jq -r '.product // empty' <<<"$doc")"
  [[ -n "$product" ]] || die "document needs a .product field ($SUPPORTED_PRODUCTS)"
  require_product "$product"

  local proposer; proposer="$(jq -r '.proposer // empty' <<<"$doc")"
  [[ -n "$proposer" ]] || proposer="$(signer_addr)"

  local proposal; proposal="$(jq '.proposal // {}' <<<"$doc")"
  jq -e 'has("isProposerLender")' <<<"$proposal" >/dev/null || die "proposal.isProposerLender is required (true = you lend, false = you borrow)"

  local nonce_space nonce expiration credit_id limit
  nonce_space="$(jq -r '.nonceSpace // empty' <<<"$proposal")"
  [[ -n "$nonce_space" ]] || nonce_space="$(cast call "$(revoked_nonce_addr)" "currentNonceSpace(address)(uint256)" "$proposer" | first_word)"
  nonce="$(jq -r '.nonce // empty' <<<"$proposal")"
  [[ -n "$nonce" ]] || nonce="$(rand_uint)"
  expiration="$(jq -r '.expiration // empty' <<<"$proposal")"
  [[ -n "$expiration" ]] || expiration="$(( $(now_ts) + 7 * 24 * 3600 ))"
  limit="$(jq -r '.availableCreditLimit // "0"' <<<"$proposal")"
  credit_id="$(jq -r '.utilizedCreditId // empty' <<<"$proposal")"
  if [[ -z "$credit_id" ]]; then
    if [[ "$limit" != "0" ]]; then credit_id="$(rand_b32)"; else credit_id="$ZERO_B32"; fi
  fi

  proposal="$(jq \
    --arg ns "$nonce_space" --arg n "$nonce" --arg exp "$expiration" --arg ucid "$credit_id" \
    --arg loan "$(loan_addr)" --arg z "$ZERO_ADDR" --arg zb "$ZERO_B32" '
    {
      feedIntermediaryDenominations: [],
      feedInvertFlags: [false],
      availableCreditLimit: "0",
      proposerSpecHash: $zb,
      allowedAcceptor: $z,
      loanContract: $loan
    } + . + { nonceSpace: $ns, nonce: $n, expiration: $exp, utilizedCreditId: $ucid }
  ' <<<"$proposal")"

  # Sanity checks that would otherwise only surface as reverts.
  jq -e '(.feedInvertFlags | length) == ((.feedIntermediaryDenominations | length) + 1)' <<<"$proposal" >/dev/null \
    || die "feedInvertFlags must have exactly feedIntermediaryDenominations.length + 1 entries"
  jq -e '(.minCreditAmount // "0") | tostring != "0"' <<<"$proposal" >/dev/null || die "minCreditAmount must be > 0"

  proposal_tuple "$product" "$proposal" >/dev/null # validates all fields are present
  local hash; hash="$(proposal_hash "$product" "$proposal")"
  jq -n --arg product "$product" --arg addr "$(product_addr "$product")" --arg cid "$(chain_id)" \
    --arg proposer "$proposer" --arg hash "$hash" --argjson proposal "$proposal" \
    '{product: $product, productAddress: $addr, chainId: ($cid | tonumber), proposer: $proposer, hash: $hash, proposal: $proposal}'
}

# Build + publish on-chain via PWNLoan.makeProposalAcceptable. Prints the completed document.
cmd_propose() {
  local built; built="$(cmd_build "${1:--}")"
  local product; product="$(jq -r .product <<<"$built")"
  local proposal; proposal="$(jq .proposal <<<"$built")"
  local signer; signer="$(signer_addr)"
  [[ "$(lower "$signer")" == "$(lower "$(jq -r .proposer <<<"$built")")" ]] \
    || die "on-chain proposals are registered for msg.sender; proposer must equal the signer ($signer)"
  local out; out="$(send "$(loan_addr)" "makeProposalAcceptable(address,bytes)" "$(product_addr "$product")" "$(encode_proposal "$product" "$proposal")")"
  if is_dry_run; then
    echo "$out" >&2  # the unsigned tx; the document below is what acceptors need
  else
    require_success "$out" "makeProposalAcceptable"
  fi
  echo "$built"
}

# Off-chain alternative to `propose`: build + sign the proposal digest. Prints the document with .signature.
# NOTE: PWNLoan's EIP-712 domain typehash declares `bytes32 salt` but the salt is never encoded, so
# eth_signTypedData (wallet UIs, viem signTypedData) produces a DIFFERENT digest. Sign the raw digest
# returned by PWNLoan.hashProposal instead (cast wallet sign --no-hash). EOAs only; contract wallets
# should use `propose` (on-chain) instead of EIP-1271 gymnastics.
cmd_sign() {
  local built; built="$(cmd_build "${1:--}")"
  [[ -n "${PWN_SIGNER:-}" ]] || die "set PWN_SIGNER to sign"
  local hash; hash="$(jq -r .hash <<<"$built")"
  local signature; signature="$(cast wallet sign --no-hash "${SIGNER_ARGS[@]}" "$hash")"
  jq --arg s "$signature" '. + {signature: $s}' <<<"$built"
}

# Retract an on-chain proposal (cheaper and more targeted than revoking a nonce).
cmd_withdraw() {
  local hash="${1:?usage: withdraw <proposalHash>}"
  send "$(loan_addr)" "makeProposalUnacceptable(bytes32)" "$hash"
}

cmd_revoke_nonce() {
  local nonce="${1:?usage: revoke-nonce <nonce> [nonceSpace]}" space="${2:-}"
  if [[ -n "$space" ]]; then
    send "$(revoked_nonce_addr)" "revokeNonce(uint256,uint256)" "$space" "$nonce"
  else
    send "$(revoked_nonce_addr)" "revokeNonce(uint256)" "$nonce"
  fi
}

cmd_revoke_nonce_space() {
  log "Revoking the whole current nonce space: EVERY proposal you made in it (signed or on-chain) becomes unusable."
  send "$(revoked_nonce_addr)" "revokeNonceSpace()"
}

# Scan ProposalAcceptable events and print one JSON document per still-acceptable proposal.
cmd_scan() {
  local from="" to="latest" proposer_filter="" product_filter="" all=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --from-block) from="$2"; shift 2 ;;
      --to-block) to="$2"; shift 2 ;;
      --proposer) proposer_filter="$2"; shift 2 ;;
      --product) product_filter="$2"; shift 2 ;;
      --all) all=1; shift ;;
      *) die "unknown scan option $1" ;;
    esac
  done
  if [[ -z "$from" ]]; then
    local head; head="$(cast block-number)"
    from=$(( head > 50000 ? head - 50000 : 0 ))
  fi
  local loan; loan="$(loan_addr)"
  local topic; topic="$(cast sig-event "ProposalAcceptable(bytes32,address,address,bytes)")"
  local args=(--from-block "$from" --to-block "$to" --address "$loan" "$topic")
  # topic[2] = proposer; filter server-side when given
  [[ -n "$proposer_filter" ]] && args+=("" "$(cast abi-encode 'f(address)' "$proposer_filter")")
  local logs; logs="$(cast logs --json "${args[@]}")"
  local cid; cid="$(chain_id)"
  local now; now="$(now_ts)"

  jq -c '.[]' <<<"$logs" | while read -r entry; do
    local hash proposer product_address data name
    hash="$(jq -r '.topics[1]' <<<"$entry")"
    proposer="0x$(jq -r '.topics[2]' <<<"$entry" | tail -c 41)"
    product_address="0x$(jq -r '.topics[3]' <<<"$entry" | tail -c 41)"
    if [[ -n "$proposer_filter" && "$(lower "$proposer")" != "$(lower "$proposer_filter")" ]]; then continue; fi
    name="$(product_name_by_addr "$product_address")"
    [[ -n "$name" ]] || { log "skip $hash: unknown product $product_address"; continue; }
    [[ -z "$product_filter" || "$product_filter" == "$name" ]] || continue
    # event data = abi.encode(bytes proposal)
    data="$(cast abi-decode "f()(bytes)" "$(jq -r .data <<<"$entry")")"
    local proposal; proposal="$(decode_proposal "$name" "$data")" || { log "skip $hash: cannot decode"; continue; }
    local state acceptable expired usable
    state="$(proposal_state "$proposer" "$hash" "$proposal" "$now")" || { log "skip $hash: state lookup failed"; continue; }
    read -r acceptable expired usable <<<"$state"
    local live=false
    [[ "$acceptable" == "true" && "$expired" == "false" && "$usable" == "true" ]] && live=true
    [[ "$all" == "1" || "$live" == "true" ]] || continue
    local spec; spec="$(guess_proposer_spec "$proposer" "$proposal")"
    if [[ "$spec" == "null" && "$(jq -r .proposerSpecHash <<<"$proposal")" != "$ZERO_B32" ]]; then
      log "note $hash: proposer spec (hooks) unknown; add .proposerSpec to the document before accepting"
    fi
    jq -cn --arg product "$name" --arg addr "$product_address" --arg cid "$cid" --arg proposer "$proposer" --arg hash "$hash" \
      --argjson proposal "$proposal" --argjson live "$live" --argjson spec "$spec" \
      --argjson block "$(jq '.blockNumber' <<<"$entry" | xargs cast to-dec)" \
      '{product: $product, productAddress: $addr, chainId: ($cid|tonumber), proposer: $proposer, hash: $hash, block: $block, live: $live, proposal: $proposal}
       + (if $spec != null then {proposerSpec: $spec} else {} end)'
  done
}

# Inspect whether a proposal can be accepted right now, and what it would cost.
cmd_check() {
  local file="${1:?usage: check <proposal.json|-> [--credit-amount N] [--ltv N]}"; shift
  local credit="" ltv=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --credit-amount) credit="$2"; shift 2 ;;
      --ltv) ltv="$2"; shift 2 ;;
      *) die "unknown check option $1" ;;
    esac
  done
  local doc product proposer proposal product_address
  load_doc "$file"
  local loan; loan="$(loan_addr)"
  local hash; hash="$(proposal_hash "$product" "$proposal")"
  local is_lender; is_lender="$(jq -r .isProposerLender <<<"$proposal")"
  local credit_addr coll_addr; credit_addr="$(jq -r .creditAddress <<<"$proposal")"; coll_addr="$(jq -r .collateralAddress <<<"$proposal")"
  [[ -n "$credit" ]] || credit="$(jq -r .minCreditAmount <<<"$proposal")"
  [[ -n "$ltv" ]] || ltv="$(default_ltv "$proposal")"
  require_uint credit-amount "$credit"; require_uint ltv "$ltv"

  local state acceptable expired usable
  state="$(proposal_state "$proposer" "$hash" "$proposal" "$(now_ts)")"
  read -r acceptable expired usable <<<"$state"

  local limit utilized remaining credit_ok=true
  limit="$(jq -r .availableCreditLimit <<<"$proposal")"
  if [[ "$limit" != "0" ]]; then
    utilized="$(cast call "$(utilized_credit_addr)" "utilizedCredit(address,bytes32)(uint256)" "$proposer" "$(jq -r .utilizedCreditId <<<"$proposal")" | first_word)"
    if big_ge "$limit" "$utilized"; then remaining="$(big_sub "$limit" "$utilized")"; else remaining=0; fi
    big_ge "$remaining" "$credit" || credit_ok=false
  else
    utilized="n/a"; remaining="single-use"
  fi

  local quote_err="" coll_amount
  if ! coll_amount="$(collateral_quote "$product_address" "$proposal" "$credit" "$ltv" 2>&1)"; then
    # Typical causes: stale feed (>1 day), missing feed in registry, wrong feed path / invert flags.
    quote_err="$(grep -o 'custom error [^,]*\|revert[^,]*' <<<"$coll_amount" | head -1)"
    [[ -n "$quote_err" ]] || quote_err="$(head -c 200 <<<"$coll_amount")"
    coll_amount="0"
  else
    coll_amount="$(first_word <<<"$coll_amount")"
  fi

  # Funding side of the proposer: lender needs credit balance+allowance, borrower needs collateral.
  local fund_token fund_need
  if [[ "$is_lender" == "true" ]]; then fund_token="$credit_addr"; fund_need="$credit"; else fund_token="$coll_addr"; fund_need="$coll_amount"; fi
  local bal allow funding_ok=false
  bal="$(cast call "$fund_token" "balanceOf(address)(uint256)" "$proposer" | first_word)"
  allow="$(cast call "$fund_token" "allowance(address,address)(uint256)" "$proposer" "$loan" | first_word)"
  big_ge "$bal" "$fund_need" && big_ge "$allow" "$fund_need" && funding_ok=true

  # The proposer's hooks must be passed at acceptance and hash to proposal.proposerSpecHash.
  local spec expected_spec_hash actual_spec_hash spec_ok=false
  spec="$(jq -c '.proposerSpec // null' <<<"$doc")"
  expected_spec_hash="$(jq -r .proposerSpecHash <<<"$proposal")"
  actual_spec_hash="$(spec_hash "$is_lender" "$spec")"
  [[ "$(lower "$actual_spec_hash")" == "$(lower "$expected_spec_hash")" ]] && spec_ok=true

  jq -n --arg hash "$hash" --argjson acceptable "$acceptable" --argjson expired "$expired" --argjson usable "$usable" \
    --arg limit "$limit" --arg utilized "$utilized" --arg remaining "$remaining" --argjson credit_ok "$credit_ok" \
    --arg credit "$credit" --arg ltv "$ltv" --arg coll "$coll_amount" --arg qerr "$quote_err" \
    --arg ft "$fund_token" --arg need "$fund_need" --arg bal "$bal" --arg allow "$allow" --argjson funding_ok "$funding_ok" \
    --argjson spec_ok "$spec_ok" --arg spec_expected "$expected_spec_hash" \
    --arg role "$( [[ "$is_lender" == "true" ]] && echo lender || echo borrower )" '
    {
      hash: $hash,
      onChainAcceptable: $acceptable,
      expired: $expired,
      nonceUsable: $usable,
      availableCreditLimit: $limit, utilizedCredit: $utilized, remainingCredit: $remaining, creditFits: $credit_ok,
      quote: ({ creditAmount: $credit, loanToValue: $ltv, collateralAmount: $coll }
              + (if $qerr != "" then {error: $qerr} else {} end)),
      proposerRole: $role,
      proposerFunding: { token: $ft, needed: $need, balance: $bal, allowanceToLoan: $allow, ok: $funding_ok },
      proposerSpec: ({ ok: $spec_ok, expectedHash: $spec_expected }
              + (if $spec_ok then {} else {error: "the document has no .proposerSpec (hooks) matching proposerSpecHash; accept would revert with InvalidProposerSpecHash"} end))
    }
    | .acceptableNow = ((.expired | not) and .nonceUsable and .proposerFunding.ok and (.quote.error == null)
        and .creditFits and .proposerSpec.ok)
  '
  log "note: onChainAcceptable=false is fine if you hold an off-chain signature for this proposal."
}

# Approve the PWNLoan contract to pull an ERC20 amount from the signer. Sets the allowance to exactly
# <amount>; `accept --approve` and `repay --approve` add to the existing allowance instead.
cmd_approve() {
  local token="${1:?usage: approve <token> <amount|max> [spender]}" amount="${2:?amount}" spender="${3:-}"
  [[ "$amount" == "max" ]] && amount="$MAX_UINT"
  require_uint amount "$amount"
  [[ -n "$spender" ]] || spender="$(loan_addr)"
  send "$token" "approve(address,uint256)" "$spender" "$amount"
}

# Accept a proposal (on-chain or signed) and create a loan.
cmd_accept() {
  local file="${1:?usage: accept <proposal.json|-> --credit-amount N [--ltv N] [--signature 0x..] [--approve] [--extra-data 0x..]}"; shift
  local credit="" ltv="" signature="" approve=0 extra_data="0x"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --credit-amount) credit="$2"; shift 2 ;;
      --ltv) ltv="$2"; shift 2 ;;
      --signature) signature="$2"; shift 2 ;;
      --approve) approve=1; shift ;;
      --extra-data) extra_data="$2"; shift 2 ;;
      *) die "unknown accept option $1" ;;
    esac
  done
  [[ -n "$credit" ]] || die "--credit-amount is required (in credit token base units)"
  local doc product proposer proposal product_address
  load_doc "$file"
  local loan; loan="$(loan_addr)"
  [[ -n "$ltv" ]] || ltv="$(default_ltv "$proposal")"
  require_uint credit-amount "$credit"; require_uint ltv "$ltv"
  # Signature: --signature flag, else .signature from the document (from `sign`), else 0x (on-chain proposal).
  [[ -n "$signature" ]] || signature="$(jq -r '.signature // "0x"' <<<"$doc")"
  local values; values="$(acceptor_tuple "$product" "$credit" "$ltv")"

  # Only the proposer's side is checked; the acceptor (us) passes an empty spec for its own side.
  local is_lender; is_lender="$(jq -r .isProposerLender <<<"$proposal")"
  local spec; spec="$(jq -c '.proposerSpec // null' <<<"$doc")"
  [[ "$(lower "$(spec_hash "$is_lender" "$spec")")" == "$(lower "$(jq -r .proposerSpecHash <<<"$proposal")")" ]] \
    || die "proposal.proposerSpecHash does not match the document's .proposerSpec (hooks); accept would revert with InvalidProposerSpecHash"
  local lender_spec="$EMPTY_LENDER_SPEC" borrower_spec="$EMPTY_BORROWER_SPEC"
  if [[ "$is_lender" == "true" ]]; then lender_spec="$(spec_tuple true "$spec")"; else borrower_spec="$(spec_tuple false "$spec")"; fi

  if [[ "$approve" == "1" ]]; then
    if [[ "$is_lender" == "true" ]]; then
      # We are the borrower: approve collateral (+1% buffer for oracle moves between quote and inclusion).
      local quote; quote="$(collateral_quote "$product_address" "$proposal" "$credit" "$ltv" | first_word)"
      log "collateral quote: $quote (approving it plus a 1% buffer)"
      approve_more "$(jq -r .collateralAddress <<<"$proposal")" "$(with_buffer "$quote" 2)"
    else
      # We are the lender: approve the principal on top of what our own open offers rely on.
      approve_more "$(jq -r .creditAddress <<<"$proposal")" "$credit"
    fi
  fi

  local data; data="$(encode_proposal_data "$product" "$proposal" "$values")"
  local out
  out="$(send "$loan" "create((address,address,bytes,bytes32[],bytes),(address,bytes,address,bytes),(address,bytes),bytes)" \
    "($proposer,$product_address,$data,[],$signature)" "$lender_spec" "$borrower_spec" "$extra_data")"
  if is_dry_run; then echo "$out"; return; fi
  local topic; topic="$(cast sig-event "LOANCreated(uint256,bytes32,address,(bool,bytes32,(uint8,address,uint256,uint256),address,uint256),(address,bytes,address,bytes),(address,bytes),bytes)")"
  local loan_id
  loan_id="$(jq -r --arg t "$topic" --arg a "$(lower "$loan")" \
    '.logs[] | select((.address|ascii_downcase) == $a and .topics[0] == $t) | .topics[1]' <<<"$out" | head -1)"
  jq -n --arg tx "$(jq -r .transactionHash <<<"$out")" --arg status "$(jq -r .status <<<"$out")" \
    --arg id "$( [[ -n "$loan_id" ]] && cast to-dec "$loan_id" || echo "")" '{tx: $tx, status: $status, loanId: $id}'
}

# product_loan_data <product-name> <product-address> <loanId>: the product's LoanData as named JSON.
product_loan_data() {
  local name="$1" product_address="$2" id="$3" loan; loan="$(loan_addr)"
  local pairs names_csv types_csv
  pairs="$(loan_data_fields "$name" | tr ' ' '\n')"
  names_csv="$(cut -d: -f1 <<<"$pairs" | paste -sd, -)"
  types_csv="$(cut -d: -f2 <<<"$pairs" | paste -sd, -)"
  local sig="loanData(address,uint256)($types_csv)"
  local raw
  if ! raw="$(cast call "$product_address" "$sig" "$loan" "$id" --json 2>&1)"; then
    jq -cn --arg e "$(head -c 200 <<<"$raw")" '{error: ("loanData call failed: " + $e)}'
    return
  fi
  local data; data="$(jq -c --arg names "$names_csv" '
    . as $v | ($names | split(",")) as $n
    | reduce range(0; $n | length) as $i ({}; .[$n[$i]] = ($v[$i] | tostring))' <<<"$raw")"
  if [[ "$name" == "installments" ]]; then
    local debt_limit; debt_limit="$(cast call "$product_address" "getDefaultDebtLimit(address,uint256,uint256)(uint256)" "$loan" "$id" 0 | first_word)"
    data="$(jq -c --arg l "$debt_limit" '. + {currentDebtLimit: $l}' <<<"$data")"
  fi
  echo "$data"
}

cmd_loan() {
  local id="${1:?usage: loan <loanId>}" loan; loan="$(loan_addr)"
  local raw status debt owner
  raw="$(cast call "$loan" "getLOAN(uint256)($LOAN_TUPLE)" "$id" --json)"
  status="$(cast call "$loan" "getLOANStatus(uint256)(uint8)" "$id")"
  debt="$(cast call "$loan" "getLOANDebt(uint256)(uint256)" "$id" | first_word)"
  owner="$(cast call "$(loan_token_addr)" "ownerOf(uint256)(address)" "$id" 2>/dev/null || echo "$ZERO_ADDR")" # burned / never minted
  local product_address; product_address="$(jq -r '.[0][7]' <<<"$raw")"
  local name; name="$(product_name_by_addr "$product_address")"
  local product_data='{"error": "unknown product"}'
  [[ -z "$name" ]] || product_data="$(product_loan_data "$name" "$product_address" "$id")"
  jq -n --argjson r "$raw" --arg status "$status" --arg debt "$debt" --arg owner "$owner" --arg name "$name" --argjson product_data "$product_data" '
    def s: tostring;
    ($r[0]) as $l |
    {
      status: ($status|tonumber), statusName: ({"0":"DEAD","2":"RUNNING","3":"REPAID","4":"DEFAULTED"}[$status] // "UNKNOWN"),
      borrower: $l[0], lastUpdateTimestamp: ($l[1]|s),
      collateral: {category: $l[2][0], address: $l[2][1], id: ($l[2][2]|s), amount: ($l[2][3]|s)},
      creditAddress: $l[3], principal: ($l[4]|s), pastAccruedInterest: ($l[5]|s), unclaimedRepayment: ($l[6]|s),
      product: $l[7], productName: $name, debt: $debt, loanOwner: $owner, productData: $product_data
    }'
}

cmd_repay() {
  local id="${1:?usage: repay <loanId> [amount|0=full] [--approve]}"; shift
  local amount=0 approve=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --approve) approve=1; shift ;;
      -*) die "unknown repay option $1" ;;
      *) amount="$1"; shift ;;
    esac
  done
  require_uint amount "$amount"
  local loan; loan="$(loan_addr)"
  if [[ "$approve" == "1" ]]; then
    local credit_addr need
    credit_addr="$(cast call "$loan" "getLOAN(uint256)($LOAN_TUPLE)" "$id" --json | jq -r '.[0][3]')"
    if [[ "$(big_norm "$amount")" == "0" ]]; then
      # Interest keeps accruing until inclusion: approve debt + 0.1% when repaying in full.
      need="$(with_buffer "$(cast call "$loan" "getLOANDebt(uint256)(uint256)" "$id" | first_word)" 3)"
    else
      need="$amount"
    fi
    approve_more "$credit_addr" "$need"
  fi
  send "$loan" "repay(uint256,uint256)" "$id" "$amount"
}

cmd_claim() { send "$(loan_addr)" "claimRepayment(uint256)" "${1:?usage: claim <loanId>}"; }

cmd_liquidate() { send "$(loan_addr)" "liquidate(uint256,bytes)" "${1:?usage: liquidate <loanId>}" 0x; }

cmd_help() {
  sed -n '2,24p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
  cat <<'EOF'
Commands:
  addresses [chainId]                         Print v1.5 deployment for a chain (default: RPC chain).
  build <doc.json|->                          Fill defaults + compute the proposal hash. No transaction.
  propose <doc.json|->                        build, then PWNLoan.makeProposalAcceptable (on-chain proposal).
  sign <doc.json|->                           build, then sign the digest off-chain (EOA only; prefer propose).
  withdraw <proposalHash>                     PWNLoan.makeProposalUnacceptable (retract on-chain proposal).
  revoke-nonce <nonce> [nonceSpace]           Revoke one nonce (kills every proposal using it).
  revoke-nonce-space                          Revoke ALL your outstanding proposals at once.
  scan [--from-block N] [--to-block N] [--proposer 0x..] [--product NAME] [--all]
                                              List live on-chain proposals from ProposalAcceptable events.
  check <doc.json|-> [--credit-amount N] [--ltv N]
                                              Validity, collateral quote, proposer funding and proposer spec.
  approve <token> <amount|max> [spender]      ERC20 approve, sets the allowance (default spender: PWNLoan).
  accept <doc.json|-> --credit-amount N [--ltv N] [--signature 0x..] [--approve] [--extra-data 0x..]
                                              PWNLoan.create from a proposal; prints loanId. --approve adds
                                              what this loan needs to your current allowance.
  loan <loanId>                               Loan state, status, debt, owner, product data.
  repay <loanId> [amount|0] [--approve]       Repay part or all (0 = full debt).
  claim <loanId>                              Claim repayments held in PWNLoan (LOAN owner only).
  liquidate <loanId>                          Liquidate a DEFAULTED loan via its product.
EOF
}

main() {
  local cmd="${1:-help}"; shift || true
  # Resolve the chain once; subcommands call chain_id() from many subshells.
  if [[ -n "${ETH_RPC_URL:-}" && -z "${PWN_CHAIN_ID:-}" && "$cmd" != help ]]; then
    PWN_CHAIN_ID="$(cast chain-id)"; export PWN_CHAIN_ID
  fi
  case "$cmd" in
    addresses) cmd_addresses "$@" ;;
    build) cmd_build "$@" ;;
    propose) cmd_propose "$@" ;;
    sign) cmd_sign "$@" ;;
    withdraw) cmd_withdraw "$@" ;;
    revoke-nonce) cmd_revoke_nonce "$@" ;;
    revoke-nonce-space) cmd_revoke_nonce_space "$@" ;;
    scan) cmd_scan "$@" ;;
    check) cmd_check "$@" ;;
    approve) cmd_approve "$@" ;;
    accept) cmd_accept "$@" ;;
    loan) cmd_loan "$@" ;;
    repay) cmd_repay "$@" ;;
    claim) cmd_claim "$@" ;;
    liquidate) cmd_liquidate "$@" ;;
    help|-h|--help) cmd_help ;;
    *) die "unknown command '$cmd' (see: pwn.sh help)" ;;
  esac
}

main "$@"
