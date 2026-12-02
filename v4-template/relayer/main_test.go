package main

import (
	"math/big"
	"os"
	"testing"
	"time"
)

func TestMoveMilliBps(t *testing.T) {
	a := big.NewInt(1_000_000)
	if got := moveMilliBps(a, big.NewInt(1_000_100)); got != 1000 { // +1 bps
		t.Fatalf("1 bps = %d", got)
	}
	if got := moveMilliBps(a, big.NewInt(999_950)); got != 500 { // -0.5 bps
		t.Fatalf("0.5 bps = %d", got)
	}
}

func TestAdapterTiers(t *testing.T) {
	os.Setenv("RPC_URL", "x")
	os.Setenv("DATA_STREAMS_API_KEY", "k")
	os.Setenv("DATA_STREAMS_USER_SECRET", "s")
	os.Setenv("RELAYER_PRIVATE_KEY", "00")
	feed := "0x000b1d44b9c8ef5a3a2c1e0d1a9d1c1b8f6a7e5d4c3b2a190807060504030201"
	os.Setenv("ADAPTERS", "0x5c3E2d381871DF6FD486Abd0aCa44f91C1d5cF3d:"+feed+",0x00328A04e15Bc3aC94899cEeA444b740bAeF39eB:"+feed+":0.4:2")
	c, err := loadConfig()
	if err != nil {
		t.Skipf("config needs other env: %v", err)
	}
	if len(c.markets) != 2 {
		t.Fatalf("markets=%d", len(c.markets))
	}
	if c.markets[0].minMoveMilliBps != 10_000 || c.markets[0].heartbeat != 30*time.Second {
		t.Fatalf("defaults wrong: %+v", c.markets[0])
	}
	if c.markets[1].minMoveMilliBps != 400 || c.markets[1].heartbeat != 2*time.Second {
		t.Fatalf("tier wrong: %+v", c.markets[1])
	}
}
