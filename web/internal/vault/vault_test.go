package vault

import (
	"bytes"
	"crypto/ecdh"
	"crypto/rand"
	"encoding/base64"
	"testing"
	"time"
)

func TestSealUnsealAndTamperRejection(t *testing.T) {
	seed := bytes.Repeat([]byte{0x42}, 32)
	v, err := FromSeed(seed)
	if err != nil {
		t.Fatalf("FromSeed: %v", err)
	}

	curve := ecdh.X25519()
	clientPriv, err := curve.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("client keygen: %v", err)
	}
	clientPubB64 := base64.StdEncoding.EncodeToString(clientPriv.PublicKey().Bytes())

	nonce := make([]byte, 16)
	if _, err := rand.Read(nonce); err != nil {
		t.Fatalf("nonce: %v", err)
	}
	clientNonceB64 := base64.StdEncoding.EncodeToString(nonce)
	token := "test-bearer-session-token-123"
	plaintext := []byte(`{"secret":"proxies:\n  - name: BDIX\n"}`)

	env, err := v.Seal("bundle", token, clientPubB64, clientNonceB64, plaintext, 7, "prev0", "chain7")
	if err != nil {
		t.Fatalf("Seal: %v", err)
	}

	out, err := Unseal(env, clientPriv, clientNonceB64, token, "bundle", v.PublicKeyBase64())
	if err != nil {
		t.Fatalf("Unseal: %v", err)
	}
	if !bytes.Equal(out, plaintext) {
		t.Fatalf("plaintext mismatch: got %q want %q", out, plaintext)
	}

	// Wrong token must fail
	if _, err := Unseal(env, clientPriv, clientNonceB64, "wrong-token", "bundle", v.PublicKeyBase64()); err == nil {
		t.Fatal("expected Unseal failure on wrong session token")
	}

	// Wrong pinned key must fail
	otherV, _ := NewEphemeral()
	if _, err := Unseal(env, clientPriv, clientNonceB64, token, "bundle", otherV.PublicKeyBase64()); err == nil {
		t.Fatal("expected Unseal failure on mismatched signing pubkey")
	}

	// Tampered chain hash must fail
	badChain := *env
	badChain.ChainHash = "tampered"
	if _, err := Unseal(&badChain, clientPriv, clientNonceB64, token, "bundle", v.PublicKeyBase64()); err == nil {
		t.Fatal("expected Unseal failure on tampered chain_hash")
	}

	// Expired envelope must fail
	expiredEnv, err := v.sealWithKey(
		"bundle", token, clientPubB64, clientNonceB64,
		plaintext, 1, "p", "c", nil, time.Now().UTC().Unix()-300,
	)
	if err != nil {
		t.Fatalf("sealWithKey expired: %v", err)
	}
	if _, err := Unseal(expiredEnv, clientPriv, clientNonceB64, token, "bundle", v.PublicKeyBase64()); err == nil {
		t.Fatal("expected Unseal failure on expired envelope")
	}
}
