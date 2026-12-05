package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/bluesky-social/indigo/atproto/atclient"
	"github.com/bluesky-social/indigo/atproto/atdata"
	"github.com/bluesky-social/indigo/atproto/syntax"
	"github.com/ipfs/go-cid"
	"github.com/multiformats/go-multihash"
)

type receipt struct {
	URI string `json:"uri"`
	CID string `json:"cid"`
}
type intent struct{ Key, Created string }

func contentID(codec uint64, b []byte) (cid.Cid, error) {
	return (cid.Prefix{Version: 1, Codec: codec, MhType: multihash.SHA2_256, MhLength: 32}).Sum(b)
}
func editionIntent(dir, owner string, id cid.Cid) (intent, error) {
	path := filepath.Join(dir, fmt.Sprintf(".livefire-%s-%s.json", strings.ReplaceAll(owner, ":", "_"), id.String()))
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		now := time.Now().UTC()
		var seed [2]byte
		if _, err := rand.Read(seed[:]); err != nil {
			return intent{}, err
		}
		planned := intent{syntax.NewTIDFromTime(now, uint(binary.LittleEndian.Uint16(seed[:])&1023)).String(), now.Format("2006-01-02T15:04:05.000Z")}
		file, createErr := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
		if createErr == nil {
			writeErr := json.NewEncoder(file).Encode(planned)
			err = errors.Join(writeErr, file.Sync(), file.Close())
			if err != nil {
				return intent{}, err
			}
			return planned, nil
		}
		if !errors.Is(createErr, os.ErrExist) {
			return intent{}, createErr
		}
		data, err = os.ReadFile(path)
	}
	if err != nil {
		return intent{}, err
	}
	var result intent
	// Another process may have just reserved the same edition.
	for attempt := 0; !json.Valid(data) && attempt < 5; attempt++ {
		time.Sleep(50 * time.Millisecond)
		data, err = os.ReadFile(path)
		if err != nil {
			return intent{}, err
		}
	}
	if err = json.Unmarshal(data, &result); err != nil {
		return intent{}, fmt.Errorf("incomplete edition intent %s: %w", path, err)
	}
	if _, err = syntax.ParseTID(result.Key); err != nil {
		return intent{}, err
	}
	_, err = time.Parse(time.RFC3339Nano, result.Created)
	return result, err
}
func upload(ctx context.Context, api *atclient.APIClient, data []byte, want atdata.Blob) error {
	req := atclient.NewAPIRequest("POST", "com.atproto.repo.uploadBlob", bytes.NewReader(data))
	req.Headers.Set("Content-Type", want.MimeType)
	resp, err := api.Do(ctx, req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return fmt.Errorf("PDS upload failed (HTTP %d)", resp.StatusCode)
	}
	var out struct{ Blob atdata.Blob }
	err = json.NewDecoder(io.LimitReader(resp.Body, 8192)).Decode(&out)
	if err != nil {
		return err
	}
	if out.Blob != want {
		return errors.New("PDS returned unexpected blob metadata")
	}
	return nil
}
func publish(ctx context.Context, api *atclient.APIClient, owner, dir string, plan *recordPlan) (receipt, error) {
	value := plan.value
	collection := value["$type"].(string)
	canonical, err := atdata.MarshalCBOR(value)
	if err != nil {
		return receipt{}, err
	}
	id, err := contentID(cid.DagCBOR, canonical)
	if err != nil {
		return receipt{}, err
	}
	edition, err := editionIntent(dir, owner, id)
	if err != nil {
		return receipt{}, err
	}
	want := receipt{"at://" + owner + "/" + collection + "/" + edition.Key, id.String()}
	params := map[string]any{"repo": owner, "collection": collection, "rkey": edition.Key}
	var found receipt
	err = api.Get(ctx, "com.atproto.repo.getRecord", params, &found)
	if err == nil {
		if found != want {
			return receipt{}, errors.New("record key already belongs to another edition")
		}
		return want, nil
	}
	var missing *atclient.APIError
	if !errors.As(err, &missing) || (missing.Name != "RecordNotFound" && missing.StatusCode != 404) {
		return receipt{}, err
	}
	for _, asset := range plan.files {
		if err := upload(ctx, api, asset.bytes, asset.blob); err != nil {
			return receipt{}, fmt.Errorf("%s: %w", asset.name, err)
		}
	}
	params["record"] = value
	var saved receipt
	if err := api.Post(ctx, "com.atproto.repo.createRecord", params, &saved); err != nil {
		delete(params, "record")
		if e := api.Get(ctx, "com.atproto.repo.getRecord", params, &saved); e != nil || saved != want {
			return receipt{}, err
		}
	}
	if saved != want {
		return receipt{}, errors.New("PDS returned unexpected edition URI or CID")
	}
	return want, nil
}
