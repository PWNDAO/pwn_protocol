#!/usr/bin/env bash
# pwn.sh — command-line helper for agents interacting with PWN protocol v1.5.
#
# Requires: cast (Foundry), jq >= 1.7 (big-number safe).
#
# Environment:
#   ETH_RPC_URL       RPC endpoint (required for anything that touches the chain).
#   PWN_SIGNER        Signer flags passed to `cast send` and `cast wallet address`,
#                     e.g. "--private-key 0x..." or "--account agent --password-file ~/.pw"
#                     or "--unlocked --from 0x..." (local forks only).
#   PWN_FROM          Optional address of the signer (skips `cast wallet address`).
#   PWN_DRY_RUN=1     Do not send transactions; print {to, data, description} JSON lines instead.
#                     Use this to hand transactions to a Safe, a wallet MCP, or a human.
#   PWN_DEPLOYMENTS   Path to deployments JSON (default: bundled assets/deployments.json).
#   PWN_LOAN          Override the PWNLoan address (e.g. new chain, fork with custom deployment).
#   PWN_PRODUCT_<NAME> Override a product address, e.g. PWN_PRODUCT_INSTALLMENTS=0x...
#
# Run `pwn.sh help` for the command list.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOYMENTS="${PWN_DEPLOYMENTS:-$SCRIPT_DIR/../assets/deployments.json}"

ZERO_ADDR=0x0000000000000000000000000000000000000000
ZERO_B32=0x0000000000000000000000000000000000000000000000000000000000000000
MAX_SAFE_INT=9007199254740991

# ---------------------------------------------------------------------------
# Product definitions (struct field order MUST match the Solidity structs)
# ---------------------------------------------------------------------------

CHAINLINK_ERC20_COMMON_TAIL="minCreditAmount availableCreditLimit utilizedCreditId nonceSpace nonce expiration proposerSpecHash isProposerLender allowedAcceptor loanContract"

product_fields() {
  case "$1" in
    installments) echo "collateralAddress creditAddress feedIntermediaryDenominations feedInvertFlags loanToValue interestAPR postponement duration $CHAINLINK_ERC20_COMMON_TAIL" ;;
    fixed|stable) echo "collateralAddress creditAddress feedIntermediaryDenominations feedInvertFlags acceptableLoanToValue interestAPR duration liquidationLoanToValue $CHAINLINK_ERC20_COMMON_TAIL" ;;
    *) die "unsupported product '$1' (supported: installments, fixed, stable)" ;;
  esac
}

product_types() {
  case "$1" in
    installments|fixed|stable) echo "(address,address,address[],bool[],uint256,uint256,uint256,uint256,uint256,uint256,bytes32,uint256,uint256,uint256,bytes32,bool,address,address)" ;;
    *) die "unsupported product '$1'" ;;
  esac
}

acceptor_types() {
  case "$1" in
    installments) echo "(uint256)" ;;          # creditAmount
    fixed|stable) echo "(uint256,uint256)" ;;  # creditAmount, loanToValue
    *) die "unsupported product '$1'" ;;
  esac
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

die() { echo "error: $*" >&2; exit 1; }
log() { echo "$*" >&2; }

need_rpc() { [[ -n "${ETH_RPC_URL:-}" ]] || die "set ETH_RPC_URL"; }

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
  local env_name="PWN_PRODUCT_$(echo "$1" | tr '[:lower:]' '[:upper:]')"
  if [[ -n "${!env_name:-}" ]]; then echo "${!env_name}"; return; fi
  local key="$1"; [[ "$key" == "uniswapv3individual" ]] && key=uniswapV3Individual
  local a; a="$(deployment "products.$key")"
  [[ -n "$a" && "$a" != "$ZERO_ADDR" ]] || die "product '$1' is not deployed on chain $(chain_id) (set $env_name to override)"
  echo "$a"
}

product_name_by_addr() { # reverse lookup in deployments + env overrides
  local addr; addr="$(echo "$1" | tr '[:upper:]' '[:lower:]')"
  local p
  for p in installments fixed stable; do
    local a; a="$( (product_addr "$p" 2>/dev/null || true) | tr '[:upper:]' '[:lower:]')"
    if [[ -n "$a" && "$a" == "$addr" ]]; then echo "$p"; return; fi
  done
  echo ""
}

revoked_nonce_addr() { deployment revokedNonce; }
utilized_credit_addr() { deployment utilizedCredit; }
loan_token_addr() { deployment loanToken; }

signer_addr() {
  if [[ -n "${PWN_FROM:-}" ]]; then echo "$PWN_FROM"; return; fi
  [[ -n "${PWN_SIGNER:-}" ]] || die "set PWN_SIGNER (e.g. '--private-key 0x..' or '--account name') or PWN_FROM"
  # shellcheck disable=SC2086
  cast wallet address $PWN_SIGNER
}

now_ts() { need_rpc; cast block latest -f timestamp; }

rand_uint() { cast to-dec "0x$(od -An -N31 -tx1 /dev/urandom | tr -d ' \n')"; }
rand_b32() { echo "0x$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')"; }

# send <to> <sig> [args...]  — honours PWN_DRY_RUN; prints tx receipt JSON on stdout when sent.
send() {
  local to="$1" sig="$2"; shift 2
  if [[ "${PWN_DRY_RUN:-0}" == "1" ]]; then
    jq -cn --arg to "$to" --arg data "$(cast calldata "$sig" "$@")" --arg desc "$sig" \
      '{to: $to, value: "0", data: $data, description: $desc}'
    return 0
  fi
  [[ -n "${PWN_SIGNER:-}" ]] || die "set PWN_SIGNER to send transactions (or PWN_DRY_RUN=1)"
  log "-> $sig @ $to"
  # shellcheck disable=SC2086
  cast send --json $PWN_SIGNER "$to" "$sig" "$@"
}

# send_step: like send, but for intermediate txs (approvals). Dry-run: prints the tx JSON on stdout,
# so a caller collects every tx in order. Live: logs "tx <hash> status" to stderr and fails on revert.
send_step() {
  local out; out="$(send "$@")"
  if [[ "${PWN_DRY_RUN:-0}" == "1" ]]; then echo "$out"; return; fi
  log "tx $(jq -r .transactionHash <<<"$out") status $(jq -r .status <<<"$out")"
  [[ "$(jq -r .status <<<"$out")" == "0x1" ]] || die "transaction reverted"
}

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
    . as $p
    | ($fields | split(" ")) as $f
    | "(" + ($f | map(. as $k | (if ($p | has($k)) then $p[$k] else error("missing field: " + $k) end) | lit) | join(",")) + ")"
  ' <<<"$2"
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

read_doc() { # read a proposal document from a file or '-' (stdin)
  local src="${1:--}"
  if [[ "$src" == "-" ]]; then cat; else cat "$src"; fi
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
  [[ -n "$product" ]] || die "document needs a .product field (installments|fixed|stable)"
  product_fields "$product" >/dev/null

  local proposer; proposer="$(jq -r '.proposer // empty' <<<"$doc")"
  [[ -n "$proposer" ]] || proposer="$(signer_addr)"

  local p; p="$(jq '.proposal // {}' <<<"$doc")"
  jq -e 'has("isProposerLender")' <<<"$p" >/dev/null || die "proposal.isProposerLender is required (true = you lend, false = you borrow)"

  local nonce_space nonce expiration ucid limit
  nonce_space="$(jq -r '.nonceSpace // empty' <<<"$p")"
  [[ -n "$nonce_space" ]] || nonce_space="$(cast call "$(revoked_nonce_addr)" "currentNonceSpace(address)(uint256)" "$proposer" | awk '{print $1}')"
  nonce="$(jq -r '.nonce // empty' <<<"$p")"
  [[ -n "$nonce" ]] || nonce="$(rand_uint)"
  expiration="$(jq -r '.expiration // empty' <<<"$p")"
  [[ -n "$expiration" ]] || expiration="$(( $(now_ts) + 7 * 24 * 3600 ))"
  limit="$(jq -r '.availableCreditLimit // "0"' <<<"$p")"
  ucid="$(jq -r '.utilizedCreditId // empty' <<<"$p")"
  if [[ -z "$ucid" ]]; then
    if [[ "$limit" != "0" ]]; then ucid="$(rand_b32)"; else ucid="$ZERO_B32"; fi
  fi

  p="$(jq \
    --arg ns "$nonce_space" --arg n "$nonce" --arg exp "$expiration" --arg ucid "$ucid" \
    --arg loan "$(loan_addr)" --arg z "$ZERO_ADDR" --arg zb "$ZERO_B32" '
    {
      feedIntermediaryDenominations: [],
      feedInvertFlags: [false],
      availableCreditLimit: "0",
      proposerSpecHash: $zb,
      allowedAcceptor: $z,
      loanContract: $loan
    } + . + { nonceSpace: $ns, nonce: $n, expiration: $exp, utilizedCreditId: $ucid }
  ' <<<"$p")"

  # Sanity checks that would otherwise only surface as reverts.
  jq -e '(.feedInvertFlags | length) == ((.feedIntermediaryDenominations | length) + 1)' <<<"$p" >/dev/null \
    || die "feedInvertFlags must have exactly feedIntermediaryDenominations.length + 1 entries"
  jq -e '(.minCreditAmount // "0") | tostring != "0"' <<<"$p" >/dev/null || die "minCreditAmount must be > 0"

  proposal_tuple "$product" "$p" >/dev/null # validates all fields are present
  local hash; hash="$(proposal_hash "$product" "$p")"
  jq -n --arg product "$product" --arg addr "$(product_addr "$product")" --arg cid "$(chain_id)" \
    --arg proposer "$proposer" --arg hash "$hash" --argjson p "$p" \
    '{product: $product, productAddress: $addr, chainId: ($cid | tonumber), proposer: $proposer, hash: $hash, proposal: $p}'
}

# Build + publish on-chain via PWNLoan.makeProposalAcceptable. Prints the completed document.
cmd_propose() {
  local built; built="$(cmd_build "${1:--}")"
  local product; product="$(jq -r .product <<<"$built")"
  local p; p="$(jq .proposal <<<"$built")"
  local signer; signer="$(signer_addr)"
  [[ "$(echo "$signer" | tr '[:upper:]' '[:lower:]')" == "$(jq -r .proposer <<<"$built" | tr '[:upper:]' '[:lower:]')" ]] \
    || die "on-chain proposals are registered for msg.sender; proposer must equal the signer ($signer)"
  local out; out="$(send "$(loan_addr)" "makeProposalAcceptable(address,bytes)" "$(product_addr "$product")" "$(encode_proposal "$product" "$p")")"
  if [[ "${PWN_DRY_RUN:-0}" == "1" ]]; then
    echo "$out" >&2  # the unsigned tx; the document below is what acceptors need
  else
    log "tx $(jq -r .transactionHash <<<"$out") status $(jq -r .status <<<"$out")"
    [[ "$(jq -r .status <<<"$out")" == "0x1" ]] || die "makeProposalAcceptable failed"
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
  local sig
  # shellcheck disable=SC2086
  sig="$(cast wallet sign --no-hash $PWN_SIGNER "$hash")"
  jq --arg s "$sig" '. + {signature: $s}' <<<"$built"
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
  local from="" to="latest" proposer="" product_filter="" all=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --from-block) from="$2"; shift 2 ;;
      --to-block) to="$2"; shift 2 ;;
      --proposer) proposer="$2"; shift 2 ;;
      --product) product_filter="$2"; shift 2 ;;
      --all) all=1; shift ;;
      *) die "unknown scan option $1" ;;
    esac
  done
  [[ -n "$from" ]] || from=$(( $(cast block-number) - 50000 ))
  local loan; loan="$(loan_addr)"
  local topic; topic="$(cast sig-event "ProposalAcceptable(bytes32,address,address,bytes)")"
  local args=(--from-block "$from" --to-block "$to" --address "$loan" "$topic")
  # topic[2] = proposer; filter server-side when given
  [[ -n "$proposer" ]] && args+=("" "$(cast abi-encode 'f(address)' "$proposer")")
  local logs; logs="$(cast logs --json "${args[@]}")"
  local cid; cid="$(chain_id)"
  local now; now="$(now_ts)"

  jq -c '.[]' <<<"$logs" | while read -r entry; do
    local hash who paddr data name
    hash="$(jq -r '.topics[1]' <<<"$entry")"
    who="0x$(jq -r '.topics[2]' <<<"$entry" | tail -c 41)"
    paddr="0x$(jq -r '.topics[3]' <<<"$entry" | tail -c 41)"
    if [[ -n "$proposer" && "$(echo "$who" | tr '[:upper:]' '[:lower:]')" != "$(echo "$proposer" | tr '[:upper:]' '[:lower:]')" ]]; then continue; fi
    name="$(product_name_by_addr "$paddr")"
    [[ -n "$name" ]] || { log "skip $hash: unknown product $paddr"; continue; }
    [[ -z "$product_filter" || "$product_filter" == "$name" ]] || continue
    # event data = abi.encode(bytes proposal)
    data="$(cast abi-decode "f()(bytes)" "$(jq -r .data <<<"$entry")")"
    local p; p="$(decode_proposal "$name" "$data")" || { log "skip $hash: cannot decode"; continue; }
    local acceptable expired usable
    acceptable="$(cast call "$loan" "isProposalAcceptable(address,bytes32)(bool)" "$who" "$hash")"
    expired="$(jq -r --arg now "$now" '(.expiration | tonumber) <= ($now | tonumber)' <<<"$p")"
    usable="$(cast call "$(revoked_nonce_addr)" "isNonceUsable(address,uint256,uint256)(bool)" "$who" \
      "$(jq -r .nonceSpace <<<"$p")" "$(jq -r .nonce <<<"$p")")"
    local live=false
    [[ "$acceptable" == "true" && "$expired" == "false" && "$usable" == "true" ]] && live=true
    [[ "$all" == "1" || "$live" == "true" ]] || continue
    jq -cn --arg product "$name" --arg addr "$paddr" --arg cid "$cid" --arg proposer "$who" --arg hash "$hash" \
      --argjson p "$p" --argjson live "$live" --argjson block "$(jq '.blockNumber' <<<"$entry" | xargs cast to-dec)" \
      '{product: $product, productAddress: $addr, chainId: ($cid|tonumber), proposer: $proposer, hash: $hash, block: $block, live: $live, proposal: $p}'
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
  local doc; doc="$(read_doc "$file")"
  local product proposer p loan paddr
  product="$(jq -r .product <<<"$doc")"; proposer="$(jq -r .proposer <<<"$doc")"; p="$(jq .proposal <<<"$doc")"
  loan="$(loan_addr)"; paddr="$(product_addr "$product")"
  local hash; hash="$(proposal_hash "$product" "$p")"
  local is_lender; is_lender="$(jq -r .isProposerLender <<<"$p")"
  local credit_addr coll_addr; credit_addr="$(jq -r .creditAddress <<<"$p")"; coll_addr="$(jq -r .collateralAddress <<<"$p")"
  [[ -n "$credit" ]] || credit="$(jq -r .minCreditAmount <<<"$p")"
  if [[ -z "$ltv" ]]; then
    ltv="$(jq -r '.loanToValue // .acceptableLoanToValue' <<<"$p")"
  fi

  local acceptable expired usable now limit utilized remaining coll_amount
  now="$(now_ts)"
  acceptable="$(cast call "$loan" "isProposalAcceptable(address,bytes32)(bool)" "$proposer" "$hash")"
  expired="$(jq -r --arg now "$now" '(.expiration|tonumber) <= ($now|tonumber)' <<<"$p")"
  usable="$(cast call "$(revoked_nonce_addr)" "isNonceUsable(address,uint256,uint256)(bool)" "$proposer" "$(jq -r .nonceSpace <<<"$p")" "$(jq -r .nonce <<<"$p")")"
  limit="$(jq -r .availableCreditLimit <<<"$p")"
  if [[ "$limit" != "0" ]]; then
    utilized="$(cast call "$(utilized_credit_addr)" "utilizedCredit(address,bytes32)(uint256)" "$proposer" "$(jq -r .utilizedCreditId <<<"$p")" | awk '{print $1}')"
    remaining="$(jq -rn --arg l "$limit" --arg u "$utilized" '($l|tonumber) - ($u|tonumber) | if . < 0 then 0 else . end | tostring')"
  else
    utilized="n/a"; remaining="single-use"
  fi
  local quote_err=""
  if ! coll_amount="$(cast call "$paddr" "getCollateralAmount(address,uint256,address,address[],bool[],uint256)(uint256)" \
    "$credit_addr" "$credit" "$coll_addr" \
    "[$(jq -r '.feedIntermediaryDenominations | join(",")' <<<"$p")]" \
    "[$(jq -r '.feedInvertFlags | map(tostring) | join(",")' <<<"$p")]" "$ltv" 2>&1)"; then
    # Typical causes: stale feed (>1 day), missing feed in registry, wrong feed path / invert flags.
    quote_err="$(grep -o 'custom error [^,]*\|revert[^,]*' <<<"$coll_amount" | head -1)"
    [[ -n "$quote_err" ]] || quote_err="$(head -c 200 <<<"$coll_amount")"
    coll_amount="0"
  else
    coll_amount="$(awk '{print $1}' <<<"$coll_amount")"
  fi

  # Funding side of the proposer: lender needs credit balance+allowance, borrower needs collateral.
  local fund_token fund_need
  if [[ "$is_lender" == "true" ]]; then fund_token="$credit_addr"; fund_need="$credit"; else fund_token="$coll_addr"; fund_need="$coll_amount"; fi
  local bal allow
  bal="$(cast call "$fund_token" "balanceOf(address)(uint256)" "$proposer" | awk '{print $1}')"
  allow="$(cast call "$fund_token" "allowance(address,address)(uint256)" "$proposer" "$loan" | awk '{print $1}')"

  jq -n --arg hash "$hash" --argjson acceptable "$acceptable" --argjson expired "$expired" --argjson usable "$usable" \
    --arg limit "$limit" --arg utilized "$utilized" --arg remaining "$remaining" --arg credit "$credit" --arg ltv "$ltv" \
    --arg coll "$coll_amount" --arg qerr "$quote_err" --arg ft "$fund_token" --arg need "$fund_need" --arg bal "$bal" --arg allow "$allow" \
    --arg role "$( [[ "$is_lender" == "true" ]] && echo lender || echo borrower )" '
    {
      hash: $hash,
      onChainAcceptable: $acceptable,
      expired: $expired,
      nonceUsable: $usable,
      availableCreditLimit: $limit, utilizedCredit: $utilized, remainingCredit: $remaining,
      quote: ({ creditAmount: $credit, loanToValue: $ltv, collateralAmount: $coll }
              + (if $qerr != "" then {error: $qerr} else {} end)),
      proposerRole: $role,
      proposerFunding: { token: $ft, needed: $need, balance: $bal, allowanceToLoan: $allow,
        ok: (($bal|tonumber) >= ($need|tonumber) and ($allow|tonumber) >= ($need|tonumber)) }
    }
    | .acceptableNow = ((.expired | not) and .nonceUsable and .proposerFunding.ok and (.quote.error == null)
        and (.remainingCredit == "single-use" or ((.remainingCredit|tonumber) >= ($credit|tonumber))))
  '
  log "note: onChainAcceptable=false is fine if you hold an off-chain signature for this proposal."
}

# Approve the PWNLoan contract to pull an ERC20 amount from the signer.
cmd_approve() {
  local token="${1:?usage: approve <token> <amount|max> [spender]}" amount="${2:?amount}" spender="${3:-}"
  [[ "$amount" == "max" ]] && amount="115792089237316195423570985008687907853269984665640564039457584007913129639935"
  [[ -n "$spender" ]] || spender="$(loan_addr)"
  send "$token" "approve(address,uint256)" "$spender" "$amount"
}

# Accept a proposal (on-chain or signed) and create a loan.
cmd_accept() {
  local file="${1:?usage: accept <proposal.json|-> --credit-amount N [--ltv N] [--signature 0x..] [--approve] [--extra 0x..]}"; shift
  local credit="" ltv="" sig="" approve=0 extra="0x"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --credit-amount) credit="$2"; shift 2 ;;
      --ltv) ltv="$2"; shift 2 ;;
      --signature) sig="$2"; shift 2 ;;
      --approve) approve=1; shift ;;
      --extra) extra="$2"; shift 2 ;;
      *) die "unknown accept option $1" ;;
    esac
  done
  [[ -n "$credit" ]] || die "--credit-amount is required (in credit token base units)"
  local doc; doc="$(read_doc "$file")"
  local product proposer p loan paddr
  product="$(jq -r .product <<<"$doc")"; proposer="$(jq -r .proposer <<<"$doc")"; p="$(jq .proposal <<<"$doc")"
  loan="$(loan_addr)"; paddr="$(product_addr "$product")"
  # Signature: --signature flag, else .signature from the document (from `sign`), else 0x (on-chain proposal).
  [[ -n "$sig" ]] || sig="$(jq -r '.signature // "0x"' <<<"$doc")"

  local values
  case "$product" in
    installments) values="($credit)" ;;
    fixed|stable)
      [[ -n "$ltv" ]] || ltv="$(jq -r .acceptableLoanToValue <<<"$p")"
      values="($credit,$ltv)" ;;
  esac

  if [[ "$approve" == "1" ]]; then
    local is_lender; is_lender="$(jq -r .isProposerLender <<<"$p")"
    if [[ "$is_lender" == "true" ]]; then
      # We are the borrower: approve collateral (+1% buffer for oracle moves between quote and inclusion).
      local q; q="$(cast call "$paddr" "getCollateralAmount(address,uint256,address,address[],bool[],uint256)(uint256)" \
        "$(jq -r .creditAddress <<<"$p")" "$credit" "$(jq -r .collateralAddress <<<"$p")" \
        "[$(jq -r '.feedIntermediaryDenominations | join(",")' <<<"$p")]" \
        "[$(jq -r '.feedInvertFlags | map(tostring) | join(",")' <<<"$p")]" \
        "${ltv:-$(jq -r '.loanToValue // .acceptableLoanToValue' <<<"$p")}" | awk '{print $1}')"
      local qb; qb="$(jq -rn --arg q "$q" '($q|tonumber) * 101 / 100 | floor | tostring')"
      log "collateral quote: $q (approving $qb incl. 1% buffer)"
      send_step "$(jq -r .collateralAddress <<<"$p")" "approve(address,uint256)" "$loan" "$qb"
    else
      # We are the lender: approve exactly the principal.
      send_step "$(jq -r .creditAddress <<<"$p")" "approve(address,uint256)" "$loan" "$credit"
    fi
  fi

  local data; data="$(encode_proposal_data "$product" "$p" "$values")"
  local empty_lender="($ZERO_ADDR,0x,$ZERO_ADDR,0x)" empty_borrower="($ZERO_ADDR,0x)"
  local out
  out="$(send "$loan" "create((address,address,bytes,bytes32[],bytes),(address,bytes,address,bytes),(address,bytes),bytes)" \
    "($proposer,$paddr,$data,[],$sig)" "$empty_lender" "$empty_borrower" "$extra")"
  if [[ "${PWN_DRY_RUN:-0}" == "1" ]]; then echo "$out"; return; fi
  local topic; topic="$(cast sig-event "LOANCreated(uint256,bytes32,address,(bool,bytes32,(uint8,address,uint256,uint256),address,uint256),(address,bytes,address,bytes),(address,bytes),bytes)")"
  local loan_id
  loan_id="$(jq -r --arg t "$topic" --arg a "$(echo "$loan" | tr '[:upper:]' '[:lower:]')" \
    '.logs[] | select((.address|ascii_downcase) == $a and .topics[0] == $t) | .topics[1]' <<<"$out" | head -1)"
  jq -n --arg tx "$(jq -r .transactionHash <<<"$out")" --arg status "$(jq -r .status <<<"$out")" \
    --arg id "$( [[ -n "$loan_id" ]] && cast to-dec "$loan_id" || echo "")" '{tx: $tx, status: $status, loanId: $id}'
}

cmd_loan() {
  local id="${1:?usage: loan <loanId>}" loan; loan="$(loan_addr)"
  local raw status debt owner
  raw="$(cast call "$loan" "getLOAN(uint256)((address,uint40,(uint8,address,uint256,uint256),address,uint256,uint256,uint256,address))" "$id" --json)"
  status="$(cast call "$loan" "getLOANStatus(uint256)(uint8)" "$id")"
  debt="$(cast call "$loan" "getLOANDebt(uint256)(uint256)" "$id" | awk '{print $1}')"
  owner="$(cast call "$(loan_token_addr)" "ownerOf(uint256)(address)" "$id" 2>/dev/null || echo "$ZERO_ADDR")"
  local product; product="$(jq -r '.[0][7]' <<<"$raw")"
  local pname; pname="$(product_name_by_addr "$product")"
  local extra="{}"
  case "$pname" in
    installments)
      local ld lim
      ld="$(cast call "$product" "loanData(address,uint256)(uint40,uint40,uint176)" "$loan" "$id" --json)"
      lim="$(cast call "$product" "getDefaultDebtLimit(address,uint256,uint256)(uint256)" "$loan" "$id" 0 | awk '{print $1}')"
      extra="$(jq -c --arg lim "$lim" '{aprBps: (.[0]|tostring), defaultTimestamp: (.[1]|tostring), debtLimitTangent: (.[2]|tostring), currentDebtLimit: $lim}' <<<"$ld")" ;;
    fixed|stable)
      local ld
      ld="$(cast call "$product" "loanData(address,uint256)(uint40,$( [[ $pname == fixed ]] && echo 'uint40,' )uint40,uint16,bytes)" "$loan" "$id" --json 2>/dev/null || echo null)"
      extra="$(jq -c '{loanData: .}' <<<"$ld")" ;;
  esac
  jq -n --argjson r "$raw" --arg status "$status" --arg debt "$debt" --arg owner "$owner" --arg pname "$pname" --argjson extra "$extra" '
    def s: tostring;
    ($r[0]) as $l |
    {
      status: ($status|tonumber), statusName: ({"0":"DEAD","2":"RUNNING","3":"REPAID","4":"DEFAULTED"}[$status] // "UNKNOWN"),
      borrower: $l[0], lastUpdateTimestamp: ($l[1]|s),
      collateral: {category: $l[2][0], address: $l[2][1], id: ($l[2][2]|s), amount: ($l[2][3]|s)},
      creditAddress: $l[3], principal: ($l[4]|s), pastAccruedInterest: ($l[5]|s), unclaimedRepayment: ($l[6]|s),
      product: $l[7], productName: $pname, debt: $debt, loanOwner: $owner, productData: $extra
    }'
}

cmd_repay() {
  local id="${1:?usage: repay <loanId> [amount|0=full] [--approve]}" amount="${2:-0}" approve="${3:-}"
  local loan; loan="$(loan_addr)"
  if [[ "$approve" == "--approve" || "$amount" == "--approve" ]]; then
    [[ "$amount" == "--approve" ]] && amount=0
    local credit debt need
    credit="$(cast call "$loan" "getLOAN(uint256)((address,uint40,(uint8,address,uint256,uint256),address,uint256,uint256,uint256,address))" "$id" --json | jq -r '.[0][3]')"
    debt="$(cast call "$loan" "getLOANDebt(uint256)(uint256)" "$id" | awk '{print $1}')"
    # Interest keeps accruing until inclusion: approve debt + 0.1% when repaying in full.
    if [[ "$amount" == "0" ]]; then need="$(jq -rn --arg d "$debt" '($d|tonumber) * 1001 / 1000 | floor | tostring')"; else need="$amount"; fi
    send_step "$credit" "approve(address,uint256)" "$loan" "$need"
  fi
  send "$loan" "repay(uint256,uint256)" "$id" "$amount"
}

cmd_claim() { send "$(loan_addr)" "claimRepayment(uint256)" "${1:?usage: claim <loanId>}"; }

cmd_liquidate() { send "$(loan_addr)" "liquidate(uint256,bytes)" "${1:?usage: liquidate <loanId>}" 0x; }

cmd_help() {
  sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
  cat <<'EOF'
Commands:
  addresses [chainId]                         Print v1.5 deployment for a chain (default: RPC chain).
  build <doc.json|->                          Fill defaults + compute EIP-712 hash. No transaction.
  propose <doc.json|->                        build, then PWNLoan.makeProposalAcceptable (on-chain proposal).
  sign <doc.json|->                           build, then sign the digest off-chain (EOA only; prefer propose).
  withdraw <proposalHash>                     PWNLoan.makeProposalUnacceptable (retract on-chain proposal).
  revoke-nonce <nonce> [nonceSpace]           Revoke one nonce (kills every proposal using it).
  revoke-nonce-space                          Revoke ALL your outstanding proposals at once.
  scan [--from-block N] [--to-block N] [--proposer 0x..] [--product NAME] [--all]
                                              List live on-chain proposals from ProposalAcceptable events.
  check <doc.json|-> [--credit-amount N] [--ltv N]
                                              Validity + collateral quote + proposer funding for a proposal.
  approve <token> <amount|max> [spender]      ERC20 approve (default spender: PWNLoan).
  accept <doc.json|-> --credit-amount N [--ltv N] [--signature 0x..] [--approve] [--extra 0x..]
                                              PWNLoan.create from a proposal; prints loanId.
  loan <loanId>                               Loan state, status, debt, owner, product data.
  repay <loanId> [amount|0] [--approve]       Repay part or all (0 = full debt).
  claim <loanId>                              Claim repayments held in the vault (LOAN owner only).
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
