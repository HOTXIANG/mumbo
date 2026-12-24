package mcp

import (
	"sort"
	"time"
)

// ToolCallStats holds aggregated invocation counters for a single MCP tool.
// Tool arguments and payloads are never recorded.
type ToolCallStats struct {
	Name       string     `json:"name"`
	Calls      uint64     `json:"calls"`
	Errors     uint64     `json:"errors"`
	LastCallAt *time.Time `json:"last_call_at,omitempty"`
}

// DiagnosticsSnapshot is a read-only, secret-free summary of an MCP server's
// registered capabilities and call counters.
type DiagnosticsSnapshot struct {
	RegisteredTools     []string        `json:"registered_tools"`
	RegisteredResources []string        `json:"registered_resources"`
	RegisteredPrompts   []string        `json:"registered_prompts"`
	TotalCalls          uint64          `json:"total_calls"`
	TotalErrors         uint64          `json:"total_errors"`
	LastCallAt          *time.Time      `json:"last_call_at,omitempty"`
	ToolStats           []ToolCallStats `json:"tool_stats"`
}

type toolCounter struct {
	calls      uint64
	errors     uint64
	lastCallAt time.Time
}

func (s *Server) recordToolCall(name string, isError bool) {
	now := time.Now().UTC()
	s.diagMu.Lock()
	defer s.diagMu.Unlock()

	if s.toolStats == nil {
		s.toolStats = make(map[string]*toolCounter)
	}
	c, ok := s.toolStats[name]
	if !ok {
		c = &toolCounter{}
		s.toolStats[name] = c
	}
	c.calls++
	s.totalCalls++
	if isError {
		c.errors++
		s.totalErrors++
	}
	c.lastCallAt = now
	s.lastCallAt = now
}

// Diagnostics returns a thread-safe, read-only snapshot of registered tool,
// resource, and prompt names alongside per-tool call/error counts.
// Secrets and tool arguments are never included.
func (s *Server) Diagnostics() DiagnosticsSnapshot {
	if s == nil {
		return DiagnosticsSnapshot{
			RegisteredTools:     []string{},
			RegisteredResources: []string{},
			RegisteredPrompts:   []string{},
			ToolStats:           []ToolCallStats{},
		}
	}

	s.diagMu.RLock()
	defer s.diagMu.RUnlock()

	tools := make([]string, len(s.tools))
	for i, t := range s.tools {
		tools[i] = t.def.Name
	}
	resources := make([]string, len(s.resources))
	for i, r := range s.resources {
		resources[i] = r.def.URI
	}
	prompts := make([]string, len(s.prompts))
	for i, p := range s.prompts {
		prompts[i] = p.def.Name
	}

	stats := make([]ToolCallStats, 0, len(s.toolStats))
	for name, c := range s.toolStats {
		var last *time.Time
		if !c.lastCallAt.IsZero() {
			ts := c.lastCallAt.UTC()
			last = &ts
		}
		stats = append(stats, ToolCallStats{
			Name:       name,
			Calls:      c.calls,
			Errors:     c.errors,
			LastCallAt: last,
		})
	}
	sort.Slice(stats, func(i, j int) bool {
		return stats[i].Name < stats[j].Name
	})

	var lastCall *time.Time
	if !s.lastCallAt.IsZero() {
		ts := s.lastCallAt.UTC()
		lastCall = &ts
	}

	return DiagnosticsSnapshot{
		RegisteredTools:     tools,
		RegisteredResources: resources,
		RegisteredPrompts:   prompts,
		TotalCalls:          s.totalCalls,
		TotalErrors:         s.totalErrors,
		LastCallAt:          lastCall,
		ToolStats:           stats,
	}
}
