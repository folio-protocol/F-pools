#!/usr/bin/env bash
# One-command local demo: Anvil + FPools NVDAx5 market + UI.
#
#   ./scripts/demo.sh            # start everything (UI on http://localhost:5173)
#   ./scripts/demo-price.sh 250  # move the mock NVDA price to $250 and sync the mark
#   ./scripts/demo-stop.sh       # stop anvil and the UI
#
# Uses Anvil's public default account #0 (worthless outside a local node).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
STATE="$ROOT/.demo"
RPC="http://127.0.0.1:8545"
ANVIL_KEY="0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80"

for bin in anvil forge cast npm; do
  command -v "$bin" >/dev/null || { echo "missing dependency: $bin" >&2; exit 1; }
done

mkdir -p "$STATE"
"$ROOT/scripts/demo-stop.sh" >/dev/null 2>&1 || true

echo "==> starting anvil"
anvil --port 8545 >"$STATE/anvil.log" 2>&1 &
echo $! >"$STATE/anvil.pid"
for _ in $(seq 1 30); do cast chain-id --rpc-url "$RPC" >/dev/null 2>&1 && break; sleep 0.5; done
cast chain-id --rpc-url "$RPC" >/dev/null || { echo "anvil did not start; see $STATE/anvil.log" >&2; exit 1; }

echo "==> deploying NVDAx5 market (LocalLab)"
cd "$ROOT/v4-template"
forge script script/battle/LocalLab.s.sol --rpc-url "$RPC" --broadcast --private-key "$ANVIL_KEY" \
  >"$STATE/deploy.log" 2>&1 || { tail -40 "$STATE/deploy.log"; exit 1; }

# console2.log lines look like "  Hook 0xabc..." -> grab the trailing address by label.
get() { grep -E "^ *$1( |\()" "$STATE/deploy.log" | grep -oE '0x[0-9a-fA-F]{40}' | tail -1; }
HOOK=$(get Hook); SYNTH=$(get Synth); FEED=$(get Feed); QUOTE=$(get Quote)
PM=$(get PoolManager); ROUTER=$(get SwapRouter); LENS=$(get Lens)
for v in HOOK SYNTH FEED QUOTE PM ROUTER LENS; do
  [ -n "${!v}" ] || { echo "could not parse $v from deploy log" >&2; tail -30 "$STATE/deploy.log"; exit 1; }
done

cat >"$STATE/addresses.env" <<ENV
HOOK=$HOOK
SYNTH=$SYNTH
FEED=$FEED
QUOTE=$QUOTE
LENS=$LENS
ENV

cat >"$ROOT/fpools-ui/.env.demo" <<ENV
VITE_CHAIN_ID=31337
VITE_RPC_URL=$RPC
VITE_QUOTE=$QUOTE
VITE_POOL_MANAGER=$PM
VITE_V4_SWAP_ROUTER=$ROUTER
VITE_LENS=$LENS
VITE_DEMO_HOOK=$HOOK
VITE_DEMO_SYNTH=$SYNTH
VITE_DEMO_FEED=$FEED
ENV

cat <<MSG

  NVDAx5 market live on Anvil
    hook   $HOOK
    synth  $SYNTH
    feed   $FEED   (mock NVDA/USD, starts at \$200)

  Wallet setup (MetaMask): add network  RPC $RPC  chain id 31337,
  then import Anvil account #0 (0xf39F…2266; its key is printed at the top of .demo/anvil.log). It holds 1M mock USDG minus 20k backing.

  Move the price:  ./scripts/demo-price.sh 250
  Stop:            ./scripts/demo-stop.sh

MSG

echo "==> starting UI on http://localhost:5173"
cd "$ROOT/fpools-ui"
[ -d node_modules ] || npm install
npm run dev -- --mode demo >"$STATE/ui.log" 2>&1 &
echo $! >"$STATE/ui.pid"
sleep 2
echo "UI log: $STATE/ui.log"
