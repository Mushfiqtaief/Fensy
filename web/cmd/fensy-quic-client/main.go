package main

import (
	"bufio"
	"context"
	"crypto/tls"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/quic-go/quic-go"
)

type statusMsg struct {
	Status    string `json:"status"`
	Scope     string `json:"scope,omitempty"`
	LiveCount int    `json:"live_count,omitempty"`
	Reason    string `json:"reason,omitempty"`
	Error     string `json:"error,omitempty"`
}

var outMu sync.Mutex

func emit(m statusMsg) {
	b, _ := json.Marshal(m)
	outMu.Lock()
	fmt.Println(string(b))
	outMu.Unlock()
}

func main() {
	server := flag.String("server", "192.3.180.227:4244", "QUIC server host:port")
	alpn := flag.String("alpn", "fensy-quic", "QUIC ALPN")
	platform := flag.String("platform", "unknown", "Client platform")
	device := flag.String("device", "Fensy Client", "Device name")
	version := flag.String("version", "2.2.4", "App version")
	flag.Parse()

	// Read session token from the first line of stdin so secrets never appear in CLI args.
	reader := bufio.NewReader(os.Stdin)
	tokenLine, err := reader.ReadString('\n')
	if err != nil && strings.TrimSpace(tokenLine) == "" {
		emit(statusMsg{Status: "logout", Reason: "missing token"})
		os.Exit(1)
	}
	token := strings.TrimSpace(tokenLine)
	if token == "" {
		emit(statusMsg{Status: "logout", Reason: "empty token"})
		os.Exit(1)
	}

	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()

	// Monitor stdin: when parent Flutter app exits and closes stdin, shut down immediately.
	go func() {
		buf := make([]byte, 64)
		for {
			_, rErr := reader.Read(buf)
			if rErr != nil {
				cancel()
				return
			}
		}
	}()

	backoff := time.Second
	const maxBackoff = 15 * time.Second

	for {
		if ctx.Err() != nil {
			return
		}
		emit(statusMsg{Status: "connecting"})
		kicked, reason, connErr := runSession(ctx, *server, *alpn, token, *platform, *device, *version)
		if kicked {
			emit(statusMsg{Status: "logout", Reason: reason})
			return
		}
		if ctx.Err() != nil {
			emit(statusMsg{Status: "disconnected"})
			return
		}
		if connErr != nil {
			emit(statusMsg{Status: "disconnected", Error: connErr.Error()})
		} else {
			emit(statusMsg{Status: "disconnected"})
		}

		select {
		case <-ctx.Done():
			return
		case <-time.After(backoff):
		}
		backoff *= 2
		if backoff > maxBackoff {
			backoff = maxBackoff
		}
	}
}

func runSession(ctx context.Context, addr, alpn, token, platform, device, version string) (kicked bool, reason string, err error) {
	dialCtx, dialCancel := context.WithTimeout(ctx, 10*time.Second)
	defer dialCancel()

	tlsConf := &tls.Config{
		InsecureSkipVerify: true, // Server uses persisted self-signed QUIC leaf cert.
		NextProtos:         []string{alpn},
	}
	qConf := &quic.Config{
		MaxIdleTimeout:  15 * time.Second,
		KeepAlivePeriod: 4 * time.Second,
	}

	conn, err := quic.DialAddr(dialCtx, addr, tlsConf, qConf)
	if err != nil {
		return false, "", err
	}
	defer conn.CloseWithError(0, "client exit")

	stream, err := conn.OpenStreamSync(dialCtx)
	if err != nil {
		return false, "", err
	}
	defer stream.Close()

	authPayload, _ := json.Marshal(map[string]string{
		"token":       token,
		"platform":    platform,
		"device":      device,
		"app_version": version,
	})
	if _, err := stream.Write(append(authPayload, '\n')); err != nil {
		return false, "", err
	}

	scanner := bufio.NewScanner(stream)
	scanner.Buffer(make([]byte, 64*1024), 64*1024)

	_ = stream.SetReadDeadline(time.Now().Add(10 * time.Second))
	if !scanner.Scan() {
		if sErr := scanner.Err(); sErr != nil {
			return false, "", sErr
		}
		return false, "", fmt.Errorf("stream closed before auth response")
	}

	var first struct {
		Event     string `json:"event"`
		LiveCount int    `json:"live_count"`
		Reason    string `json:"reason"`
	}
	if err := json.Unmarshal(scanner.Bytes(), &first); err != nil {
		return false, "", err
	}
	if first.Event == "logout" {
		return true, first.Reason, nil
	}
	if first.Event != "session_ready" {
		return false, "", fmt.Errorf("unexpected handshake event: %s", first.Event)
	}

	emit(statusMsg{Status: "connected", LiveCount: first.LiveCount})

	pingDone := make(chan struct{})
	go func() {
		defer close(pingDone)
		ticker := time.NewTicker(5 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				_ = conn.CloseWithError(0, "shutdown")
				return
			case <-ticker.C:
				if _, wErr := stream.Write([]byte("{\"event\":\"ping\"}\n")); wErr != nil {
					return
				}
			}
		}
	}()

	for {
		_ = stream.SetReadDeadline(time.Now().Add(15 * time.Second))
		if !scanner.Scan() {
			if sErr := scanner.Err(); sErr != nil {
				return false, "", sErr
			}
			return false, "", nil
		}
		var msg struct {
			Event     string `json:"event"`
			Scope     string `json:"scope"`
			LiveCount int    `json:"live_count"`
			Reason    string `json:"reason"`
		}
		if err := json.Unmarshal(scanner.Bytes(), &msg); err != nil {
			continue
		}
		if msg.Event == "logout" {
			return true, msg.Reason, nil
		}
		if msg.Event == "config_updated" {
			emit(statusMsg{Status: "config_updated", Scope: msg.Scope})
		}
	}
}
