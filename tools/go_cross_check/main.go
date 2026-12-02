// Cross-check harness: Go whatsmeow's appstate.Processor against whatsmeow_ex.
//   gen                         -> JSON fixture (patches + snapshot made by Go)
//   decode NAME KEYID KEYDATA PATCHHEX... -> JSON of what Go decodes from our patches
package main

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"time"

	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/proto/waServerSync"
	"go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/util/hkdfutil"
	waLog "go.mau.fi/whatsmeow/util/log"
	"google.golang.org/protobuf/encoding/protojson"
	"google.golang.org/protobuf/proto"
)

type mem struct {
	keys     map[string]store.AppStateSyncKey
	versions map[string]struct {
		v uint64
		h [128]byte
	}
	macs map[string][]byte
}

func (m *mem) PutAppStateSyncKey(_ context.Context, id []byte, k store.AppStateSyncKey) error {
	m.keys[string(id)] = k
	return nil
}
func (m *mem) GetAppStateSyncKey(_ context.Context, id []byte) (*store.AppStateSyncKey, error) {
	if k, ok := m.keys[string(id)]; ok {
		return &k, nil
	}
	return nil, nil
}
func (m *mem) GetLatestAppStateSyncKeyID(context.Context) ([]byte, error) {
	for id := range m.keys {
		return []byte(id), nil
	}
	return nil, nil
}
func (m *mem) GetAllAppStateSyncKeys(context.Context) ([]*store.AppStateSyncKey, error) { return nil, nil }
func (m *mem) PutAppStateVersion(_ context.Context, n string, v uint64, h [128]byte) error {
	m.versions[n] = struct {
		v uint64
		h [128]byte
	}{v, h}
	return nil
}
func (m *mem) GetAppStateVersion(_ context.Context, n string) (uint64, [128]byte, error) {
	x := m.versions[n]
	return x.v, x.h, nil
}
func (m *mem) DeleteAppStateVersion(_ context.Context, n string) error { delete(m.versions, n); return nil }
func (m *mem) PutAppStateMutationMACs(_ context.Context, n string, _ uint64, ms []store.AppStateMutationMAC) error {
	for _, x := range ms {
		m.macs[n+string(x.IndexMAC)] = x.ValueMAC
	}
	return nil
}
func (m *mem) DeleteAppStateMutationMACs(_ context.Context, n string, ims [][]byte) error {
	for _, i := range ims {
		delete(m.macs, n+string(i))
	}
	return nil
}
func (m *mem) GetAppStateMutationMAC(_ context.Context, n string, im []byte) ([]byte, error) {
	return m.macs[n+string(im)], nil
}

func newProc(keyID, keyData []byte) (*appstate.Processor, *mem) {
	m := &mem{keys: map[string]store.AppStateSyncKey{}, versions: map[string]struct {
		v uint64
		h [128]byte
	}{}, macs: map[string][]byte{}}
	m.keys[string(keyID)] = store.AppStateSyncKey{Data: keyData, Timestamp: 1}
	dev := &store.Device{AppStateKeys: m, AppState: m}
	return appstate.NewProcessor(dev, waLog.Noop), m
}

func must(err error) {
	if err != nil {
		panic(err)
	}
}

func withVersion(raw []byte, v uint64) *waServerSync.SyncdPatch {
	var p waServerSync.SyncdPatch
	must(proto.Unmarshal(raw, &p))
	p.Version = &waServerSync.SyncdVersion{Version: proto.Uint64(v)}
	return &p
}

type out struct {
	Mutations []map[string]any `json:"mutations"`
	Version   uint64           `json:"version"`
	Hash      string           `json:"hash"`
}

func dump(muts []appstate.Mutation, st appstate.HashState) out {
	o := out{Version: st.Version, Hash: hex.EncodeToString(st.Hash[:])}
	for _, m := range muts {
		a, _ := protojson.Marshal(m.Action)
		o.Mutations = append(o.Mutations, map[string]any{"op": m.Operation.String(), "index": m.Index, "version": m.Version, "action": json.RawMessage(a)})
	}
	return o
}

func main() {
	ctx := context.Background()
	switch os.Args[1] {
	case "gen":
		keyID, _ := hex.DecodeString("000000017a6b")
		keyData := []byte("0123456789abcdef0123456789abcdef")
		proc, _ := newProc(keyID, keyData)
		name := appstate.WAPatchRegularHigh
		chat, _ := types.ParseJID("201000000001@s.whatsapp.net")
		sender, _ := types.ParseJID("201000000002@s.whatsapp.net")
		end := int64(1767225600000)
		ts := time.UnixMilli(1764633600000)

		p1info := appstate.BuildMuteAbs(chat, true, &end)
		p1info.Mutations = append(p1info.Mutations, appstate.BuildStar(chat, sender, "3EB0AAAA", false, true).Mutations...)
		p1info.Timestamp = ts
		raw1, err := proc.EncodePatch(ctx, keyID, appstate.HashState{}, p1info)
		must(err)
		p1 := withVersion(raw1, 1)
		_, st1, err := proc.DecodePatches(ctx, &appstate.PatchList{Name: name, Patches: []*waServerSync.SyncdPatch{p1}}, appstate.HashState{}, true)
		must(err)

		p2info := appstate.BuildMuteAbs(chat, false, nil)
		p2info.Timestamp = ts.Add(time.Minute)
		raw2, err := proc.EncodePatch(ctx, keyID, st1, p2info)
		must(err)
		p2 := withVersion(raw2, 2)
		muts2, st2, err := proc.DecodePatches(ctx, &appstate.PatchList{Name: name, Patches: []*waServerSync.SyncdPatch{p2}}, st1, true)
		must(err)
		_ = muts2

		// Snapshot of the live set at v2: the star from p1, the unmute from p2.
		keys := hkdfutil.SHA256(keyData, nil, []byte("WhatsApp Mutation Keys"), 160)
		mac := hmac.New(sha256.New, keys[96:128])
		mac.Write(st2.Hash[:])
		vb := make([]byte, 8)
		binary.BigEndian.PutUint64(vb, st2.Version)
		mac.Write(vb)
		mac.Write([]byte(name))
		snap := &waServerSync.SyncdSnapshot{
			Version: &waServerSync.SyncdVersion{Version: proto.Uint64(2)},
			Records: []*waServerSync.SyncdRecord{p1.Mutations[1].Record, p2.Mutations[0].Record},
			Mac:     mac.Sum(nil),
			KeyID:   &waServerSync.KeyId{ID: keyID},
		}
		proc2, _ := newProc(keyID, keyData)
		smuts, sst, err := proc2.DecodePatches(ctx, &appstate.PatchList{Name: name, Snapshot: snap}, appstate.HashState{}, true)
		must(err)
		allMuts, _, err := func() ([]appstate.Mutation, appstate.HashState, error) {
			p3, _ := newProc(keyID, keyData)
			return p3.DecodePatches(ctx, &appstate.PatchList{Name: name, Patches: []*waServerSync.SyncdPatch{p1, p2}}, appstate.HashState{}, true)
		}()
		must(err)
		b1, _ := proto.Marshal(p1)
		b2, _ := proto.Marshal(p2)
		bs, _ := proto.Marshal(snap)
		json.NewEncoder(os.Stdout).Encode(map[string]any{
			"key_id": hex.EncodeToString(keyID), "key_data": hex.EncodeToString(keyData), "name": name,
			"patches": []string{hex.EncodeToString(b1), hex.EncodeToString(b2)}, "patches_decoded": dump(allMuts, st2),
			"snapshot": hex.EncodeToString(bs), "snapshot_decoded": dump(smuts, sst),
		})
	case "vote":
		vote(os.Args[2:])
	case "decode":
		name := appstate.WAPatchName(os.Args[2])
		keyID, _ := hex.DecodeString(os.Args[3])
		keyData, _ := hex.DecodeString(os.Args[4])
		proc, _ := newProc(keyID, keyData)
		st := appstate.HashState{}
		var all []appstate.Mutation
		for i, h := range os.Args[5:] {
			raw, _ := hex.DecodeString(h)
			p := withVersion(raw, uint64(i+1))
			muts, st2, err := proc.DecodePatches(ctx, &appstate.PatchList{Name: name, Patches: []*waServerSync.SyncdPatch{p}}, st, true)
			if err != nil {
				fmt.Fprintln(os.Stderr, "decode error:", err)
				os.Exit(2)
			}
			all = append(all, muts...)
			st = st2
		}
		json.NewEncoder(os.Stdout).Encode(dump(all, st))
	}
}
