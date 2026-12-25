package main

import (
	"context"
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	"fensy-backend/internal/api"
	"fensy-backend/internal/crawler"
	"fensy-backend/internal/geoip"
	"fensy-backend/internal/presence"
	"fensy-backend/internal/quicserver"
	"fensy-backend/internal/store"
	"fensy-backend/internal/vault"
)

func envOr(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}

func main() {
	httpAddr := envOr("FENSY_HTTP_ADDR", ":8090")
	quicAddr := envOr("FENSY_QUIC_ADDR", ":4244")
	quicPublicAddr := envOr("FENSY_QUIC_PUBLIC_ADDR", "192.3.180.227:4244")
	publicBaseURL := envOr("FENSY_PUBLIC_BASE_URL", "http://192.3.180.227:8090")
	dataDir := envOr("FENSY_DATA_DIR", "./data")
	adminUser := envOr("FENSY_ADMIN_USER", "admin")
	adminPass := os.Getenv("FENSY_ADMIN_PASS")
	alpn := envOr("FENSY_QUIC_ALPN", quicserver.DefaultALPN)

	dbPath := filepath.Join(dataDir, "fensy.db")
	st, err := store.Open(dbPath)
	if err != nil {
		log.Fatalf("open database %s: %v", dbPath, err)
	}
	defer st.Close()

	if adminPass != "" {
		created, err := st.EnsureDefaultAdmin(adminUser, adminPass)
		if err != nil {
			log.Fatalf("seed default admin: %v", err)
		}
		if created {
			log.Printf("Seeded initial admin user %q", adminUser)
		}
	}

	hub := presence.NewHub()

	geoSettings := geoip.DefaultSettings()
	if rec, gErr := st.GetAppConfig(api.GeoSettingsKey); gErr == nil && rec.Content != "" {
		var saved geoip.Settings
		if jErr := json.Unmarshal([]byte(rec.Content), &saved); jErr == nil {
			geoSettings = geoip.NormalizeSettings(saved)
		}
	}
	geoSvc := geoip.NewService(dataDir, geoSettings)
	defer geoSvc.Close()

	crawlerSettings := crawler.DefaultSettings()
	if rec, cErr := st.GetAppConfig(api.CrawlerSettingsKey); cErr == nil && rec.Content != "" {
		var saved crawler.Settings
		if jErr := json.Unmarshal([]byte(rec.Content), &saved); jErr == nil {
			crawlerSettings = crawler.NormalizeSettings(saved)
		}
	}
	crawlerSvc := crawler.NewService(
		filepath.Join(dataDir, "db"),
		crawlerSettings,
		func() string {
			rec, _ := st.GetAppConfig("mihomo_config")
			return rec.Content
		},
		func(_ string) {
			hub.BroadcastEvent("config_updated", "plugins")
		},
	)

	certPath := filepath.Join(dataDir, "quic-cert.pem")
	keyPath := filepath.Join(dataDir, "quic-key.pem")
	tlsConf, err := quicserver.LoadOrCreateTLSConfig(certPath, keyPath, alpn)
	if err != nil {
		log.Fatalf("init QUIC TLS config: %v", err)
	}

	configVault, err := vault.LoadOrCreate(dataDir)
	if err != nil {
		log.Fatalf("init sealed vault: %v", err)
	}
	log.Printf("[Vault] Ed25519 public key: %s (fp=%s)", configVault.PublicKeyBase64(), configVault.Fingerprint())

	qSrv := quicserver.New(st, hub, tlsConf)
	boundQuicAddr, err := qSrv.Listen(quicAddr)
	if err != nil {
		log.Fatalf("start QUIC listener: %v", err)
	}
	defer qSrv.Close()

	httpHandler, err := api.NewServer(api.Config{
		Store:          st,
		Hub:            hub,
		Geo:            geoSvc,
		Crawler:        crawlerSvc,
		Vault:          configVault,
		QuicPublicAddr: quicPublicAddr,
		DataDir:        dataDir,
		PublicBaseURL:  publicBaseURL,
		CookieSecure:   false,
	})
	if err != nil {
		log.Fatalf("init HTTP server: %v", err)
	}

	httpSrv := &http.Server{
		Addr:              httpAddr,
		Handler:           httpHandler,
		ReadHeaderTimeout: 10 * time.Second,
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	geoSvc.StartAutoSync(ctx)
	crawlerSvc.Start(ctx)
	hub.StartSampler(ctx)

	go func() {
		log.Printf("[HTTP] Admin Console & API listening on %s", httpAddr)
		if err := httpSrv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			log.Fatalf("HTTP server error: %v", err)
		}
	}()

	go func() {
		log.Printf("[QUIC] Live presence listener serving %s (ALPN=%s)", boundQuicAddr.String(), alpn)
		if err := qSrv.Serve(ctx); err != nil {
			log.Printf("QUIC serve ended: %v", err)
		}
	}()

	<-ctx.Done()
	log.Println("Shutting down fensy-backend...")
	shutCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_ = httpSrv.Shutdown(shutCtx)
	_ = qSrv.Close()
}
