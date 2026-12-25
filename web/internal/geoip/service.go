package geoip

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/oschwald/maxminddb-golang"
)

const (
	DefaultCountryURL = "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/country.mmdb"
	DefaultASNURL     = "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/GeoLite2-ASN.mmdb"
	maxMMDBBytes      = 64 << 20 // 64 MB safety limit
)

type Settings struct {
	CountryURL        string `json:"country_url"`
	ASNURL            string `json:"asn_url"`
	AutoSyncEnabled   bool   `json:"auto_sync_enabled"`
	SyncIntervalHours int    `json:"sync_interval_hours"`
}

func DefaultSettings() Settings {
	return Settings{
		CountryURL:        DefaultCountryURL,
		ASNURL:            DefaultASNURL,
		AutoSyncEnabled:   true,
		SyncIntervalHours: 168,
	}
}

func NormalizeSettings(s Settings) Settings {
	def := DefaultSettings()
	if strings.TrimSpace(s.CountryURL) == "" {
		s.CountryURL = def.CountryURL
	} else {
		s.CountryURL = strings.TrimSpace(s.CountryURL)
	}
	if strings.TrimSpace(s.ASNURL) == "" {
		s.ASNURL = def.ASNURL
	} else {
		s.ASNURL = strings.TrimSpace(s.ASNURL)
	}
	if s.SyncIntervalHours <= 0 {
		s.SyncIntervalHours = def.SyncIntervalHours
	}
	if s.SyncIntervalHours > 720 {
		s.SyncIntervalHours = 720
	}
	return s
}

func ValidateURL(raw string) error {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil {
		return fmt.Errorf("invalid URL: %w", err)
	}
	if u.Scheme != "http" && u.Scheme != "https" {
		return errors.New("URL must use http or https")
	}
	if u.Host == "" {
		return errors.New("URL must contain a host")
	}
	return nil
}

type DBFileStatus struct {
	Loaded       bool       `json:"loaded"`
	Path         string     `json:"path"`
	SizeBytes    int64      `json:"size_bytes"`
	UpdatedAt    *time.Time `json:"updated_at,omitempty"`
	BuildEpoch   uint       `json:"build_epoch,omitempty"`
	DatabaseType string     `json:"database_type,omitempty"`
	Error        string     `json:"error,omitempty"`
}

type Status struct {
	Country       DBFileStatus `json:"country"`
	ASN           DBFileStatus `json:"asn"`
	Settings      Settings     `json:"settings"`
	LastSyncAt    *time.Time   `json:"last_sync_at,omitempty"`
	LastSyncError string       `json:"last_sync_error,omitempty"`
	Syncing       bool         `json:"syncing"`
}

type LookupResult struct {
	IP          string `json:"ip"`
	CountryCode string `json:"country_code"`
	CountryName string `json:"country_name"`
	ASN         uint   `json:"asn"`
	ASNOrg      string `json:"asn_org"`
}

type Service struct {
	geoDir string

	mu            sync.RWMutex
	settings      Settings
	countryReader *maxminddb.Reader
	asnReader     *maxminddb.Reader
	countryErr    string
	asnErr        string
	lastSyncAt    *time.Time
	lastSyncError string
	syncing       bool
}

func NewService(dataDir string, initial Settings) *Service {
	if strings.TrimSpace(dataDir) == "" {
		dataDir = "./data"
	}
	geoDir := filepath.Join(dataDir, "geo")
	_ = os.MkdirAll(geoDir, 0o755)

	s := &Service{
		geoDir:   geoDir,
		settings: NormalizeSettings(initial),
	}
	s.loadFromDisk()
	return s
}

func (s *Service) countryPath() string {
	return filepath.Join(s.geoDir, "country.mmdb")
}

func (s *Service) asnPath() string {
	return filepath.Join(s.geoDir, "GeoLite2-ASN.mmdb")
}

func (s *Service) loadFromDisk() {
	s.mu.Lock()
	defer s.mu.Unlock()

	if r, err := openMMDBIfExists(s.countryPath()); err != nil {
		s.countryErr = err.Error()
	} else if r != nil {
		if s.countryReader != nil {
			_ = s.countryReader.Close()
		}
		s.countryReader = r
		s.countryErr = ""
	}

	if r, err := openMMDBIfExists(s.asnPath()); err != nil {
		s.asnErr = err.Error()
	} else if r != nil {
		if s.asnReader != nil {
			_ = s.asnReader.Close()
		}
		s.asnReader = r
		s.asnErr = ""
	}
}

func openMMDBIfExists(path string) (*maxminddb.Reader, error) {
	info, err := os.Stat(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, nil
		}
		return nil, err
	}
	if info.IsDir() || info.Size() == 0 {
		return nil, nil
	}
	return maxminddb.Open(path)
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
	s.mu.Unlock()
	return norm
}

func (s *Service) Status() Status {
	s.mu.RLock()
	defer s.mu.RUnlock()

	var lastSync *time.Time
	if s.lastSyncAt != nil {
		t := *s.lastSyncAt
		lastSync = &t
	}
	return Status{
		Country:       buildDBStatus(s.countryPath(), s.countryReader, s.countryErr),
		ASN:           buildDBStatus(s.asnPath(), s.asnReader, s.asnErr),
		Settings:      s.settings,
		LastSyncAt:    lastSync,
		LastSyncError: s.lastSyncError,
		Syncing:       s.syncing,
	}
}

func buildDBStatus(path string, r *maxminddb.Reader, lastErr string) DBFileStatus {
	st := DBFileStatus{
		Path:  filepath.Base(path),
		Error: lastErr,
	}
	if info, err := os.Stat(path); err == nil && !info.IsDir() {
		st.SizeBytes = info.Size()
		t := info.ModTime().UTC()
		st.UpdatedAt = &t
	}
	if r != nil {
		st.Loaded = true
		st.BuildEpoch = r.Metadata.BuildEpoch
		st.DatabaseType = r.Metadata.DatabaseType
	}
	return st
}

type mmdbCountryRecord struct {
	Country struct {
		ISOCode string            `maxminddb:"iso_code"`
		Names   map[string]string `maxminddb:"names"`
	} `maxminddb:"country"`
	RegisteredCountry struct {
		ISOCode string            `maxminddb:"iso_code"`
		Names   map[string]string `maxminddb:"names"`
	} `maxminddb:"registered_country"`
	ISOCode string `maxminddb:"iso_code"`
}

type mmdbASNRecord struct {
	AutonomousSystemNumber       uint   `maxminddb:"autonomous_system_number"`
	AutonomousSystemOrganization string `maxminddb:"autonomous_system_organization"`
}

func (s *Service) Lookup(ipStr string) LookupResult {
	trimmed := strings.TrimSpace(ipStr)
	res := LookupResult{IP: trimmed}
	ip := net.ParseIP(trimmed)
	if ip == nil {
		return res
	}

	s.mu.RLock()
	cr := s.countryReader
	ar := s.asnReader
	s.mu.RUnlock()

	if cr != nil {
		var rec mmdbCountryRecord
		if err := cr.Lookup(ip, &rec); err == nil {
			code := strings.ToUpper(strings.TrimSpace(rec.Country.ISOCode))
			name := rec.Country.Names["en"]
			if code == "" {
				code = strings.ToUpper(strings.TrimSpace(rec.ISOCode))
			}
			if code == "" {
				code = strings.ToUpper(strings.TrimSpace(rec.RegisteredCountry.ISOCode))
				if name == "" {
					name = rec.RegisteredCountry.Names["en"]
				}
			}
			res.CountryCode = code
			res.CountryName = name
		}
	}

	if ar != nil {
		var rec mmdbASNRecord
		if err := ar.Lookup(ip, &rec); err == nil {
			res.ASN = rec.AutonomousSystemNumber
			res.ASNOrg = strings.TrimSpace(rec.AutonomousSystemOrganization)
		}
	}

	return res
}

func (s *Service) Sync(ctx context.Context) error {
	s.mu.Lock()
	if s.syncing {
		s.mu.Unlock()
		return errors.New("GeoIP/ASN sync already in progress")
	}
	s.syncing = true
	cfg := s.settings
	s.mu.Unlock()

	defer func() {
		s.mu.Lock()
		s.syncing = false
		s.mu.Unlock()
	}()

	var errs []string
	cReader, cErr := downloadAndOpenMMDB(ctx, cfg.CountryURL, s.countryPath())
	if cErr != nil {
		errs = append(errs, fmt.Sprintf("country.mmdb: %v", cErr))
	}
	aReader, aErr := downloadAndOpenMMDB(ctx, cfg.ASNURL, s.asnPath())
	if aErr != nil {
		errs = append(errs, fmt.Sprintf("GeoLite2-ASN.mmdb: %v", aErr))
	}

	now := time.Now().UTC()
	s.mu.Lock()
	if cReader != nil {
		if s.countryReader != nil {
			_ = s.countryReader.Close()
		}
		s.countryReader = cReader
		s.countryErr = ""
	} else if cErr != nil {
		s.countryErr = cErr.Error()
	}

	if aReader != nil {
		if s.asnReader != nil {
			_ = s.asnReader.Close()
		}
		s.asnReader = aReader
		s.asnErr = ""
	} else if aErr != nil {
		s.asnErr = aErr.Error()
	}

	s.lastSyncAt = &now
	s.lastSyncError = strings.Join(errs, "; ")
	s.mu.Unlock()

	if len(errs) > 0 {
		return errors.New(strings.Join(errs, "; "))
	}
	return nil
}

func downloadAndOpenMMDB(ctx context.Context, srcURL, destPath string) (*maxminddb.Reader, error) {
	if err := ValidateURL(srcURL); err != nil {
		return nil, err
	}
	if err := os.MkdirAll(filepath.Dir(destPath), 0o755); err != nil {
		return nil, err
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, srcURL, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", "Fensy-Backend/1.0")

	client := &http.Client{Timeout: 90 * time.Second}
	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("HTTP %d from %s", resp.StatusCode, srcURL)
	}

	tmpPath := destPath + ".tmp"
	f, err := os.OpenFile(tmpPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o644)
	if err != nil {
		return nil, err
	}

	limited := io.LimitReader(resp.Body, maxMMDBBytes+1)
	written, copyErr := io.Copy(f, limited)
	closeErr := f.Close()
	if copyErr != nil {
		_ = os.Remove(tmpPath)
		return nil, copyErr
	}
	if closeErr != nil {
		_ = os.Remove(tmpPath)
		return nil, closeErr
	}
	if written == 0 || written > maxMMDBBytes {
		_ = os.Remove(tmpPath)
		return nil, errors.New("downloaded MMDB file is empty or exceeds 64 MB limit")
	}

	testReader, err := maxminddb.Open(tmpPath)
	if err != nil {
		_ = os.Remove(tmpPath)
		return nil, fmt.Errorf("invalid MMDB file: %w", err)
	}
	_ = testReader.Close()

	if err := os.Rename(tmpPath, destPath); err != nil {
		_ = os.Remove(tmpPath)
		return nil, err
	}

	return maxminddb.Open(destPath)
}

func (s *Service) StartAutoSync(ctx context.Context) {
	go func() {
		ticker := time.NewTicker(1 * time.Hour)
		defer ticker.Stop()

		// Initial catch-up check shortly after boot if DBs are missing and auto-sync is enabled.
		select {
		case <-ctx.Done():
			return
		case <-time.After(8 * time.Second):
			st := s.Status()
			if st.Settings.AutoSyncEnabled && (!st.Country.Loaded || !st.ASN.Loaded) {
				syncCtx, cancel := context.WithTimeout(ctx, 2*time.Minute)
				if err := s.Sync(syncCtx); err != nil {
					log.Printf("[GeoIP] initial sync warning: %v", err)
				} else {
					log.Printf("[GeoIP] initial Country & ASN MMDB sync completed")
				}
				cancel()
			}
		}

		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				st := s.Status()
				if !st.Settings.AutoSyncEnabled {
					continue
				}
				interval := time.Duration(st.Settings.SyncIntervalHours) * time.Hour
				due := st.LastSyncAt == nil || time.Since(*st.LastSyncAt) >= interval
				if !st.Country.Loaded || !st.ASN.Loaded {
					due = true
				}
				if due {
					syncCtx, cancel := context.WithTimeout(ctx, 2*time.Minute)
					if err := s.Sync(syncCtx); err != nil {
						log.Printf("[GeoIP] auto-sync warning: %v", err)
					} else {
						log.Printf("[GeoIP] auto-sync refreshed Country & ASN MMDB databases")
					}
					cancel()
				}
			}
		}
	}()
}

func (s *Service) Close() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	var err error
	if s.countryReader != nil {
		if e := s.countryReader.Close(); e != nil {
			err = e
		}
		s.countryReader = nil
	}
	if s.asnReader != nil {
		if e := s.asnReader.Close(); e != nil && err == nil {
			err = e
		}
		s.asnReader = nil
	}
	return err
}
