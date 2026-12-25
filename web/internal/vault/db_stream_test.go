package vault

import (
	"bytes"
	"crypto/ecdh"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"testing"
	"time"
)

func testHandshakeKeys(t *testing.T) (*ecdh.PrivateKey, string, string) {
	t.Helper()
	priv, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("x25519 keygen: %v", err)
	}
	nonce := make([]byte, 16)
	if _, err := rand.Read(nonce); err != nil {
		t.Fatalf("nonce: %v", err)
	}
	return priv,
		base64.StdEncoding.EncodeToString(priv.PublicKey().Bytes()),
		base64.StdEncoding.EncodeToString(nonce)
}

func TestStreamSealUnsealMultiChunkAndBoundary(t *testing.T) {
	v, err := FromSeed(bytes.Repeat([]byte{0x77}, 32))
	if err != nil {
		t.Fatalf("FromSeed: %v", err)
	}
	clientPriv, clientPubB64, clientNonceB64 := testHandshakeKeys(t)
	token := "session-token-for-db-stream"

	cases := []struct {
		name string
		size int
	}{
		{"small", 123},
		{"exact_chunk", DBStreamChunkSize},
		{"two_chunks_exact", DBStreamChunkSize * 2},
		{"multi_chunk_unaligned", DBStreamChunkSize*3 + 1729},
		{"empty", 0},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			plain := make([]byte, tc.size)
			if tc.size > 0 {
				_, _ = rand.Read(plain)
			}
			sum := sha256.Sum256(plain)
			shaHex := hex.EncodeToString(sum[:])

			var sealed bytes.Buffer
			if err := v.StreamSeal(
				&sealed,
				bytes.NewReader(plain),
				int64(len(plain)),
				shaHex,
				"ftp",
				token,
				clientPubB64,
				clientNonceB64,
				true,
			); err != nil {
				t.Fatalf("StreamSeal: %v", err)
			}

			if !bytes.HasPrefix(sealed.Bytes(), []byte(DBStreamMagic)) {
				t.Fatalf("missing FSVDB1 prefix")
			}

			var out bytes.Buffer
			hdr, err := StreamUnseal(
				bytes.NewReader(sealed.Bytes()),
				&out,
				"ftp",
				token,
				clientPriv,
				clientNonceB64,
				v.PublicKeyBase64(),
			)
			if err != nil {
				t.Fatalf("StreamUnseal: %v", err)
			}
			if !hdr.IsFTP || hdr.PlainSize != int64(tc.size) {
				t.Fatalf("unexpected header metadata: %+v", hdr)
			}
			if !bytes.Equal(out.Bytes(), plain) {
				t.Fatalf("decrypted mismatch: got %d bytes want %d", out.Len(), len(plain))
			}
		})
	}
}

func TestStreamUnsealRejectsTamperingAndBadKeys(t *testing.T) {
	v, err := FromSeed(bytes.Repeat([]byte{0x19}, 32))
	if err != nil {
		t.Fatalf("FromSeed: %v", err)
	}
	clientPriv, clientPubB64, clientNonceB64 := testHandshakeKeys(t)
	token := "valid-token"

	plain := bytes.Repeat([]byte("SQLite format 3\x00test-data-"), 5000)
	sum := sha256.Sum256(plain)
	shaHex := hex.EncodeToString(sum[:])

	var sealed bytes.Buffer
	if err := v.StreamSeal(&sealed, bytes.NewReader(plain), int64(len(plain)), shaHex, "ftp", token, clientPubB64, clientNonceB64, true); err != nil {
		t.Fatalf("StreamSeal: %v", err)
	}
	raw := sealed.Bytes()

	// 1. Tampered ciphertext byte must fail
	tampered := append([]byte(nil), raw...)
	tampered[len(tampered)-10] ^= 0xff
	if _, err := StreamUnseal(bytes.NewReader(tampered), &bytes.Buffer{}, "ftp", token, clientPriv, clientNonceB64, v.PublicKeyBase64()); err == nil {
		t.Fatal("expected failure on tampered chunk")
	}

	// 2. Truncated stream must fail
	truncated := raw[:len(raw)-500]
	if _, err := StreamUnseal(bytes.NewReader(truncated), &bytes.Buffer{}, "ftp", token, clientPriv, clientNonceB64, v.PublicKeyBase64()); err == nil {
		t.Fatal("expected failure on truncated stream")
	}

	// 3. Wrong token must fail
	if _, err := StreamUnseal(bytes.NewReader(raw), &bytes.Buffer{}, "ftp", "bad-token", clientPriv, clientNonceB64, v.PublicKeyBase64()); err == nil {
		t.Fatal("expected failure on wrong session token")
	}

	// 4. Wrong pinned signing key must fail
	other, _ := NewEphemeral()
	if _, err := StreamUnseal(bytes.NewReader(raw), &bytes.Buffer{}, "ftp", token, clientPriv, clientNonceB64, other.PublicKeyBase64()); err == nil {
		t.Fatal("expected failure on wrong pinned signing key")
	}

	// 5. Expired header must fail
	var expired bytes.Buffer
	if err := v.streamSealAt(&expired, bytes.NewReader(plain), int64(len(plain)), shaHex, "ftp", token, clientPubB64, clientNonceB64, true, time.Now().UTC().Unix()-300); err != nil {
		t.Fatalf("streamSealAt: %v", err)
	}
	if _, err := StreamUnseal(bytes.NewReader(expired.Bytes()), &bytes.Buffer{}, "ftp", token, clientPriv, clientNonceB64, v.PublicKeyBase64()); err == nil {
		t.Fatal("expected failure on expired stream header")
	}
}
