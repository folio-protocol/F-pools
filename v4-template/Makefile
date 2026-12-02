.PHONY: battle pentest fork lab

# Local battle tests (mock feed, 6-decimal quote, no RPC)
battle:
	forge test --match-contract FPoolsBattle -vvv

# Invariant pentest (random actors)
pentest:
	forge test --match-contract FPoolsInvariant -vvv

# Canonical TSLAx5 on a 4663 fork. Requires ROBINHOOD_RPC_URL.
fork:
	forge test --fork-url $(ROBINHOOD_RPC_URL) --match-contract 'FPoolsLiveFork|FPoolsMainnetSwap|ForkTest' -vvv

# Interactive Anvil lab (start `anvil` in another terminal first).
# The key below is Anvil's public default account #0 -- worthless outside a local node.
lab:
	forge script script/battle/LocalLab.s.sol --rpc-url http://127.0.0.1:8545 --broadcast --private-key 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80
