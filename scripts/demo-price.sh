#!/usr/bin/env bash
# Usage: ./scripts/demo-price.sh <usd-price>   e.g. 250 or 187.5
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
[ -f "$ROOT/.demo/addresses.env" ] || { echo "run ./scripts/demo.sh first" >&2; exit 1; }
# shellcheck disable=SC1091
source "$ROOT/.demo/addresses.env"
RPC="http://127.0.0.1:8545"
KEY="0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80"
PRICE="${1:?usage: demo-price.sh <usd-price>}"
RAW=$(python3 -c "print(int(round(float('$PRICE') * 1e8)))")
cast send "$FEED" "set(int256)" "$RAW" --rpc-url "$RPC" --private-key "$KEY" >/dev/null
cast send "$HOOK" "sync()" --rpc-url "$RPC" --private-key "$KEY" >/dev/null
echo "NVDA -> \$$PRICE; mark synced. Hit Refresh in the UI."
echo "health (mark, leverage, lpEquity, claim, dormant):"
cast call "$LENS" "poolHealth(address)(uint256,uint256,uint256,uint256,bool)" "$HOOK" --rpc-url "$RPC" 2>/dev/null || true
