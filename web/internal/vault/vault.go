package vault

import (
	"crypto/ecdh"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"

	"golang.org/x/crypto/chacha20poly1305"
	"golang.org/x/crypto/hkdf"
)

const (
	Version           = "FSV1"
	Algorithm         = "X25519-HKDF-SHA256-CHACHA20POLY1305-ED25519"
	EnvelopeTTLSecond = int64(120)
	ClockSkewSecond   = int64(60)
)

type Envelope struct {
	Version            string `json:"version"`
	Alg                string `json:"alg"`
	Scope              string `json:"scope"`
	ServerEphemeralPub string `json:"server_ephemeral_pub"`
	ServerSigningPub   string `json:"server_signing_pub"`
	IssuedAt           int64  `json:"issued_at"`
	ExpiresAt          int64  `json:"expires_at"`
	ChainHeight        int64  `json:"chain_height"`
	PrevHash           string `json:"prev_hash"`
	ChainHash          string `json:"chain_hash"`
	Ciphertext         string `json:"ciphertext"`
	Signature          string `json:"signature"`
}

type Vault struct {
	signPriv ed25519.PrivateKey
	signPub  ed25519.PublicKey
}

// AppProtocolKey derives the 32-byte protocol binding secret shared exclusively
// with official Fensy clients so bearer tokens alone cannot decrypt payloads.
func AppProtocolKey() []byte {
	h := sha256.New()
	_, _ = h.Write([]byte{0x9f, 0x3b, 0x71, 0xd4, 0x22, 0x8e, 0x5c, 0x0a})
	_, _ = h.Write([]byte{0x6e, 0x19, 0xa5, 0x47, 0xc3, 0x01, 0xf8, 0xb2})
	_, _ = h.Write([]byte{0x44, 0xd9, 0x12, 0x6b, 0x85, 0xe7, 0x39, 0x5f})
	_, _ = h.Write([]byte{0x7a, 0xc0, 0x4e, 0x91, 0x16, 0x53, 0xde, 0x28})
	_, _ = h.Write([]byte("fensy-vault-protocol-binding-v1"))
	return h.Sum(nil)
}

func NewEphemeral() (*Vault, error) {
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return nil, err
	}
	return &Vault{signPriv: priv, signPub: pub}, nil
}

func FromSeed(seed []byte) (*Vault, error) {
	if len(seed) != ed25519.SeedSize {
		return nil, fmt.Errorf("invalid ed25519 seed length: %d", len(seed))
	}
	priv := ed25519.NewKeyFromSeed(seed)
	pub := priv.Public().(ed25519.PublicKey)
	return &Vault{signPriv: priv, signPub: pub}, nil
}

// LoadOrCreate loads a persistent Ed25519 signing key from FENSY_VAULT_SIGNING_SEED
// or `<dataDir>/vault_ed25519.key`, creating one with 0600 permissions if absent.
func LoadOrCreate(dataDir string) (*Vault, error) {
	if envHex := strings.TrimSpace(os.Getenv("FENSY_VAULT_SIGNING_SEED")); envHex != "" {
		seed, err := hex.DecodeString(envHex)
		if err != nil {
			return nil, fmt.Errorf("decode FENSY_VAULT_SIGNING_SEED: %w", err)
		}
		return FromSeed(seed)
	}
	if strings.TrimSpace(dataDir) == "" {
		return NewEphemeral()
	}

	keyPath := filepath.Join(dataDir, "vault_ed25519.key")
	if raw, err := os.ReadFile(keyPath); err == nil {
		seed, hErr := hex.DecodeString(strings.TrimSpace(string(raw)))
		if hErr == nil && len(seed) == ed25519.SeedSize {
			return FromSeed(seed)
		}
	}

	if err := os.MkdirAll(dataDir, 0o700); err != nil {
		return nil, fmt.Errorf("create vault dir: %w", err)
	}
	seed := make([]byte, ed25519.SeedSize)
	if _, err := rand.Read(seed); err != nil {
		return nil, err
	}
	v, err := FromSeed(seed)
	if err != nil {
		return nil, err
	}
	if err := os.WriteFile(keyPath, []byte(hex.EncodeToString(seed)+"\n"), 0o600); err != nil {
		return nil, fmt.Errorf("persist vault signing key: %w", err)
	}
	return v, nil
}

func (v *Vault) PublicKeyBase64() string {
	return base64.StdEncoding.EncodeToString(v.signPub)
}

func (v *Vault) Fingerprint() string {
	sum := sha256.Sum256(v.signPub)
	return hex.EncodeToString(sum[:])[:16]
}

func decodeClientHandshake(clientPubB64, clientNonceB64 string) ([]byte, []byte, string, string, error) {
	pubBytes, err := base64.StdEncoding.DecodeString(strings.TrimSpace(clientPubB64))
	if err != nil || len(pubBytes) != 32 {
		return nil, nil, "", "", errors.New("invalid X-Fensy-Client-PubKey")
	}
	nonceBytes, err := base64.StdEncoding.DecodeString(strings.TrimSpace(clientNonceB64))
	if err != nil || len(nonceBytes) < 16 || len(nonceBytes) > 32 {
		return nil, nil, "", "", errors.New("invalid X-Fensy-Client-Nonce")
	}
	return pubBytes, nonceBytes,
		base64.StdEncoding.EncodeToString(pubBytes),
		base64.StdEncoding.EncodeToString(nonceBytes),
		nil
}

func deriveEnvelopeMaterial(
	shared []byte,
	sessionToken string,
	srvPub, clientPub, clientNonce []byte,
	scope string,
	issuedAt, expiresAt int64,
	srvPubB64, clientPubB64, clientNonceB64, chainHash string,
) (aeadKey, aeadNonce, aad []byte, err error) {
	saltH := sha256.New()
	_, _ = saltH.Write([]byte(sessionToken))
	_, _ = saltH.Write(srvPub)
	_, _ = saltH.Write(clientPub)
	_, _ = saltH.Write(clientNonce)
	salt := saltH.Sum(nil)

	protoKey := AppProtocolKey()
	ikm := make([]byte, 0, len(shared)+len(protoKey))
	ikm = append(ikm, shared...)
	ikm = append(ikm, protoKey...)

	info := fmt.Sprintf("%s|%s|%d|%d", Version, scope, issuedAt, expiresAt)
	hk := hkdf.New(sha256.New, ikm, salt, []byte(info))
	derived := make([]byte, 44)
	if _, err := io.ReadFull(hk, derived); err != nil {
		return nil, nil, nil, err
	}

	aadStr := fmt.Sprintf(
		"%s|%s|%d|%d|%s|%s|%s|%s",
		Version,
		scope,
		issuedAt,
		expiresAt,
		srvPubB64,
		clientPubB64,
		clientNonceB64,
		chainHash,
	)
	return derived[0:32], derived[32:44], []byte(aadStr), nil
}

func (v *Vault) Seal(
	scope string,
	sessionToken string,
	clientPubB64 string,
	clientNonceB64 string,
	plaintext []byte,
	chainHeight int64,
	prevHash string,
	chainHash string,
) (*Envelope, error) {
	return v.sealWithKey(
		scope, sessionToken, clientPubB64, clientNonceB64,
		plaintext, chainHeight, prevHash, chainHash,
		nil, time.Now().UTC().Unix(),
	)
}

func (v *Vault) sealWithKey(
	scope string,
	sessionToken string,
	clientPubB64 string,
	clientNonceB64 string,
	plaintext []byte,
	chainHeight int64,
	prevHash string,
	chainHash string,
	fixedSrvPriv *ecdh.PrivateKey,
	issuedAt int64,
) (*Envelope, error) {
	if strings.TrimSpace(sessionToken) == "" {
		return nil, errors.New("session token required for sealed envelope")
	}
	clientPubBytes, clientNonceBytes, normPubB64, normNonceB64, err := decodeClientHandshake(clientPubB64, clientNonceB64)
	if err != nil {
		return nil, err
	}

	curve := ecdh.X25519()
	remotePub, err := curve.NewPublicKey(clientPubBytes)
	if err != nil {
		return nil, fmt.Errorf("invalid X25519 client pubkey: %w", err)
	}

	srvPriv := fixedSrvPriv
	if srvPriv == nil {
		srvPriv, err = curve.GenerateKey(rand.Reader)
		if err != nil {
			return nil, err
		}
	}
	srvPubBytes := srvPriv.PublicKey().Bytes()
	srvPubB64 := base64.StdEncoding.EncodeToString(srvPubBytes)

	shared, err := srvPriv.ECDH(remotePub)
	if err != nil {
		return nil, fmt.Errorf("x25519 exchange failed: %w", err)
	}

	expiresAt := issuedAt + EnvelopeTTLSecond
	aeadKey, aeadNonce, aad, err := deriveEnvelopeMaterial(
		shared, sessionToken, srvPubBytes, clientPubBytes, clientNonceBytes,
		scope, issuedAt, expiresAt, srvPubB64, normPubB64, normNonceB64, chainHash,
	)
	if err != nil {
		return nil, err
	}

	aead, err := chacha20poly1305.New(aeadKey)
	if err != nil {
		return nil, err
	}
	sealed := aead.Seal(nil, aeadNonce, plaintext, aad)
	ctB64 := base64.StdEncoding.EncodeToString(sealed)

	sigH := sha256.New()
	_, _ = sigH.Write(aad)
	_, _ = sigH.Write([]byte("|"))
	_, _ = sigH.Write([]byte(ctB64))
	sigDigest := sigH.Sum(nil)
	sig := ed25519.Sign(v.signPriv, sigDigest)

	return &Envelope{
		Version:            Version,
		Alg:                Algorithm,
		Scope:              scope,
		ServerEphemeralPub: srvPubB64,
		ServerSigningPub:   v.PublicKeyBase64(),
		IssuedAt:           issuedAt,
		ExpiresAt:          expiresAt,
		ChainHeight:        chainHeight,
		PrevHash:           prevHash,
		ChainHash:          chainHash,
		Ciphertext:         ctB64,
		Signature:          base64.StdEncoding.EncodeToString(sig),
	}, nil
}

func Unseal(
	env *Envelope,
	clientPriv *ecdh.PrivateKey,
	clientNonceB64 string,
	sessionToken string,
	expectedScope string,
	pinnedSigningPubB64 string,
) ([]byte, error) {
	if env == nil {
		return nil, errors.New("nil envelope")
	}
	if env.Version != Version {
		return nil, fmt.Errorf("unsupported vault version: %s", env.Version)
	}
	if env.Scope != expectedScope {
		return nil, fmt.Errorf("scope mismatch: got %q want %q", env.Scope, expectedScope)
	}
	now := time.Now().UTC().Unix()
	if env.ExpiresAt+ClockSkewSecond < now || env.IssuedAt-ClockSkewSecond > now {
		return nil, errors.New("sealed envelope expired or not yet valid")
	}

	srvSignPub, err := base64.StdEncoding.DecodeString(env.ServerSigningPub)
	if err != nil || len(srvSignPub) != ed25519.PublicKeySize {
		return nil, errors.New("invalid server signing public key")
	}
	if pinnedSigningPubB64 != "" {
		pinned, pErr := base64.StdEncoding.DecodeString(pinnedSigningPubB64)
		if pErr != nil || len(pinned) != ed25519.PublicKeySize || subtle.ConstantTimeCompare(srvSignPub, pinned) != 1 {
			return nil, errors.New("server signing key does not match pinned key")
		}
	}

	srvEphBytes, err := base64.StdEncoding.DecodeString(env.ServerEphemeralPub)
	if err != nil || len(srvEphBytes) != 32 {
		return nil, errors.New("invalid server ephemeral pubkey")
	}
	clientPubBytes := clientPriv.PublicKey().Bytes()
	clientNonceBytes, err := base64.StdEncoding.DecodeString(clientNonceB64)
	if err != nil || len(clientNonceBytes) < 16 {
		return nil, errors.New("invalid client nonce")
	}

	curve := ecdh.X25519()
	srvEphPub, err := curve.NewPublicKey(srvEphBytes)
	if err != nil {
		return nil, err
	}
	shared, err := clientPriv.ECDH(srvEphPub)
	if err != nil {
		return nil, err
	}

	normClientPubB64 := base64.StdEncoding.EncodeToString(clientPubBytes)
	normClientNonceB64 := base64.StdEncoding.EncodeToString(clientNonceBytes)
	aeadKey, aeadNonce, aad, err := deriveEnvelopeMaterial(
		shared, sessionToken, srvEphBytes, clientPubBytes, clientNonceBytes,
		env.Scope, env.IssuedAt, env.ExpiresAt, env.ServerEphemeralPub, normClientPubB64, normClientNonceB64, env.ChainHash,
	)
	if err != nil {
		return nil, err
	}

	sigBytes, err := base64.StdEncoding.DecodeString(env.Signature)
	if err != nil || len(sigBytes) != ed25519.SignatureSize {
		return nil, errors.New("invalid envelope signature encoding")
	}
	sigH := sha256.New()
	_, _ = sigH.Write(aad)
	_, _ = sigH.Write([]byte("|"))
	_, _ = sigH.Write([]byte(env.Ciphertext))
	if !ed25519.Verify(srvSignPub, sigH.Sum(nil), sigBytes) {
		return nil, errors.New("envelope ed25519 signature verification failed")
	}

	ctBytes, err := base64.StdEncoding.DecodeString(env.Ciphertext)
	if err != nil {
		return nil, errors.New("invalid ciphertext base64")
	}
	aead, err := chacha20poly1305.New(aeadKey)
	if err != nil {
		return nil, err
	}
	plaintext, err := aead.Open(nil, aeadNonce, ctBytes, aad)
	if err != nil {
		return nil, fmt.Errorf("envelope decryption failed: %w", err)
	}
	return plaintext, nil
}
