package vault

import (
	"crypto/ecdh"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strings"
	"time"

	"golang.org/x/crypto/chacha20poly1305"
	"golang.org/x/crypto/hkdf"
)

const (
	DBStreamMagic     = "FSVDB1"
	DBStreamChunkSize = 65536
	DBStreamMaxHeader = 16384
)

type DBStreamHeader struct {
	V           string `json:"v"`
	Alg         string `json:"alg"`
	Scope       string `json:"scope"`
	ChunkSize   int    `json:"chunk_size"`
	PlainSize   int64  `json:"plain_size"`
	PlainSha256 string `json:"plain_sha256"`
	IsFTP       bool   `json:"is_ftp"`
	ServerPub   string `json:"server_pub"`
	Salt        string `json:"salt"`
	NoncePrefix string `json:"nonce_prefix"`
	IssuedAt    int64  `json:"issued_at"`
	ExpiresAt   int64  `json:"expires_at"`
	SigningPub  string `json:"signing_pub"`
	Sig         string `json:"sig"`
}

func dbStreamTranscript(h *DBStreamHeader, normClientNonceB64, normClientPubB64 string) []byte {
	s := fmt.Sprintf(
		"%s|%s|%s|%d|%d|%s|%t|%s|%s|%s|%d|%d|%s|%s",
		h.V,
		h.Alg,
		h.Scope,
		h.ChunkSize,
		h.PlainSize,
		h.PlainSha256,
		h.IsFTP,
		h.ServerPub,
		h.Salt,
		h.NoncePrefix,
		h.IssuedAt,
		h.ExpiresAt,
		normClientNonceB64,
		normClientPubB64,
	)
	return []byte(s)
}

func deriveDBStreamKey(
	shared []byte,
	sessionToken string,
	salt []byte,
	scope string,
	normClientNonceB64 string,
) ([]byte, error) {
	tokenHash := sha256.Sum256([]byte(sessionToken))
	protoKey := AppProtocolKey()
	ikm := make([]byte, 0, len(shared)+len(tokenHash)+len(protoKey))
	ikm = append(ikm, shared...)
	ikm = append(ikm, tokenHash[:]...)
	ikm = append(ikm, protoKey...)

	info := fmt.Sprintf("fensy-vault-db-v1|%s|%s", scope, normClientNonceB64)
	hk := hkdf.New(sha256.New, ikm, salt, []byte(info))
	key := make([]byte, 32)
	if _, err := io.ReadFull(hk, key); err != nil {
		return nil, err
	}
	return key, nil
}

// StreamSeal encrypts plaintext database bytes from r into FSVDB1 chunked wire
// format written to w, authenticated with Ed25519 and per-chunk ChaCha20-Poly1305.
func (v *Vault) StreamSeal(
	w io.Writer,
	r io.Reader,
	plainSize int64,
	plainSha256 string,
	scope string,
	sessionToken string,
	clientPubB64 string,
	clientNonceB64 string,
	isFTP bool,
) error {
	return v.streamSealAt(
		w, r, plainSize, plainSha256, scope, sessionToken,
		clientPubB64, clientNonceB64, isFTP, time.Now().UTC().Unix(),
	)
}

func (v *Vault) streamSealAt(
	w io.Writer,
	r io.Reader,
	plainSize int64,
	plainSha256 string,
	scope string,
	sessionToken string,
	clientPubB64 string,
	clientNonceB64 string,
	isFTP bool,
	issuedAt int64,
) error {
	if strings.TrimSpace(sessionToken) == "" {
		return errors.New("session token required for encrypted database delivery")
	}
	clientPubBytes, _, normPubB64, normNonceB64, err := decodeClientHandshake(clientPubB64, clientNonceB64)
	if err != nil {
		return err
	}

	curve := ecdh.X25519()
	remotePub, err := curve.NewPublicKey(clientPubBytes)
	if err != nil {
		return fmt.Errorf("invalid X25519 client pubkey: %w", err)
	}
	srvPriv, err := curve.GenerateKey(rand.Reader)
	if err != nil {
		return err
	}
	srvPubBytes := srvPriv.PublicKey().Bytes()
	shared, err := srvPriv.ECDH(remotePub)
	if err != nil {
		return fmt.Errorf("x25519 exchange failed: %w", err)
	}

	salt := make([]byte, 32)
	if _, err := rand.Read(salt); err != nil {
		return err
	}
	noncePrefix := make([]byte, 8)
	if _, err := rand.Read(noncePrefix); err != nil {
		return err
	}

	aeadKey, err := deriveDBStreamKey(shared, sessionToken, salt, scope, normNonceB64)
	if err != nil {
		return err
	}
	aead, err := chacha20poly1305.New(aeadKey)
	if err != nil {
		return err
	}

	hdr := DBStreamHeader{
		V:           DBStreamMagic,
		Alg:         Algorithm,
		Scope:       scope,
		ChunkSize:   DBStreamChunkSize,
		PlainSize:   plainSize,
		PlainSha256: strings.ToLower(strings.TrimSpace(plainSha256)),
		IsFTP:       isFTP,
		ServerPub:   base64.StdEncoding.EncodeToString(srvPubBytes),
		Salt:        base64.StdEncoding.EncodeToString(salt),
		NoncePrefix: base64.StdEncoding.EncodeToString(noncePrefix),
		IssuedAt:    issuedAt,
		ExpiresAt:   issuedAt + EnvelopeTTLSecond,
		SigningPub:  v.PublicKeyBase64(),
	}

	transcript := dbStreamTranscript(&hdr, normNonceB64, normPubB64)
	sigDigest := sha256.Sum256(transcript)
	hdr.Sig = base64.StdEncoding.EncodeToString(ed25519.Sign(v.signPriv, sigDigest[:]))

	hdrJSON, err := json.Marshal(hdr)
	if err != nil {
		return err
	}
	if _, err := io.WriteString(w, DBStreamMagic); err != nil {
		return err
	}
	var lenBuf [4]byte
	binary.BigEndian.PutUint32(lenBuf[:], uint32(len(hdrJSON)))
	if _, err := w.Write(lenBuf[:]); err != nil {
		return err
	}
	if _, err := w.Write(hdrJSON); err != nil {
		return err
	}

	buf := make([]byte, DBStreamChunkSize)
	peekBuf := make([]byte, 1)
	hasPeeked := false
	var chunkIndex uint32
	nonce := make([]byte, 12)
	copy(nonce[:8], noncePrefix)
	aad := make([]byte, 5)

	for {
		offset := 0
		if hasPeeked {
			buf[0] = peekBuf[0]
			offset = 1
			hasPeeked = false
		}
		n, readErr := io.ReadFull(r, buf[offset:])
		total := offset + n
		if total == 0 {
			if errors.Is(readErr, io.EOF) || errors.Is(readErr, io.ErrUnexpectedEOF) {
				break
			}
			if readErr != nil {
				return readErr
			}
			break
		}

		isFinal := false
		if readErr == nil {
			// Check whether another byte exists so isFinal is accurate even when plainSize is a chunk multiple.
			pn, pErr := r.Read(peekBuf)
			if pn > 0 {
				hasPeeked = true
			} else if pErr == io.EOF {
				isFinal = true
			} else if pErr != nil {
				return pErr
			}
		} else if errors.Is(readErr, io.EOF) || errors.Is(readErr, io.ErrUnexpectedEOF) {
			isFinal = true
		} else {
			return readErr
		}

		binary.BigEndian.PutUint32(nonce[8:12], chunkIndex)
		binary.BigEndian.PutUint32(aad[0:4], chunkIndex)
		if isFinal {
			aad[4] = 1
		} else {
			aad[4] = 0
		}

		sealed := aead.Seal(nil, nonce, buf[:total], aad)
		binary.BigEndian.PutUint32(lenBuf[:], uint32(len(sealed)))
		if _, err := w.Write(lenBuf[:]); err != nil {
			return err
		}
		if _, err := w.Write(sealed); err != nil {
			return err
		}

		chunkIndex++
		if isFinal {
			break
		}
	}

	return nil
}

// StreamUnseal reads an FSVDB1 stream from r, verifies its Ed25519 signature,
// decrypts chunks in order, verifies the final SHA-256 and byte count, and
// writes plaintext bytes to w.
func StreamUnseal(
	r io.Reader,
	w io.Writer,
	expectedScope string,
	sessionToken string,
	clientPriv *ecdh.PrivateKey,
	clientNonceB64 string,
	pinnedSigningPubB64 string,
) (*DBStreamHeader, error) {
	var magic [6]byte
	if _, err := io.ReadFull(r, magic[:]); err != nil {
		return nil, fmt.Errorf("read stream magic: %w", err)
	}
	if string(magic[:]) != DBStreamMagic {
		return nil, fmt.Errorf("unexpected stream magic %q", string(magic[:]))
	}

	var lenBuf [4]byte
	if _, err := io.ReadFull(r, lenBuf[:]); err != nil {
		return nil, fmt.Errorf("read header length: %w", err)
	}
	hdrLen := binary.BigEndian.Uint32(lenBuf[:])
	if hdrLen == 0 || hdrLen > DBStreamMaxHeader {
		return nil, fmt.Errorf("invalid header length: %d", hdrLen)
	}

	hdrBytes := make([]byte, hdrLen)
	if _, err := io.ReadFull(r, hdrBytes); err != nil {
		return nil, fmt.Errorf("read header body: %w", err)
	}
	var hdr DBStreamHeader
	if err := json.Unmarshal(hdrBytes, &hdr); err != nil {
		return nil, fmt.Errorf("parse stream header: %w", err)
	}

	if hdr.V != DBStreamMagic {
		return nil, fmt.Errorf("unsupported stream version: %s", hdr.V)
	}
	if hdr.Scope != expectedScope {
		return nil, fmt.Errorf("scope mismatch: got %q want %q", hdr.Scope, expectedScope)
	}
	if hdr.ChunkSize <= 0 || hdr.ChunkSize > 4<<20 {
		return nil, fmt.Errorf("invalid chunk size: %d", hdr.ChunkSize)
	}
	now := time.Now().UTC().Unix()
	if hdr.ExpiresAt+ClockSkewSecond < now || hdr.IssuedAt-ClockSkewSecond > now {
		return nil, errors.New("stream header expired or not yet valid")
	}

	srvSignPub, err := base64.StdEncoding.DecodeString(hdr.SigningPub)
	if err != nil || len(srvSignPub) != ed25519.PublicKeySize {
		return nil, errors.New("invalid server signing pubkey")
	}
	if pinnedSigningPubB64 != "" {
		pinned, pErr := base64.StdEncoding.DecodeString(pinnedSigningPubB64)
		if pErr != nil || len(pinned) != ed25519.PublicKeySize || subtle.ConstantTimeCompare(srvSignPub, pinned) != 1 {
			return nil, errors.New("server signing key does not match pinned key")
		}
	}

	clientPubBytes := clientPriv.PublicKey().Bytes()
	normClientPubB64 := base64.StdEncoding.EncodeToString(clientPubBytes)
	clientNonceBytes, err := base64.StdEncoding.DecodeString(strings.TrimSpace(clientNonceB64))
	if err != nil || len(clientNonceBytes) < 16 {
		return nil, errors.New("invalid client nonce")
	}
	normClientNonceB64 := base64.StdEncoding.EncodeToString(clientNonceBytes)

	sigBytes, err := base64.StdEncoding.DecodeString(hdr.Sig)
	if err != nil || len(sigBytes) != ed25519.SignatureSize {
		return nil, errors.New("invalid stream header signature encoding")
	}
	transcript := dbStreamTranscript(&hdr, normClientNonceB64, normClientPubB64)
	sigDigest := sha256.Sum256(transcript)
	if !ed25519.Verify(srvSignPub, sigDigest[:], sigBytes) {
		return nil, errors.New("stream header ed25519 signature verification failed")
	}

	srvEphBytes, err := base64.StdEncoding.DecodeString(hdr.ServerPub)
	if err != nil || len(srvEphBytes) != 32 {
		return nil, errors.New("invalid server ephemeral pubkey")
	}
	srvEphPub, err := ecdh.X25519().NewPublicKey(srvEphBytes)
	if err != nil {
		return nil, err
	}
	shared, err := clientPriv.ECDH(srvEphPub)
	if err != nil {
		return nil, err
	}

	salt, err := base64.StdEncoding.DecodeString(hdr.Salt)
	if err != nil || len(salt) != 32 {
		return nil, errors.New("invalid stream salt")
	}
	noncePrefix, err := base64.StdEncoding.DecodeString(hdr.NoncePrefix)
	if err != nil || len(noncePrefix) != 8 {
		return nil, errors.New("invalid nonce prefix")
	}

	aeadKey, err := deriveDBStreamKey(shared, sessionToken, salt, hdr.Scope, normClientNonceB64)
	if err != nil {
		return nil, err
	}
	aead, err := chacha20poly1305.New(aeadKey)
	if err != nil {
		return nil, err
	}

	nonce := make([]byte, 12)
	copy(nonce[:8], noncePrefix)
	aad := make([]byte, 5)
	var chunkIndex uint32
	var totalPlain int64
	hasher := sha256.New()
	sawFinal := hdr.PlainSize == 0

	for {
		_, err := io.ReadFull(r, lenBuf[:])
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return nil, fmt.Errorf("read chunk length: %w", err)
		}
		ctLen := binary.BigEndian.Uint32(lenBuf[:])
		maxCt := uint32(hdr.ChunkSize + aead.Overhead())
		if ctLen < uint32(aead.Overhead()) || ctLen > maxCt {
			return nil, fmt.Errorf("invalid encrypted chunk length: %d", ctLen)
		}
		ct := make([]byte, ctLen)
		if _, err := io.ReadFull(r, ct); err != nil {
			return nil, fmt.Errorf("read encrypted chunk %d: %w", chunkIndex, err)
		}

		binary.BigEndian.PutUint32(nonce[8:12], chunkIndex)
		binary.BigEndian.PutUint32(aad[0:4], chunkIndex)

		// First try non-final unless previous logic expects final; try final only if open fails or detect via trailing byte?
		// Better: try non-final (0) and final (1)? No — AEAD authenticates aad[4], so at most 2 cheap checks only when ambiguous,
		// OR compute isFinal cleanly from remaining expected bytes when PlainSize >= 0!
		plainLenExpected := int64(ctLen) - int64(aead.Overhead())
		isFinal := totalPlain+plainLenExpected == hdr.PlainSize
		if isFinal {
			aad[4] = 1
		} else {
			aad[4] = 0
		}

		plainChunk, err := aead.Open(nil, nonce, ct, aad)
		if err != nil {
			return nil, fmt.Errorf("decrypt chunk %d failed: %w", chunkIndex, err)
		}
		if len(plainChunk) > 0 {
			if _, err := w.Write(plainChunk); err != nil {
				return nil, err
			}
			_, _ = hasher.Write(plainChunk)
			totalPlain += int64(len(plainChunk))
		}
		chunkIndex++
		if isFinal {
			sawFinal = true
			// Ensure no trailing garbage follows final chunk
			var extra [1]byte
			if en, eErr := r.Read(extra[:]); en > 0 || (eErr != nil && !errors.Is(eErr, io.EOF)) {
				return nil, errors.New("unexpected trailing data after final chunk")
			}
			break
		}
	}

	if !sawFinal || totalPlain != hdr.PlainSize {
		return nil, fmt.Errorf("truncated stream: got %d bytes want %d", totalPlain, hdr.PlainSize)
	}
	if hdr.PlainSha256 != "" {
		gotSha := hex.EncodeToString(hasher.Sum(nil))
		if subtle.ConstantTimeCompare([]byte(gotSha), []byte(hdr.PlainSha256)) != 1 {
			return nil, fmt.Errorf("stream sha256 mismatch: got %s want %s", gotSha, hdr.PlainSha256)
		}
	}

	return &hdr, nil
}
