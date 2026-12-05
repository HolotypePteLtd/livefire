package main

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/bluesky-social/indigo/atproto/atdata"
	"github.com/bluesky-social/indigo/atproto/auth/oauth"
	"github.com/bluesky-social/indigo/atproto/identity"
	"github.com/bluesky-social/indigo/atproto/syntax"
	"github.com/ipfs/go-cid"
	"net/url"
)

func TestDirectPublish(t *testing.T) {
	dir := t.TempDir()
	const collection = "org.fixture.creation"
	if err := os.WriteFile(filepath.Join(dir, "texture.bin"), []byte("test bytes"), 0600); err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(dir, "record.json")
	if err := os.WriteFile(file, []byte(`{"$type":"org.fixture.creation","assets":[{"$file":"texture.bin","mimeType":"application/octet-stream"}]}`), 0600); err != nil {
		t.Fatal(err)
	}
	plan, err := readPlan(file)
	if err != nil {
		t.Fatal(err)
	}
	scopes := plan.scopes()
	var record receipt
	var uploads, creates int
	const owner = "did:plc:abcdefghijklmnopqrstuvwx"
	pds := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "DPoP fixture" || len(strings.Split(r.Header.Get("DPoP"), ".")) != 3 {
			t.Error("missing signed request")
			w.WriteHeader(401)
			return
		}
		switch r.URL.Path {
		case "/xrpc/com.atproto.repo.getRecord":
			if record.URI == "" {
				w.WriteHeader(400)
				io.WriteString(w, `{"error":"RecordNotFound"}`)
				return
			}
			json.NewEncoder(w).Encode(record)
		case "/xrpc/com.atproto.repo.uploadBlob":
			data, e := io.ReadAll(r.Body)
			if e != nil {
				t.Error(e)
			}
			id, e := contentID(cid.Raw, data)
			if e != nil {
				t.Error(e)
			}
			if string(data) != "test bytes" {
				t.Error("incorrect blob")
			}
			uploads++
			json.NewEncoder(w).Encode(map[string]any{"blob": atdata.Blob{Ref: atdata.CIDLink(id), MimeType: r.Header.Get("Content-Type"), Size: int64(len(data))}})
		case "/xrpc/com.atproto.repo.createRecord":
			creates++
			var input struct {
				Repo, Collection, Rkey string
				Record                 json.RawMessage
			}
			if e := json.NewDecoder(r.Body).Decode(&input); e != nil {
				t.Error(e)
			}
			value, e := atdata.UnmarshalJSON(input.Record)
			if e != nil {
				t.Error(e)
			}
			b, e := atdata.MarshalCBOR(value)
			if e != nil {
				t.Error(e)
			}
			id, e := contentID(cid.DagCBOR, b)
			if e != nil {
				t.Error(e)
			}
			if input.Repo != owner || input.Collection != collection || len(atdata.ExtractBlobs(value)) != 1 {
				t.Error("wrong edition")
			}
			record = receipt{"at://" + owner + "/" + collection + "/" + input.Rkey, id.String()}
			// Simulate a commit whose successful response got lost.
			w.WriteHeader(503)
		default:
			t.Errorf("unexpected route %s", r.URL.Path)
			w.WriteHeader(404)
		}
	}))
	defer pds.Close()
	// Exercise an authorization-code exchange before the authenticated writes.
	var challenge string
	provider := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("DPoP") == "" {
			t.Error("missing authorization-server proof")
		}
		switch r.URL.Path {
		case "/par":
			challenge = r.FormValue("code_challenge")
			if challenge == "" || r.FormValue("code_challenge_method") != "S256" {
				t.Error("missing PKCE")
			}
			io.WriteString(w, `{"request_uri":"urn:fixture:action","expires_in":300}`)
		case "/token":
			if r.FormValue("code") != "fixture-code" || oauth.S256CodeChallenge(r.FormValue("code_verifier")) != challenge {
				t.Error("code or verifier mismatch")
			}
			json.NewEncoder(w).Encode(map[string]string{"sub": owner, "scope": strings.Join(scopes, " "), "access_token": "fixture", "refresh_token": "fixture-refresh", "token_type": "DPoP"})
		default:
			w.WriteHeader(404)
		}
	}))
	defer provider.Close()
	store := &flowStore{MemStore: oauth.NewMemStore()}
	config := oauth.NewPublicConfig(gateway+"/b/fixture/agent/oauth-client.json", origin+"/api/agent-auth/callback", scopes)
	app := oauth.NewClientApp(&config, store)
	accounts := identity.NewMockDirectory()
	did := syntax.DID(owner)
	accounts.Insert(identity.Identity{DID: did, Handle: "fixture.example", Services: map[string]identity.ServiceEndpoint{"atproto_pds": {Type: "AtprotoPersonalDataServer", URL: pds.URL}}})
	app.Dir = accounts
	app.Client = provider.Client()
	ctx := context.Background()
	info, err := app.SendAuthRequest(ctx, &oauth.AuthServerMetadata{Issuer: provider.URL, TokenEndpoint: provider.URL + "/token", PushedAuthorizationRequestEndpoint: provider.URL + "/par"}, scopes, "fixture.example")
	if err != nil {
		t.Fatal(err)
	}
	info.AccountDID = &did
	if err := store.SaveAuthRequestInfo(ctx, *info); err != nil {
		t.Fatal(err)
	}
	result, err := app.ProcessCallback(ctx, url.Values{"state": {store.state}, "iss": {store.issuer}, "code": {"fixture-code"}})
	if err != nil {
		t.Fatal(err)
	}
	session, err := app.ResumeSession(ctx, result.AccountDID, result.SessionID)
	if err != nil {
		t.Fatal(err)
	}
	if session.Data.HostURL != pds.URL {
		t.Fatal("wrong PDS")
	}
	session.Client = pds.Client()
	for i := 0; i < 2; i++ {
		saved, err := publish(context.Background(), session.APIClient(), owner, dir, plan)
		if err != nil || saved != record || record.URI == "" {
			t.Fatalf("publish: %v %#v", err, saved)
		}
	}
	if uploads != 1 || creates != 1 {
		t.Fatal(uploads, creates)
	}
}
