#!/usr/bin/env bash
# Read-only pool snapshot. usage: snap.sh <hook> [trader]   (needs ETH_RPC_URL)
H=$1; T=${2:-0x04b604Bab2Bde035308749605CB34ABa1530C75e}
O=$(cast call $H 'oracle()(address)'); R=$(cast call $H 'risk()(address)'); S=$(cast call $H 'synth()(address)')
f() { cast --from-wei "$(echo $1 | awk '{print $1}')"; }
P=$(cast call $O 'price()(uint256)' 2>/dev/null | awk '{print $1}')
X=$(cast call $H 'xTrader()(uint256)' | awk '{print $1}'); Y=$(cast call $H 'yPool()(uint256)' | awk '{print $1}')
echo "oracle=$( [ -n "$P" ] && f $P || echo STALE/CLOSED ) mark=$(f $(cast call $H 'markPrice()(uint256)')) x=$(f $X) y=$(f $Y) lev=$(f $(cast call $R 'currentLeverage(uint256,uint256)(uint256)' $Y $X)) synthBal=$(f $(cast call $S 'balanceOf(address)(uint256)' $T)) tUSDG=$(cast call $(cast call $H 'quote()(address)') 'balanceOf(address)(uint256)' $T | awk '{print $1/1e6}')"
