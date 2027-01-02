package api

import (
	"net/http"
	"runtime"
	"strings"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/observability"
)

type adminOverviewServer struct {
	Name            string `json:"name"`
	Version         string `json:"version"`
	ProtocolVersion string `json:"protocol_version"`
}

type adminRuntimeStats struct {
	GoVersion     string `json:"go_version"`
	Goroutines    int    `json:"goroutines"`
	MemAllocBytes uint64 `json:"mem_alloc_bytes"`
	MemSysBytes   uint64 `json:"mem_sys_bytes"`
	GCCount       uint32 `json:"gc_count"`
}

type adminCounts struct {
	Channels           int    `json:"channels"`
	ActiveRooms        int    `json:"active_rooms"`
	ActiveParticipants int    `json:"active_participants"`
	EventsRecorded     uint64 `json:"events_recorded"`
	EventsBuffered     int    `json:"events_buffered"`
}

type adminMCPSummary struct {
	Enabled      bool   `json:"enabled"`
	Endpoint     string `json:"endpoint"`
	DebugTools   bool   `json:"debug_tools"`
	AuthRequired bool   `json:"auth_required"`
	ToolCalls    uint64 `json:"tool_calls"`
	ToolErrors   uint64 `json:"tool_errors"`
}

type adminOverviewResponse struct {
	Server        adminOverviewServer           `json:"server"`
	UptimeSeconds int64                         `json:"uptime_seconds"`
	Runtime       adminRuntimeStats             `json:"runtime"`
	Counts        adminCounts                   `json:"counts"`
	Health        observability.ReadinessReport `json:"health"`
	MCP           adminMCPSummary               `json:"mcp"`
}

func (s *Server) handleReady(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	report := s.readinessReport(r)
	status := http.StatusOK
	if !report.Ready {
		status = http.StatusServiceUnavailable
	}
	writeJSON(w, status, report)
}

func (s *Server) handleAdminOverview(w http.ResponseWriter, r *http.Request) {
	var mem runtime.MemStats
	runtime.ReadMemStats(&mem)

	startedAt := s.startedAt
	if startedAt.IsZero() {
		startedAt = time.Now().UTC()
	}
	uptime := int64(time.Since(startedAt).Seconds())
	if uptime < 0 {
		uptime = 0
	}

	channelsCount, activeRooms, activeParticipants := s.operationalCounts()
	var eventsRecorded, mcpCalls, mcpErrors uint64
	var eventsBuffered int
	if s.eventLog != nil {
		eventsRecorded = s.eventLog.TotalRecorded()
		eventsBuffered = s.eventLog.Len()
		mcpCalls, mcpErrors = s.eventLog.MCPToolCounts()
	}

	mcpEndpoint := ""
	if s.cfg.MCPEnabled {
		mcpEndpoint = strings.TrimSpace(s.cfg.MCPPath)
		if mcpEndpoint == "" {
			mcpEndpoint = config.DefaultMCPPath
		}
	}

	writeJSON(w, http.StatusOK, adminOverviewResponse{
		Server: adminOverviewServer{
			Name:            s.cfg.ServerName,
			Version:         s.cfg.ServerVersion,
			ProtocolVersion: s.cfg.ProtocolVersion,
		},
		UptimeSeconds: uptime,
		Runtime: adminRuntimeStats{
			GoVersion:     runtime.Version(),
			Goroutines:    runtime.NumGoroutine(),
			MemAllocBytes: mem.Alloc,
			MemSysBytes:   mem.Sys,
			GCCount:       mem.NumGC,
		},
		Counts: adminCounts{
			Channels:           channelsCount,
			ActiveRooms:        activeRooms,
			ActiveParticipants: activeParticipants,
			EventsRecorded:     eventsRecorded,
			EventsBuffered:     eventsBuffered,
		},
		Health: s.readinessReport(r),
		MCP: adminMCPSummary{
			Enabled:      s.cfg.MCPEnabled,
			Endpoint:     mcpEndpoint,
			DebugTools:   s.cfg.MCPAllowDebugTools,
			AuthRequired: strings.TrimSpace(s.cfg.MCPAuthToken) != "",
			ToolCalls:    mcpCalls,
			ToolErrors:   mcpErrors,
		},
	})
}

func (s *Server) readinessReport(r *http.Request) observability.ReadinessReport {
	checker := s.health
	if checker == nil {
		checker = observability.NewChecker(observability.CheckerOptions{
			DataPath:  s.cfg.DataPath,
			LiveKit:   s.rooms,
			RedisAddr: s.cfg.RedisAddr,
		})
	}
	return checker.Check(r.Context())
}

func (s *Server) operationalCounts() (channels, activeRooms, activeParticipants int) {
	if s.channels != nil {
		channels = s.channels.Count()
	}
	if s.presence != nil {
		participants := s.presence.ListParticipants()
		roomSet := make(map[string]struct{}, len(participants))
		for _, p := range participants {
			// The hidden server mixer (ADR-0009) never counts as an active user.
			if livekit.IsMixerIdentity(p.Identity) {
				continue
			}
			activeParticipants++
			if p.RoomName != "" {
				roomSet[p.RoomName] = struct{}{}
			}
		}
		activeRooms = len(roomSet)
	} else if s.mcpPresence != nil {
		activeRooms = s.mcpPresence.ActiveRoomCount()
		activeParticipants = s.mcpPresence.ParticipantCount()
	}
	return channels, activeRooms, activeParticipants
}

func (s *Server) stateSnapshot() observability.StateSnapshot {
	channels, activeRooms, activeParticipants := s.operationalCounts()
	var eventsTotal, mcpCalls, mcpErrors uint64
	if s.eventLog != nil {
		eventsTotal = s.eventLog.TotalRecorded()
		mcpCalls, mcpErrors = s.eventLog.MCPToolCounts()
	}
	return observability.StateSnapshot{
		Channels:           channels,
		ActiveRooms:        activeRooms,
		ActiveParticipants: activeParticipants,
		EventsTotal:        eventsTotal,
		MCPToolCalls:       mcpCalls,
		MCPToolErrors:      mcpErrors,
	}
}
