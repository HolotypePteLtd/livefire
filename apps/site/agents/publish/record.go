package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"sort"
	"strings"
	"time"

	"github.com/bluesky-social/indigo/atproto/atdata"
	"github.com/bluesky-social/indigo/atproto/syntax"
	"github.com/ipfs/go-cid"
)

var gateway = "https://games.example.com"

var releasePath = regexp.MustCompile(`^/b/(?:[a-z2-7]{24}|did:web:[a-z0-9.-]{1,253})/[a-f0-9]{32}/agent/oauth-client\.json$`)
var mimePattern = regexp.MustCompile(`^[a-z0-9][a-z0-9.+-]*/[a-z0-9][a-z0-9.+-]*$`)

type localBlob struct {
	name  string
	bytes []byte
	blob  atdata.Blob
}
type recordPlan struct {
	value map[string]any
	files []localBlob
	total int
}

func boundedFile(root *os.Root, name string, limit int64) ([]byte, error) {
	if !filepath.IsLocal(name) {
		return nil, errors.New("file must be inside the record folder")
	}
	f, err := root.Open(name)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	stat, err := f.Stat()
	if err != nil {
		return nil, err
	}
	if !stat.Mode().IsRegular() || stat.Size() > limit {
		return nil, fmt.Errorf("invalid file or file size: %s", name)
	}
	data, err := io.ReadAll(io.LimitReader(f, limit+1))
	if int64(len(data)) > limit {
		return nil, errors.New("file too large")
	}
	return data, err
}
func (p *recordPlan) resolve(root *os.Root, v any, depth int) (any, error) {
	if depth > 32 {
		return nil, errors.New("record nesting exceeds limit")
	}
	switch x := v.(type) {
	case map[string]any:
		if f, ok := x["$file"]; ok {
			name, ok := f.(string)
			mime, _ := x["mimeType"].(string)
			if !ok || len(x) != 2 || !mimePattern.MatchString(mime) || len(mime) > 80 || len(p.files) >= 256 {
				return nil, errors.New("invalid local blob reference")
			}
			data, err := boundedFile(root, name, min(16<<20, int64(64<<20-p.total)))
			if err != nil {
				return nil, err
			}
			id, err := contentID(cid.Raw, data)
			if err != nil {
				return nil, err
			}
			blob := atdata.Blob{Ref: atdata.CIDLink(id), Size: int64(len(data)), MimeType: mime}
			p.total += len(data)
			p.files = append(p.files, localBlob{name, data, blob})
			return blob, nil
		}
		for k, child := range x {
			resolved, err := p.resolve(root, child, depth+1)
			if err != nil {
				return nil, err
			}
			x[k] = resolved
		}
	case []any:
		for i, child := range x {
			resolved, err := p.resolve(root, child, depth+1)
			if err != nil {
				return nil, err
			}
			x[i] = resolved
		}
	}
	return v, nil
}
func readPlan(path string) (*recordPlan, error) {
	if path == "" {
		return nil, errors.New("supply -record FILE")
	}
	root, err := os.OpenRoot(filepath.Dir(path))
	if err != nil {
		return nil, err
	}
	defer root.Close()
	raw, err := boundedFile(root, filepath.Base(path), 1<<20)
	if err != nil {
		return nil, err
	}
	var v map[string]any
	decoder := json.NewDecoder(strings.NewReader(string(raw)))
	decoder.UseNumber()
	if !json.Valid(raw) {
		return nil, errors.New("invalid record JSON")
	}
	if err := decoder.Decode(&v); err != nil {
		return nil, err
	}
	collection, _ := v["$type"].(string)
	if _, err = syntax.ParseNSID(collection); err != nil {
		return nil, err
	}
	p := &recordPlan{}
	if _, err = p.resolve(root, v, 0); err != nil {
		return nil, err
	}
	expanded, err := json.Marshal(v)
	if err != nil {
		return nil, err
	}
	p.value, err = atdata.UnmarshalJSON(expanded)
	return p, err
}
func (p *recordPlan) scopes() []string {
	scopes := []string{"atproto", "repo:" + p.value["$type"].(string) + "?action=create"}
	var types []string
	for _, f := range p.files {
		t := "blob:" + f.blob.MimeType
		if !slices.Contains(types, t) {
			types = append(types, t)
		}
	}
	sort.Strings(types)
	return append(scopes, types...)
}
func checkClient(ctx context.Context, clientID string, scopes []string) error {
	path, ok := strings.CutPrefix(clientID, gateway)
	if !ok || !releasePath.MatchString(path) {
		return errors.New("use the release-specific client URL from Livefire")
	}
	req, err := http.NewRequestWithContext(ctx, "GET", clientID, nil)
	if err != nil {
		return err
	}
	client := http.Client{Timeout: 15 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	res, err := client.Do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	if res.StatusCode != 200 {
		return fmt.Errorf("release metadata returned HTTP %d", res.StatusCode)
	}
	var meta struct {
		ClientID  string `json:"client_id"`
		Scope     string
		Redirects []string `json:"redirect_uris"`
	}
	if err = json.NewDecoder(io.LimitReader(res.Body, 8192)).Decode(&meta); err != nil {
		return err
	}
	if meta.ClientID != clientID || !slices.Equal(meta.Redirects, []string{gateway + "/api/agent-auth/callback"}) {
		return errors.New("unexpected release client")
	}
	for _, scope := range scopes {
		if !slices.Contains(strings.Fields(meta.Scope), scope) {
			return fmt.Errorf("release does not declare permission %s", scope)
		}
	}
	return nil
}
