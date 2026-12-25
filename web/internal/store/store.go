package store

import (
	"crypto/rand"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"net/netip"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"golang.org/x/crypto/bcrypt"
	_ "modernc.org/sqlite"
)

var (
	ErrInvalidCredentials = errors.New("invalid username or password")
	ErrUserDisabled       = errors.New("account is disabled by administrator")
	ErrUserExpired        = errors.New("account has expired")
	ErrUserExists         = errors.New("username already exists")
	ErrRuleExists         = errors.New("access rule already exists")
	ErrNotFound           = errors.New("not found")
	ErrUnauthorized       = errors.New("unauthorized")
)

const (
	RuleTypeASN     = "asn"
	RuleTypeIPCIDR  = "ip_cidr"
	RuleTypeCountry = "country"
)

type Admin struct {
	ID        int64     `json:"id"`
	Username  string    `json:"username"`
	CreatedAt time.Time `json:"created_at"`
	UpdatedAt time.Time `json:"updated_at"`
}

type User struct {
	ID          int64      `json:"id"`
	Username    string     `json:"username"`
	DisplayName string     `json:"display_name"`
	IsActive    bool       `json:"is_active"`
	MaxDevices  int        `json:"max_devices"`
	Note        string     `json:"note"`
	ExpiresAt   *time.Time `json:"expires_at,omitempty"`
	LastSeenAt  *time.Time `json:"last_seen_at,omitempty"`
	CreatedAt   time.Time  `json:"created_at"`
	UpdatedAt   time.Time  `json:"updated_at"`
}

type UserSession struct {
	ID         int64     `json:"id"`
	UserID     int64     `json:"user_id"`
	DeviceName string    `json:"device_name"`
	DeviceID   string    `json:"device_id"`
	Platform   string    `json:"platform"`
	AppVersion string    `json:"app_version"`
	IPAddress  string    `json:"ip_address"`
	Revoked    bool      `json:"revoked"`
	ExpiresAt  time.Time `json:"expires_at"`
	LastSeenAt time.Time `json:"last_seen_at"`
	CreatedAt  time.Time `json:"created_at"`
}

type UserStats struct {
	TotalUsers    int `json:"total_users"`
	ActiveUsers   int `json:"active_users"`
	DisabledUsers int `json:"disabled_users"`
	Active24h     int `json:"active_24h"`
}

type Plugin struct {
	ID          string    `json:"id"`
	Name        string    `json:"name"`
	Version     string    `json:"version"`
	Category    string    `json:"category"`
	YamlContent string    `json:"yaml_content"`
	Sha256      string    `json:"sha256"`
	IsEnabled   bool      `json:"is_enabled"`
	SortOrder   int       `json:"sort_order"`
	CreatedAt   time.Time `json:"created_at"`
	UpdatedAt   time.Time `json:"updated_at"`
}

type AppConfigRecord struct {
	Key       string     `json:"key"`
	Content   string     `json:"content"`
	Sha256    string     `json:"sha256"`
	Version   int        `json:"version"`
	UpdatedAt *time.Time `json:"updated_at,omitempty"`
}

type AccessRule struct {
	ID        int64     `json:"id"`
	RuleType  string    `json:"rule_type"`
	Value     string    `json:"value"`
	Label     string    `json:"label"`
	IsEnabled bool      `json:"is_enabled"`
	CreatedAt time.Time `json:"created_at"`
	UpdatedAt time.Time `json:"updated_at"`
}

type LedgerEntry struct {
	Height       int64     `json:"height"`
	Scope        string    `json:"scope"`
	RevisionHash string    `json:"revision_hash"`
	PrevHash     string    `json:"prev_hash"`
	ChainHash    string    `json:"chain_hash"`
	CreatedAt    time.Time `json:"created_at"`
}

type HostedDatabaseMeta struct {
	Filename    string    `json:"filename"`
	DisplayName string    `json:"display_name"`
	IsFTP       bool      `json:"is_ftp"`
	UpdatedAt   time.Time `json:"updated_at"`
}

type AuditLog struct {
	ID        int64     `json:"id"`
	Actor     string    `json:"actor"`
	Action    string    `json:"action"`
	Target    string    `json:"target"`
	Detail    string    `json:"detail"`
	IPAddress string    `json:"ip_address"`
	CreatedAt time.Time `json:"created_at"`
}

type CreateUserInput struct {
	Username    string
	DisplayName string
	Password    string
	MaxDevices  int
	Note        string
	ExpiresAt   *time.Time
}

type UpdateUserInput struct {
	DisplayName    *string
	Password       *string
	IsActive       *bool
	MaxDevices     *int
	Note           *string
	ExpiresAt      *time.Time
	ClearExpiresAt bool
}

type Store struct {
	db *sql.DB
}

func NewToken() (string, error) {
	b := make([]byte, 32)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return hex.EncodeToString(b), nil
}

func HashToken(raw string) string {
	sum := sha256.Sum256([]byte(raw))
	return hex.EncodeToString(sum[:])
}

func formatTime(t time.Time) string {
	return t.UTC().Format(time.RFC3339)
}

func parseTime(raw string) (time.Time, error) {
	if raw == "" {
		return time.Time{}, errors.New("empty timestamp")
	}
	if t, err := time.Parse(time.RFC3339Nano, raw); err == nil {
		return t.UTC(), nil
	}
	if t, err := time.Parse(time.RFC3339, raw); err == nil {
		return t.UTC(), nil
	}
	return time.Parse("2006-01-02 15:04:05", raw)
}

func parseNullTime(ns sql.NullString) *time.Time {
	if !ns.Valid || strings.TrimSpace(ns.String) == "" {
		return nil
	}
	if t, err := parseTime(ns.String); err == nil {
		return &t
	}
	return nil
}

func Open(dbPath string) (*Store, error) {
	if dbPath != ":memory:" {
		dir := filepath.Dir(dbPath)
		if dir != "" && dir != "." {
			if err := os.MkdirAll(dir, 0o755); err != nil {
				return nil, fmt.Errorf("create db dir: %w", err)
			}
		}
	}

	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		return nil, fmt.Errorf("open sqlite: %w", err)
	}
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)

	for _, pragma := range []string{
		"PRAGMA journal_mode=WAL;",
		"PRAGMA busy_timeout=5000;",
		"PRAGMA foreign_keys=ON;",
	} {
		if _, err := db.Exec(pragma); err != nil {
			_ = db.Close()
			return nil, fmt.Errorf("exec %s: %w", pragma, err)
		}
	}

	s := &Store{db: db}
	if err := s.migrate(); err != nil {
		_ = db.Close()
		return nil, err
	}
	return s, nil
}

func (s *Store) Close() error {
	return s.db.Close()
}

func (s *Store) migrate() error {
	schema := `
CREATE TABLE IF NOT EXISTS admins (
	id INTEGER PRIMARY KEY AUTOINCREMENT,
	username TEXT NOT NULL UNIQUE COLLATE NOCASE,
	password_hash TEXT NOT NULL,
	created_at TEXT NOT NULL,
	updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS admin_sessions (
	id INTEGER PRIMARY KEY AUTOINCREMENT,
	admin_id INTEGER NOT NULL REFERENCES admins(id) ON DELETE CASCADE,
	token_hash TEXT NOT NULL UNIQUE,
	expires_at TEXT NOT NULL,
	created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS users (
	id INTEGER PRIMARY KEY AUTOINCREMENT,
	username TEXT NOT NULL UNIQUE COLLATE NOCASE,
	display_name TEXT NOT NULL DEFAULT '',
	password_hash TEXT NOT NULL,
	is_active INTEGER NOT NULL DEFAULT 1,
	max_devices INTEGER NOT NULL DEFAULT 3,
	note TEXT NOT NULL DEFAULT '',
	expires_at TEXT,
	last_seen_at TEXT,
	created_at TEXT NOT NULL,
	updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS user_sessions (
	id INTEGER PRIMARY KEY AUTOINCREMENT,
	user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
	token_hash TEXT NOT NULL UNIQUE,
	device_name TEXT NOT NULL DEFAULT '',
	device_id TEXT NOT NULL DEFAULT '',
	platform TEXT NOT NULL DEFAULT '',
	app_version TEXT NOT NULL DEFAULT '',
	ip_address TEXT NOT NULL DEFAULT '',
	revoked INTEGER NOT NULL DEFAULT 0,
	expires_at TEXT NOT NULL,
	last_seen_at TEXT NOT NULL,
	created_at TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_admin_sessions_token ON admin_sessions(token_hash);
CREATE INDEX IF NOT EXISTS idx_user_sessions_token ON user_sessions(token_hash);
CREATE INDEX IF NOT EXISTS idx_user_sessions_user ON user_sessions(user_id, revoked, expires_at);

CREATE TABLE IF NOT EXISTS plugins (
	id TEXT PRIMARY KEY,
	name TEXT NOT NULL,
	version TEXT NOT NULL DEFAULT '1.0.0',
	category TEXT NOT NULL DEFAULT 'MOVIE',
	yaml_content TEXT NOT NULL,
	sha256 TEXT NOT NULL,
	is_enabled INTEGER NOT NULL DEFAULT 1,
	sort_order INTEGER NOT NULL DEFAULT 0,
	created_at TEXT NOT NULL,
	updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS app_configs (
	key TEXT PRIMARY KEY,
	content TEXT NOT NULL,
	sha256 TEXT NOT NULL,
	version INTEGER NOT NULL DEFAULT 1,
	updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS access_rules (
	id INTEGER PRIMARY KEY AUTOINCREMENT,
	rule_type TEXT NOT NULL CHECK(rule_type IN ('asn', 'ip_cidr', 'country')),
	value TEXT NOT NULL,
	label TEXT NOT NULL DEFAULT '',
	is_enabled INTEGER NOT NULL DEFAULT 1,
	created_at TEXT NOT NULL,
	updated_at TEXT NOT NULL,
	UNIQUE(rule_type, value)
);

CREATE INDEX IF NOT EXISTS idx_access_rules_enabled ON access_rules(is_enabled, rule_type);

CREATE TABLE IF NOT EXISTS config_ledger (
	id INTEGER PRIMARY KEY AUTOINCREMENT,
	scope TEXT NOT NULL,
	revision_hash TEXT NOT NULL,
	prev_hash TEXT NOT NULL,
	chain_hash TEXT NOT NULL,
	created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS hosted_databases (
	filename TEXT PRIMARY KEY,
	display_name TEXT NOT NULL DEFAULT '',
	is_ftp INTEGER NOT NULL DEFAULT 0,
	updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS audit_logs (
	id INTEGER PRIMARY KEY AUTOINCREMENT,
	actor TEXT NOT NULL,
	action TEXT NOT NULL,
	target TEXT NOT NULL DEFAULT '',
	detail TEXT NOT NULL DEFAULT '',
	ip_address TEXT NOT NULL DEFAULT '',
	created_at TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_audit_logs_created ON audit_logs(created_at DESC, id DESC);
`
	if _, err := s.db.Exec(schema); err != nil {
		return fmt.Errorf("migrate schema: %w", err)
	}
	if err := s.ensurePluginCategoryColumn(); err != nil {
		return fmt.Errorf("migrate plugins category column: %w", err)
	}
	return nil
}

func (s *Store) ensurePluginCategoryColumn() error {
	rows, err := s.db.Query(`PRAGMA table_info(plugins)`)
	if err != nil {
		return err
	}
	defer rows.Close()
	hasCategory := false
	for rows.Next() {
		var cid int
		var name, ctype string
		var notnull int
		var dflt sql.NullString
		var pk int
		if err := rows.Scan(&cid, &name, &ctype, &notnull, &dflt, &pk); err != nil {
			return err
		}
		if strings.EqualFold(name, "category") {
			hasCategory = true
		}
	}
	if err := rows.Err(); err != nil {
		return err
	}
	if !hasCategory {
		if _, err := s.db.Exec(`ALTER TABLE plugins ADD COLUMN category TEXT NOT NULL DEFAULT 'MOVIE'`); err != nil {
			return err
		}
	}
	return nil
}

// EnsureDefaultAdmin seeds an initial admin account only when the admins table is empty.
func (s *Store) EnsureDefaultAdmin(username, password string) (bool, error) {
	username = strings.TrimSpace(username)
	if username == "" {
		username = "admin"
	}
	if password == "" {
		return false, errors.New("admin seed password must not be empty")
	}

	var count int
	if err := s.db.QueryRow("SELECT COUNT(*) FROM admins").Scan(&count); err != nil {
		return false, err
	}
	if count > 0 {
		return false, nil
	}

	hash, err := bcrypt.GenerateFromPassword([]byte(password), bcrypt.DefaultCost)
	if err != nil {
		return false, err
	}
	now := formatTime(time.Now())
	_, err = s.db.Exec(
		"INSERT INTO admins (username, password_hash, created_at, updated_at) VALUES (?, ?, ?, ?)",
		username, string(hash), now, now,
	)
	if err != nil {
		return false, err
	}
	return true, nil
}

func (s *Store) AuthenticateAdmin(username, password string) (Admin, error) {
	var adm Admin
	var passHash, createdRaw, updatedRaw string
	err := s.db.QueryRow(
		"SELECT id, username, password_hash, created_at, updated_at FROM admins WHERE username = ?",
		strings.TrimSpace(username),
	).Scan(&adm.ID, &adm.Username, &passHash, &createdRaw, &updatedRaw)
	if errors.Is(err, sql.ErrNoRows) {
		return Admin{}, ErrInvalidCredentials
	}
	if err != nil {
		return Admin{}, err
	}
	if err := bcrypt.CompareHashAndPassword([]byte(passHash), []byte(password)); err != nil {
		return Admin{}, ErrInvalidCredentials
	}
	adm.CreatedAt, _ = parseTime(createdRaw)
	adm.UpdatedAt, _ = parseTime(updatedRaw)
	return adm, nil
}

func (s *Store) CreateAdminSession(adminID int64, ttl time.Duration) (string, time.Time, error) {
	raw, err := NewToken()
	if err != nil {
		return "", time.Time{}, err
	}
	now := time.Now().UTC()
	exp := now.Add(ttl)
	_, err = s.db.Exec(
		"INSERT INTO admin_sessions (admin_id, token_hash, expires_at, created_at) VALUES (?, ?, ?, ?)",
		adminID, HashToken(raw), formatTime(exp), formatTime(now),
	)
	if err != nil {
		return "", time.Time{}, err
	}
	return raw, exp, nil
}

func (s *Store) ValidateAdminSession(rawToken string) (Admin, error) {
	if strings.TrimSpace(rawToken) == "" {
		return Admin{}, ErrUnauthorized
	}
	var adm Admin
	var expRaw, createdRaw, updatedRaw string
	err := s.db.QueryRow(`
		SELECT a.id, a.username, a.created_at, a.updated_at, s.expires_at
		FROM admin_sessions s
		JOIN admins a ON a.id = s.admin_id
		WHERE s.token_hash = ?
	`, HashToken(rawToken)).Scan(&adm.ID, &adm.Username, &createdRaw, &updatedRaw, &expRaw)
	if errors.Is(err, sql.ErrNoRows) {
		return Admin{}, ErrUnauthorized
	}
	if err != nil {
		return Admin{}, err
	}
	exp, err := parseTime(expRaw)
	if err != nil || !exp.After(time.Now().UTC()) {
		_, _ = s.db.Exec("DELETE FROM admin_sessions WHERE token_hash = ?", HashToken(rawToken))
		return Admin{}, ErrUnauthorized
	}
	adm.CreatedAt, _ = parseTime(createdRaw)
	adm.UpdatedAt, _ = parseTime(updatedRaw)
	return adm, nil
}

func (s *Store) DeleteAdminSession(rawToken string) error {
	_, err := s.db.Exec("DELETE FROM admin_sessions WHERE token_hash = ?", HashToken(rawToken))
	return err
}

func (s *Store) UpdateAdminPassword(adminID int64, currentPassword, newPassword string) error {
	if len(newPassword) < 6 {
		return errors.New("password must be at least 6 characters")
	}
	var passHash string
	err := s.db.QueryRow("SELECT password_hash FROM admins WHERE id = ?", adminID).Scan(&passHash)
	if errors.Is(err, sql.ErrNoRows) {
		return ErrNotFound
	}
	if err != nil {
		return err
	}
	if err := bcrypt.CompareHashAndPassword([]byte(passHash), []byte(currentPassword)); err != nil {
		return ErrInvalidCredentials
	}
	newHash, err := bcrypt.GenerateFromPassword([]byte(newPassword), bcrypt.DefaultCost)
	if err != nil {
		return err
	}
	_, err = s.db.Exec(
		"UPDATE admins SET password_hash = ?, updated_at = ? WHERE id = ?",
		string(newHash), formatTime(time.Now()), adminID,
	)
	return err
}

func (s *Store) CreateUser(in CreateUserInput) (User, error) {
	username := strings.TrimSpace(in.Username)
	if len(username) < 2 || len(username) > 64 {
		return User{}, errors.New("username must be between 2 and 64 characters")
	}
	if len(in.Password) < 4 {
		return User{}, errors.New("password must be at least 4 characters")
	}
	maxDev := in.MaxDevices
	if maxDev <= 0 {
		maxDev = 3
	}
	if maxDev > 50 {
		maxDev = 50
	}
	hash, err := bcrypt.GenerateFromPassword([]byte(in.Password), bcrypt.DefaultCost)
	if err != nil {
		return User{}, err
	}
	now := formatTime(time.Now())
	var expStr sql.NullString
	if in.ExpiresAt != nil {
		expStr = sql.NullString{String: formatTime(*in.ExpiresAt), Valid: true}
	}

	res, err := s.db.Exec(`
		INSERT INTO users (username, display_name, password_hash, is_active, max_devices, note, expires_at, created_at, updated_at)
		VALUES (?, ?, ?, 1, ?, ?, ?, ?, ?)
	`, username, strings.TrimSpace(in.DisplayName), string(hash), maxDev, strings.TrimSpace(in.Note), expStr, now, now)
	if err != nil {
		if strings.Contains(strings.ToLower(err.Error()), "unique") {
			return User{}, ErrUserExists
		}
		return User{}, err
	}
	id, err := res.LastInsertId()
	if err != nil {
		return User{}, err
	}
	return s.GetUser(id)
}

func scanUser(scanner interface{ Scan(dest ...any) error }) (User, error) {
	var u User
	var activeInt int
	var expNS, lastSeenNS sql.NullString
	var createdRaw, updatedRaw string
	err := scanner.Scan(
		&u.ID, &u.Username, &u.DisplayName, &activeInt, &u.MaxDevices,
		&u.Note, &expNS, &lastSeenNS, &createdRaw, &updatedRaw,
	)
	if err != nil {
		return User{}, err
	}
	u.IsActive = activeInt != 0
	u.ExpiresAt = parseNullTime(expNS)
	u.LastSeenAt = parseNullTime(lastSeenNS)
	u.CreatedAt, _ = parseTime(createdRaw)
	u.UpdatedAt, _ = parseTime(updatedRaw)
	return u, nil
}

func (s *Store) GetUser(id int64) (User, error) {
	row := s.db.QueryRow(`
		SELECT id, username, display_name, is_active, max_devices, note, expires_at, last_seen_at, created_at, updated_at
		FROM users WHERE id = ?
	`, id)
	u, err := scanUser(row)
	if errors.Is(err, sql.ErrNoRows) {
		return User{}, ErrNotFound
	}
	return u, err
}

func (s *Store) ListUsers(search string) ([]User, error) {
	q := strings.TrimSpace(search)
	var rows *sql.Rows
	var err error
	if q == "" {
		rows, err = s.db.Query(`
			SELECT id, username, display_name, is_active, max_devices, note, expires_at, last_seen_at, created_at, updated_at
			FROM users ORDER BY id DESC
		`)
	} else {
		like := "%" + q + "%"
		rows, err = s.db.Query(`
			SELECT id, username, display_name, is_active, max_devices, note, expires_at, last_seen_at, created_at, updated_at
			FROM users
			WHERE username LIKE ? OR display_name LIKE ? OR note LIKE ?
			ORDER BY id DESC
		`, like, like, like)
	}
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	users := make([]User, 0)
	for rows.Next() {
		u, err := scanUser(rows)
		if err != nil {
			return nil, err
		}
		users = append(users, u)
	}
	return users, rows.Err()
}

func (s *Store) UpdateUser(id int64, in UpdateUserInput) (User, error) {
	if _, err := s.GetUser(id); err != nil {
		return User{}, err
	}

	sets := []string{"updated_at = ?"}
	args := []any{formatTime(time.Now())}

	if in.DisplayName != nil {
		sets = append(sets, "display_name = ?")
		args = append(args, strings.TrimSpace(*in.DisplayName))
	}
	if in.Password != nil {
		if len(*in.Password) < 4 {
			return User{}, errors.New("password must be at least 4 characters")
		}
		hash, err := bcrypt.GenerateFromPassword([]byte(*in.Password), bcrypt.DefaultCost)
		if err != nil {
			return User{}, err
		}
		sets = append(sets, "password_hash = ?")
		args = append(args, string(hash))
	}
	if in.IsActive != nil {
		val := 0
		if *in.IsActive {
			val = 1
		}
		sets = append(sets, "is_active = ?")
		args = append(args, val)
	}
	if in.MaxDevices != nil {
		md := *in.MaxDevices
		if md <= 0 {
			md = 1
		}
		if md > 50 {
			md = 50
		}
		sets = append(sets, "max_devices = ?")
		args = append(args, md)
	}
	if in.Note != nil {
		sets = append(sets, "note = ?")
		args = append(args, strings.TrimSpace(*in.Note))
	}
	if in.ClearExpiresAt {
		sets = append(sets, "expires_at = NULL")
	} else if in.ExpiresAt != nil {
		sets = append(sets, "expires_at = ?")
		args = append(args, formatTime(*in.ExpiresAt))
	}

	args = append(args, id)
	query := fmt.Sprintf("UPDATE users SET %s WHERE id = ?", strings.Join(sets, ", "))
	if _, err := s.db.Exec(query, args...); err != nil {
		return User{}, err
	}
	if in.IsActive != nil && !*in.IsActive {
		_, _ = s.db.Exec("UPDATE user_sessions SET revoked = 1 WHERE user_id = ?", id)
	}
	return s.GetUser(id)
}

func (s *Store) DeleteUser(id int64) error {
	res, err := s.db.Exec("DELETE FROM users WHERE id = ?", id)
	if err != nil {
		return err
	}
	n, _ := res.RowsAffected()
	if n == 0 {
		return ErrNotFound
	}
	return nil
}

func (s *Store) CountUsersStats() (UserStats, error) {
	var stats UserStats
	cutoff := formatTime(time.Now().UTC().Add(-24 * time.Hour))
	err := s.db.QueryRow(`
		SELECT
			COUNT(*),
			COALESCE(SUM(CASE WHEN is_active = 1 THEN 1 ELSE 0 END), 0),
			COALESCE(SUM(CASE WHEN is_active = 0 THEN 1 ELSE 0 END), 0),
			COALESCE(SUM(CASE WHEN last_seen_at IS NOT NULL AND last_seen_at >= ? THEN 1 ELSE 0 END), 0)
		FROM users
	`, cutoff).Scan(&stats.TotalUsers, &stats.ActiveUsers, &stats.DisabledUsers, &stats.Active24h)
	return stats, err
}

func (s *Store) AuthenticateAppUser(username, password string) (User, error) {
	var u User
	var passHash string
	var activeInt int
	var expNS, lastSeenNS sql.NullString
	var createdRaw, updatedRaw string
	err := s.db.QueryRow(`
		SELECT id, username, display_name, password_hash, is_active, max_devices, note, expires_at, last_seen_at, created_at, updated_at
		FROM users WHERE username = ?
	`, strings.TrimSpace(username)).Scan(
		&u.ID, &u.Username, &u.DisplayName, &passHash, &activeInt, &u.MaxDevices,
		&u.Note, &expNS, &lastSeenNS, &createdRaw, &updatedRaw,
	)
	if errors.Is(err, sql.ErrNoRows) {
		return User{}, ErrInvalidCredentials
	}
	if err != nil {
		return User{}, err
	}
	if err := bcrypt.CompareHashAndPassword([]byte(passHash), []byte(password)); err != nil {
		return User{}, ErrInvalidCredentials
	}
	u.IsActive = activeInt != 0
	u.ExpiresAt = parseNullTime(expNS)
	u.LastSeenAt = parseNullTime(lastSeenNS)
	u.CreatedAt, _ = parseTime(createdRaw)
	u.UpdatedAt, _ = parseTime(updatedRaw)

	if !u.IsActive {
		return User{}, ErrUserDisabled
	}
	if u.ExpiresAt != nil && !u.ExpiresAt.After(time.Now().UTC()) {
		return User{}, ErrUserExpired
	}
	return u, nil
}

func (s *Store) CreateUserSession(
	userID int64,
	maxDevices int,
	deviceName, deviceID, platform, appVersion, ipAddress string,
	ttl time.Duration,
) (rawToken string, sessionID int64, expiresAt time.Time, evictedSessionIDs []int64, err error) {
	if maxDevices <= 0 {
		maxDevices = 3
	}

	tx, err := s.db.Begin()
	if err != nil {
		return "", 0, time.Time{}, nil, err
	}
	defer func() {
		if err != nil {
			_ = tx.Rollback()
		}
	}()

	now := time.Now().UTC()
	nowStr := formatTime(now)
	exp := now.Add(ttl)

	// Revoke oldest active sessions beyond maxDevices - 1 so the new session fits.
	rows, err := tx.Query(`
		SELECT id FROM user_sessions
		WHERE user_id = ? AND revoked = 0 AND expires_at > ?
		ORDER BY last_seen_at DESC, id DESC
	`, userID, nowStr)
	if err != nil {
		return "", 0, time.Time{}, nil, err
	}
	var activeIDs []int64
	for rows.Next() {
		var sid int64
		if scanErr := rows.Scan(&sid); scanErr != nil {
			rows.Close()
			return "", 0, time.Time{}, nil, scanErr
		}
		activeIDs = append(activeIDs, sid)
	}
	rows.Close()

	keep := maxDevices - 1
	if keep < 0 {
		keep = 0
	}
	if len(activeIDs) > keep {
		evictedSessionIDs = activeIDs[keep:]
		for _, eid := range evictedSessionIDs {
			if _, err = tx.Exec("UPDATE user_sessions SET revoked = 1 WHERE id = ?", eid); err != nil {
				return "", 0, time.Time{}, nil, err
			}
		}
	}

	rawToken, err = NewToken()
	if err != nil {
		return "", 0, time.Time{}, nil, err
	}
	res, err := tx.Exec(`
		INSERT INTO user_sessions (user_id, token_hash, device_name, device_id, platform, app_version, ip_address, revoked, expires_at, last_seen_at, created_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, 0, ?, ?, ?)
	`, userID, HashToken(rawToken), strings.TrimSpace(deviceName), strings.TrimSpace(deviceID),
		strings.TrimSpace(platform), strings.TrimSpace(appVersion), strings.TrimSpace(ipAddress),
		formatTime(exp), nowStr, nowStr)
	if err != nil {
		return "", 0, time.Time{}, nil, err
	}
	sessionID, err = res.LastInsertId()
	if err != nil {
		return "", 0, time.Time{}, nil, err
	}
	_, _ = tx.Exec("UPDATE users SET last_seen_at = ?, updated_at = ? WHERE id = ?", nowStr, nowStr, userID)

	if err = tx.Commit(); err != nil {
		return "", 0, time.Time{}, nil, err
	}
	return rawToken, sessionID, exp, evictedSessionIDs, nil
}

func (s *Store) ValidateUserSession(rawToken string) (UserSession, User, error) {
	if strings.TrimSpace(rawToken) == "" {
		return UserSession{}, User{}, ErrUnauthorized
	}
	var sess UserSession
	var u User
	var revokedInt, activeInt int
	var sessExpRaw, sessSeenRaw, sessCreatedRaw string
	var uExpNS, uSeenNS sql.NullString
	var uCreatedRaw, uUpdatedRaw string

	err := s.db.QueryRow(`
		SELECT
			s.id, s.user_id, s.device_name, s.device_id, s.platform, s.app_version, s.ip_address,
			s.revoked, s.expires_at, s.last_seen_at, s.created_at,
			u.id, u.username, u.display_name, u.is_active, u.max_devices, u.note,
			u.expires_at, u.last_seen_at, u.created_at, u.updated_at
		FROM user_sessions s
		JOIN users u ON u.id = s.user_id
		WHERE s.token_hash = ?
	`, HashToken(rawToken)).Scan(
		&sess.ID, &sess.UserID, &sess.DeviceName, &sess.DeviceID, &sess.Platform, &sess.AppVersion, &sess.IPAddress,
		&revokedInt, &sessExpRaw, &sessSeenRaw, &sessCreatedRaw,
		&u.ID, &u.Username, &u.DisplayName, &activeInt, &u.MaxDevices, &u.Note,
		&uExpNS, &uSeenNS, &uCreatedRaw, &uUpdatedRaw,
	)
	if errors.Is(err, sql.ErrNoRows) {
		return UserSession{}, User{}, ErrUnauthorized
	}
	if err != nil {
		return UserSession{}, User{}, err
	}

	sess.Revoked = revokedInt != 0
	sess.ExpiresAt, _ = parseTime(sessExpRaw)
	sess.LastSeenAt, _ = parseTime(sessSeenRaw)
	sess.CreatedAt, _ = parseTime(sessCreatedRaw)

	u.IsActive = activeInt != 0
	u.ExpiresAt = parseNullTime(uExpNS)
	u.LastSeenAt = parseNullTime(uSeenNS)
	u.CreatedAt, _ = parseTime(uCreatedRaw)
	u.UpdatedAt, _ = parseTime(uUpdatedRaw)

	now := time.Now().UTC()
	if sess.Revoked || !sess.ExpiresAt.After(now) {
		return UserSession{}, User{}, ErrUnauthorized
	}
	if !u.IsActive {
		return UserSession{}, User{}, ErrUserDisabled
	}
	if u.ExpiresAt != nil && !u.ExpiresAt.After(now) {
		return UserSession{}, User{}, ErrUserExpired
	}
	return sess, u, nil
}

func (s *Store) TouchSession(sessionID, userID int64, platform, device, appVersion, ip string) error {
	now := formatTime(time.Now())
	_, err := s.db.Exec(`
		UPDATE user_sessions
		SET last_seen_at = ?,
			platform = CASE WHEN ? != '' THEN ? ELSE platform END,
			device_name = CASE WHEN ? != '' THEN ? ELSE device_name END,
			app_version = CASE WHEN ? != '' THEN ? ELSE app_version END,
			ip_address = CASE WHEN ? != '' THEN ? ELSE ip_address END
		WHERE id = ?
	`, now, platform, platform, device, device, appVersion, appVersion, ip, ip, sessionID)
	if err != nil {
		return err
	}
	_, err = s.db.Exec("UPDATE users SET last_seen_at = ? WHERE id = ?", now, userID)
	return err
}

func (s *Store) RevokeSessionByToken(rawToken string) (int64, error) {
	if strings.TrimSpace(rawToken) == "" {
		return 0, nil
	}
	hash := HashToken(rawToken)
	var sessionID int64
	err := s.db.QueryRow("SELECT id FROM user_sessions WHERE token_hash = ?", hash).Scan(&sessionID)
	if errors.Is(err, sql.ErrNoRows) {
		return 0, nil
	}
	if err != nil {
		return 0, err
	}
	_, err = s.db.Exec("UPDATE user_sessions SET revoked = 1 WHERE id = ?", sessionID)
	return sessionID, err
}

func (s *Store) RevokeSessionByID(sessionID int64) error {
	_, err := s.db.Exec("UPDATE user_sessions SET revoked = 1 WHERE id = ?", sessionID)
	return err
}

func (s *Store) RevokeAllUserSessions(userID int64) error {
	_, err := s.db.Exec("UPDATE user_sessions SET revoked = 1 WHERE user_id = ?", userID)
	return err
}

func sha256Hex(raw string) string {
	sum := sha256.Sum256([]byte(raw))
	return hex.EncodeToString(sum[:])
}

func NormalizePluginCategory(raw string) string {
	switch strings.ToUpper(strings.ReplaceAll(strings.TrimSpace(raw), "_", "")) {
	case "LIVETV", "LIVE":
		return "LIVETV"
	default:
		return "MOVIE"
	}
}

func scanPlugin(scanner interface{ Scan(dest ...any) error }) (Plugin, error) {
	var p Plugin
	var enabledInt int
	var createdRaw, updatedRaw string
	err := scanner.Scan(
		&p.ID, &p.Name, &p.Version, &p.Category, &p.YamlContent, &p.Sha256,
		&enabledInt, &p.SortOrder, &createdRaw, &updatedRaw,
	)
	if err != nil {
		return Plugin{}, err
	}
	p.Category = NormalizePluginCategory(p.Category)
	p.IsEnabled = enabledInt != 0
	p.CreatedAt, _ = parseTime(createdRaw)
	p.UpdatedAt, _ = parseTime(updatedRaw)
	return p, nil
}

func (s *Store) ListPlugins(onlyEnabled bool) ([]Plugin, error) {
	query := `
		SELECT id, name, version, category, yaml_content, sha256, is_enabled, sort_order, created_at, updated_at
		FROM plugins`
	if onlyEnabled {
		query += ` WHERE is_enabled = 1`
	}
	query += ` ORDER BY sort_order ASC, name COLLATE NOCASE ASC, id ASC`

	rows, err := s.db.Query(query)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	out := make([]Plugin, 0)
	for rows.Next() {
		p, err := scanPlugin(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, p)
	}
	return out, rows.Err()
}

func (s *Store) GetPlugin(id string) (Plugin, error) {
	row := s.db.QueryRow(`
		SELECT id, name, version, category, yaml_content, sha256, is_enabled, sort_order, created_at, updated_at
		FROM plugins WHERE id = ?
	`, id)
	p, err := scanPlugin(row)
	if errors.Is(err, sql.ErrNoRows) {
		return Plugin{}, ErrNotFound
	}
	return p, err
}

func (s *Store) UpsertPlugin(id, name, version, category, yamlContent string, isEnabled bool, sortOrder int) (Plugin, error) {
	now := formatTime(time.Now())
	normCategory := NormalizePluginCategory(category)
	hash := sha256Hex(yamlContent)
	enabledInt := 0
	if isEnabled {
		enabledInt = 1
	}
	_, err := s.db.Exec(`
		INSERT INTO plugins (id, name, version, category, yaml_content, sha256, is_enabled, sort_order, created_at, updated_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(id) DO UPDATE SET
			name = excluded.name,
			version = excluded.version,
			category = excluded.category,
			yaml_content = excluded.yaml_content,
			sha256 = excluded.sha256,
			is_enabled = excluded.is_enabled,
			sort_order = excluded.sort_order,
			updated_at = excluded.updated_at
	`, id, name, version, normCategory, yamlContent, hash, enabledInt, sortOrder, now, now)
	if err != nil {
		return Plugin{}, err
	}
	_, _ = s.AppendConfigLedger("plugins", hash)
	return s.GetPlugin(id)
}

func (s *Store) DeletePlugin(id string) error {
	res, err := s.db.Exec("DELETE FROM plugins WHERE id = ?", id)
	if err != nil {
		return err
	}
	n, _ := res.RowsAffected()
	if n == 0 {
		return ErrNotFound
	}
	_, _ = s.AppendConfigLedger("plugins", sha256Hex("delete:"+id))
	return nil
}

func (s *Store) GetAppConfig(key string) (AppConfigRecord, error) {
	var rec AppConfigRecord
	var updatedRaw string
	err := s.db.QueryRow(`
		SELECT key, content, sha256, version, updated_at
		FROM app_configs WHERE key = ?
	`, key).Scan(&rec.Key, &rec.Content, &rec.Sha256, &rec.Version, &updatedRaw)
	if errors.Is(err, sql.ErrNoRows) {
		return AppConfigRecord{
			Key:     key,
			Content: "",
			Sha256:  sha256Hex(""),
			Version: 0,
		}, nil
	}
	if err != nil {
		return AppConfigRecord{}, err
	}
	if t, pErr := parseTime(updatedRaw); pErr == nil {
		rec.UpdatedAt = &t
	}
	return rec, nil
}

func (s *Store) SetAppConfig(key, content string) (AppConfigRecord, error) {
	now := formatTime(time.Now())
	hash := sha256Hex(content)
	_, err := s.db.Exec(`
		INSERT INTO app_configs (key, content, sha256, version, updated_at)
		VALUES (?, ?, ?, 1, ?)
		ON CONFLICT(key) DO UPDATE SET
			content = excluded.content,
			sha256 = excluded.sha256,
			version = app_configs.version + 1,
			updated_at = excluded.updated_at
	`, key, content, hash, now)
	if err != nil {
		return AppConfigRecord{}, err
	}
	if key == "mihomo_config" {
		_, _ = s.AppendConfigLedger("mihomo", hash)
	}
	return s.GetAppConfig(key)
}

var genesisLedgerHash = strings.Repeat("0", 64)

func (s *Store) LatestConfigLedger() (LedgerEntry, error) {
	var e LedgerEntry
	var createdRaw string
	err := s.db.QueryRow(`
		SELECT id, scope, revision_hash, prev_hash, chain_hash, created_at
		FROM config_ledger ORDER BY id DESC LIMIT 1
	`).Scan(&e.Height, &e.Scope, &e.RevisionHash, &e.PrevHash, &e.ChainHash, &createdRaw)
	if errors.Is(err, sql.ErrNoRows) {
		return LedgerEntry{
			Height:       0,
			Scope:        "genesis",
			RevisionHash: genesisLedgerHash,
			PrevHash:     genesisLedgerHash,
			ChainHash:    genesisLedgerHash,
			CreatedAt:    time.Now().UTC(),
		}, nil
	}
	if err != nil {
		return LedgerEntry{}, err
	}
	e.CreatedAt, _ = parseTime(createdRaw)
	return e, nil
}

func (s *Store) AppendConfigLedger(scope, revisionHash string) (LedgerEntry, error) {
	latest, err := s.LatestConfigLedger()
	if err != nil {
		return LedgerEntry{}, err
	}
	now := time.Now().UTC()
	prev := latest.ChainHash
	if prev == "" {
		prev = genesisLedgerHash
	}
	payload := fmt.Sprintf("%s|%s|%s|%d", prev, scope, revisionHash, now.Unix())
	chainHash := sha256Hex(payload)
	nowStr := formatTime(now)
	res, err := s.db.Exec(`
		INSERT INTO config_ledger (scope, revision_hash, prev_hash, chain_hash, created_at)
		VALUES (?, ?, ?, ?, ?)
	`, scope, revisionHash, prev, chainHash, nowStr)
	if err != nil {
		return LedgerEntry{}, err
	}
	id, err := res.LastInsertId()
	if err != nil {
		return LedgerEntry{}, err
	}
	return LedgerEntry{
		Height:       id,
		Scope:        scope,
		RevisionHash: revisionHash,
		PrevHash:     prev,
		ChainHash:    chainHash,
		CreatedAt:    now,
	}, nil
}

func NormalizeAccessRule(ruleType, value string) (string, string, error) {
	rt := strings.ToLower(strings.TrimSpace(ruleType))
	v := strings.TrimSpace(value)
	switch rt {
	case RuleTypeASN:
		v = strings.TrimPrefix(strings.ToUpper(v), "AS")
		n, err := strconv.ParseUint(strings.TrimSpace(v), 10, 32)
		if err != nil || n == 0 {
			return "", "", errors.New("ASN must be a positive number (e.g. AS13335 or 13335)")
		}
		return RuleTypeASN, fmt.Sprintf("AS%d", n), nil
	case RuleTypeIPCIDR:
		if strings.Contains(v, "/") {
			p, err := netip.ParsePrefix(v)
			if err != nil {
				return "", "", errors.New("invalid CIDR prefix (e.g. 103.108.140.0/22)")
			}
			return RuleTypeIPCIDR, p.Masked().String(), nil
		}
		addr, err := netip.ParseAddr(v)
		if err != nil {
			return "", "", errors.New("invalid IP address or CIDR (e.g. 1.2.3.4 or 10.0.0.0/8)")
		}
		return RuleTypeIPCIDR, netip.PrefixFrom(addr, addr.BitLen()).String(), nil
	case RuleTypeCountry:
		v = strings.ToUpper(v)
		if len(v) != 2 || v[0] < 'A' || v[0] > 'Z' || v[1] < 'A' || v[1] > 'Z' {
			return "", "", errors.New("country must be a 2-letter ISO 3166-1 code (e.g. BD, US)")
		}
		return RuleTypeCountry, v, nil
	default:
		return "", "", errors.New("rule_type must be 'asn', 'ip_cidr', or 'country'")
	}
}

func scanAccessRule(scanner interface{ Scan(dest ...any) error }) (AccessRule, error) {
	var r AccessRule
	var enabledInt int
	var createdRaw, updatedRaw string
	err := scanner.Scan(&r.ID, &r.RuleType, &r.Value, &r.Label, &enabledInt, &createdRaw, &updatedRaw)
	if err != nil {
		return AccessRule{}, err
	}
	r.IsEnabled = enabledInt != 0
	r.CreatedAt, _ = parseTime(createdRaw)
	r.UpdatedAt, _ = parseTime(updatedRaw)
	return r, nil
}

func (s *Store) ListAccessRules(onlyEnabled bool) ([]AccessRule, error) {
	query := `SELECT id, rule_type, value, label, is_enabled, created_at, updated_at FROM access_rules`
	if onlyEnabled {
		query += ` WHERE is_enabled = 1`
	}
	query += ` ORDER BY id DESC`
	rows, err := s.db.Query(query)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	out := make([]AccessRule, 0)
	for rows.Next() {
		r, err := scanAccessRule(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

func (s *Store) GetAccessRule(id int64) (AccessRule, error) {
	row := s.db.QueryRow(`
		SELECT id, rule_type, value, label, is_enabled, created_at, updated_at
		FROM access_rules WHERE id = ?
	`, id)
	r, err := scanAccessRule(row)
	if errors.Is(err, sql.ErrNoRows) {
		return AccessRule{}, ErrNotFound
	}
	return r, err
}

func (s *Store) CreateAccessRule(ruleType, value, label string, isEnabled bool) (AccessRule, error) {
	normType, normValue, err := NormalizeAccessRule(ruleType, value)
	if err != nil {
		return AccessRule{}, err
	}
	now := formatTime(time.Now())
	enabledInt := 0
	if isEnabled {
		enabledInt = 1
	}
	res, err := s.db.Exec(`
		INSERT INTO access_rules (rule_type, value, label, is_enabled, created_at, updated_at)
		VALUES (?, ?, ?, ?, ?, ?)
	`, normType, normValue, strings.TrimSpace(label), enabledInt, now, now)
	if err != nil {
		if strings.Contains(strings.ToLower(err.Error()), "unique") {
			return AccessRule{}, ErrRuleExists
		}
		return AccessRule{}, err
	}
	id, err := res.LastInsertId()
	if err != nil {
		return AccessRule{}, err
	}
	return s.GetAccessRule(id)
}

func (s *Store) UpdateAccessRule(id int64, value, label *string, isEnabled *bool) (AccessRule, error) {
	existing, err := s.GetAccessRule(id)
	if err != nil {
		return AccessRule{}, err
	}
	nextVal := existing.Value
	if value != nil {
		_, normVal, nErr := NormalizeAccessRule(existing.RuleType, *value)
		if nErr != nil {
			return AccessRule{}, nErr
		}
		nextVal = normVal
	}
	nextLabel := existing.Label
	if label != nil {
		nextLabel = strings.TrimSpace(*label)
	}
	nextEnabled := existing.IsEnabled
	if isEnabled != nil {
		nextEnabled = *isEnabled
	}
	enabledInt := 0
	if nextEnabled {
		enabledInt = 1
	}
	_, err = s.db.Exec(`
		UPDATE access_rules
		SET value = ?, label = ?, is_enabled = ?, updated_at = ?
		WHERE id = ?
	`, nextVal, nextLabel, enabledInt, formatTime(time.Now()), id)
	if err != nil {
		if strings.Contains(strings.ToLower(err.Error()), "unique") {
			return AccessRule{}, ErrRuleExists
		}
		return AccessRule{}, err
	}
	return s.GetAccessRule(id)
}

func (s *Store) DeleteAccessRule(id int64) error {
	res, err := s.db.Exec("DELETE FROM access_rules WHERE id = ?", id)
	if err != nil {
		return err
	}
	n, _ := res.RowsAffected()
	if n == 0 {
		return ErrNotFound
	}
	return nil
}

func (s *Store) EnsureAutoUser(deviceKey, deviceName, note string) (User, bool, error) {
	key := strings.TrimSpace(deviceKey)
	if key == "" {
		key = strings.TrimSpace(deviceName)
	}
	if key == "" {
		return User{}, false, errors.New("device identifier required for auto user")
	}

	sum := sha256.Sum256([]byte("fensy-auto:" + key))
	username := "auto_" + hex.EncodeToString(sum[:6])

	row := s.db.QueryRow(`
		SELECT id, username, display_name, is_active, max_devices, note, expires_at, last_seen_at, created_at, updated_at
		FROM users WHERE username = ?
	`, username)
	existing, err := scanUser(row)
	if err == nil {
		now := time.Now().UTC()
		if !existing.IsActive {
			return User{}, false, ErrUserDisabled
		}
		if existing.ExpiresAt != nil && !existing.ExpiresAt.After(now) {
			return User{}, false, ErrUserExpired
		}
		disp := existing.DisplayName
		if strings.TrimSpace(disp) == "" {
			disp = strings.TrimSpace(deviceName)
		}
		_, _ = s.db.Exec(`
			UPDATE users SET display_name = ?, note = ?, updated_at = ? WHERE id = ?
		`, disp, strings.TrimSpace(note), formatTime(now), existing.ID)
		updated, gErr := s.GetUser(existing.ID)
		if gErr != nil {
			return existing, false, nil
		}
		return updated, false, nil
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return User{}, false, err
	}

	randPass, err := NewToken()
	if err != nil {
		return User{}, false, err
	}
	hash, err := bcrypt.GenerateFromPassword([]byte(randPass), bcrypt.DefaultCost)
	if err != nil {
		return User{}, false, err
	}
	disp := strings.TrimSpace(deviceName)
	if disp == "" {
		disp = username
	}
	now := formatTime(time.Now())
	res, err := s.db.Exec(`
		INSERT INTO users (username, display_name, password_hash, is_active, max_devices, note, created_at, updated_at)
		VALUES (?, ?, ?, 1, 3, ?, ?, ?)
	`, username, disp, string(hash), strings.TrimSpace(note), now, now)
	if err != nil {
		if strings.Contains(strings.ToLower(err.Error()), "unique") {
			// Concurrent request inserted it; re-fetch safely.
			row2 := s.db.QueryRow(`
				SELECT id, username, display_name, is_active, max_devices, note, expires_at, last_seen_at, created_at, updated_at
				FROM users WHERE username = ?
			`, username)
			u2, err2 := scanUser(row2)
			if err2 == nil {
				if !u2.IsActive {
					return User{}, false, ErrUserDisabled
				}
				return u2, false, nil
			}
		}
		return User{}, false, err
	}
	id, err := res.LastInsertId()
	if err != nil {
		return User{}, false, err
	}
	created, err := s.GetUser(id)
	return created, true, err
}

func scanHostedDatabaseMeta(scanner interface{ Scan(dest ...any) error }) (HostedDatabaseMeta, error) {
	var m HostedDatabaseMeta
	var isFTPInt int
	var updatedRaw string
	if err := scanner.Scan(&m.Filename, &m.DisplayName, &isFTPInt, &updatedRaw); err != nil {
		return HostedDatabaseMeta{}, err
	}
	m.IsFTP = isFTPInt != 0
	m.UpdatedAt, _ = parseTime(updatedRaw)
	return m, nil
}

func (s *Store) ListHostedDatabaseMeta() (map[string]HostedDatabaseMeta, error) {
	rows, err := s.db.Query(`
		SELECT filename, display_name, is_ftp, updated_at
		FROM hosted_databases
	`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	out := make(map[string]HostedDatabaseMeta)
	for rows.Next() {
		m, scanErr := scanHostedDatabaseMeta(rows)
		if scanErr != nil {
			return nil, scanErr
		}
		out[m.Filename] = m
	}
	return out, rows.Err()
}

func (s *Store) GetHostedDatabaseMeta(filename string) (HostedDatabaseMeta, error) {
	row := s.db.QueryRow(`
		SELECT filename, display_name, is_ftp, updated_at
		FROM hosted_databases WHERE filename = ?
	`, strings.TrimSpace(filename))
	m, err := scanHostedDatabaseMeta(row)
	if errors.Is(err, sql.ErrNoRows) {
		return HostedDatabaseMeta{}, ErrNotFound
	}
	return m, err
}

func (s *Store) UpsertHostedDatabaseMeta(filename, displayName string, isFTP bool) (HostedDatabaseMeta, error) {
	clean := filepath.Base(strings.TrimSpace(filename))
	if clean == "" || clean == "." {
		return HostedDatabaseMeta{}, errors.New("filename must not be empty")
	}
	ftpInt := 0
	if isFTP {
		ftpInt = 1
	}
	now := formatTime(time.Now())
	_, err := s.db.Exec(`
		INSERT INTO hosted_databases (filename, display_name, is_ftp, updated_at)
		VALUES (?, ?, ?, ?)
		ON CONFLICT(filename) DO UPDATE SET
			display_name = excluded.display_name,
			is_ftp = excluded.is_ftp,
			updated_at = excluded.updated_at
	`, clean, strings.TrimSpace(displayName), ftpInt, now)
	if err != nil {
		return HostedDatabaseMeta{}, err
	}
	return s.GetHostedDatabaseMeta(clean)
}

func (s *Store) RenameHostedDatabaseMeta(oldFilename, newFilename string, displayName *string, isFTP *bool) (HostedDatabaseMeta, error) {
	oldClean := filepath.Base(strings.TrimSpace(oldFilename))
	newClean := filepath.Base(strings.TrimSpace(newFilename))
	if oldClean == "" || newClean == "" {
		return HostedDatabaseMeta{}, errors.New("filenames must not be empty")
	}

	existing, err := s.GetHostedDatabaseMeta(oldClean)
	nextDisplay := ""
	nextFTP := false
	if err == nil {
		nextDisplay = existing.DisplayName
		nextFTP = existing.IsFTP
	} else if !errors.Is(err, ErrNotFound) {
		return HostedDatabaseMeta{}, err
	}
	if displayName != nil {
		nextDisplay = strings.TrimSpace(*displayName)
	}
	if isFTP != nil {
		nextFTP = *isFTP
	}

	if oldClean != newClean {
		_, _ = s.db.Exec("DELETE FROM hosted_databases WHERE filename = ?", oldClean)
	}
	return s.UpsertHostedDatabaseMeta(newClean, nextDisplay, nextFTP)
}

func (s *Store) DeleteHostedDatabaseMeta(filename string) error {
	clean := filepath.Base(strings.TrimSpace(filename))
	if clean == "" {
		return nil
	}
	_, err := s.db.Exec("DELETE FROM hosted_databases WHERE filename = ?", clean)
	return err
}

func (s *Store) ListUserSessions(userID int64, limit int) ([]UserSession, error) {
	if limit <= 0 || limit > 200 {
		limit = 50
	}
	rows, err := s.db.Query(`
		SELECT id, user_id, device_name, device_id, platform, app_version, ip_address, revoked, expires_at, last_seen_at, created_at
		FROM user_sessions
		WHERE user_id = ?
		ORDER BY last_seen_at DESC, id DESC
		LIMIT ?
	`, userID, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	out := make([]UserSession, 0)
	for rows.Next() {
		var sess UserSession
		var revokedInt int
		var expRaw, seenRaw, createdRaw string
		if err := rows.Scan(
			&sess.ID, &sess.UserID, &sess.DeviceName, &sess.DeviceID, &sess.Platform,
			&sess.AppVersion, &sess.IPAddress, &revokedInt, &expRaw, &seenRaw, &createdRaw,
		); err != nil {
			return nil, err
		}
		sess.Revoked = revokedInt != 0
		sess.ExpiresAt, _ = parseTime(expRaw)
		sess.LastSeenAt, _ = parseTime(seenRaw)
		sess.CreatedAt, _ = parseTime(createdRaw)
		out = append(out, sess)
	}
	return out, rows.Err()
}

func (s *Store) CountPlugins() (total int, enabled int, err error) {
	err = s.db.QueryRow(`
		SELECT COUNT(*), COALESCE(SUM(CASE WHEN is_enabled = 1 THEN 1 ELSE 0 END), 0)
		FROM plugins
	`).Scan(&total, &enabled)
	return total, enabled, err
}

func (s *Store) RecordAudit(actor, action, target, detail, ip string) error {
	now := formatTime(time.Now())
	if len(detail) > 500 {
		detail = detail[:500]
	}
	_, err := s.db.Exec(`
		INSERT INTO audit_logs (actor, action, target, detail, ip_address, created_at)
		VALUES (?, ?, ?, ?, ?, ?)
	`, strings.TrimSpace(actor), strings.TrimSpace(action), strings.TrimSpace(target), strings.TrimSpace(detail), strings.TrimSpace(ip), now)
	if err != nil {
		return err
	}
	_, _ = s.db.Exec(`
		DELETE FROM audit_logs
		WHERE id <= COALESCE((SELECT id FROM audit_logs ORDER BY id DESC LIMIT 1 OFFSET 5000), 0)
	`)
	return nil
}

func (s *Store) ListAuditLogs(actionPrefix, search string, limit int) ([]AuditLog, error) {
	if limit <= 0 {
		limit = 100
	}
	if limit > 500 {
		limit = 500
	}
	var clauses []string
	var args []any

	if ap := strings.TrimSpace(actionPrefix); ap != "" {
		clauses = append(clauses, "action LIKE ?")
		args = append(args, ap+"%")
	}
	if q := strings.TrimSpace(search); q != "" {
		like := "%" + q + "%"
		clauses = append(clauses, "(actor LIKE ? OR action LIKE ? OR target LIKE ? OR detail LIKE ? OR ip_address LIKE ?)")
		args = append(args, like, like, like, like, like)
	}
	query := "SELECT id, actor, action, target, detail, ip_address, created_at FROM audit_logs"
	if len(clauses) > 0 {
		query += " WHERE " + strings.Join(clauses, " AND ")
	}
	query += " ORDER BY id DESC LIMIT ?"
	args = append(args, limit)

	rows, err := s.db.Query(query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	out := make([]AuditLog, 0)
	for rows.Next() {
		var a AuditLog
		var createdRaw string
		if err := rows.Scan(&a.ID, &a.Actor, &a.Action, &a.Target, &a.Detail, &a.IPAddress, &createdRaw); err != nil {
			return nil, err
		}
		a.CreatedAt, _ = parseTime(createdRaw)
		out = append(out, a)
	}
	return out, rows.Err()
}
