# fpools-stream-relay

Relays Chainlink Data Streams **v11** `full_report`s to `DataStreamsOracleAdapter`.
The relayer is untrusted: the adapter verifies every report on-chain via the Chainlink VerifierProxy.

```bash
cp .env.example .env   # fill in; .env is gitignored
set -a; source .env; set +a
go run .
```

- Pushes when the status changes, the mid moves >= `MIN_MOVE_BPS`, or `MIN_UPDATE_INTERVAL_SECS` elapsed.
- Per-adapter override: `ADAPTERS=addr:feedId[:moveBps[:heartbeatSecs]]` (fractional bps ok). High-leverage pools need a much tighter trigger (see docs/DATA_STREAMS_TESTNET_SETUP.md §10).
- Closed/unknown markets are pushed once on status change, then skipped.
- `SYNC_HOOKS=0xHook,...` makes the relayer call `sync()` on each hook after pushing its adapter, so pool marks move with the stream instead of waiting for a trade.
- If the verifier has a fee manager the relayer approves LINK to the adapter and pays the fee per update.
- Credentials are server-side only. Only the `streams` API key/secret are used here; the candlestick key is not needed.
