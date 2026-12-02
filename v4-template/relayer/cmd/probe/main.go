// probe: lists the streams your credentials can access and prints the latest report for each
// (decoded for v8/v11). Read-only; never prints credentials.
package main

import (
	"context"
	"fmt"
	"log"
	"os"

	streams "github.com/smartcontractkit/data-streams-sdk/go"
	"github.com/smartcontractkit/data-streams-sdk/go/feed"
	"github.com/smartcontractkit/data-streams-sdk/go/report"
	v11 "github.com/smartcontractkit/data-streams-sdk/go/report/v11"
	v8 "github.com/smartcontractkit/data-streams-sdk/go/report/v8"
)

func main() {
	c, err := streams.New(streams.Config{
		ApiKey: os.Getenv("DATA_STREAMS_API_KEY"), ApiSecret: os.Getenv("DATA_STREAMS_USER_SECRET"),
		RestURL: os.Getenv("DATA_STREAMS_REST_URL"), WsURL: os.Getenv("DATA_STREAMS_WS_URL"),
	})
	if err != nil {
		log.Fatal(err)
	}
	ctx := context.Background()
	feeds, err := c.GetFeeds(ctx)
	if err != nil {
		log.Fatalf("GetFeeds: %v", err)
	}
	fmt.Printf("%d feeds accessible\n", len(feeds))
	for _, f := range feeds {
		id := f.FeedID
		fmt.Printf("%s  version=%v\n", id.String(), id.Version())
		r, err := c.GetLatestReport(ctx, id)
		if err != nil {
			fmt.Printf("   latest: %v\n", err)
			continue
		}
		switch id.Version() {
		case feed.FeedVersion(11):
			d, err := report.Decode[v11.Data](r.FullReport)
			if err == nil {
				fmt.Printf("   v11 obs=%d mid=%s bid=%s ask=%s status=%d\n", d.Data.ObservationsTimestamp, d.Data.Mid, d.Data.Bid, d.Data.Ask, d.Data.MarketStatus)
			}
		case feed.FeedVersion(8):
			d, err := report.Decode[v8.Data](r.FullReport)
			if err == nil {
				fmt.Printf("   v8 obs=%d mid=%s status=%d\n", d.Data.ObservationsTimestamp, d.Data.MidPrice, d.Data.MarketStatus)
			}
		}
	}
}
