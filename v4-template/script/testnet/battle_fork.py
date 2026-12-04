#!/usr/bin/env python3
"""Stress scenarios on a LOCAL anvil fork of Robinhood testnet (nothing touches the live chain).
Overwrites the Data Streams adapter's cached price/status to simulate shocks, close, stale oracle.
Setup: see script/testnet/README.md. Needs these env vars (copy script/testnet/.env.example):
  RPC_URL, RELAYER_PRIVATE_KEY (LP wallet), TRADER_PRIVATE_KEY,
  ADAPTER_ADDRESS, TESTNET_USDG, HOOK_5X and/or HOOK_500X."""
import os, subprocess, sys, time, json

RPC = os.environ["RPC_URL"]; PORT = "8546"; FORK = f"http://127.0.0.1:{PORT}"
LPK = os.environ["RELAYER_PRIVATE_KEY"]; TRK = os.environ["TRADER_PRIVATE_KEY"]
ADAPTER = os.environ["ADAPTER_ADDRESS"]
TUSDG = os.environ["TESTNET_USDG"]
H = {k: os.environ[v] for k, v in (("5x", "HOOK_5X"), ("500x", "HOOK_500X")) if os.environ.get(v)}
# Wallet addresses are derived from the keys, never hard-coded.
def _addr(pk): return subprocess.run(["cast", "wallet", "address", "--private-key", pk], capture_output=True, text=True, check=True).stdout.strip()
LP = _addr(LPK); TR = _addr(TRK)

def sh(cmd, check=True):
    p = subprocess.run(cmd, capture_output=True, text=True)
    out = (p.stdout + p.stderr)
    if check and p.returncode: raise RuntimeError(out[-400:])
    return p.returncode, out
def cast(*a, check=True): return sh(["cast", *a, "--rpc-url", FORK], check)
def call(to, sig, *a): return cast("call", to, sig, *a)[1].split()[0]
def w(x): return int(x) / 1e18

def set_oracle(mid_wad, status=2, age=0):
    ts = int(cast("block", "latest", "--field", "timestamp")[1].split()[0]) - age
    cast("rpc", "anvil_setStorageAt", ADAPTER, "0x0", "0x%064x" % ((status << 32) | ts))
    cast("rpc", "anvil_setStorageAt", ADAPTER, "0x1", "0x%064x" % int(mid_wad))
    # forge caches fork storage per block number; mine a block so the next script sees the new oracle
    cast("rpc", "anvil_mine", "1")
def oracle_ok():
    rc, out = cast("call", ADAPTER, "price()(uint256)", check=False); return rc == 0, out.strip()[:60]

def swap(kind, hook, amt, key):
    sig = f"{kind}(address,uint256)"
    rc, out = sh(["forge", "script", "script/testnet/TradeProbe.s.sol", "--tc", "TradeProbe", "--sig", sig, hook, str(amt),
                  "--rpc-url", FORK, "--private-key", key, "--broadcast"], check=False)
    ok = "ONCHAIN EXECUTION COMPLETE" in out
    why = "" if ok else next((l.strip() for l in out.splitlines() if "revert" in l.lower() or "Error" in l), out[-120:])
    return ok, why
def bal(tok, a): return int(call(tok, "balanceOf(address)(uint256)", a))
def state(hook):
    risk = call(hook, "risk()(address)")
    x, y = w(call(hook, "xTrader()(uint256)")), w(call(hook, "yPool()(uint256)"))
    try: m = w(call(hook, "markPrice()(uint256)"))
    except Exception: m = float("nan")
    lev = w(call(risk, "currentLeverage(uint256,uint256)(uint256)", str(int(y*1e18)), str(int(x*1e18)))) if x or y else 0
    return dict(x=x, y=y, mark=m, T=x*m, lev=lev, risk=risk)
def show(label, hook):
    s = state(hook); print(f"   [{label}] mark={s['mark']:.6g} x={s['x']:.5g} T={s['T']:.2f} Y={s['y']:.2f} LPE={s['y']-s['T']:.2f} lev={s['lev']:.2f}"); return s

def lp_add(hook, amt):
    sh(["forge","script","script/testnet/TradeProbe.s.sol","--tc","TradeProbe","--sig","backing(address,uint256)",hook,str(amt),"--rpc-url",FORK,"--private-key",LPK,"--broadcast"])
def lp_exit(hook):
    sh_ = int(call(hook, "sharesOf(address)(uint256)", LP)); q0 = bal(TUSDG, LP)
    rc, out = cast("send", hook, "removeBacking(uint256)", str(sh_), "--private-key", LPK, check=False)
    return rc == 0, (bal(TUSDG, LP) - q0) / 1e6, out[-160:] if rc else ""
def sell_all(hook):
    s = call(hook, "synth()(address)"); b = bal(s, TR); q0 = bal(TUSDG, TR)
    if b == 0: return True, 0.0, "nothing"
    ok, why = swap("sell", hook, b, TRK); return ok, (bal(TUSDG, TR) - q0) / 1e6, why

def scenario(name, fn, hook_key):
    hook = H[hook_key]
    snap = cast("rpc", "evm_snapshot")[1].strip().strip('"')
    print(f"\n=== {name} [{hook_key}] ===")
    try: fn(hook)
    except Exception as e: print("   !! harness error:", str(e)[:300])
    cast("rpc", "evm_revert", snap)

def base_setup(hook, lp=100_000, long=20_000):
    p0 = int(call(ADAPTER, "price()(uint256)", ) ) if oracle_ok()[0] else 151_000_000_000_000_000_000
    set_oracle(p0); lp_add(hook, lp * 10**6); set_oracle(p0)
    ok, why = swap("buy", hook, long * 10**6, TRK); print(f"   buy {long} tUSDG: {'ok' if ok else 'FAIL '+why}")
    show("after buy", hook); return p0

def s_down(hook):
    p0 = base_setup(hook); set_oracle(p0 * 0.997); print("   oracle -0.3%"); s = show("shocked", hook)
    ok, got, why = sell_all(hook); print(f"   trader sell: {'ok' if ok else 'FAIL '+why}, got {got:.2f} tUSDG"); set_oracle(p0*0.997)
    ok, got, why = lp_exit(hook); print(f"   LP exit: {'ok' if ok else 'FAIL '+why}, got {got:.2f} tUSDG (deposited 100000)")
def s_up(hook):
    p0 = base_setup(hook); set_oracle(p0 * 1.01); print("   oracle +1% (bank-run)"); s = show("shocked", hook)
    print(f"   claim/backing = {s['T']/s['y']:.4f}")
    ok, got, why = lp_exit(hook); print(f"   LP exit: {'ok' if ok else 'FAIL '+why}, got {got:.2f} tUSDG"); set_oracle(p0*1.01)
    show("after LP exit", hook)
    ok, got, why = sell_all(hook); print(f"   trader sell: {'ok' if ok else 'FAIL '+why}, got {got:.2f} tUSDG"); show("final", hook)
def s_crash(hook):
    p0 = base_setup(hook); set_oracle(p0 * 0.95); print("   oracle -5% (crash)"); show("crashed", hook)
    minp = w(call(state(hook)["risk"], "minPrice()(uint256)")); print(f"   minPrice={minp:.6g}")
    ok, why = swap("buy", hook, 100 * 10**6, TRK); print(f"   new buy: {'ALLOWED' if ok else 'blocked ('+why[:80]+')'}"); set_oracle(p0*0.95)
    ok, got, why = sell_all(hook); print(f"   trader sell: {'ok' if ok else 'FAIL '+why}, got {got:.4f} tUSDG"); set_oracle(p0*0.95)
    ok, got, why = lp_exit(hook); print(f"   LP exit: {'ok' if ok else 'FAIL '+why}, got {got:.2f} tUSDG")
    set_oracle(p0); ok, why = swap("buy", hook, 100 * 10**6, TRK); print(f"   after recovery buy: {'ok' if ok else 'FAIL '+why}")
def s_closed(hook):
    p0 = base_setup(hook); set_oracle(p0, status=5); print("   marketStatus=5 (closed)"); print("   oracle:", oracle_ok())
    ok, why = swap("buy", hook, 100 * 10**6, TRK); print(f"   buy: {'ALLOWED' if ok else 'blocked'}"); set_oracle(p0, status=5)
    ok, got, why = sell_all(hook); print(f"   sell: {'ok, got %.2f' % got if ok else 'blocked (%s)' % why[:70]}"); set_oracle(p0, status=5)
    ok, got, why = lp_exit(hook); print(f"   LP exit at last fresh mark: {'ok, got %.2f' % got if ok else 'FAIL '+why}")
def s_stale(hook):
    p0 = base_setup(hook); set_oracle(p0, age=300); print("   report 300 s old"); print("   oracle:", oracle_ok())
    ok, why = swap("buy", hook, 100 * 10**6, TRK); print(f"   buy: {'ALLOWED' if ok else 'blocked'}"); set_oracle(p0, age=300)
    ok, got, why = lp_exit(hook); print(f"   LP exit: {'ok, got %.2f' % got if ok else 'FAIL '+why}")

def s_crash2(hook):
    """crash with the LP staying in, then oracle recovers: does the market wake?"""
    p0 = base_setup(hook); set_oracle(p0 * 0.95); print("   oracle -5% (crash), LP stays in"); show("crashed", hook)
    ok, why = swap("buy", hook, 100 * 10**6, TRK); print(f"   buy during crash: {'ALLOWED' if ok else 'blocked'}")
    set_oracle(p0); s = show("oracle back to start", hook)
    ok, why = swap("buy", hook, 100 * 10**6, TRK); print(f"   buy after recovery: {'ok' if ok else 'FAIL '+why[-60:]}")
    ok, got, why = sell_all(hook); print(f"   trader sell all: {'ok, got %.2f' % got if ok else 'FAIL '+why[-60:]}")
    ok, got, why = lp_exit(hook); print(f"   LP exit: {'ok, got %.2f' % got if ok else 'FAIL'} (deposited 100000)")

SC = {"crash2": s_crash2, "down": s_down, "up": s_up, "crash": s_crash, "closed": s_closed, "stale": s_stale}
if __name__ == "__main__":
    pool = sys.argv[1]
    if pool not in H: sys.exit(f"set HOOK_{pool.upper()} (see script/testnet/.env.example)")
    names = sys.argv[2:] or list(SC)
    node = subprocess.Popen(["anvil", "--fork-url", RPC, "--port", PORT, "--silent"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        for _ in range(60):
            if cast("block", "latest", check=False)[0] == 0: break
            time.sleep(1)
        # make the LP wallet own no shares in the fork's 500x pool baseline (it already exited live)
        for n in names: scenario(n, SC[n], pool)
    finally:
        node.terminate()
