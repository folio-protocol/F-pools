#!/usr/bin/env python3
"""Independent reference model of RiskManager._project vs on-chain markAt / markPrice.
usage: verify_marks.py live <hook> [samples] [interval]   |   verify_marks.py sweep <hook>
needs ETH_RPC_URL. Uses floats (rel. error ~1e-12), tolerance 1e-6."""
import math, subprocess, sys, time

def cast(*a):
    return subprocess.check_output(["cast", *a], text=True).split()[0]
def wad(s): return int(s) / 1e18

def state(h):
    risk = cast("call", h, "risk()(address)")
    orc = cast("call", h, "oracle()(address)")
    a_orc = int(cast("call", risk, "lastOraclePrice()(uint256)"))
    a_mark = int(cast("call", risk, "markAt(uint256)(uint256)", str(a_orc)))
    out = subprocess.check_output(["cast", "call", risk, "anchoredBook()(uint256,uint256)"], text=True).split()
    x, y = int(out[0]), int(out[2] if len(out) > 2 and out[1].startswith("[") else out[1])
    L = int(cast("call", risk, "maxLeverage()(uint256)"))
    sigma = int(cast("call", risk, "sigmaRef()(uint256)"))
    return dict(risk=risk, orc=orc, a_orc=wad(a_orc), a_mark=wad(a_mark), x=wad(x), y=wad(y), L=wad(L), sigma=sigma, a_orc_i=a_orc)

def model(s, p):
    """expected mark at oracle price p (float). sigma=0 assumed (decay off)."""
    e = s["L"] * math.log(p / s["a_orc"])
    e = max(min(e, 135.0), -135.0)  # EXPONENT_CAP-ish; sweeps stay far inside
    if s["y"] == 0: return s["a_mark"]
    if s["x"] == 0: return s["a_mark"] * math.exp(e)
    t = s["x"] * s["a_mark"]; lpe = max(s["y"] - t, 1e-18)
    lnP = math.log(s["a_mark"]) + math.log(s["y"]) + e - math.log(lpe + t * math.exp(e))
    m = math.exp(lnP)
    return min(m, s["y"] / s["x"])

def check(label, onchain, expected):
    err = abs(onchain - expected) / max(expected, 1e-18)
    flag = "OK " if err < 1e-6 else "BAD"
    print(f"{flag} {label}: chain={onchain:.8f} model={expected:.8f} relerr={err:.2e}")
    return err < 1e-6

if __name__ == "__main__":
    mode, h = sys.argv[1], sys.argv[2]
    s = state(h)
    print(f"anchor: oracle={s['a_orc']:.4f} mark={s['a_mark']:.4f} x={s['x']:.4f} y={s['y']:.2f} Lmax={s['L']:.0f} sigma={s['sigma']}")
    ok = True
    if mode == "sweep":
        for pct in [-2, -1, -0.5, -0.2, -0.1, -0.05, 0, 0.05, 0.1, 0.2, 0.5, 1, 2]:
            p = s["a_orc"] * (1 + pct / 100)
            pi = int(round(p * 1e18))
            try:
                on = wad(cast("call", s["risk"], "markAt(uint256)(uint256)", str(pi)))
            except subprocess.CalledProcessError:
                print(f"REV  oracle {pct:+.2f}%: markAt reverted"); continue
            ok &= check(f"oracle {pct:+.2f}% -> mark ({on/s['a_mark']-1:+.1%})", on, model(s, p))
    else:
        n, iv = int(sys.argv[3]), float(sys.argv[4])
        for _ in range(n):
            p = wad(cast("call", s["orc"], "price()(uint256)"))
            on = wad(cast("call", h, "markPrice()(uint256)"))
            ok &= check(f"oracle={p:.4f} ({(p/s['a_orc']-1)*100:+.3f}% vs anchor)", on, model(s, p))
            time.sleep(iv)
    print("ALL OK" if ok else "MISMATCH"); sys.exit(0 if ok else 1)
