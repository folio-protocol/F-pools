#!/usr/bin/env bash
# usage: battle_ladder.sh <hook> <amt1_tUSDG> <amt2> ...
# Needs RPC_URL and TRADER_PRIVATE_KEY in the environment (see script/testnet/README.md).
: "${RPC_URL:?set RPC_URL}"; : "${TRADER_PRIVATE_KEY:?set TRADER_PRIVATE_KEY}"
H=$1; shift; TR=$(cast wallet address --private-key "$TRADER_PRIVATE_KEY")
for A in "$@"; do
  echo "--- buy $A tUSDG"
  forge script script/testnet/TradeProbe.s.sol --tc TradeProbe --sig "buy(address,uint256)" $H $((A*1000000)) \
    --rpc-url $RPC_URL --private-key "$TRADER_PRIVATE_KEY" --broadcast 2>&1 | grep -E "SUCCESSFUL|Error|revert" | head -2
  script/testnet/snap.sh $H $TR
  python3 - <<PY
import subprocess
def c(*a): return subprocess.check_output(["cast",*a],text=True).split()[0]
h="$H"; r=c("call",h,"risk()(address)")
x=int(c("call",h,"xTrader()(uint256)"))/1e18; y=int(c("call",h,"yPool()(uint256)"))/1e18
m=int(c("call",h,"markPrice()(uint256)"))/1e18; L=int(c("call",r,"maxLeverage()(uint256)"))/1e18
t=x*m; lpe=y-t; print(f"   check: T={t:.2f} LPE={lpe:.2f} T/Y={t/y:.1%} expected lev={L*lpe/(lpe+t):.4f}")
PY
done
