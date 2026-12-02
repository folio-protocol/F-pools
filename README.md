# FPools

Uniswap v4 hook for USDG-settled leveraged synthetics on [Robinhood Chain](https://robinhood.com/) (chain ID `4663`).

Traders buy a fungible long token. LPs are the short / counterparty. The v4 USDG/FPools pool is the execution and backing book — no per-trader position ledger and no separate collateral vault. Contracts are generic (`FPools*`); asset name and symbol are constructor args (`NVDAx5`, `TSLAx5`, `PONSx5`, …).

Fills track an oracle mark, not a Uniswap CLAMM curve. HEAD leverage is computed from the book on every oracle sync:

```text
L = L_max × LPE / (LPE + T)
```

`T = 0` → `L_max` (default 5×). Empty book or `LPE = 0` → `0`. If a mark would make trader claim exceed USDG on the hook (`Y`), the book clamps `P = Y / X_trader` and pauses new longs.

## Layout

| Path | What |
|---|---|
| [`v4-template/`](v4-template/) | Foundry project — contracts, tests, deploy scripts |
| [`v4-template/src/`](v4-template/src/) | `FPoolsHook`, `FPoolsToken`, `RiskManager`, `OracleAdapter`, `TwapOracleAdapter`, factory |
| [`v4-template/script/`](v4-template/script/) | `DeployFPools.s.sol` + `script/config/<market>.json` |
| [`v4-template/docs/`](v4-template/docs/) | Whitepaper, development notes, math audit, factory deploy |
| [`fpools-ui/`](fpools-ui/) | Vite + wagmi frontend (hash routes `#/` and `#/pool/<id>`) |

Started from [uniswapfoundation/v4-template](https://github.com/uniswapfoundation/v4-template). Protocol code lives under `v4-template/src/`, not `Counter.sol`.

## Architecture

```text
Chainlink (stocks) or Uniswap v3 TWAP (crypto)
        │
        ▼
   OracleAdapter / TwapOracleAdapter
        │
        ▼
   RiskManager          (P_target, L, solvency, pause)
        │
        ▼
   FPoolsHook           (custom curve, LP backing, mint/burn)
        │
        ▼
   Uniswap v4 PoolManager + Universal Router V2.1.1
        │
   Traders (long ERC-20)     LPs (USDG backing / short)
```

| Contract | Role |
|---|---|
| `FPoolsToken` | Fungible synth. Hook is the minter. |
| `OracleAdapter` | Chainlink stock feed → WAD. Pause + sequencer guards. |
| `TwapOracleAdapter` | Uniswap v3 observe TWAP (e.g. 60s or 1h). |
| `RiskManager` | Compound from last mark. Dynamic `L`. Bank-run clamp. |
| `FPoolsHook` | `beforeSwap` custom curve. Holds USDG. LP shares. |
| `FPoolsFactory` | Permissionless create — **not broadcast on 4663 yet**. |

Trader-held tokens are claims (`TraderClaim = X_trader × P`). AMM inventory is not. `LP Equity = Y − TraderClaim`.

Production swaps are **SETTLE → SWAP → TAKE** on Universal Router V2.1.1 (not SWAP → SETTLE → TAKE). That avoids a PoolManager USDG float.

## Robinhood Chain

Shared infra:

| Piece | Address |
|---|---|
| USDG (6 decimals) | `0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168` |
| PoolManager | `0x8366a39CC670B4001A1121B8F6A443A643e40951` |
| Universal Router V2.1.1 | `0x8876789976dEcBfCbBbe364623C63652db8C0904` |
| Permit2 | `0x000000000022D473030F116dDEE9F6B43aC78BA3` |

Markets (hook + synth) are listed in [`fpools-ui/src/pools.ts`](fpools-ui/src/pools.ts). After each `DeployFPools.s.sol` broadcast, add a row there.

| Market | Status | Oracle | Hook |
|---|---|---|---|
| PONSx5-60s | Live (HEAD — dynamic L) | v3 TWAP 60s | `0x296B323B124699Bb328922f07A68fc80B72D9688` |
| TSLAx5 | Legacy V1 (stored 5× → 1×) | Chainlink RHTSLA/USD | `0xd8b4e3F317A755bC9CBEDb9D68D8069B24d11688` |
| Older PONS books | Legacy | v3 TWAP 60s / 1h | see catalog |

## Contracts

From `v4-template/` (Foundry stable, `solc 0.8.30`, Cancun):

```bash
cd v4-template
forge install
forge test
```

Battle / fork helpers ([`v4-template/Makefile`](v4-template/Makefile)):

```bash
make battle      # FPoolsBattle — local mock feed
make pentest     # invariant fuzz
make fork        # live 4663 fork (needs ROBINHOOD_RPC_URL)
```

Copy [`v4-template/.env.example`](v4-template/.env.example) and set `ROBINHOOD_RPC_URL`. Do not commit `.env`.

### Deploy a market

Configs: `v4-template/script/config/{tsla,nvda,pons,pons-60}.json`.

```bash
cd v4-template
FPOOLS_CONFIG=script/config/pons-60.json forge script script/DeployFPools.s.sol \
  --rpc-url "$ROBINHOOD_RPC_URL" \
  --account <keystore> --sender <address> \
  --broadcast
```

Then add `hook` + `synth` from the broadcast log to `fpools-ui/src/pools.ts`. The factory is not live yet.

## Local demo

Requires [Foundry](https://getfoundry.sh) and Node 18+.

```bash
make demo              # Anvil + NVDAx5 market + UI at http://localhost:5173
make demo-price P=250  # move the mock NVDA oracle to $250 and sync the mark
make demo-stop
```

In MetaMask add a network (RPC `http://127.0.0.1:8545`, chain id `31337`) and import Anvil's public default account #0 (key is at the top of `.demo/anvil.log`). It holds mock USDG. Then buy NVDAx5, add backing, and move the price to watch leverage, claim, and capacity update.

## Frontend

```bash
cd fpools-ui
npm install
npm run dev          # http://localhost:5173/
```

Optional `fpools-ui/.env.local`:

```
VITE_RPC_URL=
VITE_FACTORY=        # leave empty until the factory is on-chain
```

Per-market hook/synth come from `src/pools.ts`, not `VITE_HOOK` / `VITE_SYNTH`.

## Docs

| Doc | Use |
|---|---|
| [`v4-template/docs/FPOOLS_WHITEPAPER.md`](v4-template/docs/FPOOLS_WHITEPAPER.md) | Product + math. |
| [`v4-template/docs/FPOOLS_SYSTEM.md`](v4-template/docs/FPOOLS_SYSTEM.md) | System / contract overview. |

Invariants:

```text
P_AMM ≈ P_target
LP_Equity + TraderClaim = Y     (USDG on the hook)
If projected claim > Y:
  P_target = Y / X_trader, pause
```

## License & disclaimer

**All rights reserved.** This repository is source-available for review and evaluation only — no copying, forking, modification, redistribution, or deployment without written permission. See [LICENSE](LICENSE). Third-party code keeps its own licenses ([THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)).

The contracts are **unaudited**. Do not use them with real funds.
