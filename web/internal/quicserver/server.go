package quicserver

import (
	"bufio"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"log"
	"math/big"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"fensy-backend/internal/presence"
	"fensy-backend/internal/store"
	"github.com/quic-go/quic-go"
)

const (
	DefaultALPN    = "fensy-quic"
	maxIdleTimeout = 15 * time.Second
	keepAlive      = 4 * time.Second
)

type Server struct {
	store     *store.Store
	hub       *presence.Hub
	tlsConf   *tls.Config
	transport *quic.Transport
	listener  *quic.Listener
	mu        sync.Mutex
}

func New(st *store.Store, hub *presence.Hub, tlsConf *tls.Config) *Server {
	return &Server{
		store:   st,
		hub:     hub,
		tlsConf: tlsConf,
	}
}

// LoadOrCreateTLSConfig loads an existing self-signed ECDSA cert/key or generates a 10-year cert.
func LoadOrCreateTLSConfig(certPath, keyPath, alpn string) (*tls.Config, error) {
	if alpn == "" {
		alpn = DefaultALPN
	}
	if certPath != "" && keyPath != "" {
		if cert, err := tls.LoadX509KeyPair(certPath, keyPath); err == nil {
			return &tls.Config{
				Certificates: []tls.Certificate{cert},
				NextProtos:   []string{alpn},
			}, nil
		}
	}

	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, err
	}
	serial, _ := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 128))
	now := time.Now().UTC()
	tmpl := &x509.Certificate{
		SerialNumber: serial,
		Subject:      pkix.Name{Organization: []string{"Fensy"}},
		NotBefore:    now.Add(-time.Hour),
		NotAfter:     now.Add(10 * 365 * 24 * time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	certDER, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		return nil, err
	}

	if certPath != "" && keyPath != "" {
		_ = os.MkdirAll(filepath.Dir(certPath), 0o755)
		_ = os.MkdirAll(filepath.Dir(keyPath), 0o755)

		certPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: certDER})
		keyBytes, kErr := x509.MarshalECPrivateKey(key)
		if kErr == nil {
			keyPEM := pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyBytes})
			_ = os.WriteFile(certPath, certPEM, 0o644)
			_ = os.WriteFile(keyPath, keyPEM, 0o600)
		}
	}

	return &tls.Config{
		Certificates: []tls.Certificate{{
			Certificate: [][]byte{certDER},
			PrivateKey:  key,
		}},
		NextProtos: []string{alpn},
	}, nil
}

// Listen binds the UDP socket and prepares the QUIC listener so tests can inspect Addr().
func (s *Server) Listen(addr string) (net.Addr, error) {
	udpAddr, err := net.ResolveUDPAddr("udp", addr)
	if err != nil {
		return nil, fmt.Errorf("resolve udp %s: %w", addr, err)
	}
	udpConn, err := net.ListenUDP("udp", udpAddr)
	if err != nil {
		return nil, fmt.Errorf("listen udp %s: %w", addr, err)
	}
	_ = udpConn.SetReadBuffer(4 << 20)
	_ = udpConn.SetWriteBuffer(4 << 20)

	tr := &quic.Transport{Conn: udpConn}
	ln, err := tr.Listen(s.tlsConf, &quic.Config{
		MaxIdleTimeout:  maxIdleTimeout,
		KeepAlivePeriod: keepAlive,
	})
	if err != nil {
		_ = udpConn.Close()
		return nil, fmt.Errorf("quic listen: %w", err)
	}

	s.mu.Lock()
	s.transport = tr
	s.listener = ln
	s.mu.Unlock()

	return ln.Addr(), nil
}

func (s *Server) Serve(ctx context.Context) error {
	s.mu.Lock()
	ln := s.listener
	s.mu.Unlock()
	if ln == nil {
		return fmt.Errorf("listener not initialized")
	}

	for {
		conn, err := ln.Accept(ctx)
		if err != nil {
			if ctx.Err() != nil {
				return nil
			}
			return err
		}
		go s.handleConnection(ctx, conn)
	}
}

func (s *Server) Close() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.listener != nil {
		_ = s.listener.Close()
	}
	if s.transport != nil {
		return s.transport.Close()
	}
	return nil
}

func (s *Server) handleConnection(ctx context.Context, conn *quic.Conn) {
	stream, err := conn.AcceptStream(ctx)
	if err != nil {
		_ = conn.CloseWithError(1, "stream accept failed")
		return
	}

	var writeMu sync.Mutex
	writeJSON := func(v any) {
		b, mErr := json.Marshal(v)
		if mErr != nil {
			return
		}
		writeMu.Lock()
		_, _ = stream.Write(append(b, '\n'))
		writeMu.Unlock()
	}

	scanner := bufio.NewScanner(stream)
	scanner.Buffer(make([]byte, 64*1024), 64*1024)

	_ = stream.SetReadDeadline(time.Now().Add(8 * time.Second))
	if !scanner.Scan() {
		_ = conn.CloseWithError(1, "auth timeout")
		return
	}

	var authMsg struct {
		Token      string `json:"token"`
		Platform   string `json:"platform"`
		Device     string `json:"device"`
		AppVersion string `json:"app_version"`
	}
	if err := json.Unmarshal(scanner.Bytes(), &authMsg); err != nil || strings.TrimSpace(authMsg.Token) == "" {
		writeJSON(map[string]any{"event": "logout", "reason": "unauthorized"})
		_ = conn.CloseWithError(1, "bad auth")
		return
	}

	sess, user, err := s.store.ValidateUserSession(authMsg.Token)
	if err != nil {
		writeJSON(map[string]any{"event": "logout", "reason": err.Error()})
		_ = conn.CloseWithError(1, "invalid session")
		return
	}

	connID, err := store.NewToken()
	if err != nil {
		connID = fmt.Sprintf("conn-%d-%d", sess.ID, time.Now().UnixNano())
	} else {
		connID = connID[:16]
	}

	remoteIP := extractRemoteIP(conn.RemoteAddr())
	platform := firstNonEmpty(strings.TrimSpace(authMsg.Platform), sess.Platform, "unknown")
	device := firstNonEmpty(strings.TrimSpace(authMsg.Device), sess.DeviceName, "Fensy Client")
	appVersion := firstNonEmpty(strings.TrimSpace(authMsg.AppVersion), sess.AppVersion)

	now := time.Now().UTC()
	var closeOnce sync.Once
	lc := &presence.LiveConn{
		ConnID:      connID,
		SessionID:   sess.ID,
		UserID:      user.ID,
		Username:    user.Username,
		DisplayName: user.DisplayName,
		Platform:    platform,
		DeviceName:  device,
		AppVersion:  appVersion,
		RemoteIP:    remoteIP,
		ConnectedAt: now,
		LastPingAt:  now,
		Send:        writeJSON,
		Kick: func(reason string) {
			closeOnce.Do(func() {
				if reason == "" {
					reason = "kicked by administrator"
				}
				writeJSON(map[string]any{"event": "logout", "reason": reason})
				_ = stream.Close()
				_ = conn.CloseWithError(0x100, reason)
			})
		},
	}

	_ = s.store.TouchSession(sess.ID, user.ID, platform, device, appVersion, remoteIP)
	liveCount := s.hub.Register(lc)
	log.Printf("[QUIC] user=%s (id=%d) connected (%s / %s, live=%d)", user.Username, user.ID, platform, remoteIP, liveCount)

	defer func() {
		rem := s.hub.Unregister(connID)
		closeOnce.Do(func() {
			_ = stream.Close()
			_ = conn.CloseWithError(0, "closed")
		})
		log.Printf("[QUIC] user=%s (id=%d) disconnected (live=%d)", user.Username, user.ID, rem)
	}()

	writeJSON(map[string]any{"event": "session_ready", "live_count": liveCount})

	lastDBTouch := now
	_ = stream.SetReadDeadline(time.Now().Add(maxIdleTimeout))
	for scanner.Scan() {
		_ = stream.SetReadDeadline(time.Now().Add(maxIdleTimeout))
		var payload struct {
			Event string `json:"event"`
		}
		if err := json.Unmarshal(scanner.Bytes(), &payload); err != nil {
			continue
		}
		if payload.Event == "ping" {
			// Verify session hasn't been revoked/disabled while connected.
			if _, _, vErr := s.store.ValidateUserSession(authMsg.Token); vErr != nil {
				writeJSON(map[string]any{"event": "logout", "reason": vErr.Error()})
				return
			}
			live := s.hub.Touch(connID)
			if time.Since(lastDBTouch) >= 60*time.Second {
				_ = s.store.TouchSession(sess.ID, user.ID, platform, device, appVersion, remoteIP)
				lastDBTouch = time.Now().UTC()
			}
			writeJSON(map[string]any{"event": "pong", "live_count": live})
		}
	}
}

func extractRemoteIP(addr net.Addr) string {
	if addr == nil {
		return ""
	}
	host, _, err := net.SplitHostPort(addr.String())
	if err == nil {
		return host
	}
	return addr.String()
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if v != "" {
			return v
		}
	}
	return ""
}
