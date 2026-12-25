package main_test

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ecdh"
	"crypto/rand"
	"crypto/tls"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"fensy-backend/internal/api"
	"fensy-backend/internal/crawler"
	"fensy-backend/internal/geoip"
	"fensy-backend/internal/presence"
	"fensy-backend/internal/quicserver"
	"fensy-backend/internal/store"
	"fensy-backend/internal/vault"
	"github.com/quic-go/quic-go"
)

type testEnv struct {
	store    *store.Store
	hub      *presence.Hub
	geo      *geoip.Service
	crawler  *crawler.Service
	quicSrv  *quicserver.Server
	quicAddr string
	httpSrv  *httptest.Server
	cancel   context.CancelFunc
}

func setupEnv(t *testing.T) *testEnv {
	t.Helper()
	dir := t.TempDir()
	st, err := store.Open(filepath.Join(dir, "test.db"))
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	created, err := st.EnsureDefaultAdmin("admin", "AdminSecret123!")
	if err != nil || !created {
		t.Fatalf("seed admin failed: created=%v err=%v", created, err)
	}

	hub := presence.NewHub()
	geoSvc := geoip.NewService(dir, geoip.DefaultSettings())
	crawlerSvc := crawler.NewService(filepath.Join(dir, "db"), crawler.Settings{
		Enabled:              false,
		IntervalHours:        6,
		BaseURL:              crawler.DefaultBaseURL,
		OutputFilename:       crawler.DefaultOutputFilename,
		EnableIMDbEnrichment: false,
	}, nil, nil)
	tlsConf, err := quicserver.LoadOrCreateTLSConfig(
		filepath.Join(dir, "cert.pem"),
		filepath.Join(dir, "key.pem"),
		quicserver.DefaultALPN,
	)
	if err != nil {
		t.Fatalf("quic tls: %v", err)
	}
	qSrv := quicserver.New(st, hub, tlsConf)
	addr, err := qSrv.Listen("127.0.0.1:0")
	if err != nil {
		t.Fatalf("quic listen: %v", err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	go func() { _ = qSrv.Serve(ctx) }()

	httpHandler, err := api.NewServer(api.Config{
		Store:          st,
		Hub:            hub,
		Geo:            geoSvc,
		Crawler:        crawlerSvc,
		QuicPublicAddr: addr.String(),
		DataDir:        dir,
	})
	if err != nil {
		t.Fatalf("http server: %v", err)
	}
	ts := httptest.NewServer(httpHandler)

	t.Cleanup(func() {
		cancel()
		ts.Close()
		_ = qSrv.Close()
		_ = geoSvc.Close()
		_ = st.Close()
	})

	return &testEnv{
		store:    st,
		hub:      hub,
		geo:      geoSvc,
		crawler:  crawlerSvc,
		quicSrv:  qSrv,
		quicAddr: addr.String(),
		httpSrv:  ts,
		cancel:   cancel,
	}
}

func doJSON(t *testing.T, method, url, bearer string, body any) (*http.Response, map[string]any) {
	t.Helper()
	var buf bytes.Buffer
	if body != nil {
		if err := json.NewEncoder(&buf).Encode(body); err != nil {
			t.Fatalf("encode json: %v", err)
		}
	}
	req, err := http.NewRequest(method, url, &buf)
	if err != nil {
		t.Fatalf("new req: %v", err)
	}
	req.Header.Set("Content-Type", "application/json")
	if bearer != "" {
		req.Header.Set("Authorization", "Bearer "+bearer)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("do %s %s: %v", method, url, err)
	}
	defer resp.Body.Close()

	var m map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&m)
	return resp, m
}

func dialQuicClient(t *testing.T, addr, token string) (*quic.Conn, *quic.Stream, *bufio.Scanner) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	conn, err := quic.DialAddr(ctx, addr, &tls.Config{
		InsecureSkipVerify: true,
		NextProtos:         []string{quicserver.DefaultALPN},
	}, &quic.Config{
		MaxIdleTimeout:  15 * time.Second,
		KeepAlivePeriod: 5 * time.Second,
	})
	if err != nil {
		t.Fatalf("quic dial: %v", err)
	}
	stream, err := conn.OpenStreamSync(ctx)
	if err != nil {
		_ = conn.CloseWithError(1, "open fail")
		t.Fatalf("open stream: %v", err)
	}

	authLine, _ := json.Marshal(map[string]string{
		"token":       token,
		"platform":    "windows",
		"device":      "Test-PC",
		"app_version": "2.2.4",
	})
	if _, err := stream.Write(append(authLine, '\n')); err != nil {
		t.Fatalf("write auth: %v", err)
	}

	scanner := bufio.NewScanner(stream)
	if !scanner.Scan() {
		t.Fatalf("expected session_ready, got EOF err=%v", scanner.Err())
	}
	var ready map[string]any
	if err := json.Unmarshal(scanner.Bytes(), &ready); err != nil {
		t.Fatalf("unmarshal session_ready: %v", err)
	}
	if ready["event"] != "session_ready" {
		t.Fatalf("expected session_ready, got %v", ready)
	}
	return conn, stream, scanner
}

func waitUntil(t *testing.T, timeout time.Duration, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if cond() {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("condition not satisfied within %v", timeout)
}

func TestAdminOnlyAuthAndNoPublicSignup(t *testing.T) {
	env := setupEnv(t)

	// 1. Website root serves Admin Console only.
	resp, err := http.Get(env.httpSrv.URL + "/")
	if err != nil {
		t.Fatalf("GET /: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 on /, got %d", resp.StatusCode)
	}

	// 2. Unauthenticated admin API rejected.
	r401, _ := doJSON(t, http.MethodGet, env.httpSrv.URL+"/api/admin/users", "", nil)
	if r401.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 for unauth /api/admin/users, got %d", r401.StatusCode)
	}

	// 3. No public user signup endpoint exists.
	for _, ep := range []string{"/api/app/register", "/api/register", "/api/signup"} {
		regResp, _ := doJSON(t, http.MethodPost, env.httpSrv.URL+ep, "", map[string]string{
			"username": "attacker",
			"password": "password123",
		})
		if regResp.StatusCode != http.StatusNotFound && regResp.StatusCode != http.StatusMethodNotAllowed {
			t.Fatalf("expected 404/405 on %s, got %d", ep, regResp.StatusCode)
		}
	}

	// 4. Wrong admin password rejected.
	badAdm, _ := doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/admin/login", "", map[string]string{
		"username": "admin",
		"password": "wrong",
	})
	if badAdm.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 on wrong admin pass, got %d", badAdm.StatusCode)
	}

	// 5. Valid admin login succeeds.
	okAdm, admData := doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/admin/login", "", map[string]string{
		"username": "admin",
		"password": "AdminSecret123!",
	})
	if okAdm.StatusCode != http.StatusOK || admData["token"] == "" {
		t.Fatalf("expected 200 on admin login, got %d (%v)", okAdm.StatusCode, admData)
	}
}

func TestQuicLiveUserDetectionAndAdminProvisioningLifecycle(t *testing.T) {
	env := setupEnv(t)

	// Login as admin
	_, admData := doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/admin/login", "", map[string]string{
		"username": "admin",
		"password": "AdminSecret123!",
	})
	adminToken := admData["token"].(string)

	// Create user alice from admin panel API
	cResp, cData := doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/admin/users", adminToken, map[string]any{
		"username":     "alice",
		"display_name": "Alice Tester",
		"password":     "PassAlice99",
		"max_devices":  2,
		"note":         "VIP",
	})
	if cResp.StatusCode != http.StatusCreated {
		t.Fatalf("create user failed: %d %v", cResp.StatusCode, cData)
	}
	userObj := cData["user"].(map[string]any)
	aliceID := int64(userObj["id"].(float64))

	// App login succeeds for alice
	appResp, appData := doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/app/login", "", map[string]any{
		"username":    "alice",
		"password":    "PassAlice99",
		"device_name": "Desktop",
		"platform":    "windows",
		"app_version": "2.2.4",
	})
	if appResp.StatusCode != http.StatusOK {
		t.Fatalf("app login failed: %d %v", appResp.StatusCode, appData)
	}
	appToken := appData["token"].(string)

	// Verify /api/app/me works
	meResp, _ := doJSON(t, http.MethodGet, env.httpSrv.URL+"/api/app/me", appToken, nil)
	if meResp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 on /api/app/me, got %d", meResp.StatusCode)
	}

	// Dial real QUIC client
	conn, stream, scanner := dialQuicClient(t, env.quicAddr, appToken)
	defer func() {
		_ = stream.Close()
		_ = conn.CloseWithError(0, "done")
	}()

	// Live user count must reflect 1 via hub and /api/admin/stats
	waitUntil(t, 2*time.Second, func() bool {
		return env.hub.Snapshot().LiveUsers == 1
	})
	_, stats := doJSON(t, http.MethodGet, env.httpSrv.URL+"/api/admin/stats", adminToken, nil)
	if int(stats["live_users"].(float64)) != 1 {
		t.Fatalf("expected live_users=1, got %v", stats["live_users"])
	}

	// Ping / pong round-trip
	if _, err := stream.Write([]byte("{\"event\":\"ping\"}\n")); err != nil {
		t.Fatalf("write ping: %v", err)
	}
	if !scanner.Scan() {
		t.Fatalf("expected pong, got EOF")
	}
	if !strings.Contains(scanner.Text(), "\"pong\"") {
		t.Fatalf("expected pong event, got %s", scanner.Text())
	}

	// Admin disables alice -> immediate QUIC logout event and live count drops to 0
	isFalse := false
	dResp, _ := doJSON(t, http.MethodPatch, env.httpSrv.URL+"/api/admin/users/"+strconvID(aliceID), adminToken, map[string]any{
		"is_active": isFalse,
	})
	if dResp.StatusCode != http.StatusOK {
		t.Fatalf("disable user failed: %d", dResp.StatusCode)
	}

	if !scanner.Scan() {
		// Connection may close cleanly after logout write
	} else if !strings.Contains(scanner.Text(), "\"logout\"") {
		t.Fatalf("expected logout event when disabled, got %s", scanner.Text())
	}

	waitUntil(t, 2*time.Second, func() bool {
		return env.hub.Snapshot().LiveUsers == 0
	})

	// Token must now fail /api/app/me
	meAfter, _ := doJSON(t, http.MethodGet, env.httpSrv.URL+"/api/app/me", appToken, nil)
	if meAfter.StatusCode != http.StatusUnauthorized && meAfter.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 401/403 after disable, got %d", meAfter.StatusCode)
	}
}

func TestQuicDisconnectDropsLiveCountImmediately(t *testing.T) {
	env := setupEnv(t)

	_, admData := doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/admin/login", "", map[string]string{
		"username": "admin",
		"password": "AdminSecret123!",
	})
	adminToken := admData["token"].(string)

	_, _ = doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/admin/users", adminToken, map[string]any{
		"username": "bob",
		"password": "PassBob123",
	})
	_, appData := doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/app/login", "", map[string]any{
		"username": "bob",
		"password": "PassBob123",
	})
	appToken := appData["token"].(string)

	conn, stream, _ := dialQuicClient(t, env.quicAddr, appToken)
	waitUntil(t, 2*time.Second, func() bool {
		return env.hub.Snapshot().LiveUsers == 1
	})

	_ = stream.Close()
	_ = conn.CloseWithError(0, "user closed app")

	waitUntil(t, 2*time.Second, func() bool {
		return env.hub.Snapshot().LiveUsers == 0
	})
}

func strconvID(id int64) string {
	b, _ := json.Marshal(id)
	return string(b)
}

func TestServerManagedPluginsMihomoQuicPushAndDatabaseHosting(t *testing.T) {
	env := setupEnv(t)

	_, admData := doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/admin/login", "", map[string]string{
		"username": "admin",
		"password": "AdminSecret123!",
	})
	adminToken := admData["token"].(string)

	// Create test app user and sign in
	_, _ = doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/admin/users", adminToken, map[string]any{
		"username": "syncuser",
		"password": "SyncPass123",
	})
	_, appData := doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/app/login", "", map[string]any{
		"username": "syncuser",
		"password": "SyncPass123",
	})
	appToken := appData["token"].(string)

	// Connect real QUIC client to listen for server-pushed config_updated events
	conn, stream, scanner := dialQuicClient(t, env.quicAddr, appToken)
	defer func() {
		_ = stream.Close()
		_ = conn.CloseWithError(0, "done")
	}()

	// 1. Admin creates plugin -> QUIC client receives config_updated(plugins)
	pluginYAML := "id: bdix.sample\nname: Sample BDIX\nversion: 1.2.0\nbase_url: http://sample.local\n"
	pResp, pData := doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/admin/plugins", adminToken, map[string]any{
		"yaml_content": pluginYAML,
		"is_enabled":   true,
	})
	if pResp.StatusCode != http.StatusCreated {
		t.Fatalf("create plugin failed: %d %v", pResp.StatusCode, pData)
	}
	if !scanner.Scan() || !strings.Contains(scanner.Text(), `"config_updated"`) || !strings.Contains(scanner.Text(), `"plugins"`) {
		t.Fatalf("expected QUIC config_updated plugins event, got %q (err=%v)", scanner.Text(), scanner.Err())
	}

	// App cannot mutate admin plugins
	forbResp, _ := doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/admin/plugins", appToken, map[string]any{
		"yaml_content": pluginYAML,
	})
	if forbResp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 when app user calls admin plugin endpoint, got %d", forbResp.StatusCode)
	}

	// 2. Admin saves invalid Mihomo YAML -> 400
	badMihomo, _ := doJSON(t, http.MethodPut, env.httpSrv.URL+"/api/admin/mihomo", adminToken, map[string]any{
		"content": "just a bare string not yaml mapping",
	})
	if badMihomo.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for non-mapping mihomo yaml, got %d", badMihomo.StatusCode)
	}

	// Valid Mihomo YAML -> version 1 + QUIC config_updated(mihomo)
	mihomoYAML := "mixed-port: 30609\nmode: rule\nproxies:\n  - name: DIRECT_NODE\n    type: direct\n"
	mResp, mData := doJSON(t, http.MethodPut, env.httpSrv.URL+"/api/admin/mihomo", adminToken, map[string]any{
		"content": mihomoYAML,
	})
	if mResp.StatusCode != http.StatusOK || int(mData["version"].(float64)) != 1 {
		t.Fatalf("put mihomo failed: %d %v", mResp.StatusCode, mData)
	}
	if !scanner.Scan() || !strings.Contains(scanner.Text(), `"config_updated"`) || !strings.Contains(scanner.Text(), `"mihomo"`) {
		t.Fatalf("expected QUIC config_updated mihomo event, got %q (err=%v)", scanner.Text(), scanner.Err())
	}

	// 3. Plaintext fetch without encrypted handshake MUST fail (400)
	plainResp, _ := doJSON(t, http.MethodGet, env.httpSrv.URL+"/api/app/bundle", appToken, nil)
	if plainResp.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 when handshake headers omitted, got %d", plainResp.StatusCode)
	}

	// 4. App fetches sealed bundle with ephemeral X25519 + nonce and verifies Ed25519 + ChainLedger
	clientPriv, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("x25519 keygen: %v", err)
	}
	nonceBytes := make([]byte, 16)
	if _, err := rand.Read(nonceBytes); err != nil {
		t.Fatalf("nonce: %v", err)
	}
	clientPubB64 := base64.StdEncoding.EncodeToString(clientPriv.PublicKey().Bytes())
	clientNonceB64 := base64.StdEncoding.EncodeToString(nonceBytes)

	req, _ := http.NewRequest(http.MethodGet, env.httpSrv.URL+"/api/app/bundle", nil)
	req.Header.Set("Authorization", "Bearer "+appToken)
	req.Header.Set("X-Fensy-Client-PubKey", clientPubB64)
	req.Header.Set("X-Fensy-Client-Nonce", clientNonceB64)
	bResp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("sealed bundle req: %v", err)
	}
	rawEnvelopeBytes, _ := io.ReadAll(bResp.Body)
	_ = bResp.Body.Close()
	if bResp.StatusCode != http.StatusOK {
		t.Fatalf("sealed bundle failed: %d (%s)", bResp.StatusCode, string(rawEnvelopeBytes))
	}
	if strings.Contains(string(rawEnvelopeBytes), "bdix.sample") || strings.Contains(string(rawEnvelopeBytes), "DIRECT_NODE") {
		t.Fatalf("plaintext config leaked on wire: %s", string(rawEnvelopeBytes))
	}

	var envMsg vault.Envelope
	if err := json.Unmarshal(rawEnvelopeBytes, &envMsg); err != nil {
		t.Fatalf("unmarshal sealed envelope: %v", err)
	}
	if envMsg.ChainHeight < 2 {
		t.Fatalf("expected chain_height >= 2 after plugin+mihomo writes, got %d", envMsg.ChainHeight)
	}

	plainBundleBytes, err := vault.Unseal(&envMsg, clientPriv, clientNonceB64, appToken, "bundle", "")
	if err != nil {
		t.Fatalf("Unseal failed: %v", err)
	}
	var bData map[string]any
	if err := json.Unmarshal(plainBundleBytes, &bData); err != nil {
		t.Fatalf("unmarshal unsealed bundle: %v", err)
	}
	pluginsSlice := bData["plugins"].([]any)
	if len(pluginsSlice) != 1 {
		t.Fatalf("expected 1 enabled plugin in bundle, got %d", len(pluginsSlice))
	}
	mihomoMap := bData["mihomo"].(map[string]any)
	if !strings.Contains(mihomoMap["content"].(string), "DIRECT_NODE") {
		t.Fatalf("expected unsealed mihomo YAML, got %v", mihomoMap)
	}

	// 4. Multipart DB upload on VPS + authenticated download + unauthenticated rejection
	var bodyBuf bytes.Buffer
	mw := multipart.NewWriter(&bodyBuf)
	fw, err := mw.CreateFormFile("file", "sample.db.gz")
	if err != nil {
		t.Fatalf("form file: %v", err)
	}
	_, _ = fw.Write([]byte("fake-gzip-db-bytes"))
	_ = mw.Close()

	upReq, _ := http.NewRequest(http.MethodPost, env.httpSrv.URL+"/api/admin/databases", &bodyBuf)
	upReq.Header.Set("Content-Type", mw.FormDataContentType())
	upReq.Header.Set("Authorization", "Bearer "+adminToken)
	upResp, err := http.DefaultClient.Do(upReq)
	if err != nil || upResp.StatusCode != http.StatusCreated {
		t.Fatalf("upload db failed: err=%v resp=%v", err, upResp)
	}
	_ = upResp.Body.Close()

	// Unauthenticated download fails
	unauthDL, err := http.Get(env.httpSrv.URL + "/api/app/db/sample.db.gz")
	if err != nil {
		t.Fatalf("unauth dl err: %v", err)
	}
	_ = unauthDL.Body.Close()
	if unauthDL.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 on unauth DB download, got %d", unauthDL.StatusCode)
	}

	// Authenticated DB (over FSVDB1 sealed stream) and .sha256 download succeed
	cPriv, _ := ecdh.X25519().GenerateKey(rand.Reader)
	cNonce := make([]byte, 16)
	_, _ = rand.Read(cNonce)
	cNonceB64 := base64.StdEncoding.EncodeToString(cNonce)

	dlReq, _ := http.NewRequest(http.MethodGet, env.httpSrv.URL+"/api/app/db/sample.db.gz", nil)
	dlReq.Header.Set("Authorization", "Bearer "+appToken)
	dlReq.Header.Set("X-Fensy-Client-PubKey", base64.StdEncoding.EncodeToString(cPriv.PublicKey().Bytes()))
	dlReq.Header.Set("X-Fensy-Client-Nonce", cNonceB64)
	dlResp, err := http.DefaultClient.Do(dlReq)
	if err != nil || dlResp.StatusCode != http.StatusOK {
		t.Fatalf("auth db dl failed: err=%v status=%v", err, dlResp)
	}
	dlBytes, _ := io.ReadAll(dlResp.Body)
	_ = dlResp.Body.Close()
	var unsealedDB bytes.Buffer
	if _, err := vault.StreamUnseal(bytes.NewReader(dlBytes), &unsealedDB, "ftp", appToken, cPriv, cNonceB64, ""); err != nil {
		t.Fatalf("StreamUnseal failed: %v", err)
	}
	if unsealedDB.String() != "fake-gzip-db-bytes" {
		t.Fatalf("unexpected unsealed db body: %q", unsealedDB.String())
	}

	shaReq, _ := http.NewRequest(http.MethodGet, env.httpSrv.URL+"/api/app/db/sample.db.gz.sha256", nil)
	shaReq.Header.Set("Authorization", "Bearer "+appToken)
	shaResp, err := http.DefaultClient.Do(shaReq)
	if err != nil || shaResp.StatusCode != http.StatusOK {
		t.Fatalf("auth sha dl failed: err=%v status=%v", err, shaResp)
	}
	shaBytes, _ := io.ReadAll(shaResp.Body)
	_ = shaResp.Body.Close()
	if len(strings.TrimSpace(string(shaBytes))) != 64 || strings.Contains(string(shaBytes), "sample.db.gz") {
		t.Fatalf("expected filename-stripped 64-hex sha256, got: %q", string(shaBytes))
	}
}

func doJSONWithHeaders(t *testing.T, method, url, bearer string, headers map[string]string, body any) (*http.Response, map[string]any) {
	t.Helper()
	var buf bytes.Buffer
	if body != nil {
		if err := json.NewEncoder(&buf).Encode(body); err != nil {
			t.Fatalf("encode json: %v", err)
		}
	}
	req, err := http.NewRequest(method, url, &buf)
	if err != nil {
		t.Fatalf("new req: %v", err)
	}
	req.Header.Set("Content-Type", "application/json")
	if bearer != "" {
		req.Header.Set("Authorization", "Bearer "+bearer)
	}
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("do %s %s: %v", method, url, err)
	}
	defer resp.Body.Close()

	var m map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&m)
	return resp, m
}

func TestAccessRulesAutoLoginBypassAndGeoSettings(t *testing.T) {
	env := setupEnv(t)

	_, admData := doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/admin/login", "", map[string]string{
		"username": "admin",
		"password": "AdminSecret123!",
	})
	adminToken := admData["token"].(string)

	// 1. With no rules configured, auto-login returns allowed: false
	rNone, dNone := doJSONWithHeaders(t, http.MethodPost, env.httpSrv.URL+"/api/app/auto-login", "", map[string]string{
		"X-Forwarded-For": "103.108.140.25",
	}, map[string]any{
		"device_id":   "dev-auto-1",
		"device_name": "Windows (TestHost)",
		"platform":    "windows",
		"app_version": "2.2.5",
	})
	if rNone.StatusCode != http.StatusOK || dNone["allowed"] != false {
		t.Fatalf("expected allowed=false with no rules, got %d %v", rNone.StatusCode, dNone)
	}

	// 2. Test rule normalization & validation for asn / ip_cidr / country
	rASN, dASN := doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/admin/access-rules", adminToken, map[string]any{
		"rule_type": "asn",
		"value":     "13335",
		"label":     "Cloudflare",
	})
	if rASN.StatusCode != http.StatusCreated || dASN["rule"].(map[string]any)["value"] != "AS13335" {
		t.Fatalf("expected AS13335 normalization, got %d %v", rASN.StatusCode, dASN)
	}

	rCountry, dCountry := doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/admin/access-rules", adminToken, map[string]any{
		"rule_type": "country",
		"value":     "bd",
		"label":     "Bangladesh",
	})
	if rCountry.StatusCode != http.StatusCreated || dCountry["rule"].(map[string]any)["value"] != "BD" {
		t.Fatalf("expected BD normalization, got %d %v", rCountry.StatusCode, dCountry)
	}

	rBadCountry, _ := doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/admin/access-rules", adminToken, map[string]any{
		"rule_type": "country",
		"value":     "BGD",
	})
	if rBadCountry.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for 3-letter country code, got %d", rBadCountry.StatusCode)
	}

	// Add IP CIDR allow rule
	rCIDR, dCIDR := doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/admin/access-rules", adminToken, map[string]any{
		"rule_type": "ip_cidr",
		"value":     "103.108.140.0/22",
		"label":     "Campus BDIX",
	})
	if rCIDR.StatusCode != http.StatusCreated {
		t.Fatalf("create ip_cidr rule failed: %d %v", rCIDR.StatusCode, dCIDR)
	}
	cidrID := int64(dCIDR["rule"].(map[string]any)["id"].(float64))

	// 3. Matching IP bypasses login & auto-creates deterministic user + real session
	rAuto, dAuto := doJSONWithHeaders(t, http.MethodPost, env.httpSrv.URL+"/api/app/auto-login", "", map[string]string{
		"X-Forwarded-For": "103.108.141.77",
	}, map[string]any{
		"device_id":   "dev-auto-1",
		"device_name": "Windows (TestHost)",
		"platform":    "windows",
		"app_version": "2.2.5",
	})
	if rAuto.StatusCode != http.StatusOK || dAuto["allowed"] != true {
		t.Fatalf("expected auto-login allowed=true, got %d %v", rAuto.StatusCode, dAuto)
	}
	autoToken := dAuto["token"].(string)
	autoUser := dAuto["user"].(map[string]any)
	autoUserID := int64(autoUser["id"].(float64))
	if !strings.HasPrefix(autoUser["username"].(string), "auto_") {
		t.Fatalf("expected auto_ username prefix, got %v", autoUser["username"])
	}

	// Verify auto token works with /api/app/me and QUIC presence
	meResp, _ := doJSON(t, http.MethodGet, env.httpSrv.URL+"/api/app/me", autoToken, nil)
	if meResp.StatusCode != http.StatusOK {
		t.Fatalf("expected /api/app/me 200 for auto user, got %d", meResp.StatusCode)
	}

	conn, stream, _ := dialQuicClient(t, env.quicAddr, autoToken)
	waitUntil(t, 2*time.Second, func() bool {
		return env.hub.Snapshot().LiveUsers == 1
	})
	_ = stream.Close()
	_ = conn.CloseWithError(0, "done")

	// Non-matching IP still returns allowed: false
	rMiss, dMiss := doJSONWithHeaders(t, http.MethodPost, env.httpSrv.URL+"/api/app/auto-login", "", map[string]string{
		"X-Forwarded-For": "198.51.100.42",
	}, map[string]any{
		"device_id":   "dev-auto-2",
		"device_name": "Phone",
		"platform":    "android",
		"app_version": "2.2.5",
	})
	if rMiss.StatusCode != http.StatusOK || dMiss["allowed"] != false {
		t.Fatalf("expected allowed=false for non-matching IP, got %d %v", rMiss.StatusCode, dMiss)
	}

	// 4. Disabling the auto-created user blocks future auto-login for that device
	isFalse := false
	_, _ = doJSON(t, http.MethodPatch, env.httpSrv.URL+"/api/admin/users/"+strconvID(autoUserID), adminToken, map[string]any{
		"is_active": isFalse,
	})
	rBanned, _ := doJSONWithHeaders(t, http.MethodPost, env.httpSrv.URL+"/api/app/auto-login", "", map[string]string{
		"X-Forwarded-For": "103.108.141.77",
	}, map[string]any{
		"device_id":   "dev-auto-1",
		"device_name": "Windows (TestHost)",
		"platform":    "windows",
		"app_version": "2.2.5",
	})
	if rBanned.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 for disabled auto user, got %d", rBanned.StatusCode)
	}

	// 5. Disabling the CIDR rule causes subsequent devices to return allowed=false
	_, _ = doJSON(t, http.MethodPatch, env.httpSrv.URL+"/api/admin/access-rules/"+strconvID(cidrID), adminToken, map[string]any{
		"is_enabled": false,
	})
	rOff, dOff := doJSONWithHeaders(t, http.MethodPost, env.httpSrv.URL+"/api/app/auto-login", "", map[string]string{
		"X-Forwarded-For": "103.108.141.77",
	}, map[string]any{
		"device_id":   "dev-auto-3",
		"device_name": "Tablet",
		"platform":    "android",
		"app_version": "2.2.5",
	})
	if rOff.StatusCode != http.StatusOK || dOff["allowed"] != false {
		t.Fatalf("expected allowed=false after disabling rule, got %d %v", rOff.StatusCode, dOff)
	}

	// 6. GeoIP status, settings persistence, and lookup endpoint work
	gStat, gData := doJSON(t, http.MethodGet, env.httpSrv.URL+"/api/admin/geo/status", adminToken, nil)
	if gStat.StatusCode != http.StatusOK || gData["settings"] == nil {
		t.Fatalf("expected geo status 200, got %d %v", gStat.StatusCode, gData)
	}
	gPut, gPutData := doJSON(t, http.MethodPut, env.httpSrv.URL+"/api/admin/geo/settings", adminToken, map[string]any{
		"country_url":         geoip.DefaultCountryURL,
		"asn_url":             geoip.DefaultASNURL,
		"auto_sync_enabled":   false,
		"sync_interval_hours": 24,
	})
	if gPut.StatusCode != http.StatusOK || gPutData["settings"].(map[string]any)["auto_sync_enabled"] != false {
		t.Fatalf("expected geo settings updated, got %d %v", gPut.StatusCode, gPutData)
	}
	gLook, _ := doJSON(t, http.MethodGet, env.httpSrv.URL+"/api/admin/geo/lookup?ip=1.1.1.1", adminToken, nil)
	if gLook.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 on geo lookup, got %d", gLook.StatusCode)
	}

	// 7. Crawler status & settings persistence endpoints work
	cStat, cData := doJSON(t, http.MethodGet, env.httpSrv.URL+"/api/admin/crawler/status", adminToken, nil)
	if cStat.StatusCode != http.StatusOK || cData["settings"] == nil {
		t.Fatalf("expected crawler status 200, got %d %v", cStat.StatusCode, cData)
	}
	cPut, cPutData := doJSON(t, http.MethodPut, env.httpSrv.URL+"/api/admin/crawler/settings", adminToken, map[string]any{
		"enabled":                true,
		"interval_hours":         12,
		"base_url":               "http://new.circleftp.net:5000",
		"output_filename":        "circleftp.db.gz",
		"enable_imdb_enrichment": true,
	})
	if cPut.StatusCode != http.StatusOK || int(cPutData["settings"].(map[string]any)["interval_hours"].(float64)) != 12 {
		t.Fatalf("expected crawler settings updated, got %d %v", cPut.StatusCode, cPutData)
	}
}

func TestAdminRenameDatabaseAndFTPEncryptedDownload(t *testing.T) {
	env := setupEnv(t)

	_, admData := doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/admin/login", "", map[string]string{
		"username": "admin",
		"password": "AdminSecret123!",
	})
	adminToken := admData["token"].(string)

	_, _ = doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/admin/users", adminToken, map[string]any{
		"username": "ftpuser",
		"password": "FtpUserPass99",
	})
	_, appData := doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/app/login", "", map[string]any{
		"username": "ftpuser",
		"password": "FtpUserPass99",
	})
	appToken := appData["token"].(string)

	// 1. Create a plugin referencing circleftp.db.gz
	pluginYAML := "id: bdix.circleftp\nname: Circle FTP\nversion: 2.0.0\nbase_url: http://new.circleftp.net:5000\ndatabase:\n  enabled: true\n  format: sqlite-gz\n  filename: circleftp.db\n  url: " + env.httpSrv.URL + "/api/app/db/circleftp.db.gz\n  checksum_url: " + env.httpSrv.URL + "/api/app/db/circleftp.db.gz.sha256\n"
	pResp, _ := doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/admin/plugins", adminToken, map[string]any{
		"yaml_content": pluginYAML,
		"is_enabled":   true,
	})
	if pResp.StatusCode != http.StatusCreated {
		t.Fatalf("create plugin failed: %d", pResp.StatusCode)
	}

	// 2. Upload FTP database (auto-detected as is_ftp=true) and a standard DB (is_ftp=false)
	ftpPayload := bytes.Repeat([]byte("FTP-SQLITE-GZ-PAYLOAD-0123456789"), 3000)
	var ftpBuf bytes.Buffer
	mw1 := multipart.NewWriter(&ftpBuf)
	fw1, _ := mw1.CreateFormFile("file", "circleftp.db.gz")
	_, _ = fw1.Write(ftpPayload)
	_ = mw1.Close()

	up1, _ := http.NewRequest(http.MethodPost, env.httpSrv.URL+"/api/admin/databases", &ftpBuf)
	up1.Header.Set("Content-Type", mw1.FormDataContentType())
	up1.Header.Set("Authorization", "Bearer "+adminToken)
	rUp1, err := http.DefaultClient.Do(up1)
	if err != nil || rUp1.StatusCode != http.StatusCreated {
		t.Fatalf("upload circleftp failed: err=%v resp=%v", err, rUp1)
	}
	var up1Body map[string]any
	_ = json.NewDecoder(rUp1.Body).Decode(&up1Body)
	_ = rUp1.Body.Close()
	db1DTO := up1Body["database"].(map[string]any)
	if db1DTO["is_ftp"] != true || db1DTO["encrypted"] != true {
		t.Fatalf("expected auto is_ftp=true for circleftp, got %v", db1DTO)
	}

	stdPayload := []byte("PLAIN-NON-FTP-DB-BYTES")
	var stdBuf bytes.Buffer
	mw2 := multipart.NewWriter(&stdBuf)
	fw2, _ := mw2.CreateFormFile("file", "moviebox.db.gz")
	_, _ = fw2.Write(stdPayload)
	_ = mw2.Close()
	up2, _ := http.NewRequest(http.MethodPost, env.httpSrv.URL+"/api/admin/databases", &stdBuf)
	up2.Header.Set("Content-Type", mw2.FormDataContentType())
	up2.Header.Set("Authorization", "Bearer "+adminToken)
	rUp2, err := http.DefaultClient.Do(up2)
	if err != nil || rUp2.StatusCode != http.StatusCreated {
		t.Fatalf("upload moviebox failed: err=%v resp=%v", err, rUp2)
	}
	_ = rUp2.Body.Close()

	// 3. Unencrypted download of ANY hosted DB MUST fail (400) because all DBs are sealed with FSVDB1
	rawFtpReq, _ := http.NewRequest(http.MethodGet, env.httpSrv.URL+"/api/app/db/circleftp.db.gz", nil)
	rawFtpReq.Header.Set("Authorization", "Bearer "+appToken)
	rawFtpResp, err := http.DefaultClient.Do(rawFtpReq)
	if err != nil {
		t.Fatalf("raw ftp req: %v", err)
	}
	_ = rawFtpResp.Body.Close()
	if rawFtpResp.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 when fetching DB without handshake, got %d", rawFtpResp.StatusCode)
	}

	rawStdReq, _ := http.NewRequest(http.MethodGet, env.httpSrv.URL+"/api/app/db/moviebox.db.gz", nil)
	rawStdReq.Header.Set("Authorization", "Bearer "+appToken)
	rawStdResp, err := http.DefaultClient.Do(rawStdReq)
	if err != nil {
		t.Fatalf("moviebox raw req: %v", err)
	}
	_ = rawStdResp.Body.Close()
	if rawStdResp.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for unencrypted moviebox download under always-sealed policy, got %d", rawStdResp.StatusCode)
	}

	// Check .sha256 for FTP DB strips original filename
	ftpShaReq, _ := http.NewRequest(http.MethodGet, env.httpSrv.URL+"/api/app/db/circleftp.db.gz.sha256", nil)
	ftpShaReq.Header.Set("Authorization", "Bearer "+appToken)
	ftpShaResp, _ := http.DefaultClient.Do(ftpShaReq)
	ftpShaBody, _ := io.ReadAll(ftpShaResp.Body)
	_ = ftpShaResp.Body.Close()
	if strings.Contains(string(ftpShaBody), "circleftp") {
		t.Fatalf("FTP checksum should not leak original filename, got %q", string(ftpShaBody))
	}

	// 4. Rename FTP DB from admin panel -> rewrites plugin YAML & keeps is_ftp=true
	renResp, renData := doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/admin/databases/circleftp.db.gz/rename", adminToken, map[string]any{
		"new_filename":      "catalog_stream.db.gz",
		"display_name":      "Primary Cinema Index",
		"update_references": true,
	})
	if renResp.StatusCode != http.StatusOK {
		t.Fatalf("rename db failed: %d %v", renResp.StatusCode, renData)
	}
	renDTO := renData["database"].(map[string]any)
	if renDTO["filename"] != "catalog_stream.db.gz" || renDTO["display_name"] != "Primary Cinema Index" || renDTO["is_ftp"] != true {
		t.Fatalf("unexpected renamed database DTO: %v", renDTO)
	}

	// Verify plugin YAML was updated cleanly
	_, plugList := doJSON(t, http.MethodGet, env.httpSrv.URL+"/api/admin/plugins", adminToken, nil)
	plist := plugList["plugins"].([]any)
	updatedYaml := plist[0].(map[string]any)["yaml_content"].(string)
	if !strings.Contains(updatedYaml, "/api/app/db/catalog_stream.db.gz") || !strings.Contains(updatedYaml, "filename: catalog_stream.db") {
		t.Fatalf("expected plugin YAML DB references to be rewritten, got:\n%s", updatedYaml)
	}

	// 5. Encrypted download of renamed FTP DB via handshake succeeds and unseals identically
	clientPriv, _ := ecdh.X25519().GenerateKey(rand.Reader)
	nonceBytes := make([]byte, 16)
	_, _ = rand.Read(nonceBytes)
	clientPubB64 := base64.StdEncoding.EncodeToString(clientPriv.PublicKey().Bytes())
	clientNonceB64 := base64.StdEncoding.EncodeToString(nonceBytes)

	encReq, _ := http.NewRequest(http.MethodGet, env.httpSrv.URL+"/api/app/db/catalog_stream.db.gz", nil)
	encReq.Header.Set("Authorization", "Bearer "+appToken)
	encReq.Header.Set("X-Fensy-Client-PubKey", clientPubB64)
	encReq.Header.Set("X-Fensy-Client-Nonce", clientNonceB64)
	encResp, err := http.DefaultClient.Do(encReq)
	if err != nil || encResp.StatusCode != http.StatusOK {
		t.Fatalf("encrypted FTP download failed: err=%v status=%v", err, encResp)
	}
	encBody, _ := io.ReadAll(encResp.Body)
	_ = encResp.Body.Close()
	if encResp.Header.Get("X-Fensy-DB-Encrypted") != vault.DBStreamMagic || !bytes.HasPrefix(encBody, []byte(vault.DBStreamMagic)) {
		t.Fatalf("expected FSVDB1 stream header, got header=%q", encResp.Header.Get("X-Fensy-DB-Encrypted"))
	}

	var plainOut bytes.Buffer
	if _, err := vault.StreamUnseal(bytes.NewReader(encBody), &plainOut, "ftp", appToken, clientPriv, clientNonceB64, ""); err != nil {
		t.Fatalf("StreamUnseal failed: %v", err)
	}
	if !bytes.Equal(plainOut.Bytes(), ftpPayload) {
		t.Fatalf("decrypted FTP DB mismatch: got %d bytes want %d", plainOut.Len(), len(ftpPayload))
	}
}

func TestPluginCategorySupport(t *testing.T) {
	env := setupEnv(t)
	_, admData := doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/admin/login", "", map[string]string{
		"username": "admin",
		"password": "AdminSecret123!",
	})
	adminToken := admData["token"].(string)

	// 1. Default omitted category -> MOVIE
	resp1, data1 := doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/admin/plugins", adminToken, map[string]any{
		"yaml_content": "id: bdix.circleftp\nname: Circle FTP\nversion: 2.0.0\nbase_url: http://new.circleftp.net:5000\n",
		"is_enabled":   true,
	})
	if resp1.StatusCode != http.StatusCreated {
		t.Fatalf("create movie plugin failed: %d %v", resp1.StatusCode, data1)
	}
	if p1 := data1["plugin"].(map[string]any); p1["category"] != "MOVIE" {
		t.Fatalf("expected default category MOVIE, got %v", p1["category"])
	}

	// 2. Explicit LIVETV category -> LIVETV
	resp2, data2 := doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/admin/plugins", adminToken, map[string]any{
		"yaml_content": "id: bdix.livetv\nname: BD Live TV\nversion: 1.0.0\ncategory: LIVETV\ntype: html-live\nbase_url: http://tv.bdiptv.net\n",
		"is_enabled":   true,
	})
	if resp2.StatusCode != http.StatusCreated {
		t.Fatalf("create livetv plugin failed: %d %v", resp2.StatusCode, data2)
	}
	if p2 := data2["plugin"].(map[string]any); p2["category"] != "LIVETV" {
		t.Fatalf("expected category LIVETV, got %v", p2["category"])
	}

	// 3. Invalid category rejected with 400
	respBad, _ := doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/admin/plugins", adminToken, map[string]any{
		"yaml_content": "id: bad.plug\nname: Bad\ncategory: GAMES\n",
	})
	if respBad.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for invalid category, got %d", respBad.StatusCode)
	}
}

func TestControlPlaneTelemetryAuditBulkAndSecurity(t *testing.T) {
	env := setupEnv(t)

	// 1. Login as admin -> records auth.login audit entry
	lResp, admData := doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/admin/login", "", map[string]string{
		"username": "admin",
		"password": "AdminSecret123!",
	})
	if lResp.StatusCode != http.StatusOK {
		t.Fatalf("admin login failed: %d", lResp.StatusCode)
	}
	adminToken := admData["token"].(string)

	// 2. Verify security headers & CSP on root HTML + gzip on static CSS
	rootReq, _ := http.NewRequest(http.MethodGet, env.httpSrv.URL+"/", nil)
	rootResp, err := http.DefaultClient.Do(rootReq)
	if err != nil {
		t.Fatalf("GET / failed: %v", err)
	}
	_ = rootResp.Body.Close()
	if csp := rootResp.Header.Get("Content-Security-Policy"); !strings.Contains(csp, "script-src 'self'") {
		t.Fatalf("expected strict CSP header, got %q", csp)
	}
	if rootResp.Header.Get("X-Frame-Options") != "DENY" || rootResp.Header.Get("X-Content-Type-Options") != "nosniff" {
		t.Fatalf("missing baseline security headers")
	}
	if rootResp.Header.Get("Cross-Origin-Opener-Policy") != "same-origin" {
		t.Fatalf("missing COOP header, got %q", rootResp.Header.Get("Cross-Origin-Opener-Policy"))
	}

	cssReq, _ := http.NewRequest(http.MethodGet, env.httpSrv.URL+"/style.css", nil)
	cssReq.Header.Set("Accept-Encoding", "gzip")
	cssResp, err := http.DefaultClient.Do(cssReq)
	if err != nil {
		t.Fatalf("GET /style.css failed: %v", err)
	}
	_ = cssResp.Body.Close()
	if cssResp.Header.Get("Content-Encoding") != "gzip" {
		t.Fatalf("expected gzip Content-Encoding on /style.css, got %q", cssResp.Header.Get("Content-Encoding"))
	}

	// 3. Cross-site Fetch Metadata CSRF check blocks mutating admin requests
	csrfReq, _ := http.NewRequest(http.MethodPost, env.httpSrv.URL+"/api/admin/broadcast", nil)
	csrfReq.Header.Set("Authorization", "Bearer "+adminToken)
	csrfReq.Header.Set("Sec-Fetch-Site", "cross-site")
	csrfResp, err := http.DefaultClient.Do(csrfReq)
	if err != nil {
		t.Fatalf("CSRF req failed: %v", err)
	}
	_ = csrfResp.Body.Close()
	if csrfResp.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 for cross-site admin POST, got %d", csrfResp.StatusCode)
	}

	// 4. Stats includes real telemetry history and system health
	sResp, sData := doJSON(t, http.MethodGet, env.httpSrv.URL+"/api/admin/stats", adminToken, nil)
	if sResp.StatusCode != http.StatusOK {
		t.Fatalf("stats failed: %d", sResp.StatusCode)
	}
	history, ok := sData["history"].([]any)
	if !ok || len(history) == 0 {
		t.Fatalf("expected non-empty telemetry history, got %v", sData["history"])
	}
	sysMap, ok := sData["system"].(map[string]any)
	if !ok || sysMap["go_version"] == "" || sysMap["vault_fingerprint"] == "" {
		t.Fatalf("expected populated system health, got %v", sData["system"])
	}

	// 5. Create two users, login user 1 to generate a session, inspect sessions
	_, u1Data := doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/admin/users", adminToken, map[string]any{
		"username": "bulk_one",
		"password": "Password123!",
	})
	_, u2Data := doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/admin/users", adminToken, map[string]any{
		"username": "bulk_two",
		"password": "Password123!",
	})
	u1ID := int64(u1Data["user"].(map[string]any)["id"].(float64))
	u2ID := int64(u2Data["user"].(map[string]any)["id"].(float64))

	_, _ = doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/app/login", "", map[string]any{
		"username":    "bulk_one",
		"password":    "Password123!",
		"device_name": "Pixel Test",
		"platform":    "android",
	})
	sessResp, sessData := doJSON(t, http.MethodGet, fmt.Sprintf("%s/api/admin/users/%d/sessions", env.httpSrv.URL, u1ID), adminToken, nil)
	if sessResp.StatusCode != http.StatusOK {
		t.Fatalf("user sessions failed: %d %v", sessResp.StatusCode, sessData)
	}
	if list := sessData["sessions"].([]any); len(list) != 1 {
		t.Fatalf("expected 1 session for bulk_one, got %d", len(list))
	}

	// 6. Bulk disable then delete users
	bDisResp, bDisData := doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/admin/users/bulk", adminToken, map[string]any{
		"ids":    []int64{u1ID, u2ID},
		"action": "disable",
	})
	if bDisResp.StatusCode != http.StatusOK || int(bDisData["affected"].(float64)) != 2 {
		t.Fatalf("bulk disable failed: %d %v", bDisResp.StatusCode, bDisData)
	}
	bDelResp, bDelData := doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/admin/users/bulk", adminToken, map[string]any{
		"ids":    []int64{u1ID, u2ID},
		"action": "delete",
	})
	if bDelResp.StatusCode != http.StatusOK || int(bDelData["affected"].(float64)) != 2 {
		t.Fatalf("bulk delete failed: %d %v", bDelResp.StatusCode, bDelData)
	}

	// 7. Broadcast sync endpoint succeeds
	bcResp, bcData := doJSON(t, http.MethodPost, env.httpSrv.URL+"/api/admin/broadcast", adminToken, nil)
	if bcResp.StatusCode != http.StatusOK || bcData["ok"] != true {
		t.Fatalf("broadcast failed: %d %v", bcResp.StatusCode, bcData)
	}

	// 8. Audit log recorded actions and filters cleanly
	aResp, aData := doJSON(t, http.MethodGet, env.httpSrv.URL+"/api/admin/audit?action=user.bulk", adminToken, nil)
	if aResp.StatusCode != http.StatusOK {
		t.Fatalf("audit list failed: %d %v", aResp.StatusCode, aData)
	}
	logs := aData["logs"].([]any)
	if len(logs) < 2 {
		t.Fatalf("expected at least 2 user.bulk audit entries, got %d", len(logs))
	}

	// 9. SSE /api/admin/events must NOT be gzip-encoded
	sseReq, _ := http.NewRequest(http.MethodGet, env.httpSrv.URL+"/api/admin/events", nil)
	sseReq.Header.Set("Authorization", "Bearer "+adminToken)
	sseReq.Header.Set("Accept-Encoding", "gzip")
	sseClient := &http.Client{Timeout: 2 * time.Second}
	sseResp, sseErr := sseClient.Do(sseReq)
	if sseResp != nil {
		defer sseResp.Body.Close()
		if sseResp.Header.Get("Content-Encoding") == "gzip" {
			t.Fatalf("SSE /api/admin/events must not be gzip-encoded")
		}
		if !strings.HasPrefix(sseResp.Header.Get("Content-Type"), "text/event-stream") {
			t.Fatalf("expected text/event-stream, got %q", sseResp.Header.Get("Content-Type"))
		}
	} else if sseErr != nil {
		t.Fatalf("SSE request failed: %v", sseErr)
	}
}
