package api

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/netip"
	"strings"
	"time"

	"fensy-backend/internal/geoip"
	"fensy-backend/internal/store"
)

const GeoSettingsKey = "geo_settings"

type AccessMatch struct {
	Allowed bool
	Rule    *store.AccessRule
	Lookup  geoip.LookupResult
}

func (s *Server) evaluateIPAccess(ipStr string) AccessMatch {
	trimmed := strings.TrimSpace(ipStr)
	match := AccessMatch{}
	if s.geo != nil {
		match.Lookup = s.geo.Lookup(trimmed)
	} else {
		match.Lookup = geoip.LookupResult{IP: trimmed}
	}

	rules, err := s.store.ListAccessRules(true)
	if err != nil || len(rules) == 0 {
		return match
	}

	addr, addrErr := netip.ParseAddr(trimmed)

	// 1. Direct IP / CIDR match takes precedence (no MMDB dependency).
	if addrErr == nil {
		for i := range rules {
			r := &rules[i]
			if r.RuleType != store.RuleTypeIPCIDR {
				continue
			}
			prefix, pErr := netip.ParsePrefix(r.Value)
			if pErr == nil && prefix.Contains(addr) {
				cp := *r
				match.Allowed = true
				match.Rule = &cp
				return match
			}
		}
	}

	// 2. ASN match via offline GeoLite2-ASN.mmdb.
	if match.Lookup.ASN > 0 {
		asnVal := fmt.Sprintf("AS%d", match.Lookup.ASN)
		for i := range rules {
			r := &rules[i]
			if r.RuleType == store.RuleTypeASN && strings.EqualFold(r.Value, asnVal) {
				cp := *r
				match.Allowed = true
				match.Rule = &cp
				return match
			}
		}
	}

	// 3. Country ISO code match via offline country.mmdb.
	if match.Lookup.CountryCode != "" {
		for i := range rules {
			r := &rules[i]
			if r.RuleType == store.RuleTypeCountry && strings.EqualFold(r.Value, match.Lookup.CountryCode) {
				cp := *r
				match.Allowed = true
				match.Rule = &cp
				return match
			}
		}
	}

	return match
}

func (s *Server) handleAppAutoLogin(w http.ResponseWriter, r *http.Request) {
	ip := clientIP(r)
	if !s.limiter.allow("autologin:" + ip) {
		writeError(w, http.StatusTooManyRequests, "too many auto-login checks, please wait a few minutes")
		return
	}

	var req struct {
		DeviceName string `json:"device_name"`
		DeviceID   string `json:"device_id"`
		Platform   string `json:"platform"`
		AppVersion string `json:"app_version"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid JSON payload")
		return
	}

	match := s.evaluateIPAccess(ip)
	if !match.Allowed || match.Rule == nil {
		writeJSON(w, http.StatusOK, map[string]any{
			"allowed": false,
		})
		return
	}

	deviceKey := strings.TrimSpace(req.DeviceID)
	if deviceKey == "" {
		deviceKey = strings.TrimSpace(req.DeviceName) + "|" + ip
	}

	ruleLabel := match.Rule.Value
	if match.Rule.Label != "" {
		ruleLabel = fmt.Sprintf("%s (%s)", match.Rule.Value, match.Rule.Label)
	}
	var geoBits []string
	if match.Lookup.CountryCode != "" {
		geoBits = append(geoBits, match.Lookup.CountryCode)
	}
	if match.Lookup.ASN > 0 {
		if match.Lookup.ASNOrg != "" {
			geoBits = append(geoBits, fmt.Sprintf("AS%d %s", match.Lookup.ASN, match.Lookup.ASNOrg))
		} else {
			geoBits = append(geoBits, fmt.Sprintf("AS%d", match.Lookup.ASN))
		}
	}
	geoDetail := ""
	if len(geoBits) > 0 {
		geoDetail = " [" + strings.Join(geoBits, " · ") + "]"
	}
	note := fmt.Sprintf("Auto-allowed via %s | IP %s%s", ruleLabel, ip, geoDetail)
	if len(note) > 200 {
		note = note[:200]
	}

	user, _, err := s.store.EnsureAutoUser(deviceKey, req.DeviceName, note)
	if err != nil {
		switch {
		case errors.Is(err, store.ErrUserDisabled):
			writeError(w, http.StatusForbidden, "your account has been disabled by an administrator")
		case errors.Is(err, store.ErrUserExpired):
			writeError(w, http.StatusForbidden, "your account has expired")
		default:
			writeError(w, http.StatusInternalServerError, "failed to provision auto user")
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
	s.hub.Notify()

	writeJSON(w, http.StatusOK, map[string]any{
		"allowed":      true,
		"matched_rule": match.Rule,
		"token":        token,
		"expires_at":   exp,
		"quic_addr":    s.quicPublicAddr,
		"user": map[string]any{
			"id":           user.ID,
			"username":     user.Username,
			"display_name": user.DisplayName,
		},
	})
}

func (s *Server) handleAdminListAccessRules(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	rules, err := s.store.ListAccessRules(false)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to load access rules")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"rules": rules})
}

func (s *Server) handleAdminCreateAccessRule(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	var req struct {
		RuleType  string `json:"rule_type"`
		Value     string `json:"value"`
		Label     string `json:"label"`
		IsEnabled *bool  `json:"is_enabled"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid JSON payload")
		return
	}
	enabled := true
	if req.IsEnabled != nil {
		enabled = *req.IsEnabled
	}
	rule, err := s.store.CreateAccessRule(req.RuleType, req.Value, req.Label, enabled)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, store.ErrRuleExists) {
			status = http.StatusConflict
		}
		writeError(w, status, err.Error())
		return
	}
	s.audit(r, adm.Username, "access.create", rule.Value, fmt.Sprintf("type=%s enabled=%v", rule.RuleType, rule.IsEnabled))
	writeJSON(w, http.StatusCreated, map[string]any{"rule": rule})
}

func (s *Server) handleAdminUpdateAccessRule(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	id, err := parseIDParam(r, "id")
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid rule id")
		return
	}
	var req struct {
		Value     *string `json:"value"`
		Label     *string `json:"label"`
		IsEnabled *bool   `json:"is_enabled"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid JSON payload")
		return
	}
	rule, err := s.store.UpdateAccessRule(id, req.Value, req.Label, req.IsEnabled)
	if err != nil {
		switch {
		case errors.Is(err, store.ErrNotFound):
			writeError(w, http.StatusNotFound, "access rule not found")
		case errors.Is(err, store.ErrRuleExists):
			writeError(w, http.StatusConflict, err.Error())
		default:
			writeError(w, http.StatusBadRequest, err.Error())
		}
		return
	}
	s.audit(r, adm.Username, "access.update", rule.Value, fmt.Sprintf("type=%s enabled=%v", rule.RuleType, rule.IsEnabled))
	writeJSON(w, http.StatusOK, map[string]any{"rule": rule})
}

func (s *Server) handleAdminDeleteAccessRule(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	id, err := parseIDParam(r, "id")
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid rule id")
		return
	}
	if err := s.store.DeleteAccessRule(id); err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeError(w, http.StatusNotFound, "access rule not found")
			return
		}
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	s.audit(r, adm.Username, "access.delete", fmt.Sprintf("rule#%d", id), "Deleted access rule")
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleAdminGeoStatus(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	if s.geo == nil {
		writeJSON(w, http.StatusOK, geoip.Status{Settings: geoip.DefaultSettings()})
		return
	}
	writeJSON(w, http.StatusOK, s.geo.Status())
}

func (s *Server) handleAdminGeoSettings(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	var req geoip.Settings
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid JSON payload")
		return
	}
	norm := geoip.NormalizeSettings(req)
	if err := geoip.ValidateURL(norm.CountryURL); err != nil {
		writeError(w, http.StatusBadRequest, "invalid Country MMDB URL: "+err.Error())
		return
	}
	if err := geoip.ValidateURL(norm.ASNURL); err != nil {
		writeError(w, http.StatusBadRequest, "invalid ASN MMDB URL: "+err.Error())
		return
	}
	encoded, _ := json.Marshal(norm)
	if _, err := s.store.SetAppConfig(GeoSettingsKey, string(encoded)); err != nil {
		writeError(w, http.StatusInternalServerError, "failed to persist geo settings")
		return
	}
	s.audit(r, adm.Username, "geo.settings", "mmdb", "Updated GeoIP auto-sync settings")
	if s.geo != nil {
		s.geo.UpdateSettings(norm)
		writeJSON(w, http.StatusOK, s.geo.Status())
		return
	}
	writeJSON(w, http.StatusOK, geoip.Status{Settings: norm})
}

func (s *Server) handleAdminGeoSync(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	if s.geo == nil {
		writeError(w, http.StatusServiceUnavailable, "GeoIP service not configured")
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 2*time.Minute)
	defer cancel()

	syncErr := s.geo.Sync(ctx)
	status := s.geo.Status()
	if syncErr != nil {
		s.audit(r, adm.Username, "geo.sync", "mmdb", "Failed: "+syncErr.Error())
		writeJSON(w, http.StatusBadGateway, map[string]any{
			"error":  syncErr.Error(),
			"status": status,
		})
		return
	}
	s.audit(r, adm.Username, "geo.sync", "mmdb", "Synced offline MMDB databases")
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":     true,
		"status": status,
	})
}

func (s *Server) handleAdminGeoLookup(w http.ResponseWriter, r *http.Request, adm store.Admin) {
	ip := strings.TrimSpace(r.URL.Query().Get("ip"))
	if ip == "" {
		ip = clientIP(r)
	}
	if _, err := netip.ParseAddr(ip); err != nil {
		writeError(w, http.StatusBadRequest, "invalid IP address")
		return
	}
	match := s.evaluateIPAccess(ip)
	writeJSON(w, http.StatusOK, map[string]any{
		"lookup":       match.Lookup,
		"allowed":      match.Allowed,
		"matched_rule": match.Rule,
	})
}
