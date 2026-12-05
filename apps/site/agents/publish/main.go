// livefire-publish creates a player-authored AT Protocol record.
package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"path/filepath"

	"time"
)

func run() error {
	file := flag.String("record", "", "game record JSON file")
	client := flag.String("client", "", "OAuth client URL from the published release")
	handle := flag.String("handle", "", "AT Protocol handle or DID (defaults to Bluesky)")
	check := flag.Bool("check", false, "validate the record and local files without authorizing")
	flag.Parse()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Minute)
	defer cancel()
	plan, err := readPlan(*file)
	if err != nil {
		return err
	}
	scopes := plan.scopes()
	if *check && *client == "" {
		fmt.Println("Record and files validated.")
		return nil
	}
	if err := checkClient(ctx, *client, scopes); err != nil {
		return err
	}
	if *check {
		fmt.Println("Record, files and release permissions validated.")
		return nil
	}
	session, revoke, err := authorize(ctx, *handle, *client, scopes)
	if err != nil {
		return err
	}
	defer revoke()
	writeCtx, done := context.WithTimeout(context.Background(), 3*time.Minute)
	defer done()
	saved, err := publish(writeCtx, session.APIClient(), session.Data.AccountDID.String(), filepath.Dir(*file), plan)
	if err != nil {
		return err
	}
	return json.NewEncoder(os.Stdout).Encode(saved)
}
func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
