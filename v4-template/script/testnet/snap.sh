#!/usr/bin/env bash
# Read-only pool snapshot. usage: snap.sh <hook> [wallet]   (needs ETH_RPC_URL)
# [wallet] defaults to the address of $TRADER_PRIVATE_KEY, or $SNAP_WALLET if set.
H=${1:?usage: snap.sh <hook> [wallet]}
T=${2:-${SNAP_WALLET:-}}
[ -z "$T" ] && [ -n "$TRADER_PRIVATE_KEY" ] && T=$(cast wallet address --private-key "$TRADER_PRIVATE_KEY")
[ -n "$T" ] || { echo "pass a wallet address or set SNAP_WALLET / TRADER_PRIVATE_KEY" >&2; exit 1; }
O=$(cast call $H 'oracle()(address)'); R=$(cast call $H 'risk()(address)'); S=$(cast call $H 'synth()(address)')
f() { cast --from-wei "$(echo $1 | awk '{print $1}')"; }
P=$(cast call $O 'price()(uint256)' 2>/dev/null | awk '{print $1}')
X=$(cast call $H 'xTrader()(uint256)' | awk '{print $1}'); Y=$(cast call $H 'yPool()(uint256)' | awk '{print $1}')
echo "oracle=$( [ -n "$P" ] && f $P || echo STALE/CLOSED ) mark=$(f $(cast call $H 'markPrice()(uint256)')) x=$(f $X) y=$(f $Y) lev=$(f $(cast call $R 'currentLeverage(uint256,uint256)(uint256)' $Y $X)) synthBal=$(f $(cast call $S 'balanceOf(address)(uint256)' $T)) tUSDG=$(cast call $(cast call $H 'quote()(address)') 'balanceOf(address)(uint256)' $T | awk '{print $1/1e6}')"
