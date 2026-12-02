package main

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"os"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/types"
	waLog "go.mau.fi/whatsmeow/util/log"
	"google.golang.org/protobuf/proto"
)

type secrets struct{ secret []byte }

func (s *secrets) PutMessageSecrets(context.Context, []store.MessageSecretInsert) error { return nil }
func (s *secrets) PutMessageSecret(context.Context, types.JID, types.JID, types.MessageID, []byte) error {
	return nil
}
func (s *secrets) GetMessageSecret(_ context.Context, _ types.JID, sender types.JID, _ types.MessageID) ([]byte, types.JID, error) {
	return s.secret, sender, nil
}

// vote VOTER ORIG_SENDER CHAT POLL_ID SECRET_HEX OPTION...: Go seals a poll vote.
func vote(args []string) {
	voter, _ := types.ParseJID(args[0])
	orig, _ := types.ParseJID(args[1])
	chat, _ := types.ParseJID(args[2])
	secret, _ := hex.DecodeString(args[4])
	cli := whatsmeow.NewClient(&store.Device{MsgSecrets: &secrets{secret}}, waLog.Noop)
	pt, _ := proto.Marshal(&waE2E.PollVoteMessage{SelectedOptions: whatsmeow.HashPollOptions(args[5:])})
	ct, iv, err := cli.DangerousInternals().EncryptMsgSecret(context.Background(), voter, chat, orig, args[3], whatsmeow.EncSecretPollVote, pt)
	must(err)
	json.NewEncoder(os.Stdout).Encode(map[string]string{"enc_payload": hex.EncodeToString(ct), "enc_iv": hex.EncodeToString(iv)})
}
