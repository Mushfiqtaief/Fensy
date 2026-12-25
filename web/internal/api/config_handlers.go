package api

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"

	"fensy-backend/internal/crawler"
	"fensy-backend/internal/store"
	"fensy-backend/internal/vault"
	"gopkg.in/yaml.v3"
)

const (
	mihomoConfigKey = "mihomo_config"
	maxDBUploadSize = 250 << 20 // 250 MB
)

var (
	pluginIDRegex     = regexp.MustCompile(`^[a-zA-Z0-9._-]+$`)
	uploadDBRegex     = regexp.MustCompile(`^[a-zA-Z0-9._-]+\.(db|db\.gz|db\.zst)$`)
	downloadDBRegex   = regexp.MustCompile(`^[a-zA-Z0-9._-]+\.(db|db\.gz|db\.zst|sha256)$`)
)

type HostedDatabaseDTO struct {
	Filename      string    `json:"filename"`
	DisplayName   string    `json:"display_name"`
	IsFTP         bool      `json:"is_ftp"`
	Encrypted     bool      `json:"encrypted"`
	LinkedPlugins []string  `json:"linked_plugins"`
	SizeBytes     int64     `json:"size_bytes"`
	Sha256        string    `json:"sha256"`
	DownloadURL   string    `json:"download_url"`
	ChecksumURL   string    `json:"checksum_url"`
	UpdatedAt     time.Time `json:"updated_at"`
}

func (s *Server) dbDir() string {
	base := s.dataDir
	if base == "" {
		base = "./data"
	}
	return filepath.Join(base, "db")
}

func (s *Server) baseURLForRequest(r *http.Request) string {
	if s.publicBaseURL != "" {
		return s.publicBaseURL
	}
	scheme := "http"
	if r.TLS != nil || strings.EqualFold(r.Header.Get("X-Forwarded-Proto"), "https") {
		scheme = "https"
	}
	return fmt.Sprintf("%s://%s", scheme, r.Host)
}

func parseAndValidatePluginYAML(raw string) (id, name, version, category string, err error) {
	if strings.TrimSpace(raw) == "" {
		return "", "", "", "", errors.New("yaml_content must not be empty")
	}
	var doc map[string]any
	if err := yaml.Unmarshal([]byte(raw), &doc); err != nil {
		return "", "", "", "", fmt.Errorf("invalid plugin YAML: %w", err)
	}
	if len(doc) == 0 {
		return "", "", "", "", errors.New("plugin YAML must be a key-value mapping")
	}
	id = strings.TrimSpace(fmt.Sprintf("%v", doc["id"]))
	if doc["id"] == nil || id == "" || id == "<nil>" {
		return "", "", "", "", errors.New("plugin YAML must define 'id'")
	}
	if strings.Contains(id, "..") || !pluginIDRegex.MatchString(id) {
		return "", "", "", "", errors.New("plugin 'id' may only contain letters, numbers, '.', '-', and '_'")
	}
	name = strings.TrimSpace(fmt.Sprintf("%v", doc["name"]))
	if doc["name"] == nil || name == "" || name == "<nil>" {
		return "", "", "", "", errors.New("plugin YAML must define 'name'")
	}
	version = "1.0.0"
	if doc["version"] != nil {
		v := strings.TrimSpace(fmt.Sprintf("%v", doc["version"]))
		if v != "" && v != "<nil>" {
			version = v
		}
	}
	category = "MOVIE"
	if doc["category"] != nil {
		rawCat := strings.ToUpper(strings.ReplaceAll(strings.TrimSpace(fmt.Sprintf("%v", doc["category"])), "_", ""))
		switch rawCat {
		case "", "<NIL>", "MOVIE", "MOVIES":
			category = "MOVIE"
		case "LIVETV", "LIVE":
			category = "LIVETV"
		default:
			return "", "", "", "", errors.New("plugin 'category' must be MOVIE or LIVETV")
		}
	}
	return id, name, version, category, nil
}

func injectPluginCategoryIntoYAML(rawYAML, category string) string {
	norm := store.NormalizePluginCategory(category)
	lines := strings.Split(strings.ReplaceAll(rawYAML, "\r\n", "\n"), "\n")
	replaced := false
	for i, line := range lines {
		trimmed := strings.TrimSpace(line)
		if strings.HasPrefix(trimmed, "category:") && !strings.HasPrefix(line, " ") && !strings.HasPrefix(line, "\t") {
			lines[i] = "category: " + norm
			replaced = true
			break
		}
	}
	if !replaced {
		insertAt := len(lines)
		for i, line := range lines {
			trimmed := strings.TrimSpace(line)
			if strings.HasPrefix(trimmed, "version:") || strings.HasPrefix(trimmed, "name:") {
				insertAt = i + 1
			}
		}
		out := make([]string, 0, len(lines)+1)
		out = append(out, lines[:insertAt]...)
		out = append(out, "category: "+norm)
		out = append(out, lines[insertAt:]...)
		lines = out
	}
	return strings.Join(lines, "\n")
}

func validateMihomoYAML(raw string) error {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return nil // Empty content resets clients to default direct Mihomo profile.
	}
	var doc map[string]any
	if err := yaml.Unmarshal([]byte(raw), &doc); err != nil {
		return fmt.Errorf("invalid Mihomo YAML: %w", err)
	}
	if doc == nil {
		return errors.New("Mihomo YAML must be a key-value mapping")
	}
	return nil
}

func computePluginsRevision(plugins []store.Plugin) string {
	h := sha256.New()
	for _, p := range plugins {
		_, _ = io.WriteString(h, p.ID)
		_, _ = io.WriteString(h, ":")
		_, _ = io.WriteString(h, p.Category)
		_, _ = io.WriteString(h, ":")
		_, _ = io.WriteString(h, p.Sha256)
		_, _ = io.WriteString(h, "\n")
	}
	return hex.EncodeToString(h.Sum(nil))
}

func (s *Server) handleAdminListPlugins(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	plugins, err := s.store.ListPlugins(false)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to load plugins")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"plugins":  plugins,
		"revision": computePluginsRevision(plugins),
	})
}

func (s *Server) handleAdminCreatePlugin(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	var req struct {
		YamlContent string `json:"yaml_content"`
		Category    string `json:"category"`
		IsEnabled   *bool  `json:"is_enabled"`
		SortOrder   int    `json:"sort_order"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid JSON payload")
		return
	}
	yamlStr := req.YamlContent
	if strings.TrimSpace(req.Category) != "" {
		yamlStr = injectPluginCategoryIntoYAML(yamlStr, req.Category)
	}
	id, name, version, category, err := parseAndValidatePluginYAML(yamlStr)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	enabled := true
	if req.IsEnabled != nil {
		enabled = *req.IsEnabled
	}
	plugin, err := s.store.UpsertPlugin(id, name, version, category, yamlStr, enabled, req.SortOrder)
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	s.hub.BroadcastEvent("config_updated", "plugins")
	s.audit(r, adm.Username, "plugin.create", plugin.ID, fmt.Sprintf("name=%s version=%s category=%s enabled=%v", plugin.Name, plugin.Version, plugin.Category, plugin.IsEnabled))
	writeJSON(w, http.StatusCreated, map[string]any{"plugin": plugin})
}

func (s *Server) handleAdminUpdatePlugin(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	targetID := strings.TrimSpace(r.PathValue("id"))
	if targetID == "" {
		writeError(w, http.StatusBadRequest, "missing plugin id")
		return
	}
	existing, err := s.store.GetPlugin(targetID)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeError(w, http.StatusNotFound, "plugin not found")
			return
		}
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}

	var req struct {
		YamlContent *string `json:"yaml_content"`
		Category    *string `json:"category"`
		IsEnabled   *bool   `json:"is_enabled"`
		SortOrder   *int    `json:"sort_order"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid JSON payload")
		return
	}

	yamlStr := existing.YamlContent
	if req.YamlContent != nil {
		yamlStr = *req.YamlContent
	}
	if req.Category != nil && strings.TrimSpace(*req.Category) != "" {
		yamlStr = injectPluginCategoryIntoYAML(yamlStr, *req.Category)
	}
	newID, name, version, category, err := parseAndValidatePluginYAML(yamlStr)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}

	enabled := existing.IsEnabled
	if req.IsEnabled != nil {
		enabled = *req.IsEnabled
	}
	sortOrder := existing.SortOrder
	if req.SortOrder != nil {
		sortOrder = *req.SortOrder
	}

	if newID != targetID {
		_ = s.store.DeletePlugin(targetID)
	}
	updated, err := s.store.UpsertPlugin(newID, name, version, category, yamlStr, enabled, sortOrder)
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	s.hub.BroadcastEvent("config_updated", "plugins")
	s.audit(r, adm.Username, "plugin.update", updated.ID, fmt.Sprintf("name=%s version=%s category=%s enabled=%v", updated.Name, updated.Version, updated.Category, updated.IsEnabled))
	writeJSON(w, http.StatusOK, map[string]any{"plugin": updated})
}

func (s *Server) handleAdminDeletePlugin(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	id := strings.TrimSpace(r.PathValue("id"))
	if id == "" {
		writeError(w, http.StatusBadRequest, "missing plugin id")
		return
	}
	if err := s.store.DeletePlugin(id); err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeError(w, http.StatusNotFound, "plugin not found")
			return
		}
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	s.hub.BroadcastEvent("config_updated", "plugins")
	s.audit(r, adm.Username, "plugin.delete", id, "Deleted plugin")
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleAdminGetMihomo(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	rec, err := s.store.GetAppConfig(mihomoConfigKey)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to load mihomo config")
		return
	}
	writeJSON(w, http.StatusOK, rec)
}

func (s *Server) handleAdminPutMihomo(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	var req struct {
		Content string `json:"content"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid JSON payload")
		return
	}
	if err := validateMihomoYAML(req.Content); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	rec, err := s.store.SetAppConfig(mihomoConfigKey, req.Content)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to save mihomo config")
		return
	}
	s.hub.BroadcastEvent("config_updated", "mihomo")
	s.audit(r, adm.Username, "core.update", "concord", fmt.Sprintf("version=%d bytes=%d", rec.Version, len(req.Content)))
	writeJSON(w, http.StatusOK, rec)
}

func stripArchiveExt(filename string) string {
	name := strings.TrimSuffix(filename, ".gz")
	name = strings.TrimSuffix(name, ".zst")
	return name
}

func isPluginLinkedToDB(plugin store.Plugin, filename string) bool {
	baseName := stripArchiveExt(filename)
	y := plugin.YamlContent
	if strings.Contains(y, "/api/app/db/"+filename) || strings.Contains(y, filename) {
		return true
	}
	if baseName != "" && baseName != filename && strings.Contains(y, baseName) {
		return true
	}
	return false
}

func isFilenameAutoFTP(filename string, linkedPlugins []store.Plugin) bool {
	lowerFile := strings.ToLower(filename)
	if strings.Contains(lowerFile, "ftp") || strings.Contains(lowerFile, "bdix") {
		return true
	}
	for _, p := range linkedPlugins {
		combined := strings.ToLower(p.ID + "\n" + p.Name + "\n" + p.YamlContent)
		if strings.Contains(combined, "ftp") ||
			strings.Contains(combined, "bdix") ||
			strings.Contains(combined, "is_ftp: true") ||
			strings.Contains(combined, "encrypted: true") {
			return true
		}
	}
	return false
}

func resolveDatabaseMeta(
	filename string,
	metaMap map[string]store.HostedDatabaseMeta,
	plugins []store.Plugin,
) (displayName string, isFTP bool, linkedIDs []string) {
	linkedIDs = make([]string, 0)
	for _, p := range plugins {
		if isPluginLinkedToDB(p, filename) {
			linkedIDs = append(linkedIDs, p.ID)
		}
	}
	if m, ok := metaMap[filename]; ok {
		return m.DisplayName, true, linkedIDs
	}
	return "", true, linkedIDs
}

func (s *Server) isDatabaseFTP(filename string) bool {
	return true
}

func rewritePluginDatabaseReferences(yamlContent, oldFilename, newFilename string) (string, bool) {
	updated := yamlContent
	oldShaURL := "/api/app/db/" + oldFilename + ".sha256"
	newShaURL := "/api/app/db/" + newFilename + ".sha256"
	oldDBURL := "/api/app/db/" + oldFilename
	newDBURL := "/api/app/db/" + newFilename

	updated = strings.ReplaceAll(updated, oldShaURL, newShaURL)
	updated = strings.ReplaceAll(updated, oldDBURL, newDBURL)

	oldBase := stripArchiveExt(oldFilename)
	newBase := stripArchiveExt(newFilename)
	if oldBase != "" && newBase != "" && oldBase != newBase {
		re := regexp.MustCompile(`(?m)^(\s*filename:\s*['"]?)` + regexp.QuoteMeta(oldBase) + `(['"]?\s*(?:#.*)?)$`)
		updated = re.ReplaceAllString(updated, `${1}`+newBase+`${2}`)
	}
	return updated, updated != yamlContent
}

func parseOptionalBoolForm(raw string) (bool, bool) {
	v := strings.TrimSpace(strings.ToLower(raw))
	if v == "" {
		return false, false
	}
	if b, err := strconv.ParseBool(v); err == nil {
		return b, true
	}
	return false, false
}

func (s *Server) buildDatabaseDTO(r *http.Request, filename string, sizeBytes int64, modTime time.Time) HostedDatabaseDTO {
	dir := s.dbDir()
	base := s.baseURLForRequest(r)
	metaMap, _ := s.store.ListHostedDatabaseMeta()
	plugins, _ := s.store.ListPlugins(false)
	displayName, isFTP, linkedIDs := resolveDatabaseMeta(filename, metaMap, plugins)
	shaHex := readOrComputeSidecarSHA(filepath.Join(dir, filename))
	return HostedDatabaseDTO{
		Filename:      filename,
		DisplayName:   displayName,
		IsFTP:         isFTP,
		Encrypted:     isFTP,
		LinkedPlugins: linkedIDs,
		SizeBytes:     sizeBytes,
		Sha256:        shaHex,
		DownloadURL:   fmt.Sprintf("%s/api/app/db/%s", base, filename),
		ChecksumURL:   fmt.Sprintf("%s/api/app/db/%s.sha256", base, filename),
		UpdatedAt:     modTime.UTC(),
	}
}

func (s *Server) handleAdminListDatabases(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	dir := s.dbDir()
	_ = os.MkdirAll(dir, 0o755)
	entries, err := os.ReadDir(dir)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to list databases")
		return
	}
	metaMap, _ := s.store.ListHostedDatabaseMeta()
	plugins, _ := s.store.ListPlugins(false)
	base := s.baseURLForRequest(r)
	out := make([]HostedDatabaseDTO, 0)
	for _, e := range entries {
		if e.IsDir() {
			continue
		}
		name := e.Name()
		if !uploadDBRegex.MatchString(name) {
			continue
		}
		info, iErr := e.Info()
		if iErr != nil {
			continue
		}
		shaHex := readOrComputeSidecarSHA(filepath.Join(dir, name))
		displayName, isFTP, linkedIDs := resolveDatabaseMeta(name, metaMap, plugins)
		out = append(out, HostedDatabaseDTO{
			Filename:      name,
			DisplayName:   displayName,
			IsFTP:         isFTP,
			Encrypted:     isFTP,
			LinkedPlugins: linkedIDs,
			SizeBytes:     info.Size(),
			Sha256:        shaHex,
			DownloadURL:   fmt.Sprintf("%s/api/app/db/%s", base, name),
			ChecksumURL:   fmt.Sprintf("%s/api/app/db/%s.sha256", base, name),
			UpdatedAt:     info.ModTime().UTC(),
		})
	}
	sort.Slice(out, func(i, j int) bool {
		return out[i].Filename < out[j].Filename
	})
	writeJSON(w, http.StatusOK, map[string]any{"databases": out})
}

func readOrComputeSidecarSHA(filePath string) string {
	shaPath := filePath + ".sha256"
	if data, err := os.ReadFile(shaPath); err == nil {
		fields := strings.Fields(string(data))
		if len(fields) > 0 && len(fields[0]) == 64 {
			return strings.ToLower(fields[0])
		}
	}
	f, err := os.Open(filePath)
	if err != nil {
		return ""
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return ""
	}
	digest := hex.EncodeToString(h.Sum(nil))
	_ = os.WriteFile(shaPath, []byte(fmt.Sprintf("%s  %s\n", digest, filepath.Base(filePath))), 0o644)
	return digest
}

func (s *Server) handleAdminUploadDatabase(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	r.Body = http.MaxBytesReader(w, r.Body, maxDBUploadSize)
	mr, err := r.MultipartReader()
	if err != nil {
		writeError(w, http.StatusBadRequest, "expected multipart/form-data upload")
		return
	}

	dir := s.dbDir()
	if err := os.MkdirAll(dir, 0o755); err != nil {
		writeError(w, http.StatusInternalServerError, "failed to prepare database directory")
		return
	}

	var (
		uploadedFilename string
		uploadedSize     int64
		uploadedDigest   string
		uploadedModTime  time.Time
		displayName      string
		hasDisplayName   bool
	)

	for {
		part, pErr := mr.NextPart()
		if pErr == io.EOF {
			break
		}
		if pErr != nil {
			writeError(w, http.StatusBadRequest, "upload interrupted or exceeded 250 MB limit")
			return
		}
		switch part.FormName() {
		case "display_name":
			b, _ := io.ReadAll(io.LimitReader(part, 256))
			_ = part.Close()
			displayName = strings.TrimSpace(string(b))
			hasDisplayName = true
		case "is_ftp":
			_ = part.Close()
		case "file":
			filename := filepath.Base(strings.TrimSpace(part.FileName()))
			if strings.Contains(filename, "..") || !uploadDBRegex.MatchString(filename) {
				_ = part.Close()
				writeError(w, http.StatusBadRequest, "filename must end with .db, .db.gz, or .db.zst and contain no special characters")
				return
			}

			finalPath := filepath.Join(dir, filename)
			tmpPath := finalPath + ".part"
			outFile, cErr := os.OpenFile(tmpPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o644)
			if cErr != nil {
				_ = part.Close()
				writeError(w, http.StatusInternalServerError, "failed to open destination file")
				return
			}

			hasher := sha256.New()
			written, copyErr := io.Copy(outFile, io.TeeReader(part, hasher))
			_ = outFile.Close()
			_ = part.Close()
			if copyErr != nil {
				_ = os.Remove(tmpPath)
				writeError(w, http.StatusBadRequest, fmt.Sprintf("failed to write upload: %v", copyErr))
				return
			}
			if err := os.Rename(tmpPath, finalPath); err != nil {
				_ = os.Remove(tmpPath)
				writeError(w, http.StatusInternalServerError, "failed to finalize uploaded database")
				return
			}

			digest := hex.EncodeToString(hasher.Sum(nil))
			shaContent := fmt.Sprintf("%s  %s\n", digest, filename)
			_ = os.WriteFile(finalPath+".sha256", []byte(shaContent), 0o644)

			info, _ := os.Stat(finalPath)
			modTime := time.Now().UTC()
			if info != nil {
				modTime = info.ModTime().UTC()
			}
			uploadedFilename = filename
			uploadedSize = written
			uploadedDigest = digest
			uploadedModTime = modTime
		default:
			_ = part.Close()
		}
	}

	if uploadedFilename == "" {
		writeError(w, http.StatusBadRequest, "missing 'file' form field")
		return
	}

	existingMeta, err := s.store.GetHostedDatabaseMeta(uploadedFilename)
	finalDisplay := ""
	if err == nil {
		finalDisplay = existingMeta.DisplayName
	}
	if hasDisplayName {
		finalDisplay = displayName
	}

	plugins, _ := s.store.ListPlugins(false)
	linkedIDs := make([]string, 0)
	for _, p := range plugins {
		if isPluginLinkedToDB(p, uploadedFilename) {
			linkedIDs = append(linkedIDs, p.ID)
		}
	}
	const finalIsFTP = true
	_, _ = s.store.UpsertHostedDatabaseMeta(uploadedFilename, finalDisplay, finalIsFTP)

	base := s.baseURLForRequest(r)
	s.audit(r, adm.Username, "db.upload", uploadedFilename, fmt.Sprintf("size=%d display=%s", uploadedSize, finalDisplay))
	writeJSON(w, http.StatusCreated, map[string]any{
		"database": HostedDatabaseDTO{
			Filename:      uploadedFilename,
			DisplayName:   finalDisplay,
			IsFTP:         finalIsFTP,
			Encrypted:     finalIsFTP,
			LinkedPlugins: linkedIDs,
			SizeBytes:     uploadedSize,
			Sha256:        uploadedDigest,
			DownloadURL:   fmt.Sprintf("%s/api/app/db/%s", base, uploadedFilename),
			ChecksumURL:   fmt.Sprintf("%s/api/app/db/%s.sha256", base, uploadedFilename),
			UpdatedAt:     uploadedModTime,
		},
	})
}

func (s *Server) handleAdminUpdateDatabase(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	filename := filepath.Base(strings.TrimSpace(r.PathValue("filename")))
	if strings.Contains(filename, "..") || !uploadDBRegex.MatchString(filename) {
		writeError(w, http.StatusBadRequest, "invalid database filename")
		return
	}
	target := filepath.Join(s.dbDir(), filename)
	info, err := os.Stat(target)
	if err != nil || info.IsDir() {
		writeError(w, http.StatusNotFound, "database not found")
		return
	}

	var req struct {
		DisplayName *string `json:"display_name"`
		IsFTP       *bool   `json:"is_ftp"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid JSON payload")
		return
	}

	metaMap, _ := s.store.ListHostedDatabaseMeta()
	plugins, _ := s.store.ListPlugins(false)
	curDisplay, curFTP, _ := resolveDatabaseMeta(filename, metaMap, plugins)
	nextDisplay := curDisplay
	nextFTP := curFTP
	if req.DisplayName != nil {
		nextDisplay = strings.TrimSpace(*req.DisplayName)
	}
	if req.IsFTP != nil {
		nextFTP = *req.IsFTP
	}

	if _, err := s.store.UpsertHostedDatabaseMeta(filename, nextDisplay, nextFTP); err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	if req.IsFTP != nil && nextFTP != curFTP {
		s.hub.BroadcastEvent("config_updated", "plugins")
	}

	s.audit(r, adm.Username, "db.update", filename, fmt.Sprintf("display=%s ftp=%v", nextDisplay, nextFTP))
	writeJSON(w, http.StatusOK, map[string]any{
		"database": s.buildDatabaseDTO(r, filename, info.Size(), info.ModTime()),
	})
}

func (s *Server) handleAdminRenameDatabase(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	oldFilename := filepath.Base(strings.TrimSpace(r.PathValue("filename")))
	if strings.Contains(oldFilename, "..") || !uploadDBRegex.MatchString(oldFilename) {
		writeError(w, http.StatusBadRequest, "invalid source database filename")
		return
	}
	oldPath := filepath.Join(s.dbDir(), oldFilename)
	oldInfo, err := os.Stat(oldPath)
	if err != nil || oldInfo.IsDir() {
		writeError(w, http.StatusNotFound, "database not found")
		return
	}

	var req struct {
		NewFilename      string  `json:"new_filename"`
		DisplayName      *string `json:"display_name"`
		IsFTP            *bool   `json:"is_ftp"`
		UpdateReferences *bool   `json:"update_references"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid JSON payload")
		return
	}

	rawNew := strings.TrimSpace(req.NewFilename)
	if rawNew == "" {
		rawNew = oldFilename
	}
	if strings.Contains(rawNew, "/") || strings.Contains(rawNew, `\`) || strings.Contains(rawNew, "..") {
		writeError(w, http.StatusBadRequest, "new_filename must be a plain filename without path separators")
		return
	}
	newFilename := filepath.Base(rawNew)
	if !uploadDBRegex.MatchString(newFilename) {
		writeError(w, http.StatusBadRequest, "new_filename must end with .db, .db.gz, or .db.zst and contain only letters, numbers, '.', '-', '_'")
		return
	}

	metaMap, _ := s.store.ListHostedDatabaseMeta()
	plugins, _ := s.store.ListPlugins(false)
	curDisplay, curFTP, _ := resolveDatabaseMeta(oldFilename, metaMap, plugins)
	nextDisplay := curDisplay
	if req.DisplayName != nil {
		nextDisplay = strings.TrimSpace(*req.DisplayName)
	}
	nextFTP := curFTP
	if req.IsFTP != nil {
		nextFTP = *req.IsFTP
	}

	newPath := filepath.Join(s.dbDir(), newFilename)
	if newFilename != oldFilename {
		if _, statErr := os.Stat(newPath); statErr == nil {
			writeError(w, http.StatusConflict, "a database with the target filename already exists")
			return
		}
		if err := os.Rename(oldPath, newPath); err != nil {
			writeError(w, http.StatusInternalServerError, fmt.Sprintf("failed to rename database file: %v", err))
			return
		}
		oldShaPath := oldPath + ".sha256"
		newShaPath := newPath + ".sha256"
		digest := readOrComputeSidecarSHA(newPath)
		_ = os.Remove(oldShaPath)
		if digest != "" {
			_ = os.WriteFile(newShaPath, []byte(fmt.Sprintf("%s  %s\n", digest, newFilename)), 0o644)
		}
	}

	if _, err := s.store.RenameHostedDatabaseMeta(oldFilename, newFilename, &nextDisplay, &nextFTP); err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}

	updateRefs := true
	if req.UpdateReferences != nil {
		updateRefs = *req.UpdateReferences
	}
	updatedPlugins := make([]string, 0)
	crawlerUpdated := false

	if updateRefs && newFilename != oldFilename {
		for _, p := range plugins {
			nextYaml, changed := rewritePluginDatabaseReferences(p.YamlContent, oldFilename, newFilename)
			if !changed {
				continue
			}
			id, name, version, category, pErr := parseAndValidatePluginYAML(nextYaml)
			if pErr != nil {
				continue
			}
			if _, uErr := s.store.UpsertPlugin(id, name, version, category, nextYaml, p.IsEnabled, p.SortOrder); uErr == nil {
				updatedPlugins = append(updatedPlugins, id)
			}
		}

		if s.crawler != nil && strings.HasSuffix(newFilename, ".db.gz") {
			curSettings := s.crawler.Settings()
			if curSettings.OutputFilename == oldFilename {
				curSettings.OutputFilename = newFilename
				norm := crawler.NormalizeSettings(curSettings)
				if crawler.ValidateSettings(norm) == nil {
					encoded, _ := json.Marshal(norm)
					_, _ = s.store.SetAppConfig(CrawlerSettingsKey, string(encoded))
					s.crawler.UpdateSettings(norm)
					crawlerUpdated = true
				}
			}
		}
	}

	if len(updatedPlugins) > 0 || newFilename != oldFilename || (req.IsFTP != nil && nextFTP != curFTP) {
		s.hub.BroadcastEvent("config_updated", "plugins")
	}

	finalInfo, _ := os.Stat(newPath)
	sizeBytes := oldInfo.Size()
	modTime := time.Now().UTC()
	if finalInfo != nil {
		sizeBytes = finalInfo.Size()
		modTime = finalInfo.ModTime().UTC()
	}

	s.audit(r, adm.Username, "db.rename", newFilename, fmt.Sprintf("from=%s display=%s plugins_updated=%d", oldFilename, nextDisplay, len(updatedPlugins)))
	writeJSON(w, http.StatusOK, map[string]any{
		"database":        s.buildDatabaseDTO(r, newFilename, sizeBytes, modTime),
		"updated_plugins": updatedPlugins,
		"crawler_updated": crawlerUpdated,
	})
}

func (s *Server) handleAdminDeleteDatabase(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	filename := filepath.Base(strings.TrimSpace(r.PathValue("filename")))
	if strings.Contains(filename, "..") || !uploadDBRegex.MatchString(filename) {
		writeError(w, http.StatusBadRequest, "invalid database filename")
		return
	}
	target := filepath.Join(s.dbDir(), filename)
	if _, err := os.Stat(target); errors.Is(err, os.ErrNotExist) {
		writeError(w, http.StatusNotFound, "database not found")
		return
	}
	if err := os.Remove(target); err != nil {
		writeError(w, http.StatusInternalServerError, "failed to remove database")
		return
	}
	_ = os.Remove(target + ".sha256")
	_ = s.store.DeleteHostedDatabaseMeta(filename)
	s.audit(r, adm.Username, "db.delete", filename, "Deleted hosted database")
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) writeSealedAppPayload(w http.ResponseWriter, r *http.Request, scope string, payload any) {
	clientPub := strings.TrimSpace(r.Header.Get("X-Fensy-Client-PubKey"))
	clientNonce := strings.TrimSpace(r.Header.Get("X-Fensy-Client-Nonce"))
	if clientPub == "" || clientNonce == "" {
		writeError(w, http.StatusBadRequest, "encrypted handshake headers required (X-Fensy-Client-PubKey, X-Fensy-Client-Nonce)")
		return
	}

	token := extractBearer(r)
	if token == "" {
		token = extractAdminToken(r)
	}
	if token == "" {
		writeError(w, http.StatusUnauthorized, "session token required for sealed config delivery")
		return
	}

	plainBytes, err := json.Marshal(payload)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to encode payload")
		return
	}
	ledger, err := s.store.LatestConfigLedger()
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to read config ledger")
		return
	}

	env, err := s.vault.Seal(
		scope,
		token,
		clientPub,
		clientNonce,
		plainBytes,
		ledger.Height,
		ledger.PrevHash,
		ledger.ChainHash,
	)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}

	w.Header().Set("Cache-Control", "no-store")
	writeJSON(w, http.StatusOK, env)
}

func (s *Server) handleAdminVaultStatus(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	ledger, err := s.store.LatestConfigLedger()
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to read config ledger")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"version":         vault.Version,
		"alg":             vault.Algorithm,
		"signing_pub_key": s.vault.PublicKeyBase64(),
		"fingerprint":     s.vault.Fingerprint(),
		"chain_height":    ledger.Height,
		"chain_scope":     ledger.Scope,
		"chain_hash":      ledger.ChainHash,
		"prev_hash":       ledger.PrevHash,
		"updated_at":      ledger.CreatedAt,
	})
}

func (s *Server) handleAppPlugins(w http.ResponseWriter, r *http.Request) {
	plugins, err := s.store.ListPlugins(true)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to load plugins")
		return
	}
	s.writeSealedAppPayload(w, r, "plugins", map[string]any{
		"revision": computePluginsRevision(plugins),
		"plugins":  plugins,
	})
}

func (s *Server) handleAppMihomo(w http.ResponseWriter, r *http.Request) {
	rec, err := s.store.GetAppConfig(mihomoConfigKey)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to load mihomo config")
		return
	}
	s.writeSealedAppPayload(w, r, "mihomo", rec)
}

func (s *Server) handleAppBundle(w http.ResponseWriter, r *http.Request) {
	plugins, err := s.store.ListPlugins(true)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to load plugins")
		return
	}
	mihomo, err := s.store.GetAppConfig(mihomoConfigKey)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to load mihomo config")
		return
	}
	s.writeSealedAppPayload(w, r, "bundle", map[string]any{
		"plugins_revision": computePluginsRevision(plugins),
		"plugins":          plugins,
		"mihomo":           mihomo,
	})
}

func (s *Server) handleAppDownloadDatabase(w http.ResponseWriter, r *http.Request) {
	filename := filepath.Base(strings.TrimSpace(r.PathValue("filename")))
	if strings.Contains(filename, "..") || !downloadDBRegex.MatchString(filename) {
		writeError(w, http.StatusBadRequest, "invalid filename")
		return
	}
	target := filepath.Join(s.dbDir(), filename)
	info, err := os.Stat(target)
	if err != nil || info.IsDir() {
		writeError(w, http.StatusNotFound, "file not found")
		return
	}
	if strings.HasSuffix(filename, ".sha256") {
		baseDBName := strings.TrimSuffix(filename, ".sha256")
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		w.Header().Set("Cache-Control", "no-cache")
		digest := readOrComputeSidecarSHA(filepath.Join(s.dbDir(), baseDBName))
		if digest == "" {
			writeError(w, http.StatusNotFound, "checksum not found")
			return
		}
		_, _ = io.WriteString(w, digest+"\n")
		return
	}

	// All hosted databases are always sealed over FSVDB1 so neither rooted
	// devices nor network observers can inspect raw catalogs or FTP metadata.
	clientPub := strings.TrimSpace(r.Header.Get("X-Fensy-Client-PubKey"))
	clientNonce := strings.TrimSpace(r.Header.Get("X-Fensy-Client-Nonce"))
	if clientPub == "" || clientNonce == "" {
		writeError(w, http.StatusBadRequest, "encrypted handshake headers required for database (X-Fensy-Client-PubKey, X-Fensy-Client-Nonce)")
		return
	}
	token := extractBearer(r)
	if token == "" {
		token = extractAdminToken(r)
	}
	if token == "" {
		writeError(w, http.StatusUnauthorized, "session token required for encrypted database delivery")
		return
	}

	f, openErr := os.Open(target)
	if openErr != nil {
		writeError(w, http.StatusInternalServerError, "failed to open database")
		return
	}
	defer f.Close()

	plainSha := readOrComputeSidecarSHA(target)
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("X-Fensy-DB-Encrypted", vault.DBStreamMagic)
	w.Header().Set("X-Fensy-DB-Scope", "ftp")
	w.Header().Set("Cache-Control", "no-store")
	if err := s.vault.StreamSeal(w, f, info.Size(), plainSha, "ftp", token, clientPub, clientNonce, true); err != nil {
		w.Header().Del("X-Fensy-DB-Encrypted")
		w.Header().Del("X-Fensy-DB-Scope")
		writeError(w, http.StatusBadRequest, err.Error())
	}
}
