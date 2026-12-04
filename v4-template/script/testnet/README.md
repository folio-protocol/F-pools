# Testnet scripts

Helpers for exercising an FPools market on Robinhood Chain **testnet** (chain 46630).
They contain no addresses or keys: you supply your own through environment variables.

## Setup

```bash
cp script/testnet/.env.example script/testnet/.env   # gitignored
$EDITOR script/testnet/.env
set -a; source script/testnet/.env; set +a
```

Create two throwaway wallets (`cast wallet new`), fund them with testnet ETH, and deploy your own
mock USDG, oracle adapter and market first (`DeployTestnetUSDG.s.sol`, `DeployDataStreamsAdapter.s.sol`,
`DeployFPools.s.sol`). Put the resulting addresses in `.env`.

| Script | What it does |
|---|---|
| `TradeProbe.s.sol` | forge script: buy / sell / add backing through the Universal Router |
| `snap.sh <hook> [wallet]` | read-only pool snapshot (mark, leverage, balances) |
| `battle_ladder.sh <hook> <amt>...` | buys in increasing sizes and checks the leverage curve |
| `battle_fork.py <5x\|500x> [scenario...]` | stress scenarios on a **local Anvil fork** (nothing touches the live chain) |
| `verify_marks.py` | cross-checks marks against the oracle |

Wallet addresses are derived from the private keys at runtime with `cast wallet address`.
Run from `v4-template/`.
