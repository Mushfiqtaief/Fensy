package presence

import (
	"context"
	"sort"
	"sync"
	"time"
)

const maxHistoryPoints = 60

type TelemetryPoint struct {
	Timestamp       time.Time `json:"timestamp"`
	LiveUsers       int       `json:"live_users"`
	LiveConnections int       `json:"live_connections"`
}

type LiveConn struct {
	ConnID      string
	SessionID   int64
	UserID      int64
	Username    string
	DisplayName string
	Platform    string
	DeviceName  string
	AppVersion  string
	RemoteIP    string
	ConnectedAt time.Time
	LastPingAt  time.Time
	Kick        func(reason string)
	Send        func(v any)
}

type LiveSessionDTO struct {
	ConnID      string    `json:"conn_id"`
	SessionID   int64     `json:"session_id"`
	UserID      int64     `json:"user_id"`
	Username    string    `json:"username"`
	DisplayName string    `json:"display_name"`
	Platform    string    `json:"platform"`
	DeviceName  string    `json:"device_name"`
	AppVersion  string    `json:"app_version"`
	RemoteIP    string    `json:"remote_ip"`
	ConnectedAt time.Time `json:"connected_at"`
	LastPingAt  time.Time `json:"last_ping_at"`
}

type StatsSnapshot struct {
	LiveUsers       int              `json:"live_users"`
	LiveConnections int              `json:"live_connections"`
	LiveUserIDs     map[int64]int    `json:"live_user_ids"`
	Sessions        []LiveSessionDTO `json:"sessions"`
	History         []TelemetryPoint `json:"history"`
	UpdatedAt       time.Time        `json:"updated_at"`
}

// Hub maintains active QUIC client connections and broadcasts live presence changes.
type Hub struct {
	mu      sync.RWMutex
	conns   map[string]*LiveConn
	subs    map[chan StatsSnapshot]struct{}
	history []TelemetryPoint
}

func NewHub() *Hub {
	now := time.Now().UTC().Truncate(time.Minute)
	return &Hub{
		conns: make(map[string]*LiveConn),
		subs:  make(map[chan StatsSnapshot]struct{}),
		history: []TelemetryPoint{
			{Timestamp: now, LiveUsers: 0, LiveConnections: 0},
		},
	}
}

func (h *Hub) StartSampler(ctx context.Context) {
	go func() {
		ticker := time.NewTicker(time.Minute)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				h.mu.Lock()
				snap := h.snapshotLocked()
				h.recordSampleLocked(snap.LiveUsers, snap.LiveConnections, snap.UpdatedAt)
				snap.History = h.copyHistoryLocked()
				h.broadcastLocked(snap)
				h.mu.Unlock()
			}
		}
	}()
}

func (h *Hub) recordSampleLocked(liveUsers, liveConns int, at time.Time) {
	bucket := at.UTC().Truncate(time.Minute)
	n := len(h.history)
	if n > 0 && h.history[n-1].Timestamp.Equal(bucket) {
		if liveUsers > h.history[n-1].LiveUsers {
			h.history[n-1].LiveUsers = liveUsers
		}
		if liveConns > h.history[n-1].LiveConnections {
			h.history[n-1].LiveConnections = liveConns
		}
		return
	}
	h.history = append(h.history, TelemetryPoint{
		Timestamp:       bucket,
		LiveUsers:       liveUsers,
		LiveConnections: liveConns,
	})
	if len(h.history) > maxHistoryPoints {
		h.history = h.history[len(h.history)-maxHistoryPoints:]
	}
}

func (h *Hub) copyHistoryLocked() []TelemetryPoint {
	out := make([]TelemetryPoint, len(h.history))
	copy(out, h.history)
	return out
}

func (h *Hub) Register(lc *LiveConn) int {
	h.mu.Lock()
	h.conns[lc.ConnID] = lc
	snap := h.snapshotLocked()
	h.recordSampleLocked(snap.LiveUsers, snap.LiveConnections, snap.UpdatedAt)
	snap.History = h.copyHistoryLocked()
	h.broadcastLocked(snap)
	h.mu.Unlock()
	return snap.LiveUsers
}

func (h *Hub) Unregister(connID string) int {
	h.mu.Lock()
	if _, ok := h.conns[connID]; ok {
		delete(h.conns, connID)
		snap := h.snapshotLocked()
		h.recordSampleLocked(snap.LiveUsers, snap.LiveConnections, snap.UpdatedAt)
		snap.History = h.copyHistoryLocked()
		h.broadcastLocked(snap)
		h.mu.Unlock()
		return snap.LiveUsers
	}
	snap := h.snapshotLocked()
	h.mu.Unlock()
	return snap.LiveUsers
}

func (h *Hub) Touch(connID string) int {
	h.mu.Lock()
	if lc, ok := h.conns[connID]; ok {
		lc.LastPingAt = time.Now().UTC()
	}
	users := make(map[int64]struct{}, len(h.conns))
	for _, c := range h.conns {
		users[c.UserID] = struct{}{}
	}
	h.mu.Unlock()
	return len(users)
}

func (h *Hub) KickUser(userID int64, reason string) int {
	h.mu.RLock()
	var targets []*LiveConn
	for _, lc := range h.conns {
		if lc.UserID == userID {
			targets = append(targets, lc)
		}
	}
	h.mu.RUnlock()

	for _, lc := range targets {
		if lc.Kick != nil {
			lc.Kick(reason)
		}
	}
	return len(targets)
}

func (h *Hub) KickSession(sessionID int64, reason string) int {
	h.mu.RLock()
	var targets []*LiveConn
	for _, lc := range h.conns {
		if lc.SessionID == sessionID {
			targets = append(targets, lc)
		}
	}
	h.mu.RUnlock()

	for _, lc := range targets {
		if lc.Kick != nil {
			lc.Kick(reason)
		}
	}
	return len(targets)
}

func (h *Hub) KickConn(connID string, reason string) bool {
	h.mu.RLock()
	lc, ok := h.conns[connID]
	h.mu.RUnlock()
	if !ok {
		return false
	}
	if lc.Kick != nil {
		lc.Kick(reason)
	}
	return true
}

func (h *Hub) BroadcastEvent(event, scope string) int {
	h.mu.RLock()
	targets := make([]*LiveConn, 0, len(h.conns))
	for _, lc := range h.conns {
		if lc.Send != nil {
			targets = append(targets, lc)
		}
	}
	h.mu.RUnlock()

	payload := map[string]any{
		"event": event,
		"scope": scope,
	}
	for _, lc := range targets {
		go lc.Send(payload)
	}
	return len(targets)
}

func (h *Hub) Snapshot() StatsSnapshot {
	h.mu.RLock()
	defer h.mu.RUnlock()
	return h.snapshotLocked()
}

func (h *Hub) Subscribe() (<-chan StatsSnapshot, func()) {
	ch := make(chan StatsSnapshot, 16)
	h.mu.Lock()
	h.subs[ch] = struct{}{}
	h.mu.Unlock()

	unsub := func() {
		h.mu.Lock()
		if _, ok := h.subs[ch]; ok {
			delete(h.subs, ch)
			close(ch)
		}
		h.mu.Unlock()
	}
	return ch, unsub
}

func (h *Hub) Notify() {
	h.mu.Lock()
	snap := h.snapshotLocked()
	h.broadcastLocked(snap)
	h.mu.Unlock()
}

func (h *Hub) snapshotLocked() StatsSnapshot {
	userCounts := make(map[int64]int)
	sessions := make([]LiveSessionDTO, 0, len(h.conns))

	for _, lc := range h.conns {
		userCounts[lc.UserID]++
		sessions = append(sessions, LiveSessionDTO{
			ConnID:      lc.ConnID,
			SessionID:   lc.SessionID,
			UserID:      lc.UserID,
			Username:    lc.Username,
			DisplayName: lc.DisplayName,
			Platform:    lc.Platform,
			DeviceName:  lc.DeviceName,
			AppVersion:  lc.AppVersion,
			RemoteIP:    lc.RemoteIP,
			ConnectedAt: lc.ConnectedAt,
			LastPingAt:  lc.LastPingAt,
		})
	}

	sort.Slice(sessions, func(i, j int) bool {
		return sessions[i].ConnectedAt.After(sessions[j].ConnectedAt)
	})

	return StatsSnapshot{
		LiveUsers:       len(userCounts),
		LiveConnections: len(sessions),
		LiveUserIDs:     userCounts,
		Sessions:        sessions,
		History:         h.copyHistoryLocked(),
		UpdatedAt:       time.Now().UTC(),
	}
}

func (h *Hub) broadcastLocked(snap StatsSnapshot) {
	for ch := range h.subs {
		select {
		case ch <- snap:
		default:
			// Drop oldest queued snapshot if consumer is slow, then push latest.
			select {
			case <-ch:
			default:
			}
			select {
			case ch <- snap:
			default:
			}
		}
	}
}
