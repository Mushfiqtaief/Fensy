package crawler

import (
	"compress/gzip"
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/net/proxy"
	"gopkg.in/yaml.v3"
	_ "modernc.org/sqlite"
)

const (
	DefaultBaseURL        = "http://new.circleftp.net:5000"
	DefaultOutputFilename = "circleftp.db.gz"
	DefaultIntervalHours  = 6
	pageSize              = 100
	pageWorkers           = 6
	categoryWorkers       = 4
	pageRetries           = 3
	maxLogLines           = 60
)

var defaultBDIXSocksFallbacks = []string{
	"socks5://103.186.238.118:11911",
	"socks5://103.244.49.181:11911",
}

var blockedCategoryKeywords = map[string]struct{}{
	"software": {}, "softwares": {}, "game": {}, "games": {}, "pc games": {}, "pc game": {},
	"console games": {}, "linux games": {}, "game mods": {},
	"apk": {}, "android apps": {}, "android games": {}, "app": {}, "apps": {}, "application": {}, "applications": {},
	"mobile apps": {}, "iphone apps": {},
	"pdf": {}, "book": {}, "books": {}, "ebook": {}, "ebooks": {}, "magazine": {}, "magazines": {},
	"comic": {}, "comics": {}, "tutorial": {}, "tutorials": {}, "operating system": {}, "os": {}, "windows os": {},
	"tools": {}, "utilities": {}, "audiobook": {}, "audiobooks": {}, "firmware": {},
}

var blockedCategoryIDs = map[string]struct{}{
	"11": {}, "12": {}, "13": {}, "14": {}, "36": {},
}

var blockedExtensions = []string{
	".apk", ".exe", ".pdf", ".iso", ".zip", ".rar", ".7z", ".dmg", ".pkg",
	".epub", ".mobi", ".msi", ".bin", ".tar", ".gz", ".cbr", ".cbz",
}

var (
	blockedCategoryWordRes []*regexp.Regexp
	blockedTitleKeywordRe  = regexp.MustCompile(`(?i)\b(apk|apks|pc software|software|portable|repack|repacks|multiboot|keymaker|keygen|crack|cracked|activator|driver|drivers|setup|installer|toolkit|pc game|pc games|android app|android apps|android game|android games|windows os|windows 7|windows 8|windows 10|windows 11|macos|pcmover|pctrans|after effects|premiere pro|photoshop|illustrator|modelsim|matlab|autocad|easeus|probook|notebook pc|iso)\b`)
	blockedPCTagRe         = regexp.MustCompile(`(?i)\(pc\)`)
)

func init() {
	for kw := range blockedCategoryKeywords {
		blockedCategoryWordRes = append(blockedCategoryWordRes, regexp.MustCompile(`(?i)\b`+regexp.QuoteMeta(kw)+`\b`))
	}
}

type Settings struct {
	Enabled              bool   `json:"enabled"`
	IntervalHours        int    `json:"interval_hours"`
	BaseURL              string `json:"base_url"`
	ProxyOverride        string `json:"proxy_override"`
	OutputFilename       string `json:"output_filename"`
	EnableIMDbEnrichment bool   `json:"enable_imdb_enrichment"`
	MaxPagesPerCategory  int    `json:"max_pages_per_category"`
}

func DefaultSettings() Settings {
	return Settings{
		Enabled:              true,
		IntervalHours:        DefaultIntervalHours,
		BaseURL:              DefaultBaseURL,
		ProxyOverride:        "",
		OutputFilename:       DefaultOutputFilename,
		EnableIMDbEnrichment: true,
		MaxPagesPerCategory:  0,
	}
}

func NormalizeSettings(s Settings) Settings {
	def := DefaultSettings()
	if s.IntervalHours <= 0 {
		s.IntervalHours = def.IntervalHours
	}
	if s.IntervalHours > 168 {
		s.IntervalHours = 168
	}
	base := strings.TrimRight(strings.TrimSpace(s.BaseURL), "/")
	if base == "" {
		base = def.BaseURL
	}
	s.BaseURL = base
	s.ProxyOverride = strings.TrimSpace(s.ProxyOverride)
	if strings.TrimSpace(s.OutputFilename) == "" {
		s.OutputFilename = def.OutputFilename
	} else {
		s.OutputFilename = filepath.Base(strings.TrimSpace(s.OutputFilename))
	}
	if s.MaxPagesPerCategory < 0 {
		s.MaxPagesPerCategory = 0
	}
	return s
}

func ValidateSettings(s Settings) error {
	u, err := url.Parse(s.BaseURL)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
		return errors.New("base_url must be a valid http:// or https:// URL")
	}
	if !strings.HasSuffix(s.OutputFilename, ".db.gz") {
		return errors.New("output_filename must end with .db.gz")
	}
	if s.ProxyOverride != "" {
		pu, pErr := url.Parse(s.ProxyOverride)
		if pErr != nil || pu.Host == "" {
			return errors.New("proxy_override must include scheme and host:port (e.g. socks5://host:port)")
		}
		switch strings.ToLower(pu.Scheme) {
		case "socks5", "socks5h", "http", "https":
		default:
			return errors.New("proxy_override scheme must be socks5, socks5h, http, or https")
		}
	}
	return nil
}

type Status struct {
	Running        bool       `json:"running"`
	Stage          string     `json:"stage"`
	Progress       string     `json:"progress"`
	ActiveProxy    string     `json:"active_proxy,omitempty"`
	LastRunAt      *time.Time `json:"last_run_at,omitempty"`
	LastSuccessAt  *time.Time `json:"last_success_at,omitempty"`
	NextRunAt      *time.Time `json:"next_run_at,omitempty"`
	LastDurationMs int64      `json:"last_duration_ms"`
	LastItemCount  int        `json:"last_item_count"`
	LastCatCount   int        `json:"last_cat_count"`
	LastIMDbCount  int        `json:"last_imdb_count"`
	LastSha256     string     `json:"last_sha256,omitempty"`
	LastSizeBytes  int64      `json:"last_size_bytes"`
	LastError      string     `json:"last_error,omitempty"`
	Logs           []string   `json:"logs"`
	Settings       Settings   `json:"settings"`
}

type Service struct {
	dbDir        string
	mihomoLoader func() string
	onPublished  func(filename string)

	mu             sync.RWMutex
	settings       Settings
	running        bool
	stage          string
	progress       string
	activeProxy    string
	lastRunAt      *time.Time
	lastSuccessAt  *time.Time
	nextRunAt      *time.Time
	lastDurationMs int64
	lastItemCount  int
	lastCatCount   int
	lastIMDbCount  int
	lastSha256     string
	lastSizeBytes  int64
	lastError      string
	logs           []string
	runCancel      context.CancelFunc
	baseCtx        context.Context
}

func NewService(
	dbDir string,
	initial Settings,
	mihomoLoader func() string,
	onPublished func(filename string),
) *Service {
	if strings.TrimSpace(dbDir) == "" {
		dbDir = "./data/db"
	}
	_ = os.MkdirAll(dbDir, 0o755)
	norm := NormalizeSettings(initial)
	s := &Service{
		dbDir:        dbDir,
		mihomoLoader: mihomoLoader,
		onPublished:  onPublished,
		settings:     norm,
		stage:        "idle",
		progress:     "Ready",
		baseCtx:      context.Background(),
	}

	// Seed existing artifact metadata so restarts don't immediately re-crawl a fresh DB.
	finalPath := filepath.Join(dbDir, norm.OutputFilename)
	if info, err := os.Stat(finalPath); err == nil && !info.IsDir() {
		mod := info.ModTime().UTC()
		s.lastSuccessAt = &mod
		s.lastRunAt = &mod
		s.lastSizeBytes = info.Size()
		if shaBytes, sErr := os.ReadFile(finalPath + ".sha256"); sErr == nil {
			fields := strings.Fields(string(shaBytes))
			if len(fields) > 0 {
				s.lastSha256 = fields[0]
			}
		}
		if norm.Enabled {
			next := mod.Add(time.Duration(norm.IntervalHours) * time.Hour)
			s.nextRunAt = &next
		}
	} else if norm.Enabled {
		next := time.Now().UTC().Add(45 * time.Second)
		s.nextRunAt = &next
	}
	return s
}

func (s *Service) Settings() Settings {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.settings
}

func (s *Service) UpdateSettings(next Settings) Settings {
	norm := NormalizeSettings(next)
	s.mu.Lock()
	s.settings = norm
	if norm.Enabled {
		base := time.Now().UTC()
		if s.lastRunAt != nil {
			base = *s.lastRunAt
		}
		n := base.Add(time.Duration(norm.IntervalHours) * time.Hour)
		s.nextRunAt = &n
	} else {
		s.nextRunAt = nil
	}
	s.mu.Unlock()
	return norm
}

func (s *Service) Status() Status {
	s.mu.RLock()
	defer s.mu.RUnlock()
	copyTime := func(t *time.Time) *time.Time {
		if t == nil {
			return nil
		}
		c := *t
		return &c
	}
	logsCopy := make([]string, len(s.logs))
	copy(logsCopy, s.logs)

	return Status{
		Running:        s.running,
		Stage:          s.stage,
		Progress:       s.progress,
		ActiveProxy:    s.activeProxy,
		LastRunAt:      copyTime(s.lastRunAt),
		LastSuccessAt:  copyTime(s.lastSuccessAt),
		NextRunAt:      copyTime(s.nextRunAt),
		LastDurationMs: s.lastDurationMs,
		LastItemCount:  s.lastItemCount,
		LastCatCount:   s.lastCatCount,
		LastIMDbCount:  s.lastIMDbCount,
		LastSha256:     s.lastSha256,
		LastSizeBytes:  s.lastSizeBytes,
		LastError:      s.lastError,
		Logs:           logsCopy,
		Settings:       s.settings,
	}
}

func (s *Service) appendLog(msg string) {
	line := time.Now().UTC().Format("15:04:05") + " " + msg
	s.mu.Lock()
	s.logs = append(s.logs, line)
	if len(s.logs) > maxLogLines {
		s.logs = s.logs[len(s.logs)-maxLogLines:]
	}
	s.mu.Unlock()
}

func (s *Service) setProgress(stage, progress string) {
	s.mu.Lock()
	s.stage = stage
	s.progress = progress
	s.mu.Unlock()
}

func (s *Service) Start(ctx context.Context) {
	s.mu.Lock()
	s.baseCtx = ctx
	s.mu.Unlock()

	go func() {
		ticker := time.NewTicker(1 * time.Minute)
		defer ticker.Stop()

		// Initial startup check after 20s if DB is missing and auto-crawl is enabled.
		select {
		case <-ctx.Done():
			return
		case <-time.After(20 * time.Second):
			st := s.Status()
			if st.Settings.Enabled && !st.Running && st.LastSuccessAt == nil {
				_ = s.TriggerNow()
			}
		}

		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				st := s.Status()
				if !st.Settings.Enabled || st.Running {
					continue
				}
				if st.NextRunAt != nil && !time.Now().UTC().Before(*st.NextRunAt) {
					_ = s.TriggerNow()
				}
			}
		}
	}()
}

func (s *Service) TriggerNow() error {
	s.mu.Lock()
	if s.running {
		s.mu.Unlock()
		return errors.New("crawler is already running")
	}
	s.running = true
	s.stage = "connecting"
	s.progress = "Selecting working proxy..."
	s.lastError = ""
	s.logs = nil
	cfg := s.settings
	ctx, cancel := context.WithTimeout(s.baseCtx, 25*time.Minute)
	s.runCancel = cancel
	s.mu.Unlock()

	go func() {
		defer cancel()
		s.executeCrawl(ctx, cfg)
	}()
	return nil
}

func (s *Service) executeCrawl(ctx context.Context, cfg Settings) {
	started := time.Now().UTC()
	var finalErr error
	defer func() {
		finished := time.Now().UTC()
		s.mu.Lock()
		s.running = false
		s.runCancel = nil
		s.lastRunAt = &finished
		s.lastDurationMs = time.Since(started).Milliseconds()
		if finalErr != nil {
			s.stage = "error"
			s.progress = "Failed: " + finalErr.Error()
			s.lastError = finalErr.Error()
		} else {
			s.stage = "done"
			s.lastSuccessAt = &finished
		}
		if s.settings.Enabled {
			next := finished.Add(time.Duration(s.settings.IntervalHours) * time.Hour)
			s.nextRunAt = &next
		}
		s.mu.Unlock()
	}()

	client, activeProxy, err := s.resolveHTTPClient(ctx, cfg)
	if err != nil {
		finalErr = err
		s.appendLog("[Error] " + err.Error())
		return
	}
	s.mu.Lock()
	s.activeProxy = activeProxy
	s.mu.Unlock()

	s.setProgress("crawling", "Fetching categories...")
	cats, err := fetchCategories(ctx, client, cfg.BaseURL)
	if err != nil {
		finalErr = fmt.Errorf("fetch categories: %w", err)
		s.appendLog("[Error] " + finalErr.Error())
		return
	}
	s.appendLog(fmt.Sprintf("[Crawler] Found %d video categories", len(cats)))

	allItems, err := s.crawlAllCategories(ctx, client, cfg, cats)
	if err != nil {
		finalErr = err
		s.appendLog("[Error] " + finalErr.Error())
		return
	}
	if len(allItems) == 0 {
		finalErr = errors.New("crawler collected 0 valid video items")
		s.appendLog("[Error] " + finalErr.Error())
		return
	}
	s.appendLog(fmt.Sprintf("[Summary] Collected %d unique video items in %.1fs", len(allItems), time.Since(started).Seconds()))

	imdbMatched := 0
	if cfg.EnableIMDbEnrichment {
		s.setProgress("imdb", fmt.Sprintf("Matching IMDb ratings & metadata for %d items...", len(allItems)))
		imdbMatched = enrichItemsWithIMDb(ctx, allItems, s.appendLog)
		if imdbMatched > 0 {
			s.setProgress("imdb", fmt.Sprintf("Syncing Cinemeta cast & details (%d matched)...", imdbMatched))
			enrichTopItemsWithCinemeta(ctx, s.dbDir, allItems, s.appendLog)
		}
	}

	s.setProgress("compiling", fmt.Sprintf("Compiling SQLite & 64-dim embeddings (%d items)...", len(allItems)))
	tmpDBPath := filepath.Join(s.dbDir, ".crawl_"+strings.TrimSuffix(cfg.OutputFilename, ".gz")+".tmp")
	if err := compileSQLiteDatabase(tmpDBPath, cfg.BaseURL, cats, allItems, s.appendLog); err != nil {
		_ = os.Remove(tmpDBPath)
		finalErr = fmt.Errorf("compile sqlite: %w", err)
		s.appendLog("[Error] " + finalErr.Error())
		return
	}
	defer func() { _ = os.Remove(tmpDBPath) }()

	s.setProgress("compressing", "Gzip-compressing & computing SHA-256...")
	finalGzPath := filepath.Join(s.dbDir, cfg.OutputFilename)
	sizeBytes, shaHex, err := compressAndPublish(tmpDBPath, finalGzPath)
	if err != nil {
		finalErr = fmt.Errorf("compress/publish: %w", err)
		s.appendLog("[Error] " + finalErr.Error())
		return
	}

	s.mu.Lock()
	s.lastItemCount = len(allItems)
	s.lastCatCount = len(cats)
	s.lastIMDbCount = imdbMatched
	s.lastSha256 = shaHex
	s.lastSizeBytes = sizeBytes
	s.progress = fmt.Sprintf("Published %d items (%.2f MB)", len(allItems), float64(sizeBytes)/(1024*1024))
	s.mu.Unlock()

	s.appendLog(fmt.Sprintf("[Publish] %s ready (%.2f MB, sha256=%s)", cfg.OutputFilename, float64(sizeBytes)/(1024*1024), shaHex[:12]))
	log.Printf("[Crawler] Published %s (%d items, %d bytes, sha256=%s)", cfg.OutputFilename, len(allItems), sizeBytes, shaHex[:12])

	if s.onPublished != nil {
		s.onPublished(cfg.OutputFilename)
	}
}

func (s *Service) resolveHTTPClient(ctx context.Context, cfg Settings) (*http.Client, string, error) {
	candidates := make([]string, 0, 12)
	if cfg.ProxyOverride != "" {
		candidates = append(candidates, cfg.ProxyOverride)
	}
	if s.mihomoLoader != nil {
		if yamlText := strings.TrimSpace(s.mihomoLoader()); yamlText != "" {
			candidates = append(candidates, extractSocksProxiesFromMihomoYAML(yamlText)...)
		}
	}
	candidates = append(candidates, defaultBDIXSocksFallbacks...)
	candidates = append(candidates, "") // direct fallback

	seen := make(map[string]struct{}, len(candidates))
	for _, rawProxy := range candidates {
		if _, dup := seen[rawProxy]; dup {
			continue
		}
		seen[rawProxy] = struct{}{}

		client, label, err := buildClientForProxy(rawProxy)
		if err != nil {
			continue
		}
		s.appendLog("[Proxy] Probing " + label + "...")
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, cfg.BaseURL+"/api/categories", nil)
		if err != nil {
			continue
		}
		req.Header.Set("User-Agent", "FensyIndexer/2.2")
		req.Header.Set("Accept", "application/json")

		probeClient := &http.Client{
			Transport: client.Transport,
			Timeout:   6 * time.Second,
		}
		resp, err := probeClient.Do(req)
		if err != nil {
			s.appendLog(fmt.Sprintf("[Proxy] %s unavailable: %v", label, err))
			continue
		}
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		_ = resp.Body.Close()
		if resp.StatusCode == http.StatusOK && len(strings.TrimSpace(string(body))) > 2 {
			s.appendLog("[Proxy] Connected via " + label)
			return client, label, nil
		}
	}

	return nil, "", fmt.Errorf("could not reach %s directly or through any SOCKS5 proxy", cfg.BaseURL)
}

func redactProxyLabel(rawProxy string) string {
	if rawProxy == "" {
		return "direct"
	}
	u, err := url.Parse(rawProxy)
	if err != nil || u.Host == "" {
		return "proxy"
	}
	return u.Scheme + "://" + u.Host
}

func buildClientForProxy(rawProxy string) (*http.Client, string, error) {
	label := redactProxyLabel(rawProxy)
	tr := &http.Transport{
		MaxIdleConns:        32,
		MaxIdleConnsPerHost: 16,
		IdleConnTimeout:     60 * time.Second,
	}

	if rawProxy != "" {
		u, err := url.Parse(rawProxy)
		if err != nil {
			return nil, label, err
		}
		switch strings.ToLower(u.Scheme) {
		case "socks5", "socks5h":
			var auth *proxy.Auth
			if u.User != nil {
				pw, _ := u.User.Password()
				auth = &proxy.Auth{
					User:     u.User.Username(),
					Password: pw,
				}
			}
			dialer, err := proxy.SOCKS5("tcp", u.Host, auth, &net.Dialer{
				Timeout:   10 * time.Second,
				KeepAlive: 30 * time.Second,
			})
			if err != nil {
				return nil, label, err
			}
			tr.DialContext = func(ctx context.Context, network, addr string) (net.Conn, error) {
				if cd, ok := dialer.(proxy.ContextDialer); ok {
					return cd.DialContext(ctx, network, addr)
				}
				return dialer.Dial(network, addr)
			}
		case "http", "https":
			tr.Proxy = http.ProxyURL(u)
		default:
			return nil, label, fmt.Errorf("unsupported proxy scheme %q", u.Scheme)
		}
	}

	return &http.Client{
		Transport: tr,
		Timeout:   25 * time.Second,
	}, label, nil
}

func extractSocksProxiesFromMihomoYAML(rawYAML string) []string {
	var doc struct {
		Proxies []struct {
			Name     string `yaml:"name"`
			Type     string `yaml:"type"`
			Server   string `yaml:"server"`
			Port     int    `yaml:"port"`
			Username string `yaml:"username"`
			Password string `yaml:"password"`
		} `yaml:"proxies"`
		ProxyGroups []struct {
			Name    string   `yaml:"name"`
			Proxies []string `yaml:"proxies"`
		} `yaml:"proxy-groups"`
	}
	if err := yaml.Unmarshal([]byte(rawYAML), &doc); err != nil {
		return nil
	}

	byName := make(map[string]string, len(doc.Proxies))
	orderedAll := make([]string, 0, len(doc.Proxies))
	for _, p := range doc.Proxies {
		if !strings.EqualFold(p.Type, "socks5") || strings.TrimSpace(p.Server) == "" || p.Port <= 0 {
			continue
		}
		var u string
		if p.Username != "" {
			u = fmt.Sprintf("socks5://%s:%s@%s:%d", url.QueryEscape(p.Username), url.QueryEscape(p.Password), p.Server, p.Port)
		} else {
			u = fmt.Sprintf("socks5://%s:%d", p.Server, p.Port)
		}
		byName[p.Name] = u
		orderedAll = append(orderedAll, u)
	}

	out := make([]string, 0, len(orderedAll))
	for _, g := range doc.ProxyGroups {
		if strings.EqualFold(g.Name, "CircleFTP") {
			for _, ref := range g.Proxies {
				if u, ok := byName[ref]; ok {
					out = append(out, u)
				}
			}
		}
	}
	out = append(out, orderedAll...)
	return out
}

type rawCategory struct {
	ID          any           `json:"id"`
	Name        string        `json:"name"`
	ParentID    any           `json:"parentId"`
	SubCategory []rawCategory `json:"subCategory"`
}

type rawCatRef struct {
	ID   any    `json:"id"`
	Name string `json:"name"`
}

type rawPost struct {
	ID         any         `json:"id"`
	Title      string      `json:"title"`
	Type       string      `json:"type"`
	ImageSm    string      `json:"imageSm"`
	Image      string      `json:"image"`
	Year       any         `json:"year"`
	Quality    string      `json:"quality"`
	WatchTime  string      `json:"watchTime"`
	MetaData   string      `json:"metaData"`
	CreatedAt  string      `json:"createdAt"`
	Tags       any         `json:"tags"`
	Categories []rawCatRef `json:"categories"`
}

type rawPostsResp struct {
	Posts      []rawPost `json:"posts"`
	Pagination struct {
		Pages int `json:"pages"`
		Total int `json:"total"`
	} `json:"pagination"`
}

type crawledCategory struct {
	ID       string
	Name     string
	ParentID string
	Children []crawledCategory
}

type crawledPost struct {
	ID            string
	NumID         int64
	Title         string
	Type          string
	CategoryID    string
	SubCategoryID string
	PosterPath    string
	BannerPath    string
	Year          string
	Quality       string
	DurationText  string
	Synopsis      string
	Genres        string
	CreatedAt     int64
	TagsJSON      string
	IMDbID        string
	IMDbGenres    string
	IMDbRating    float64
	IMDbVotes     int
	Directors     string
	CastNames     string
}

func isBlockedCategory(name string) bool {
	lower := strings.ToLower(strings.TrimSpace(name))
	if lower == "" {
		return false
	}
	for _, re := range blockedCategoryWordRes {
		if re.MatchString(lower) {
			return true
		}
	}
	return false
}

func isBlockedCategoryID(id string) bool {
	_, ok := blockedCategoryIDs[strings.TrimSpace(id)]
	return ok
}

func isBlockedMedia(title, synopsis string) bool {
	t := strings.ToLower(title)
	s := strings.ToLower(synopsis)
	for _, ext := range blockedExtensions {
		if strings.HasSuffix(t, ext) || strings.Contains(t, ext+" ") || strings.Contains(t, ext+"]") || strings.HasSuffix(s, ext) {
			return true
		}
	}
	return blockedTitleKeywordRe.MatchString(t) || blockedPCTagRe.MatchString(t)
}

func anyToString(v any) string {
	switch x := v.(type) {
	case nil:
		return ""
	case string:
		return strings.TrimSpace(x)
	case float64:
		return strconv.FormatInt(int64(x), 10)
	case int:
		return strconv.Itoa(x)
	case int64:
		return strconv.FormatInt(x, 10)
	default:
		return strings.TrimSpace(fmt.Sprintf("%v", v))
	}
}

func fetchCategories(ctx context.Context, client *http.Client, baseURL string) ([]crawledCategory, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, baseURL+"/api/categories", nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", "FensyIndexer/2.2")
	req.Header.Set("Accept", "application/json")

	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("HTTP %d", resp.StatusCode)
	}

	var raw []rawCategory
	if err := json.NewDecoder(resp.Body).Decode(&raw); err != nil {
		return nil, err
	}

	out := make([]crawledCategory, 0, len(raw))
	for _, c := range raw {
		cid := anyToString(c.ID)
		if cid == "" || isBlockedCategoryID(cid) || isBlockedCategory(c.Name) {
			continue
		}
		cat := crawledCategory{
			ID:       cid,
			Name:     c.Name,
			ParentID: anyToString(c.ParentID),
		}
		for _, sub := range c.SubCategory {
			sid := anyToString(sub.ID)
			if sid == "" || isBlockedCategoryID(sid) || isBlockedCategory(sub.Name) {
				continue
			}
			cat.Children = append(cat.Children, crawledCategory{
				ID:       sid,
				Name:     sub.Name,
				ParentID: cid,
			})
		}
		out = append(out, cat)
	}
	return out, nil
}

func fetchPage(ctx context.Context, client *http.Client, baseURL, catID string, page int) (*rawPostsResp, error) {
	u := fmt.Sprintf("%s/api/posts?categoryExact=%s&page=%d&limit=%d&order=desc", baseURL, url.QueryEscape(catID), page, pageSize)
	var lastErr error
	for attempt := 0; attempt < pageRetries; attempt++ {
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
		if err != nil {
			return nil, err
		}
		req.Header.Set("User-Agent", "FensyIndexer/2.2")
		req.Header.Set("Accept", "application/json")

		resp, err := client.Do(req)
		if err != nil {
			lastErr = err
		} else {
			if resp.StatusCode == http.StatusOK {
				var parsed rawPostsResp
				decErr := json.NewDecoder(resp.Body).Decode(&parsed)
				_ = resp.Body.Close()
				if decErr == nil {
					return &parsed, nil
				}
				lastErr = decErr
			} else {
				_ = resp.Body.Close()
				lastErr = fmt.Errorf("HTTP %d", resp.StatusCode)
			}
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(time.Duration(attempt+1) * 400 * time.Millisecond):
		}
	}
	return nil, lastErr
}

func (s *Service) crawlAllCategories(
	ctx context.Context,
	client *http.Client,
	cfg Settings,
	cats []crawledCategory,
) ([]*crawledPost, error) {
	catCh := make(chan crawledCategory, len(cats))
	for _, c := range cats {
		catCh <- c
	}
	close(catCh)

	var (
		mu         sync.Mutex
		seenIDs    = make(map[string]struct{}, 16384)
		allItems   = make([]*crawledPost, 0, 16384)
		catsDone   atomic.Int32
		totalCount atomic.Int32
		wg         sync.WaitGroup
	)

	workers := categoryWorkers
	if len(cats) < workers {
		workers = len(cats)
	}
	if workers == 0 {
		return nil, nil
	}

	for w := 0; w < workers; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for cat := range catCh {
				if ctx.Err() != nil {
					return
				}
				posts := crawlCategory(ctx, client, cfg.BaseURL, cat, cfg.MaxPagesPerCategory, s.appendLog)
				added := 0
				mu.Lock()
				for _, rp := range posts {
					cp, keep := normalizePost(rp)
					if !keep {
						continue
					}
					if _, exists := seenIDs[cp.ID]; exists {
						continue
					}
					seenIDs[cp.ID] = struct{}{}
					allItems = append(allItems, cp)
					added++
				}
				mu.Unlock()
				done := catsDone.Add(1)
				tot := totalCount.Add(int32(added))
				s.setProgress("crawling", fmt.Sprintf("Category %d/%d (%d items)", done, len(cats), tot))
			}
		}()
	}
	wg.Wait()
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}

	sort.Slice(allItems, func(i, j int) bool {
		return allItems[i].NumID > allItems[j].NumID
	})
	return allItems, nil
}

func crawlCategory(
	ctx context.Context,
	client *http.Client,
	baseURL string,
	cat crawledCategory,
	maxPages int,
	logFn func(string),
) []rawPost {
	first, err := fetchPage(ctx, client, baseURL, cat.ID, 1)
	if err != nil || first == nil {
		logFn(fmt.Sprintf("[Crawler] Category %s (%s) failed: %v", cat.ID, cat.Name, err))
		return nil
	}

	totalPages := first.Pagination.Pages
	if totalPages <= 0 {
		totalPages = 1
	}
	if maxPages > 0 && totalPages > maxPages {
		totalPages = maxPages
	}

	posts := make([]rawPost, 0, len(first.Posts)*totalPages)
	posts = append(posts, first.Posts...)

	if totalPages > 1 {
		pageCh := make(chan int, totalPages-1)
		for p := 2; p <= totalPages; p++ {
			pageCh <- p
		}
		close(pageCh)

		var (
			pMu sync.Mutex
			pWg sync.WaitGroup
		)
		pw := pageWorkers
		if totalPages-1 < pw {
			pw = totalPages - 1
		}
		for w := 0; w < pw; w++ {
			pWg.Add(1)
			go func() {
				defer pWg.Done()
				for p := range pageCh {
					if ctx.Err() != nil {
						return
					}
					resp, fErr := fetchPage(ctx, client, baseURL, cat.ID, p)
					if fErr == nil && resp != nil && len(resp.Posts) > 0 {
						pMu.Lock()
						posts = append(posts, resp.Posts...)
						pMu.Unlock()
					}
				}
			}()
		}
		pWg.Wait()
	}

	logFn(fmt.Sprintf("[Crawler] %s (%s): %d raw posts across %d page(s)", cat.Name, cat.ID, len(posts), totalPages))
	return posts
}

func normalizePost(rp rawPost) (*crawledPost, bool) {
	pid := anyToString(rp.ID)
	if pid == "" || strings.TrimSpace(rp.Title) == "" {
		return nil, false
	}
	if isBlockedMedia(rp.Title, rp.MetaData) {
		return nil, false
	}
	catID := "0"
	subCatID := ""
	catNames := make([]string, 0, len(rp.Categories))
	for i, c := range rp.Categories {
		cid := anyToString(c.ID)
		if isBlockedCategoryID(cid) || isBlockedCategory(c.Name) {
			return nil, false
		}
		if i == 0 && cid != "" {
			catID = cid
		} else if i == 1 && cid != "" {
			subCatID = cid
		}
		if c.Name != "" {
			catNames = append(catNames, c.Name)
		}
	}

	mType := "movie"
	if strings.EqualFold(strings.TrimSpace(rp.Type), "series") {
		mType = "series"
	}

	createdEpoch := time.Now().UTC().Unix()
	if len(rp.CreatedAt) >= 10 {
		if t, err := time.Parse("2006-01-02", rp.CreatedAt[:10]); err == nil {
			createdEpoch = t.Unix()
		}
	}

	tagsPayload, _ := json.Marshal(map[string]any{"tags": rp.Tags})
	numID, _ := strconv.ParseInt(pid, 10, 64)

	return &crawledPost{
		ID:            pid,
		NumID:         numID,
		Title:         rp.Title,
		Type:          mType,
		CategoryID:    catID,
		SubCategoryID: subCatID,
		PosterPath:    strings.TrimSpace(rp.ImageSm),
		BannerPath:    strings.TrimSpace(rp.Image),
		Year:          anyToString(rp.Year),
		Quality:       strings.TrimSpace(rp.Quality),
		DurationText:  strings.TrimSpace(rp.WatchTime),
		Synopsis:      rp.MetaData,
		Genres:        strings.Join(catNames, ", "),
		CreatedAt:     createdEpoch,
		TagsJSON:      string(tagsPayload),
	}, true
}

func compileSQLiteDatabase(
	dbPath string,
	baseURL string,
	categories []crawledCategory,
	items []*crawledPost,
	logFn func(string),
) error {
	_ = os.Remove(dbPath)
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		return err
	}
	defer db.Close()
	db.SetMaxOpenConns(1)

	for _, pragma := range []string{
		"PRAGMA journal_mode = OFF;",
		"PRAGMA synchronous = OFF;",
	} {
		if _, err := db.Exec(pragma); err != nil {
			return err
		}
	}

	schema := `
CREATE TABLE plugin_info (
	key TEXT PRIMARY KEY,
	value TEXT NOT NULL
);
CREATE TABLE categories (
	id TEXT PRIMARY KEY,
	name TEXT NOT NULL,
	parent_id TEXT,
	item_count INTEGER DEFAULT 0
);
CREATE TABLE media_items (
	id TEXT PRIMARY KEY,
	title TEXT NOT NULL,
	type TEXT NOT NULL,
	category_id TEXT NOT NULL,
	sub_category_id TEXT,
	poster_url TEXT,
	banner_url TEXT,
	year TEXT,
	quality TEXT,
	duration_text TEXT,
	synopsis TEXT,
	rating REAL DEFAULT 0.0,
	imdb_votes INTEGER DEFAULT 0,
	genres TEXT,
	created_at INTEGER NOT NULL,
	extra_json TEXT,
	embedding BLOB NOT NULL,
	imdb_id TEXT,
	directors TEXT,
	cast_names TEXT
);
CREATE TABLE episodes (
	id TEXT PRIMARY KEY,
	media_id TEXT NOT NULL,
	season_num INTEGER NOT NULL DEFAULT 1,
	season_name TEXT DEFAULT 'Season 1',
	episode_num INTEGER NOT NULL,
	title TEXT NOT NULL,
	stream_url TEXT NOT NULL,
	duration_text TEXT,
	FOREIGN KEY(media_id) REFERENCES media_items(id)
);
CREATE VIRTUAL TABLE media_fts USING fts5(
	title, synopsis, genres,
	content='media_items',
	content_rowid='rowid'
);
`
	if _, err := db.Exec(schema); err != nil {
		return fmt.Errorf("create schema: %w", err)
	}

	tx, err := db.Begin()
	if err != nil {
		return err
	}
	defer func() {
		if tx != nil {
			_ = tx.Rollback()
		}
	}()

	for _, kv := range [][2]string{
		{"id", "bdix.circleftp"},
		{"name", "Circle FTP"},
		{"compiled_at", strconv.FormatInt(time.Now().UTC().Unix(), 10)},
		{"total_items", strconv.Itoa(len(items))},
		{"vector_format", "md5_64"},
	} {
		if _, err := tx.Exec("INSERT INTO plugin_info VALUES (?, ?)", kv[0], kv[1]); err != nil {
			return err
		}
	}

	catStmt, err := tx.Prepare("INSERT OR REPLACE INTO categories VALUES (?, ?, ?, 0)")
	if err != nil {
		return err
	}
	for _, cat := range categories {
		var pID sql.NullString
		if cat.ParentID != "" {
			pID = sql.NullString{String: cat.ParentID, Valid: true}
		}
		if _, err := catStmt.Exec(cat.ID, cat.Name, pID); err != nil {
			return err
		}
		for _, sub := range cat.Children {
			if _, err := catStmt.Exec(sub.ID, sub.Name, cat.ID); err != nil {
				return err
			}
		}
	}
	_ = catStmt.Close()

	itemStmt, err := tx.Prepare(`
		INSERT OR REPLACE INTO media_items (
			id, title, type, category_id, sub_category_id,
			poster_url, banner_url, year, quality, duration_text,
			synopsis, rating, imdb_votes, genres, created_at, extra_json, embedding, imdb_id,
			directors, cast_names
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
	`)
	if err != nil {
		return err
	}
	ftsStmt, err := tx.Prepare("INSERT INTO media_fts(rowid, title, synopsis, genres) VALUES (?, ?, ?, ?)")
	if err != nil {
		return err
	}

	for _, item := range items {
		genres := item.Genres
		if item.IMDbGenres != "" && item.Genres != "" {
			genres = item.IMDbGenres + ", " + item.Genres
		} else if item.IMDbGenres != "" {
			genres = item.IMDbGenres
		}
		genres = strings.Trim(genres, ", ")

		emb := ComputeEmbeddingBytes(item.Title, item.Synopsis, genres, "")

		var subID, posterURL, bannerURL, imdbID, directors, castNames sql.NullString
		if item.SubCategoryID != "" {
			subID = sql.NullString{String: item.SubCategoryID, Valid: true}
		}
		if item.PosterPath != "" {
			posterURL = sql.NullString{String: baseURL + "/uploads/" + item.PosterPath, Valid: true}
		}
		if item.BannerPath != "" {
			bannerURL = sql.NullString{String: baseURL + "/uploads/" + item.BannerPath, Valid: true}
		}
		if item.IMDbID != "" {
			imdbID = sql.NullString{String: item.IMDbID, Valid: true}
		}
		if item.Directors != "" {
			directors = sql.NullString{String: item.Directors, Valid: true}
		}
		if item.CastNames != "" {
			castNames = sql.NullString{String: item.CastNames, Valid: true}
		}

		res, err := itemStmt.Exec(
			item.ID, item.Title, item.Type, item.CategoryID, subID,
			posterURL, bannerURL, item.Year, item.Quality, item.DurationText,
			item.Synopsis, item.IMDbRating, item.IMDbVotes, genres, item.CreatedAt, item.TagsJSON, emb, imdbID,
			directors, castNames,
		)
		if err != nil {
			return err
		}
		rowID, err := res.LastInsertId()
		if err != nil {
			return err
		}
		if _, err := ftsStmt.Exec(rowID, item.Title, item.Synopsis, genres); err != nil {
			return err
		}
	}
	_ = itemStmt.Close()
	_ = ftsStmt.Close()

	for _, idxSQL := range []string{
		"CREATE INDEX idx_media_created ON media_items(created_at DESC);",
		"CREATE INDEX idx_media_rating ON media_items(rating DESC, created_at DESC);",
		"CREATE INDEX idx_media_imdb ON media_items(imdb_id);",
		"CREATE INDEX idx_media_cat ON media_items(category_id, type, created_at DESC);",
		"CREATE INDEX idx_media_type ON media_items(type, created_at DESC);",
		"CREATE INDEX idx_episodes ON episodes(media_id, season_num, episode_num);",
	} {
		if _, err := tx.Exec(idxSQL); err != nil {
			return err
		}
	}

	if err := tx.Commit(); err != nil {
		return err
	}
	tx = nil
	logFn(fmt.Sprintf("[Database] Compiled SQLite index (%d items)", len(items)))
	return nil
}

func compressAndPublish(srcDBPath, finalGzPath string) (int64, string, error) {
	inFile, err := os.Open(srcDBPath)
	if err != nil {
		return 0, "", err
	}
	defer inFile.Close()

	tmpGzPath := finalGzPath + ".tmp"
	outFile, err := os.OpenFile(tmpGzPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o644)
	if err != nil {
		return 0, "", err
	}

	hasher := sha256.New()
	mw := io.MultiWriter(outFile, hasher)
	gz, err := gzip.NewWriterLevel(mw, gzip.BestCompression)
	if err != nil {
		_ = outFile.Close()
		_ = os.Remove(tmpGzPath)
		return 0, "", err
	}

	if _, err := io.Copy(gz, inFile); err != nil {
		_ = gz.Close()
		_ = outFile.Close()
		_ = os.Remove(tmpGzPath)
		return 0, "", err
	}
	if err := gz.Close(); err != nil {
		_ = outFile.Close()
		_ = os.Remove(tmpGzPath)
		return 0, "", err
	}
	if err := outFile.Close(); err != nil {
		_ = os.Remove(tmpGzPath)
		return 0, "", err
	}

	info, err := os.Stat(tmpGzPath)
	if err != nil {
		_ = os.Remove(tmpGzPath)
		return 0, "", err
	}
	if err := os.Rename(tmpGzPath, finalGzPath); err != nil {
		_ = os.Remove(tmpGzPath)
		return 0, "", err
	}

	shaHex := hex.EncodeToString(hasher.Sum(nil))
	shaContent := fmt.Sprintf("%s  %s\n", shaHex, filepath.Base(finalGzPath))
	if err := os.WriteFile(finalGzPath+".sha256", []byte(shaContent), 0o644); err != nil {
		return info.Size(), shaHex, err
	}
	return info.Size(), shaHex, nil
}
