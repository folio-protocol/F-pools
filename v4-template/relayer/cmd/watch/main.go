// watch: streams all accessible v11 feeds for N seconds and summarizes cadence, spread, status.
package main

import (
	"context"
	"fmt"
	"log"
	"os"
	"sort"
	"time"

	streams "github.com/smartcontractkit/data-streams-sdk/go"
	"github.com/smartcontractkit/data-streams-sdk/go/feed"
	"github.com/smartcontractkit/data-streams-sdk/go/report"
	v11 "github.com/smartcontractkit/data-streams-sdk/go/report/v11"
)

type agg struct {
	n          int
	first, last *v11.Data
	statuses   map[uint32]int
}

func main() {
	c, err := streams.New(streams.Config{
		ApiKey: os.Getenv("DATA_STREAMS_API_KEY"), ApiSecret: os.Getenv("DATA_STREAMS_USER_SECRET"),
		RestURL: os.Getenv("DATA_STREAMS_REST_URL"), WsURL: os.Getenv("DATA_STREAMS_WS_URL"),
	})
	if err != nil {
		log.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	feeds, err := c.GetFeeds(ctx)
	if err != nil {
		log.Fatal(err)
	}
	var ids []feed.ID
	for _, f := range feeds {
		if f.FeedID.Version() == feed.FeedVersion(11) {
			ids = append(ids, f.FeedID)
		}
	}
	s, err := c.Stream(ctx, ids)
	if err != nil {
		log.Fatal(err)
	}
	defer s.Close()
	res := map[string]*agg{}
	for {
		r, err := s.Read(ctx)
		if err != nil {
			break
		}
		d, err := report.Decode[v11.Data](r.FullReport)
		if err != nil {
			continue
		}
		k := r.FeedID.String()
		a := res[k]
		if a == nil {
			a = &agg{statuses: map[uint32]int{}, first: &d.Data}
			res[k] = a
		}
		a.n++
		a.last = &d.Data
		a.statuses[d.Data.MarketStatus]++
	}
	keys := make([]string, 0, len(res))
	for k := range res {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	for _, k := range keys {
		a := res[k]
		fmt.Printf("%s reports=%d first_mid=%s last_mid=%s last_bid=%s last_ask=%s status=%v\n", k[:14], a.n, a.first.Mid, a.last.Mid, a.last.Bid, a.last.Ask, a.statuses)
	}
}
