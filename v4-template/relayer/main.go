// fpools-stream-relay: relays Chainlink Data Streams v11 reports to DataStreamsOracleAdapter.
//
// The relayer is untrusted by design: it only forwards signed `full_report` bytes. The adapter
// verifies them on-chain through the Chainlink VerifierProxy. Credentials are read from the
// environment and never logged.
package main

import (
	"context"
	"errors"
	"fmt"
	"log"
	"math/big"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/ethereum/go-ethereum/accounts/abi"
	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/ethclient"
	streams "github.com/smartcontractkit/data-streams-sdk/go"
	"github.com/smartcontractkit/data-streams-sdk/go/feed"
	"github.com/smartcontractkit/data-streams-sdk/go/report"
	v11 "github.com/smartcontractkit/data-streams-sdk/go/report/v11"
)

const adapterABI = `[
 {"type":"function","name":"update","stateMutability":"nonpayable","inputs":[{"name":"fullReport","type":"bytes"}],"outputs":[{"name":"midWad","type":"uint256"}]},
 {"type":"function","name":"verifierProxy","stateMutability":"view","inputs":[],"outputs":[{"type":"address"}]},
 {"type":"function","name":"lastObservationsTimestamp","stateMutability":"view","inputs":[],"outputs":[{"type":"uint32"}]},
 {"type":"function","name":"lastMarketStatus","stateMutability":"view","inputs":[],"outputs":[{"type":"uint32"}]},
 {"type":"function","name":"lastMidWad","stateMutability":"view","inputs":[],"outputs":[{"type":"uint256"}]}
]`

// FPoolsHook: sync() re-marks the pool from the oracle; oracle() maps a hook to its adapter.
const hookABI = `[
 {"type":"function","name":"sync","stateMutability":"nonpayable","inputs":[],"outputs":[]},
 {"type":"function","name":"oracle","stateMutability":"view","inputs":[],"outputs":[{"type":"address"}]}
]`

const miscABI = `[
 {"type":"function","name":"s_feeManager","stateMutability":"view","inputs":[],"outputs":[{"type":"address"}]},
 {"type":"function","name":"i_linkAddress","stateMutability":"view","inputs":[],"outputs":[{"type":"address"}]},
 {"type":"function","name":"allowance","stateMutability":"view","inputs":[{"type":"address"},{"type":"address"}],"outputs":[{"type":"uint256"}]},
 {"type":"function","name":"approve","stateMutability":"nonpayable","inputs":[{"type":"address"},{"type":"uint256"}],"outputs":[{"type":"bool"}]}
]`

type market struct {
	adapter common.Address
	feedID  feed.ID
	// Per-adapter push policy (a high-leverage pool needs a much tighter trigger).
	minMoveMilliBps int64            // push when |mid - lastPushedMid| >= this (1 bps = 1000)
	heartbeat       time.Duration    // push at least this often while the market is tradable
	hooks           []common.Address // FPools hooks reading this adapter: sync()ed after each push
	// state
	lastPushedObs    uint32
	lastPushedAt     time.Time
	lastPushedMid    *big.Int
	lastPushedStatus uint32
	havePushed       bool
	mu               sync.Mutex
}

type config struct {
	rpcURL, restURL, wsURL, apiKey, apiSecret string
	privKey                                   string
	markets                                   []*market
	minInterval                               time.Duration // default heartbeat
	minMoveBps                                float64       // default deviation trigger, in bps
	approveLink                               bool
	gasLimit                                  uint64
	syncHooks                                 []common.Address
	syncGasLimit                              uint64
	hookABI                                   abi.ABI
}

func main() {
	cfg, err := loadConfig()
	if err != nil {
		log.Fatalf("config: %v", err)
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if err := run(ctx, cfg); err != nil && !errors.Is(err, context.Canceled) {
		log.Fatalf("fatal: %v", err)
	}
}

func loadConfig() (*config, error) {
	get := func(k, def string) string {
		if v := os.Getenv(k); v != "" {
			return v
		}
		return def
	}
	c := &config{
		rpcURL:    get("RPC_URL", "https://rpc.testnet.chain.robinhood.com"),
		restURL:   get("DATA_STREAMS_REST_URL", "https://api.testnet-dataengine.chain.link"),
		wsURL:     get("DATA_STREAMS_WS_URL", "wss://ws.testnet-dataengine.chain.link"),
		apiKey:    os.Getenv("DATA_STREAMS_API_KEY"),
		apiSecret: os.Getenv("DATA_STREAMS_USER_SECRET"),
		privKey:   strings.TrimPrefix(os.Getenv("RELAYER_PRIVATE_KEY"), "0x"),
	}
	if c.apiKey == "" || c.apiSecret == "" || c.privKey == "" {
		return nil, errors.New("DATA_STREAMS_API_KEY, DATA_STREAMS_USER_SECRET and RELAYER_PRIVATE_KEY are required")
	}
	secs, _ := strconv.Atoi(get("MIN_UPDATE_INTERVAL_SECS", "30"))
	c.minInterval = time.Duration(secs) * time.Second
	c.minMoveBps, _ = strconv.ParseFloat(get("MIN_MOVE_BPS", "10"), 64)
	gl, _ := strconv.ParseUint(get("UPDATE_GAS_LIMIT", "400000"), 10, 64)
	c.gasLimit = gl
	c.approveLink = get("APPROVE_LINK", "true") == "true"
	sgl, _ := strconv.ParseUint(get("SYNC_GAS_LIMIT", "600000"), 10, 64)
	c.syncGasLimit = sgl

	// SYNC_HOOKS=0xHook,...: after each oracle push, call sync() on every hook whose oracle() is
	// that adapter, so pool marks follow the stream without waiting for a trade.
	for _, h := range strings.Split(os.Getenv("SYNC_HOOKS"), ",") {
		h = strings.TrimSpace(h)
		if h == "" {
			continue
		}
		if !common.IsHexAddress(h) {
			return nil, fmt.Errorf("bad SYNC_HOOKS entry %q", h)
		}
		c.syncHooks = append(c.syncHooks, common.HexToAddress(h))
	}

	// ADAPTERS=0xAdapter:0xFeedId[:moveBps[:heartbeatSecs]],...
	// moveBps / heartbeatSecs override MIN_MOVE_BPS / MIN_UPDATE_INTERVAL_SECS for that adapter.
	for _, pair := range strings.Split(os.Getenv("ADAPTERS"), ",") {
		pair = strings.TrimSpace(pair)
		if pair == "" {
			continue
		}
		parts := strings.Split(pair, ":")
		if len(parts) < 2 || len(parts) > 4 || !common.IsHexAddress(parts[0]) {
			return nil, fmt.Errorf("bad ADAPTERS entry %q (want 0xAdapter:0xFeedID[:moveBps[:heartbeatSecs]])", pair)
		}
		move, hb := c.minMoveBps, c.minInterval
		if len(parts) >= 3 && parts[2] != "" {
			v, err := strconv.ParseFloat(parts[2], 64)
			if err != nil || v < 0 {
				return nil, fmt.Errorf("bad moveBps in %q", pair)
			}
			move = v
		}
		if len(parts) == 4 && parts[3] != "" {
			v, err := strconv.ParseFloat(parts[3], 64)
			if err != nil || v <= 0 {
				return nil, fmt.Errorf("bad heartbeatSecs in %q", pair)
			}
			hb = time.Duration(v * float64(time.Second))
		}
		var id feed.ID
		if err := id.FromString(parts[1]); err != nil {
			return nil, fmt.Errorf("bad feed id %q: %w", parts[1], err)
		}
		if id.Version() != feed.FeedVersion(11) {
			return nil, fmt.Errorf("feed %s is %v, adapter expects v11", parts[1], id.Version())
		}
		c.markets = append(c.markets, &market{
			adapter: common.HexToAddress(parts[0]), feedID: id,
			minMoveMilliBps: int64(move * 1000), heartbeat: hb,
		})
	}
	if len(c.markets) == 0 {
		return nil, errors.New("ADAPTERS is empty")
	}
	return c, nil
}

func run(ctx context.Context, cfg *config) error {
	eth, err := ethclient.DialContext(ctx, cfg.rpcURL)
	if err != nil {
		return fmt.Errorf("dial rpc: %w", err)
	}
	chainID, err := eth.ChainID(ctx)
	if err != nil {
		return err
	}
	key, err := crypto.HexToECDSA(cfg.privKey)
	if err != nil {
		return errors.New("invalid RELAYER_PRIVATE_KEY")
	}
	auth, err := bind.NewKeyedTransactorWithChainID(key, chainID)
	if err != nil {
		return err
	}
	log.Printf("relayer %s on chain %d, %d market(s)", auth.From, chainID, len(cfg.markets))

	aABI, _ := abi.JSON(strings.NewReader(adapterABI))
	mABI, _ := abi.JSON(strings.NewReader(miscABI))
	hABI, _ := abi.JSON(strings.NewReader(hookABI))
	cfg.hookABI = hABI
	if err := attachHooks(ctx, eth, hABI, cfg); err != nil {
		return err
	}

	byFeed := map[feed.ID][]*market{}
	ids := []feed.ID{}
	for _, m := range cfg.markets {
		if cfg.approveLink {
			if err := ensureLinkApproval(ctx, eth, auth, aABI, mABI, m.adapter); err != nil {
				return fmt.Errorf("link approval for %s: %w", m.adapter, err)
			}
		}
		if err := loadAdapterState(ctx, eth, aABI, m); err != nil {
			log.Printf("warn: read adapter %s state: %v", m.adapter, err)
		}
		if _, dup := byFeed[m.feedID]; !dup {
			ids = append(ids, m.feedID) // several adapters may share one stream
		}
		byFeed[m.feedID] = append(byFeed[m.feedID], m)
	}

	client, err := streams.New(streams.Config{
		ApiKey:         cfg.apiKey,
		ApiSecret:      cfg.apiSecret,
		RestURL:        cfg.restURL,
		WsURL:          cfg.wsURL,
		WsHA:           false,
		WsMaxReconnect: 10,
		Logger:         streams.LogPrintf,
	})
	if err != nil {
		return fmt.Errorf("streams client: %w", err)
	}

	// Bootstrap from REST so the adapter is populated before the first WS tick.
	for _, m := range cfg.markets {
		r, err := client.GetLatestReport(ctx, m.feedID)
		if err != nil {
			log.Printf("warn: bootstrap %s: %v", m.feedID.String(), err)
			continue
		}
		handle(ctx, cfg, eth, auth, aABI, m, r)
	}

	for ctx.Err() == nil {
		if err := consume(ctx, cfg, client, ids, byFeed, eth, auth, aABI); err != nil && ctx.Err() == nil {
			log.Printf("stream error: %v (reconnecting in 5s)", err)
			select {
			case <-ctx.Done():
			case <-time.After(5 * time.Second):
			}
		}
	}
	return ctx.Err()
}

func consume(ctx context.Context, cfg *config, client streams.Client, ids []feed.ID, byFeed map[feed.ID][]*market,
	eth *ethclient.Client, auth *bind.TransactOpts, aABI abi.ABI) error {
	s, err := client.Stream(ctx, ids)
	if err != nil {
		return err
	}
	defer s.Close()
	log.Printf("streaming %d feed(s)", len(ids))
	for {
		r, err := s.Read(ctx)
		if err != nil {
			return err
		}
		for _, m := range byFeed[r.FeedID] {
			handle(ctx, cfg, eth, auth, aABI, m, r)
		}
	}
}

// handle decides whether a report is worth a transaction, then submits it.
func handle(ctx context.Context, cfg *config, eth *ethclient.Client, auth *bind.TransactOpts, aABI abi.ABI,
	m *market, r *streams.ReportResponse) {
	dec, err := report.Decode[v11.Data](r.FullReport)
	if err != nil {
		log.Printf("decode %s: %v", m.feedID.String(), err)
		return
	}
	d := dec.Data
	if d.Mid == nil || d.Mid.Sign() <= 0 {
		return
	}
	if m.havePushed && d.ObservationsTimestamp <= m.lastPushedObs {
		return
	}
	// Closed/unknown markets: only push on a status change (so price() flips to closed once).
	statusChanged := !m.havePushed || d.MarketStatus != m.lastPushedStatus
	if !statusChanged && d.MarketStatus != 2 && d.MarketStatus != 1 && d.MarketStatus != 3 && d.MarketStatus != 4 {
		return
	}
	moved := m.lastPushedMid != nil && moveMilliBps(m.lastPushedMid, d.Mid) >= m.minMoveMilliBps
	m.mu.Lock()
	due := time.Since(m.lastPushedAt) >= m.heartbeat
	m.mu.Unlock()
	if !(statusChanged || moved || due) {
		return
	}

	txCtx, cancel := context.WithTimeout(ctx, 90*time.Second)
	c := bind.NewBoundContract(m.adapter, aABI, eth, eth, eth)
	opts := *auth
	opts.Context = txCtx
	// Fixed gas limit skips eth_estimateGas. This chain can be idle between blocks, so the
	// estimate runs against a slightly old block and a fresh report looks like it is from the
	// future; the real tx executes at inclusion time. Replays are pre-filtered above.
	opts.GasLimit = cfg.gasLimit
	tx, err := c.Transact(&opts, "update", r.FullReport)
	if err != nil {
		cancel()
		// Replay / stale reverts are expected under races; keep going.
		log.Printf("update %s obs=%d: %v", m.adapter, d.ObservationsTimestamp, err)
		return
	}
	// Sent: record optimistically and confirm in the background, so one slow receipt never delays
	// the next adapter's push. The node hands out pending nonces, so back-to-back sends are safe.
	m.mu.Lock()
	m.havePushed, m.lastPushedObs, m.lastPushedAt = true, d.ObservationsTimestamp, time.Now()
	m.lastPushedMid, m.lastPushedStatus = d.Mid, d.MarketStatus
	m.mu.Unlock()
	why := trigger(statusChanged, moved, due)
	// Same sender, so the node orders these after the update (nonce n+1, n+2, ...). Skip when the
	// market is closed: sync() would revert on price().
	if d.MarketStatus >= 1 && d.MarketStatus <= 4 {
		for _, h := range m.hooks {
			syncHook(ctx, cfg, eth, auth, h)
		}
	}
	go func() {
		defer cancel()
		rc, err := bind.WaitMined(txCtx, eth, tx)
		if err != nil || rc.Status != 1 {
			log.Printf("update %s tx %s failed (err=%v)", m.adapter, tx.Hash(), err)
			m.mu.Lock()
			m.lastPushedAt = time.Time{} // retry on the next report
			m.mu.Unlock()
			return
		}
		// lag = age of the observation when it lands on chain: the stale-quote window this push closes.
		lag := time.Now().Unix() - int64(d.ObservationsTimestamp)
		log.Printf("updated %s obs=%d mid=%s status=%d lag=%ds trigger=%s tx=%s gas=%d", m.adapter,
			d.ObservationsTimestamp, d.Mid, d.MarketStatus, lag, why, tx.Hash(), rc.GasUsed)
	}()
}

// syncHook sends hook.sync() with a fixed gas limit (an estimate would run before the update lands).
func syncHook(ctx context.Context, cfg *config, eth *ethclient.Client, auth *bind.TransactOpts, hook common.Address) {
	txCtx, cancel := context.WithTimeout(ctx, 90*time.Second)
	opts := *auth
	opts.Context = txCtx
	opts.GasLimit = cfg.syncGasLimit
	tx, err := bind.NewBoundContract(hook, cfg.hookABI, eth, eth, eth).Transact(&opts, "sync")
	if err != nil {
		cancel()
		log.Printf("sync %s: %v", hook, err)
		return
	}
	go func() {
		defer cancel()
		rc, err := bind.WaitMined(txCtx, eth, tx)
		if err != nil || rc.Status != 1 {
			log.Printf("sync %s tx %s failed (err=%v)", hook, tx.Hash(), err)
		}
	}()
}

// attachHooks reads each SYNC_HOOKS hook's oracle() and attaches it to the market for that adapter.
func attachHooks(ctx context.Context, eth *ethclient.Client, hABI abi.ABI, cfg *config) error {
	for _, h := range cfg.syncHooks {
		var out []interface{}
		if err := bind.NewBoundContract(h, hABI, eth, eth, eth).Call(&bind.CallOpts{Context: ctx}, &out, "oracle"); err != nil {
			return fmt.Errorf("SYNC_HOOKS %s: read oracle(): %w", h, err)
		}
		oracle := out[0].(common.Address)
		found := false
		for _, m := range cfg.markets {
			if m.adapter == oracle {
				m.hooks, found = append(m.hooks, h), true
			}
		}
		if !found {
			return fmt.Errorf("SYNC_HOOKS %s reads oracle %s, which is not in ADAPTERS", h, oracle)
		}
		log.Printf("will sync hook %s after each push to %s", h, oracle)
	}
	return nil
}

func trigger(status, moved, due bool) string {
	switch {
	case status:
		return "status"
	case moved:
		return "move"
	case due:
		return "heartbeat"
	}
	return "?"
}

// moveMilliBps is |b-a|/a in thousandths of a basis point (1 bps = 1000).
func moveMilliBps(a, b *big.Int) int64 {
	diff := new(big.Int).Sub(b, a)
	diff.Abs(diff)
	diff.Mul(diff, big.NewInt(10_000_000))
	diff.Div(diff, a)
	if !diff.IsInt64() {
		return 1 << 62
	}
	return diff.Int64()
}

func loadAdapterState(ctx context.Context, eth *ethclient.Client, aABI abi.ABI, m *market) error {
	c := bind.NewBoundContract(m.adapter, aABI, eth, eth, eth)
	var out []interface{}
	if err := c.Call(&bind.CallOpts{Context: ctx}, &out, "lastObservationsTimestamp"); err != nil {
		return err
	}
	m.lastPushedObs = out[0].(uint32)
	m.havePushed = m.lastPushedObs != 0
	return nil
}

// ensureLinkApproval approves LINK to the adapter when the verifier proxy has a fee manager.
func ensureLinkApproval(ctx context.Context, eth *ethclient.Client, auth *bind.TransactOpts, aABI, mABI abi.ABI, adapter common.Address) error {
	ac := bind.NewBoundContract(adapter, aABI, eth, eth, eth)
	var out []interface{}
	if err := ac.Call(&bind.CallOpts{Context: ctx}, &out, "verifierProxy"); err != nil {
		return err
	}
	proxy := out[0].(common.Address)
	pc := bind.NewBoundContract(proxy, mABI, eth, eth, eth)
	out = nil
	if err := pc.Call(&bind.CallOpts{Context: ctx}, &out, "s_feeManager"); err != nil {
		return err
	}
	fm := out[0].(common.Address)
	if fm == (common.Address{}) {
		log.Printf("verifier %s has no fee manager: no LINK needed", proxy)
		return nil
	}
	fc := bind.NewBoundContract(fm, mABI, eth, eth, eth)
	out = nil
	if err := fc.Call(&bind.CallOpts{Context: ctx}, &out, "i_linkAddress"); err != nil {
		return err
	}
	link := out[0].(common.Address)
	lc := bind.NewBoundContract(link, mABI, eth, eth, eth)
	out = nil
	if err := lc.Call(&bind.CallOpts{Context: ctx}, &out, "allowance", auth.From, adapter); err != nil {
		return err
	}
	if out[0].(*big.Int).Cmp(new(big.Int).Lsh(big.NewInt(1), 200)) > 0 {
		return nil
	}
	max := new(big.Int).Sub(new(big.Int).Lsh(big.NewInt(1), 256), big.NewInt(1))
	opts := *auth
	opts.Context = ctx
	tx, err := lc.Transact(&opts, "approve", adapter, max)
	if err != nil {
		return err
	}
	if _, err := bind.WaitMined(ctx, eth, tx); err != nil {
		return err
	}
	log.Printf("approved LINK %s to adapter %s (fee manager %s); relayer %s must hold LINK", link, adapter, fm, auth.From)
	return nil
}
