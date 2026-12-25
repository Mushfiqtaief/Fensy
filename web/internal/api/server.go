package api

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"

	"fensy-backend/internal/adminui"
	"fensy-backend/internal/crawler"
	"fensy-backend/internal/geoip"
	"fensy-backend/internal/presence"
	"fensy-backend/internal/store"
	"fensy-backend/internal/vault"
)

const (
	adminCookieName = "fensy_admin_session"
	adminSessionTTL = 24 * time.Hour
	appSessionTTL   = 30 * 24 * time.Hour
)

type Config struct {
	Store          *store.Store
	Hub            *presence.Hub
	Geo            *geoip.Service
	Crawler        *crawler.Service
	Vault          *vault.Vault
	QuicPublicAddr string
	DataDir        string
	PublicBaseURL  string
	CookieSecure   bool
}

type Server struct {
	store          *store.Store
	hub            *presence.Hub
	geo            *geoip.Service
	crawler        *crawler.Service
	vault          *vault.Vault
	quicPublicAddr string
	dataDir        string
	publicBaseURL  string
	cookieSecure   bool
	startedAt      time.Time
	limiter        *ipRateLimiter
	mux            *http.ServeMux
	staticHandler  http.Handler
}

type SystemHealth struct {
	UptimeSec        int64  `json:"uptime_sec"`
	MemAllocBytes    uint64 `json:"mem_alloc_bytes"`
	Goroutines       int    `json:"goroutines"`
	DBSizeBytes      int64  `json:"db_size_bytes"`
	GoVersion        string `json:"go_version"`
	QuicAddr         string `json:"quic_addr"`
	VaultFingerprint string `json:"vault_fingerprint"`
	LedgerHeight     int64  `json:"ledger_height"`
	GeoIPReady       bool   `json:"geoip_ready"`
	PluginsTotal     int    `json:"plugins_total"`
	PluginsEnabled   int    `json:"plugins_enabled"`
	HostedDBCount    int    `json:"hosted_db_count"`
}

type AdminStatsResponse struct {
	LiveUsers       int                       `json:"live_users"`
	LiveConnections int                       `json:"live_connections"`
	LiveUserIDs     map[int64]int             `json:"live_user_ids"`
	Sessions        []presence.LiveSessionDTO `json:"sessions"`
	History         []presence.TelemetryPoint `json:"history"`
	System          SystemHealth              `json:"system"`
	TotalUsers      int                       `json:"total_users"`
	ActiveUsers     int                       `json:"active_users"`
	DisabledUsers   int                       `json:"disabled_users"`
	Active24h       int                       `json:"active_24h"`
	UpdatedAt       time.Time                 `json:"updated_at"`
}

type UserWithPresence struct {
	store.User
	IsOnline          bool `json:"is_online"`
	OnlineConnections int  `json:"online_connections"`
}

func NewServer(cfg Config) (*Server, error) {
	subFS, err := fs.Sub(adminui.StaticFiles, "static")
	if err != nil {
		return nil, err
	}

	v := cfg.Vault
	if v == nil {
		var vErr error
		v, vErr = vault.LoadOrCreate(cfg.DataDir)
		if vErr != nil {
			return nil, fmt.Errorf("init vault: %w", vErr)
		}
	}

	s := &Server{
		store:          cfg.Store,
		hub:            cfg.Hub,
		geo:            cfg.Geo,
		crawler:        cfg.Crawler,
		vault:          v,
		quicPublicAddr: cfg.QuicPublicAddr,
		dataDir:        cfg.DataDir,
		publicBaseURL:  strings.TrimRight(cfg.PublicBaseURL, "/"),
		cookieSecure:   cfg.CookieSecure,
		startedAt:      time.Now().UTC(),
		limiter:        newIPRateLimiter(15, 5*time.Minute),
		mux:            http.NewServeMux(),
		staticHandler:  http.FileServer(http.FS(subFS)),
	}
	if s.dataDir != "" {
		_ = os.MkdirAll(filepath.Join(s.dataDir, "db"), 0o755)
	}
	s.routes(subFS)
	return s, nil
}

func (s *Server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("X-Frame-Options", "DENY")
	w.Header().Set("Referrer-Policy", "strict-origin-when-cross-origin")
	w.Header().Set("Permissions-Policy", "camera=(), geolocation=(), microphone=()")
	w.Header().Set("Cross-Origin-Opener-Policy", "same-origin")
	w.Header().Set("Cross-Origin-Resource-Policy", "same-origin")
	w.Header().Set("Content-Security-Policy", "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'; font-src 'self'; object-src 'none'; base-uri 'none'; frame-ancestors 'none'; form-action 'self'")
	w.Header().Add("Vary", "Accept-Encoding")
	w.Header().Add("Vary", "Sec-Fetch-Site")

	if strings.HasPrefix(r.URL.Path, "/api/admin/") {
		switch r.Method {
		case http.MethodPost, http.MethodPut, http.MethodPatch, http.MethodDelete:
			if strings.EqualFold(r.Header.Get("Sec-Fetch-Site"), "cross-site") {
				writeError(w, http.StatusForbidden, "cross-site request blocked")
				return
			}
		}
	}

	s.serveWithGzip(w, r, s.mux)
}

func (s *Server) isSecureRequest(r *http.Request) bool {
	return s.cookieSecure || r.TLS != nil || strings.EqualFold(r.Header.Get("X-Forwarded-Proto"), "https")
}

func (s *Server) audit(r *http.Request, actor, action, target, detail string) {
	if s.store == nil {
		return
	}
	_ = s.store.RecordAudit(actor, action, target, detail, clientIP(r))
}

func (s *Server) routes(staticFS fs.FS) {
	s.mux.HandleFunc("GET /health", s.handleHealth)

	// App authentication & read-only sync endpoints (JSON only — no web login UI or public signup)
	s.mux.HandleFunc("POST /api/app/login", s.handleAppLogin)
	s.mux.HandleFunc("POST /api/app/auto-login", s.handleAppAutoLogin)
	s.mux.HandleFunc("GET /api/app/me", s.handleAppMe)
	s.mux.HandleFunc("POST /api/app/logout", s.handleAppLogout)
	s.mux.HandleFunc("GET /api/app/plugins", s.requireAppOrAdmin(s.handleAppPlugins))
	s.mux.HandleFunc("GET /api/app/mihomo", s.requireAppOrAdmin(s.handleAppMihomo))
	s.mux.HandleFunc("GET /api/app/bundle", s.requireAppOrAdmin(s.handleAppBundle))
	s.mux.HandleFunc("GET /api/app/db/{filename}", s.requireAppOrAdmin(s.handleAppDownloadDatabase))

	// Admin authentication endpoints
	s.mux.HandleFunc("POST /api/admin/login", s.handleAdminLogin)
	s.mux.HandleFunc("POST /api/admin/logout", s.handleAdminLogout)
	s.mux.HandleFunc("GET /api/admin/me", s.requireAdmin(s.handleAdminMe))
	s.mux.HandleFunc("POST /api/admin/password", s.requireAdmin(s.handleAdminPassword))

	// Admin dashboard & live presence telemetry
	s.mux.HandleFunc("GET /api/admin/stats", s.requireAdmin(s.handleAdminStats))
	s.mux.HandleFunc("GET /api/admin/events", s.requireAdmin(s.handleAdminEvents))
	s.mux.HandleFunc("GET /api/admin/audit", s.requireAdmin(s.handleAdminAudit))
	s.mux.HandleFunc("POST /api/admin/broadcast", s.requireAdmin(s.handleAdminBroadcast))
	s.mux.HandleFunc("POST /api/admin/live/{conn_id}/kick", s.requireAdmin(s.handleKickLiveConn))

	// Admin-only user management
	s.mux.HandleFunc("GET /api/admin/users", s.requireAdmin(s.handleListUsers))
	s.mux.HandleFunc("POST /api/admin/users", s.requireAdmin(s.handleCreateUser))
	s.mux.HandleFunc("POST /api/admin/users/bulk", s.requireAdmin(s.handleBulkUsers))
	s.mux.HandleFunc("GET /api/admin/users/{id}/sessions", s.requireAdmin(s.handleListUserSessions))
	s.mux.HandleFunc("PATCH /api/admin/users/{id}", s.requireAdmin(s.handleUpdateUser))
	s.mux.HandleFunc("POST /api/admin/users/{id}/revoke", s.requireAdmin(s.handleRevokeUser))
	s.mux.HandleFunc("DELETE /api/admin/users/{id}", s.requireAdmin(s.handleDeleteUser))

	// Admin-only access rules & GeoIP/ASN offline DB sync
	s.mux.HandleFunc("GET /api/admin/access-rules", s.requireAdmin(s.handleAdminListAccessRules))
	s.mux.HandleFunc("POST /api/admin/access-rules", s.requireAdmin(s.handleAdminCreateAccessRule))
	s.mux.HandleFunc("PATCH /api/admin/access-rules/{id}", s.requireAdmin(s.handleAdminUpdateAccessRule))
	s.mux.HandleFunc("DELETE /api/admin/access-rules/{id}", s.requireAdmin(s.handleAdminDeleteAccessRule))

	s.mux.HandleFunc("GET /api/admin/geo/status", s.requireAdmin(s.handleAdminGeoStatus))
	s.mux.HandleFunc("PUT /api/admin/geo/settings", s.requireAdmin(s.handleAdminGeoSettings))
	s.mux.HandleFunc("POST /api/admin/geo/sync", s.requireAdmin(s.handleAdminGeoSync))
	s.mux.HandleFunc("GET /api/admin/geo/lookup", s.requireAdmin(s.handleAdminGeoLookup))

	// Admin-only plugins, Mihomo config, and VPS-hosted databases
	s.mux.HandleFunc("GET /api/admin/plugins", s.requireAdmin(s.handleAdminListPlugins))
	s.mux.HandleFunc("POST /api/admin/plugins", s.requireAdmin(s.handleAdminCreatePlugin))
	s.mux.HandleFunc("PUT /api/admin/plugins/{id}", s.requireAdmin(s.handleAdminUpdatePlugin))
	s.mux.HandleFunc("DELETE /api/admin/plugins/{id}", s.requireAdmin(s.handleAdminDeletePlugin))

	s.mux.HandleFunc("GET /api/admin/mihomo", s.requireAdmin(s.handleAdminGetMihomo))
	s.mux.HandleFunc("PUT /api/admin/mihomo", s.requireAdmin(s.handleAdminPutMihomo))
	s.mux.HandleFunc("GET /api/admin/vault/status", s.requireAdmin(s.handleAdminVaultStatus))

	s.mux.HandleFunc("GET /api/admin/databases", s.requireAdmin(s.handleAdminListDatabases))
	s.mux.HandleFunc("POST /api/admin/databases", s.requireAdmin(s.handleAdminUploadDatabase))
	s.mux.HandleFunc("PATCH /api/admin/databases/{filename}", s.requireAdmin(s.handleAdminUpdateDatabase))
	s.mux.HandleFunc("POST /api/admin/databases/{filename}/rename", s.requireAdmin(s.handleAdminRenameDatabase))
	s.mux.HandleFunc("DELETE /api/admin/databases/{filename}", s.requireAdmin(s.handleAdminDeleteDatabase))

	s.mux.HandleFunc("GET /api/admin/crawler/status", s.requireAdmin(s.handleAdminCrawlerStatus))
	s.mux.HandleFunc("PUT /api/admin/crawler/settings", s.requireAdmin(s.handleAdminCrawlerSettings))
	s.mux.HandleFunc("POST /api/admin/crawler/run", s.requireAdmin(s.handleAdminCrawlerRun))

	// Unknown /api/* routes return JSON 404 (prevents fallback to HTML and blocks any /register attempts).
	s.mux.HandleFunc("/api/", func(w http.ResponseWriter, r *http.Request) {
		writeError(w, http.StatusNotFound, "endpoint not found")
	})

	// Admin panel static assets & SPA root
	s.mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet && r.Method != http.MethodHead {
			writeError(w, http.StatusMethodNotAllowed, "method not allowed")
			return
		}
		clean := strings.TrimPrefix(r.URL.Path, "/")
		if clean == "" {
			clean = "index.html"
		}
		if f, err := staticFS.Open(clean); err == nil {
			_ = f.Close()
			switch {
			case clean == "index.html":
				w.Header().Set("Cache-Control", "no-cache, must-revalidate")
			case strings.HasSuffix(clean, ".woff2"):
				w.Header().Set("Content-Type", "font/woff2")
				w.Header().Set("Cache-Control", "public, max-age=31536000, immutable")
			case strings.HasSuffix(clean, ".svg"):
				w.Header().Set("Cache-Control", "public, max-age=31536000, immutable")
			case strings.HasSuffix(clean, ".css") || strings.HasSuffix(clean, ".js"):
				w.Header().Set("Cache-Control", "public, max-age=3600")
			}
			s.staticHandler.ServeHTTP(w, r)
			return
		}
		// Serve Admin Console index.html for client paths
		data, err := fs.ReadFile(staticFS, "index.html")
		if err != nil {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.Header().Set("Cache-Control", "no-cache, must-revalidate")
		_, _ = w.Write(data)
	})
}

func (s *Server) handleHealth(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{
		"status":  "ok",
		"service": "fensy-backend",
	})
}

func (s *Server) handleAdminLogin(w http.ResponseWriter, r *http.Request) {
	ip := clientIP(r)
	if !s.limiter.allow("admin:" + ip) {
		writeError(w, http.StatusTooManyRequests, "too many login attempts, please wait a few minutes")
		return
	}

	var req struct {
		Username string `json:"username"`
		Password string `json:"password"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid JSON payload")
		return
	}
	adm, err := s.store.AuthenticateAdmin(req.Username, req.Password)
	if err != nil {
		writeError(w, http.StatusUnauthorized, "invalid admin credentials")
		return
	}

	token, exp, err := s.store.CreateAdminSession(adm.ID, adminSessionTTL)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to create session")
		return
	}

	http.SetCookie(w, &http.Cookie{
		Name:     adminCookieName,
		Value:    token,
		Path:     "/",
		Expires:  exp,
		HttpOnly: true,
		SameSite: http.SameSiteLaxMode,
		Secure:   s.isSecureRequest(r),
	})
	s.audit(r, adm.Username, "auth.login", adm.Username, "Signed in to Control Plane")
	writeJSON(w, http.StatusOK, map[string]any{
		"admin":      adm,
		"token":      token,
		"expires_at": exp,
	})
}

func (s *Server) handleAdminLogout(w http.ResponseWriter, r *http.Request) {
	actor := "admin"
	if tok := extractAdminToken(r); tok != "" {
		if adm, err := s.store.ValidateAdminSession(tok); err == nil {
			actor = adm.Username
		}
		_ = s.store.DeleteAdminSession(tok)
	}
	if s.isSecureRequest(r) {
		w.Header().Set("Clear-Site-Data", `"cookies", "storage"`)
	}
	http.SetCookie(w, &http.Cookie{
		Name:     adminCookieName,
		Value:    "",
		Path:     "/",
		MaxAge:   -1,
		HttpOnly: true,
		SameSite: http.SameSiteLaxMode,
		Secure:   s.isSecureRequest(r),
	})
	s.audit(r, actor, "auth.logout", actor, "Signed out of Control Plane")
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleAdminMe(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	writeJSON(w, http.StatusOK, map[string]any{"admin": adm})
}

func (s *Server) handleAdminPassword(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	var req struct {
		CurrentPassword string `json:"current_password"`
		NewPassword     string `json:"new_password"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid JSON payload")
		return
	}
	if err := s.store.UpdateAdminPassword(adm.ID, req.CurrentPassword, req.NewPassword); err != nil {
		if errors.Is(err, store.ErrInvalidCredentials) {
			writeError(w, http.StatusUnauthorized, "current password is incorrect")
			return
		}
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	s.audit(r, adm.Username, "auth.password", adm.Username, "Changed admin password")
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) buildSystemHealth() SystemHealth {
	var ms runtime.MemStats
	runtime.ReadMemStats(&ms)

	var dbSize int64
	if s.dataDir != "" {
		if info, err := os.Stat(filepath.Join(s.dataDir, "fensy.db")); err == nil {
			dbSize = info.Size()
		}
	}

	vaultFP := ""
	if s.vault != nil {
		vaultFP = s.vault.Fingerprint()
	}

	var ledgerHeight int64
	if ledger, err := s.store.LatestConfigLedger(); err == nil {
		ledgerHeight = ledger.Height
	}

	geoReady := false
	if s.geo != nil {
		gst := s.geo.Status()
		geoReady = gst.Country.Loaded || gst.ASN.Loaded
	}

	pluginsTotal, pluginsEnabled, _ := s.store.CountPlugins()

	hostedDBCount := 0
	if entries, err := os.ReadDir(s.dbDir()); err == nil {
		for _, e := range entries {
			if !e.IsDir() && uploadDBRegex.MatchString(e.Name()) {
				hostedDBCount++
			}
		}
	}

	uptime := int64(time.Since(s.startedAt).Seconds())
	if uptime < 0 {
		uptime = 0
	}

	return SystemHealth{
		UptimeSec:        uptime,
		MemAllocBytes:    ms.Alloc,
		Goroutines:       runtime.NumGoroutine(),
		DBSizeBytes:      dbSize,
		GoVersion:        runtime.Version(),
		QuicAddr:         s.quicPublicAddr,
		VaultFingerprint: vaultFP,
		LedgerHeight:     ledgerHeight,
		GeoIPReady:       geoReady,
		PluginsTotal:     pluginsTotal,
		PluginsEnabled:   pluginsEnabled,
		HostedDBCount:    hostedDBCount,
	}
}

func (s *Server) buildStatsPayload(snap presence.StatsSnapshot) AdminStatsResponse {
	dbStats, _ := s.store.CountUsersStats()
	history := snap.History
	if history == nil {
		history = make([]presence.TelemetryPoint, 0)
	}
	return AdminStatsResponse{
		LiveUsers:       snap.LiveUsers,
		LiveConnections: snap.LiveConnections,
		LiveUserIDs:     snap.LiveUserIDs,
		Sessions:        snap.Sessions,
		History:         history,
		System:          s.buildSystemHealth(),
		TotalUsers:      dbStats.TotalUsers,
		ActiveUsers:     dbStats.ActiveUsers,
		DisabledUsers:   dbStats.DisabledUsers,
		Active24h:       dbStats.Active24h,
		UpdatedAt:       snap.UpdatedAt,
	}
}

func (s *Server) handleAdminAudit(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	action := r.URL.Query().Get("action")
	search := r.URL.Query().Get("search")
	limit := 100
	if raw := strings.TrimSpace(r.URL.Query().Get("limit")); raw != "" {
		if n, err := strconv.Atoi(raw); err == nil && n > 0 {
			limit = n
		}
	}
	logs, err := s.store.ListAuditLogs(action, search, limit)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to load audit logs")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"logs": logs})
}

func (s *Server) handleAdminBroadcast(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	notified := s.hub.BroadcastEvent("config_updated", "all")
	s.audit(r, adm.Username, "core.broadcast", "all", fmt.Sprintf("Pushed sync event to %d live clients", notified))
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "notified": notified})
}

func (s *Server) handleListUserSessions(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	id, err := parseIDParam(r, "id")
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid user id")
		return
	}
	user, err := s.store.GetUser(id)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeError(w, http.StatusNotFound, "user not found")
			return
		}
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	sessions, err := s.store.ListUserSessions(id, 50)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to load sessions")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"user":     user,
		"sessions": sessions,
	})
}

func (s *Server) handleBulkUsers(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	var req struct {
		IDs    []int64 `json:"ids"`
		Action string  `json:"action"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid JSON payload")
		return
	}
	if len(req.IDs) == 0 {
		writeError(w, http.StatusBadRequest, "no user ids provided")
		return
	}
	action := strings.ToLower(strings.TrimSpace(req.Action))
	affected := 0
	for _, id := range req.IDs {
		switch action {
		case "enable":
			tr := true
			if _, err := s.store.UpdateUser(id, store.UpdateUserInput{IsActive: &tr}); err == nil {
				affected++
			}
		case "disable":
			fa := false
			if _, err := s.store.UpdateUser(id, store.UpdateUserInput{IsActive: &fa}); err == nil {
				s.hub.KickUser(id, "account disabled by administrator")
				affected++
			}
		case "revoke":
			if err := s.store.RevokeAllUserSessions(id); err == nil {
				s.hub.KickUser(id, "sessions revoked by administrator")
				affected++
			}
		case "delete":
			s.hub.KickUser(id, "account deleted by administrator")
			if err := s.store.DeleteUser(id); err == nil {
				affected++
			}
		default:
			writeError(w, http.StatusBadRequest, "action must be enable, disable, revoke, or delete")
			return
		}
	}
	s.hub.Notify()
	s.audit(r, adm.Username, "user.bulk", action, fmt.Sprintf("affected=%d requested=%d", affected, len(req.IDs)))
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "affected": affected})
}

func (s *Server) handleAdminStats(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	snap := s.hub.Snapshot()
	writeJSON(w, http.StatusOK, s.buildStatsPayload(snap))
}

func (s *Server) handleAdminEvents(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	flusher, ok := w.(http.Flusher)
	if !ok {
		writeError(w, http.StatusInternalServerError, "streaming unsupported")
		return
	}

	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("Connection", "keep-alive")
	w.Header().Set("X-Accel-Buffering", "no")

	sendSnap := func(snap presence.StatsSnapshot) error {
		payload := s.buildStatsPayload(snap)
		b, err := json.Marshal(payload)
		if err != nil {
			return err
		}
		if _, err := fmt.Fprintf(w, "event: stats\ndata: %s\n\n", b); err != nil {
			return err
		}
		flusher.Flush()
		return nil
	}

	if err := sendSnap(s.hub.Snapshot()); err != nil {
		return
	}

	ch, unsub := s.hub.Subscribe()
	defer unsub()

	keepalive := time.NewTicker(15 * time.Second)
	defer keepalive.Stop()

	for {
		select {
		case <-r.Context().Done():
			return
		case snap, open := <-ch:
			if !open {
				return
			}
			if err := sendSnap(snap); err != nil {
				return
			}
		case <-keepalive.C:
			if _, err := fmt.Fprint(w, ": keepalive\n\n"); err != nil {
				return
			}
			flusher.Flush()
		}
	}
}

func (s *Server) handleListUsers(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	search := r.URL.Query().Get("search")
	users, err := s.store.ListUsers(search)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to load users")
		return
	}
	snap := s.hub.Snapshot()
	out := make([]UserWithPresence, 0, len(users))
	for _, u := range users {
		conns := snap.LiveUserIDs[u.ID]
		out = append(out, UserWithPresence{
			User:              u,
			IsOnline:          conns > 0,
			OnlineConnections: conns,
		})
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"users":      out,
		"live_users": snap.LiveUsers,
	})
}

func (s *Server) handleCreateUser(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	var req struct {
		Username    string  `json:"username"`
		DisplayName string  `json:"display_name"`
		Password    string  `json:"password"`
		MaxDevices  int     `json:"max_devices"`
		Note        string  `json:"note"`
		ExpiresAt   *string `json:"expires_at"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid JSON payload")
		return
	}

	expPtr, err := parseOptionalExpiry(req.ExpiresAt)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}

	user, err := s.store.CreateUser(store.CreateUserInput{
		Username:    req.Username,
		DisplayName: req.DisplayName,
		Password:    req.Password,
		MaxDevices:  req.MaxDevices,
		Note:        req.Note,
		ExpiresAt:   expPtr,
	})
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, store.ErrUserExists) {
			status = http.StatusConflict
		}
		writeError(w, status, err.Error())
		return
	}
	s.hub.Notify()
	s.audit(r, adm.Username, "user.create", user.Username, fmt.Sprintf("max_devices=%d", user.MaxDevices))
	writeJSON(w, http.StatusCreated, map[string]any{"user": user})
}

func (s *Server) handleUpdateUser(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	id, err := parseIDParam(r, "id")
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid user id")
		return
	}

	var req struct {
		DisplayName *string `json:"display_name"`
		Password    *string `json:"password"`
		IsActive    *bool   `json:"is_active"`
		MaxDevices  *int    `json:"max_devices"`
		Note        *string `json:"note"`
		ExpiresAt   *string `json:"expires_at"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid JSON payload")
		return
	}

	in := store.UpdateUserInput{
		DisplayName: req.DisplayName,
		Password:    req.Password,
		IsActive:    req.IsActive,
		MaxDevices:  req.MaxDevices,
		Note:        req.Note,
	}
	if req.ExpiresAt != nil {
		trimmed := strings.TrimSpace(*req.ExpiresAt)
		if trimmed == "" {
			in.ClearExpiresAt = true
		} else {
			t, pErr := parseOptionalExpiry(&trimmed)
			if pErr != nil {
				writeError(w, http.StatusBadRequest, pErr.Error())
				return
			}
			in.ExpiresAt = t
		}
	}

	updated, err := s.store.UpdateUser(id, in)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeError(w, http.StatusNotFound, "user not found")
			return
		}
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}

	if req.IsActive != nil && !*req.IsActive {
		s.hub.KickUser(id, "account disabled by administrator")
	}
	if req.Password != nil && *req.Password != "" {
		_ = s.store.RevokeAllUserSessions(id)
		s.hub.KickUser(id, "password changed by administrator")
	}
	s.hub.Notify()
	s.audit(r, adm.Username, "user.update", updated.Username, fmt.Sprintf("active=%v max_devices=%d", updated.IsActive, updated.MaxDevices))
	writeJSON(w, http.StatusOK, map[string]any{"user": updated})
}

func (s *Server) handleRevokeUser(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	id, err := parseIDParam(r, "id")
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid user id")
		return
	}
	if _, err := s.store.GetUser(id); err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeError(w, http.StatusNotFound, "user not found")
			return
		}
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	if err := s.store.RevokeAllUserSessions(id); err != nil {
		writeError(w, http.StatusInternalServerError, "failed to revoke sessions")
		return
	}
	kicked := s.hub.KickUser(id, "sessions revoked by administrator")
	s.hub.Notify()
	s.audit(r, adm.Username, "user.revoke", fmt.Sprintf("user#%d", id), fmt.Sprintf("kicked=%d", kicked))
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "kicked": kicked})
}

func (s *Server) handleDeleteUser(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	id, err := parseIDParam(r, "id")
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid user id")
		return
	}
	s.hub.KickUser(id, "account deleted by administrator")
	if err := s.store.DeleteUser(id); err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeError(w, http.StatusNotFound, "user not found")
			return
		}
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	s.hub.Notify()
	s.audit(r, adm.Username, "user.delete", fmt.Sprintf("user#%d", id), "Deleted user account")
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleKickLiveConn(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	connID := r.PathValue("conn_id")
	if connID == "" {
		writeError(w, http.StatusBadRequest, "missing conn_id")
		return
	}
	if !s.hub.KickConn(connID, "disconnected by administrator") {
		writeError(w, http.StatusNotFound, "live connection not found")
		return
	}
	s.audit(r, adm.Username, "session.kick", connID, "Disconnected live QUIC session")
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleAppLogin(w http.ResponseWriter, r *http.Request) {
	ip := clientIP(r)
	if !s.limiter.allow("app:" + ip) {
		writeError(w, http.StatusTooManyRequests, "too many login attempts, please wait a few minutes")
		return
	}

	var req struct {
		Username   string `json:"username"`
		Password   string `json:"password"`
		DeviceName string `json:"device_name"`
		DeviceID   string `json:"device_id"`
		Platform   string `json:"platform"`
		AppVersion string `json:"app_version"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid JSON payload")
		return
	}

	user, err := s.store.AuthenticateAppUser(req.Username, req.Password)
	if err != nil {
		switch {
		case errors.Is(err, store.ErrUserDisabled):
			writeError(w, http.StatusForbidden, "your account has been disabled by an administrator")
		case errors.Is(err, store.ErrUserExpired):
			writeError(w, http.StatusForbidden, "your account has expired")
		default:
			writeError(w, http.StatusUnauthorized, "invalid username or password")
		}
		return
	}

	token, _, exp, evictedIDs, err := s.store.CreateUserSession(
		user.ID,
		user.MaxDevices,
		req.DeviceName,
		req.DeviceID,
		req.Platform,
		req.AppVersion,
		ip,
		appSessionTTL,
	)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to create session")
		return
	}
	for _, eid := range evictedIDs {
		s.hub.KickSession(eid, "signed in on another device")
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"token":      token,
		"expires_at": exp,
		"quic_addr":  s.quicPublicAddr,
		"user": map[string]any{
			"id":           user.ID,
			"username":     user.Username,
			"display_name": user.DisplayName,
		},
	})
}

func (s *Server) handleAppMe(w http.ResponseWriter, r *http.Request) {
	tok := extractBearer(r)
	sess, user, err := s.store.ValidateUserSession(tok)
	if err != nil {
		if errors.Is(err, store.ErrUserDisabled) || errors.Is(err, store.ErrUserExpired) {
			writeError(w, http.StatusForbidden, err.Error())
			return
		}
		writeError(w, http.StatusUnauthorized, "session invalid or expired")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"session_id": sess.ID,
		"quic_addr":  s.quicPublicAddr,
		"user": map[string]any{
			"id":           user.ID,
			"username":     user.Username,
			"display_name": user.DisplayName,
		},
	})
}

func (s *Server) handleAppLogout(w http.ResponseWriter, r *http.Request) {
	tok := extractBearer(r)
	if tok != "" {
		sid, err := s.store.RevokeSessionByToken(tok)
		if err == nil && sid > 0 {
			s.hub.KickSession(sid, "signed out")
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) requireAdmin(next func(http.ResponseWriter, *http.Request, store.Admin)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		tok := extractAdminToken(r)
		adm, err := s.store.ValidateAdminSession(tok)
		if err != nil {
			writeError(w, http.StatusUnauthorized, "admin authentication required")
			return
		}
		next(w, r, adm)
	}
}

func (s *Server) requireAppOrAdmin(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if tok := extractBearer(r); tok != "" {
			if _, _, err := s.store.ValidateUserSession(tok); err == nil {
				next(w, r)
				return
			}
		}
		if admTok := extractAdminToken(r); admTok != "" {
			if _, err := s.store.ValidateAdminSession(admTok); err == nil {
				next(w, r)
				return
			}
		}
		writeError(w, http.StatusUnauthorized, "authentication required")
	}
}

func extractAdminToken(r *http.Request) string {
	if c, err := r.Cookie(adminCookieName); err == nil && c.Value != "" {
		return c.Value
	}
	return extractBearer(r)
}

func extractBearer(r *http.Request) string {
	auth := strings.TrimSpace(r.Header.Get("Authorization"))
	if len(auth) > 7 && strings.EqualFold(auth[:7], "Bearer ") {
		return strings.TrimSpace(auth[7:])
	}
	return ""
}

func parseIDParam(r *http.Request, name string) (int64, error) {
	return strconv.ParseInt(r.PathValue(name), 10, 64)
}

func parseOptionalExpiry(raw *string) (*time.Time, error) {
	if raw == nil {
		return nil, nil
	}
	v := strings.TrimSpace(*raw)
	if v == "" {
		return nil, nil
	}
	if t, err := time.Parse(time.RFC3339, v); err == nil {
		utc := t.UTC()
		return &utc, nil
	}
	if t, err := time.Parse("2006-01-02", v); err == nil {
		endOfDay := t.UTC().Add(24*time.Hour - time.Second)
		return &endOfDay, nil
	}
	return nil, errors.New("expires_at must be YYYY-MM-DD or RFC3339")
}

func decodeJSON(r *http.Request, dst any) error {
	defer r.Body.Close()
	dec := json.NewDecoder(http.MaxBytesReader(nil, r.Body, 1<<20))
	return dec.Decode(dst)
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}

func writeError(w http.ResponseWriter, status int, msg string) {
	writeJSON(w, status, map[string]any{"error": msg})
}

func clientIP(r *http.Request) string {
	if xff := r.Header.Get("X-Forwarded-For"); xff != "" {
		parts := strings.Split(xff, ",")
		if len(parts) > 0 && strings.TrimSpace(parts[0]) != "" {
			return strings.TrimSpace(parts[0])
		}
	}
	if xri := strings.TrimSpace(r.Header.Get("X-Real-IP")); xri != "" {
		return xri
	}
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err == nil {
		return host
	}
	return r.RemoteAddr
}

type ipRateLimiter struct {
	mu     sync.Mutex
	max    int
	window time.Duration
	hits   map[string][]time.Time
}

func newIPRateLimiter(max int, window time.Duration) *ipRateLimiter {
	return &ipRateLimiter{
		max:    max,
		window: window,
		hits:   make(map[string][]time.Time),
	}
}

func (l *ipRateLimiter) allow(key string) bool {
	now := time.Now().UTC()
	cutoff := now.Add(-l.window)

	l.mu.Lock()
	defer l.mu.Unlock()

	arr := l.hits[key]
	kept := arr[:0]
	for _, ts := range arr {
		if ts.After(cutoff) {
			kept = append(kept, ts)
		}
	}
	if len(kept) >= l.max {
		l.hits[key] = kept
		return false
	}
	l.hits[key] = append(kept, now)
	return true
}
