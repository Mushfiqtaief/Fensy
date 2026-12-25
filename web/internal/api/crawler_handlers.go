package api

import (
	"encoding/json"
	"net/http"

	"fensy-backend/internal/crawler"
	"fensy-backend/internal/store"
)

const CrawlerSettingsKey = "crawler_settings"

func (s *Server) handleAdminCrawlerStatus(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	if s.crawler == nil {
		writeJSON(w, http.StatusOK, crawler.Status{
			Stage:    "idle",
			Progress: "Crawler service unavailable",
			Settings: crawler.DefaultSettings(),
		})
		return
	}
	writeJSON(w, http.StatusOK, s.crawler.Status())
}

func (s *Server) handleAdminCrawlerSettings(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	var req crawler.Settings
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid JSON payload")
		return
	}
	norm := crawler.NormalizeSettings(req)
	if err := crawler.ValidateSettings(norm); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	encoded, _ := json.Marshal(norm)
	if _, err := s.store.SetAppConfig(CrawlerSettingsKey, string(encoded)); err != nil {
		writeError(w, http.StatusInternalServerError, "failed to save crawler settings")
		return
	}
	if s.crawler != nil {
		s.crawler.UpdateSettings(norm)
		s.audit(r, adm.Username, "crawler.settings", norm.OutputFilename, "Updated crawler settings")
		writeJSON(w, http.StatusOK, s.crawler.Status())
		return
	}
	s.audit(r, adm.Username, "crawler.settings", norm.OutputFilename, "Saved crawler settings")
	writeJSON(w, http.StatusOK, crawler.Status{Settings: norm})
}

func (s *Server) handleAdminCrawlerRun(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	if s.crawler == nil {
		writeError(w, http.StatusServiceUnavailable, "crawler service unavailable")
		return
	}
	if err := s.crawler.TriggerNow(); err != nil {
		writeError(w, http.StatusConflict, err.Error())
		return
	}
	s.audit(r, adm.Username, "crawler.run", s.crawler.Settings().OutputFilename, "Triggered manual crawl")
	writeJSON(w, http.StatusAccepted, map[string]any{
		"ok":     true,
		"status": s.crawler.Status(),
	})
}
