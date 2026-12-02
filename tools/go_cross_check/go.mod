// Cross-checks whatsmeow_ex's app-state codec against upstream Go whatsmeow.
// Point the replace at a clone of https://github.com/tulir/whatsmeow, then:
//   go run . gen > ../../test/fixtures/app_state/go_regular_high.json
//   go run . decode NAME KEYID_HEX KEYDATA_HEX PATCH_HEX...   (decode patches we encoded)
module gox

go 1.26.0

require (
	go.mau.fi/whatsmeow v0.0.0
	google.golang.org/protobuf v1.36.12
)

require (
	filippo.io/edwards25519 v1.2.0 // indirect
	github.com/google/uuid v1.6.0 // indirect
	github.com/mattn/go-colorable v0.1.14 // indirect
	github.com/mattn/go-isatty v0.0.20 // indirect
	github.com/rs/zerolog v1.35.1 // indirect
	go.mau.fi/libsignal v0.2.3 // indirect
	go.mau.fi/util v0.11.1 // indirect
	golang.org/x/crypto v0.59.0 // indirect
	golang.org/x/sys v0.50.0 // indirect
)

replace go.mau.fi/whatsmeow => ../../../../../opt/whatsmeow-go
