# Agent guide

Orientation for AI coding assistants (Claude Code, Cursor, Codex, Copilot, …) and the people driving them while reviewing this repo. Humans should start with [`README.md`](README.md).

## What this is

FPools is a Uniswap v4 hook for USDG-settled leveraged synthetics on Robinhood Chain (mainnet `4663`, testnet `46630`). Traders buy a fungible long token (e.g. `NVDAx5`). LPs deposit USDG and are the short side. The v4 pool is the execution venue and the backing book: there is **no per-trader position ledger and no separate vault**. Fills price at an oracle-driven mark, not along a CLAMM curve.

## Source of truth

When documents disagree, trust them in this order:

1. The code in `v4-template/src/`.
2. [`v4-template/docs/FPOOLS_SYSTEM.md`](v4-template/docs/FPOOLS_SYSTEM.md): the current (HEAD) design, quantities, decisions and known open items (§11–§12).
3. [`whitepaper/FPOOLS_WHITEPAPER.md`](whitepaper/FPOOLS_WHITEPAPER.md): motivation and economics.
4. `README.md`: overview; may lag the code.

Before reporting a design choice as a bug, check whether `FPOOLS_SYSTEM.md` §11–§12 lists it as a decision or an accepted open item.

## Repo map

| Path | What | Language |
|---|---|---|
| `v4-template/src/` | Protocol contracts | Solidity 0.8.30 (Cancun) |
| `v4-template/test/` | Unit, fuzz, invariant (`handlers/`) and fork tests | Foundry |
| `v4-template/script/` | Deploy scripts; per-market configs in `script/config/*.json` | Foundry |
| `v4-template/script/testnet/` | Testnet / fork helper scripts (addresses come from env) | bash, Python |
| `v4-template/relayer/` | Chainlink Data Streams relayer: pushes signed reports to the adapter, optionally `sync()`s hooks | Go |
| `fpools-ui/` | Frontend (hash routes `#/`, `#/pool/<id>`, `#/create`) | React, Vite, wagmi/viem |
| `scripts/`, `Makefile` | One-command local demo on Anvil | bash |
| `v4-template/lib/` | Vendored dependencies (v4-core, v4-periphery, OpenZeppelin, …) | **don't review** |
| `v4-template/broadcast/` | Historical deploy logs | ignore |

`v4-template/` started as `uniswapfoundation/v4-template`; its `script/0*_*.s.sol` and `script/testing/` files are template leftovers, not FPools code.

## Contracts (`v4-template/src/`)

| File | Role | Read for |
|---|---|---|
| `FPoolsHook.sol` | The hook. `_beforeSwap` replaces the curve (mint/burn synth against USDG at the mark); `addBacking` / `removeBacking` for LPs; `sync()` re-marks on a new oracle print; fees | Core money flow; start here |
| `RiskManager.sol` | The mark: compounds from the last anchor (`reanchor`, `markAt`), leverage, trader claim, LP equity, solvency clamp | The math |
| `WadMath.sol` | `ln` / `exp` in WAD | Precision, rounding |
| `FPoolsToken.sol` | The synth ERC-20; the hook is the only minter | |
| `OracleAdapter.sol` | Chainlink price feed → WAD, with pause and L2 sequencer checks | Staleness |
| `DataStreamsOracleAdapter.sol` | Chainlink Data Streams: verifies relayed reports on-chain; tracks market status (pre / regular / post / overnight / closed) | Market-hours behavior |
| `TwapOracleAdapter.sol` | Uniswap v3 TWAP for crypto underlyings | Manipulation window |
| `FPoolsFactory.sol`, `FPoolsDeployers.sol` | Permissionless market creation (salt-mined hook addresses) | |
| `FPoolsProtocol.sol` | Protocol treasury and fee collection | |
| `FPoolsLens.sol` | Read-only views for the UI (`snapshot`, `account`, previews) | No state changes |
| `TransientReentrancyGuard.sol`, `FPoolsHookFlags.sol`, `IOracle.sol` | Support | |

### Core quantities

- `X_trader`: synth held outside the pool (trader claims). `Y`: USDG backing held by the hook.
- `P`: the synth mark. `TraderClaim = X_trader × P`. `LP Equity = Y − TraderClaim`.
- Mark update: `ln P` moves by `L × Δln(oracle)`, from the last anchor. Every trade, backing change or `sync()` re-anchors.
- Leverage: with `s = TraderClaim / Y`, long `L = L_max × (1 − s)` and the LPs' short leverage is `L_max × s`.
- A mark that would make `TraderClaim > Y` clamps `P = Y / X_trader` and blocks new longs.

### Invariants worth checking

- USDG held by the hook ≥ `Y` (backing) + uncollected protocol fees.
- `TraderClaim ≤ Y` after every state change.
- Only the hook mints or burns the synth. The hook owns its `RiskManager` (`DeployFPools.s.sol` transfers ownership), so only the hook can call `reanchor`.
- A trade does not move the mark itself: it settles at the mark evaluated at the current oracle price.
- LPs can still exit (`removeBacking`) while the oracle is stale or the market is closed.

`test/FPoolsInvariant.t.sol` with `test/handlers/FPoolsHandler.sol` fuzzes these.

## Build and test

```bash
# Contracts
cd v4-template
forge install          # first time
forge build --sizes    # CI runs this; the hook must stay under 24,576 B
forge test             # unit + fuzz + invariant; no RPC needed
make battle            # scenario tests on a mock feed
make pentest           # invariant fuzz only
make fork              # needs ROBINHOOD_RPC_URL (mainnet 4663 fork)

# Relayer
cd v4-template/relayer
go vet ./... && go test ./...

# UI
cd fpools-ui
npm ci
npm run build          # tsc -b && vite build
```

Local end-to-end demo from the repo root: `make demo` (Anvil + NVDAx5 + UI on http://localhost:5173), `make demo-price P=250`, `make demo-stop`.

CI (`v4-template/.github/workflows/test.yml`) runs `forge build --sizes` and `forge test -vvv`.

## Off-chain pieces

- **Relayer** (`v4-template/relayer/`): untrusted by design. The adapter verifies every report on-chain, so a wrong relayer can delay prices but cannot forge them. `SYNC_HOOKS` makes it call `sync()` on each hook after pushing that hook's adapter. Config is in `.env.example`.
- **UI** (`fpools-ui/`):
  - **Markets:** listed in `src/pools.ts`, plus factory pools from `src/factoryPools.ts`.
  - **Pool reads:** go through `FPoolsLens` (`src/lens.ts`).
  - **Swaps:** use Universal Router V2.1.1 with a **SETTLE → SWAP → TAKE** plan (`src/swapV4.ts`), and Permit2 approvals in two steps (token → Permit2, Permit2 → router).
  - **Config:** read from `VITE_*` env (`src/vite-env.d.ts`).

## Robinhood Chain constants

| | Address |
|---|---|
| USDG (6 decimals) | `0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168` |
| PoolManager | `0x8366a39CC670B4001A1121B8F6A443A643e40951` |
| Universal Router **V2.1.1** | `0x8876789976dEcBfCbBbe364623C63652db8C0904` |
| Permit2 | `0x000000000022D473030F116dDEE9F6B43aC78BA3` |

V2.1.1 adds `uint256 minHopPriceX36` to `ExactInputSingleParams`; code assuming V2.0 encoding is wrong here.

## Gotchas

- Chainlink feeds on Robinhood Chain already include the token's `uiMultiplier`; applying it again is a bug.
- USDG has 6 decimals; internal math is WAD (18). Check every conversion boundary.
- Hook addresses encode permission flags in their low bits, so deploys mine a salt (`FPoolsHookFlags.sol`, `HookMiner`).
- Stock feeds are 24/5. Expect weekend and holiday staleness, and on Data Streams a "closed" status that blocks new risk.
- High-leverage markets (e.g. 500×) amplify every oracle tick: a 0.1% NVDA move moves a 500× mark about 65%. Slippage and gas estimates must allow for a re-mark between quote and inclusion.

## Ground rules for agents

- Don't edit `v4-template/lib/` or `broadcast/`.
- Never commit secrets: `.env` files are gitignored; use `.env.example`. Use throwaway keys on testnets.
- Keep hook business logic in Solidity; assembly is only for small primitive hot paths (memory, storage, math).
- Contracts stay generic (`FPools*`); asset names and symbols are constructor or config arguments.
- After changing contracts, run `forge build --sizes` and `forge test`; after UI changes, `npm run build`.
- When citing code in a review, give `path:line`.
