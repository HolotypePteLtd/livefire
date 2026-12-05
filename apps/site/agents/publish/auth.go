package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"

	"github.com/bluesky-social/indigo/atproto/auth/oauth"
	"github.com/bluesky-social/indigo/atproto/syntax"
)

var origin = "https://publish.example.com"

type flowStore struct {
	*oauth.MemStore
	state, issuer string
}

func (s *flowStore) SaveAuthRequestInfo(ctx context.Context, info oauth.AuthRequestData) error {
	s.state, s.issuer = info.State, info.AuthServerURL
	return s.MemStore.SaveAuthRequestInfo(ctx, info)
}
func broker(ctx context.Context, endpoint, token string, body any, out any) (int, error) {
	payload, err := json.Marshal(body)
	if err != nil {
		return 0, err
	}
	req, err := http.NewRequestWithContext(ctx, "POST", origin+"/api/agent-auth/"+endpoint, bytes.NewReader(payload))
	if err != nil {
		return 0, err
	}
	req.Header.Set("Content-Type", "application/json")
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	client := http.Client{Timeout: 20 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	res, err := client.Do(req)
	if err != nil {
		return 0, err
	}
	defer res.Body.Close()
	if res.StatusCode < 200 || res.StatusCode >= 300 {
		return res.StatusCode, fmt.Errorf("Livefire handoff returned HTTP %d", res.StatusCode)
	}
	return res.StatusCode, json.NewDecoder(io.LimitReader(res.Body, 8192)).Decode(out)
}
func authorize(ctx context.Context, handle, clientID string, scopes []string) (*oauth.ClientSession, func(), error) {
	handle = strings.TrimPrefix(strings.TrimSpace(handle), "@")
	if handle == "" {
		handle = "https://bsky.social"
	} else if _, err := syntax.ParseAtIdentifier(handle); err != nil {
		return nil, nil, errors.New("supply your AT Protocol handle or DID")
	}
	store := &flowStore{MemStore: oauth.NewMemStore()}
	cfg := oauth.NewPublicConfig(clientID, gateway+"/api/agent-auth/callback", scopes)
	app := oauth.NewClientApp(&cfg, store)
	app.Client.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	link, err := app.StartAuthFlow(ctx, handle)
	if err != nil {
		return nil, nil, err
	}
	var start struct{ PollToken string }
	_, err = broker(ctx, "start", "", map[string]string{"state": store.state, "issuer": store.issuer}, &start)
	if err != nil {
		return nil, nil, err
	}
	if len(start.PollToken) != 64 {
		return nil, nil, errors.New("invalid handoff registration")
	}
	fmt.Fprintln(os.Stderr, "Approve this record in your browser:", link)
	for {
		select {
		case <-ctx.Done():
			return nil, nil, ctx.Err()
		case <-time.After(2 * time.Second):
		}
		var result struct{ State, Iss, Code, Error string }
		status, err := broker(ctx, "poll", start.PollToken, nil, &result)
		if err != nil {
			if status == 0 || status == 429 || status >= 500 {
				continue
			}
			return nil, nil, err
		}
		if status == 202 {
			continue
		}
		if result.State != store.state {
			return nil, nil, errors.New("approval did not match request")
		}
		if result.Error != "" {
			return nil, nil, errors.New("browser approval declined or expired")
		}
		session, err := app.ProcessCallback(ctx, url.Values{"code": {result.Code}, "state": {result.State}, "iss": {result.Iss}})
		if err != nil {
			return nil, nil, err
		}
		closeGrant := func() {
			c, cancel := context.WithTimeout(context.Background(), 8*time.Second)
			defer cancel()
			if err := app.Logout(c, session.AccountDID, session.SessionID); err != nil {
				fmt.Fprintln(os.Stderr, "Provider did not confirm revocation. Local session discarded.")
			}
		}
		current, err := app.ResumeSession(ctx, session.AccountDID, session.SessionID)
		if err != nil {
			closeGrant()
			return nil, nil, err
		}
		return current, closeGrant, nil
	}
}
