package mcp

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strings"
	"sync"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/attachments"
	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/auth"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/message"
	"github.com/mumbo-org/mumbo/server/internal/nodes"
	"github.com/mumbo-org/mumbo/server/internal/observability"
	"github.com/mumbo-org/mumbo/server/internal/policy"
	"github.com/mumbo-org/mumbo/server/internal/presence"
	"github.com/mumbo-org/mumbo/server/internal/profile"
	"github.com/mumbo-org/mumbo/server/internal/rbac"
	"github.com/mumbo-org/mumbo/server/internal/retention"
	"github.com/mumbo-org/mumbo/server/internal/users"
)

// Dependencies wires optional live control-plane backends into mcp.Server
// without introducing import cycles with server/internal/api.
type Dependencies struct {
	Rooms                     livekit.RoomManager
	Egress                    livekit.EgressManager
	Ingress                   livekit.IngressManager
	Agents                    livekit.AgentDispatcher
	Nodes                     *nodes.Registry
	Policy                    policy.Store
	ACL                       acl.Store
	Audit                     audit.Store
	Health                    observability.HealthChecker
	PresenceTracker           *presence.Tracker
	Messages                  message.MessageStore
	RBAC                      rbac.Store
	Users                     users.Store
	SessionRevoker            users.SessionRevoker
	Profiles                  profile.ProfileStore
	Avatars                   profile.AvatarStorage
	Attachments               attachments.Store
	Retention                 retention.Store
	RetentionCoord            *retention.Coordinator
	ListChannelLive           func(channelID string) any
	ListAllLive               func() any
	Auth                      *auth.Service
	OnMessageCreated          func(msg message.Message)
	OnMessageUpdated          func(msg message.Message)
	OnMessageDeleted          func(msg message.Message)
	OnMessageReactionsUpdated func(msg message.Message, emoji string, count int, actor, action string)
	OnReadCursorUpdated       func(channelID, identity, lastReadID string)
	OnDirectMessageCreated    func(msg message.Message)
	OnDirectMessageUpdated    func(msg message.Message)
	OnDirectMessageDeleted    func(msg message.Message)
	OnDirectReactionsUpdated  func(msg message.Message, emoji string, count int, actor, action string)
	SetChannelTyping          func(channelID, identity string, isTyping bool) (*time.Time, bool, error)
	SetDirectTyping           func(senderIdentity, peerIdentity string, isTyping bool) (*time.Time, bool, error)
	AuthMode                  string
	AllowAnonymous            bool
	WebhookDiag               func() any
	StartedAt                 time.Time
	// AudioMixCapabilities returns safe read-only ADR-0009 capability metadata
	// (server_audio_mix, default_downlink_audio_mode, mixer_healthy_workers).
	AudioMixCapabilities func() map[string]any
}

// ToolHandler executes a registered MCP tool.
type ToolHandler func(ctx context.Context, args json.RawMessage) (CallToolResult, error)

// ResourceHandler reads a registered MCP resource by URI.
type ResourceHandler func(ctx context.Context) (ResourceContents, error)

// PromptHandler renders a registered MCP prompt with string arguments.
type PromptHandler func(ctx context.Context, args map[string]string) (GetPromptResult, error)

type registeredTool struct {
	def     Tool
	handler ToolHandler
}

type registeredResource struct {
	def     Resource
	handler ResourceHandler
}

type registeredPrompt struct {
	def     Prompt
	handler PromptHandler
}

// Server is a zero-dependency MCP (2025-03-26) JSON-RPC 2.0 server dispatcher.
type Server struct {
	info         ServerInfo
	instructions string
	tools        []registeredTool
	toolIndex    map[string]int
	resources    []registeredResource
	resourceIdx  map[string]int
	prompts      []registeredPrompt
	promptIdx    map[string]int
	onToolCall   func(name string, isError bool)
	deps         Dependencies
	agents       livekit.AgentDispatcher
	diagMu       sync.RWMutex
	toolStats    map[string]*toolCounter
	totalCalls   uint64
	totalErrors  uint64
	lastCallAt   time.Time
}

// NewServer constructs an empty MCP server instance.
func NewServer(name, version, instructions string) *Server {
	return &Server{
		info: ServerInfo{
			Name:    name,
			Version: version,
		},
		instructions: instructions,
		toolIndex:    make(map[string]int),
		resourceIdx:  make(map[string]int),
		promptIdx:    make(map[string]int),
	}
}

// SetToolObserver attaches an optional callback invoked after each tools/call execution.
func (s *Server) SetToolObserver(fn func(name string, isError bool)) {
	s.onToolCall = fn
}

// SetAgentDispatcher wires a LiveKit AgentDispatcher for controlled agent dispatch MCP tools.
func (s *Server) SetAgentDispatcher(ad livekit.AgentDispatcher) {
	s.diagMu.Lock()
	defer s.diagMu.Unlock()
	s.agents = ad
	s.deps.Agents = ad
}

// SetDependencies updates optional backend dependencies used by control-plane MCP tools.
func (s *Server) SetDependencies(deps Dependencies) {
	s.diagMu.Lock()
	defer s.diagMu.Unlock()
	if deps.Agents == nil && s.agents != nil {
		deps.Agents = s.agents
	}
	if deps.Agents != nil {
		s.agents = deps.Agents
	}
	if deps.StartedAt.IsZero() && !s.deps.StartedAt.IsZero() {
		deps.StartedAt = s.deps.StartedAt
	}
	s.deps = deps
}

func (s *Server) dependencies() Dependencies {
	s.diagMu.RLock()
	defer s.diagMu.RUnlock()
	d := s.deps
	if d.Agents == nil {
		d.Agents = s.agents
	}
	return d
}

func (s *Server) agentDispatcher() livekit.AgentDispatcher {
	s.diagMu.RLock()
	defer s.diagMu.RUnlock()
	if s.deps.Agents != nil {
		return s.deps.Agents
	}
	return s.agents
}

// RegisterTool adds or replaces a tool handler.
func (s *Server) RegisterTool(def Tool, handler ToolHandler) {
	s.diagMu.Lock()
	defer s.diagMu.Unlock()
	if idx, ok := s.toolIndex[def.Name]; ok {
		s.tools[idx] = registeredTool{def: def, handler: handler}
		return
	}
	s.toolIndex[def.Name] = len(s.tools)
	s.tools = append(s.tools, registeredTool{def: def, handler: handler})
}

// RegisterResource adds or replaces a resource handler.
func (s *Server) RegisterResource(def Resource, handler ResourceHandler) {
	s.diagMu.Lock()
	defer s.diagMu.Unlock()
	if idx, ok := s.resourceIdx[def.URI]; ok {
		s.resources[idx] = registeredResource{def: def, handler: handler}
		return
	}
	s.resourceIdx[def.URI] = len(s.resources)
	s.resources = append(s.resources, registeredResource{def: def, handler: handler})
}

// RegisterPrompt adds or replaces a prompt handler.
func (s *Server) RegisterPrompt(def Prompt, handler PromptHandler) {
	s.diagMu.Lock()
	defer s.diagMu.Unlock()
	if idx, ok := s.promptIdx[def.Name]; ok {
		s.prompts[idx] = registeredPrompt{def: def, handler: handler}
		return
	}
	s.promptIdx[def.Name] = len(s.prompts)
	s.prompts = append(s.prompts, registeredPrompt{def: def, handler: handler})
}

// HandleRaw processes a single JSON-RPC request, notification, or batch array.
// When hasResponse is false, the input contained only notifications and no body
// should be emitted.
func (s *Server) HandleRaw(ctx context.Context, payload []byte) (out []byte, hasResponse bool, err error) {
	trimmed := bytes.TrimSpace(payload)
	if len(trimmed) == 0 {
		return marshalErrorResponse(json.RawMessage("null"), ErrCodeParseError, "empty JSON-RPC payload"), true, nil
	}

	if trimmed[0] == '[' {
		var batch []json.RawMessage
		if err := json.Unmarshal(trimmed, &batch); err != nil {
			return marshalErrorResponse(json.RawMessage("null"), ErrCodeParseError, "invalid JSON batch"), true, nil
		}
		if len(batch) == 0 {
			return marshalErrorResponse(json.RawMessage("null"), ErrCodeInvalidRequest, "empty JSON-RPC batch"), true, nil
		}
		responses := make([]Response, 0, len(batch))
		for _, item := range batch {
			resp, ok := s.handleSingleRaw(ctx, item)
			if ok {
				responses = append(responses, resp)
			}
		}
		if len(responses) == 0 {
			return nil, false, nil
		}
		encoded, err := json.Marshal(responses)
		if err != nil {
			return nil, false, err
		}
		return encoded, true, nil
	}

	resp, ok := s.handleSingleRaw(ctx, trimmed)
	if !ok {
		return nil, false, nil
	}
	encoded, err := json.Marshal(resp)
	if err != nil {
		return nil, false, err
	}
	return encoded, true, nil
}

func (s *Server) handleSingleRaw(ctx context.Context, raw []byte) (Response, bool) {
	var req Request
	if err := json.Unmarshal(raw, &req); err != nil {
		return errorResponse(json.RawMessage("null"), ErrCodeParseError, fmt.Sprintf("parse error: %v", err)), true
	}

	isNotification := len(bytes.TrimSpace(req.ID)) == 0
	id := req.ID
	if isNotification {
		id = json.RawMessage("null")
	}

	if req.JSONRPC != JSONRPCVersion || strings.TrimSpace(req.Method) == "" {
		if isNotification {
			return Response{}, false
		}
		return errorResponse(id, ErrCodeInvalidRequest, "invalid JSON-RPC 2.0 request"), true
	}

	if strings.HasPrefix(req.Method, "notifications/") {
		return Response{}, false
	}

	if isNotification {
		return Response{}, false
	}

	result, rpcErr := s.dispatch(ctx, req.Method, req.Params)
	if rpcErr != nil {
		return Response{
			JSONRPC: JSONRPCVersion,
			ID:      id,
			Error:   rpcErr,
		}, true
	}
	return Response{
		JSONRPC: JSONRPCVersion,
		ID:      id,
		Result:  result,
	}, true
}

func (s *Server) dispatch(ctx context.Context, method string, params json.RawMessage) (any, *RPCError) {
	switch method {
	case "initialize":
		return InitializeResult{
			ProtocolVersion: ProtocolVersion,
			Capabilities: Capabilities{
				Tools:     &ToolsCapability{},
				Resources: &ResourcesCapability{},
				Prompts:   &PromptsCapability{},
			},
			ServerInfo:   s.info,
			Instructions: s.instructions,
		}, nil

	case "ping":
		return map[string]any{}, nil

	case "tools/list":
		list := make([]Tool, len(s.tools))
		for i, t := range s.tools {
			list[i] = t.def
		}
		return ToolsListResult{Tools: list}, nil

	case "tools/call":
		var call CallToolParams
		if err := json.Unmarshal(params, &call); err != nil {
			return nil, &RPCError{Code: ErrCodeInvalidParams, Message: fmt.Sprintf("invalid tools/call params: %v", err)}
		}
		idx, ok := s.toolIndex[call.Name]
		if !ok {
			return nil, &RPCError{Code: ErrCodeMethodNotFound, Message: fmt.Sprintf("unknown tool: %s", call.Name)}
		}
		res, err := s.tools[idx].handler(ctx, call.Arguments)
		if err != nil {
			res = ToolErrorResult(err.Error())
		}
		s.recordToolCall(call.Name, res.IsError)
		if s.onToolCall != nil {
			s.onToolCall(call.Name, res.IsError)
		}
		return res, nil

	case "resources/list":
		list := make([]Resource, len(s.resources))
		for i, r := range s.resources {
			list[i] = r.def
		}
		return ResourcesListResult{Resources: list}, nil

	case "resources/read":
		var read ReadResourceParams
		if err := json.Unmarshal(params, &read); err != nil {
			return nil, &RPCError{Code: ErrCodeInvalidParams, Message: fmt.Sprintf("invalid resources/read params: %v", err)}
		}
		idx, ok := s.resourceIdx[read.URI]
		if !ok {
			return nil, &RPCError{Code: ErrCodeInvalidParams, Message: fmt.Sprintf("unknown resource: %s", read.URI)}
		}
		contents, err := s.resources[idx].handler(ctx)
		if err != nil {
			return nil, &RPCError{Code: ErrCodeInternalError, Message: err.Error()}
		}
		return ReadResourceResult{Contents: []ResourceContents{contents}}, nil

	case "prompts/list":
		list := make([]Prompt, len(s.prompts))
		for i, p := range s.prompts {
			list[i] = p.def
		}
		return PromptsListResult{Prompts: list}, nil

	case "prompts/get":
		var get GetPromptParams
		if err := json.Unmarshal(params, &get); err != nil {
			return nil, &RPCError{Code: ErrCodeInvalidParams, Message: fmt.Sprintf("invalid prompts/get params: %v", err)}
		}
		idx, ok := s.promptIdx[get.Name]
		if !ok {
			return nil, &RPCError{Code: ErrCodeInvalidParams, Message: fmt.Sprintf("unknown prompt: %s", get.Name)}
		}
		res, err := s.prompts[idx].handler(ctx, get.Arguments)
		if err != nil {
			return nil, &RPCError{Code: ErrCodeInternalError, Message: err.Error()}
		}
		return res, nil

	default:
		return nil, &RPCError{Code: ErrCodeMethodNotFound, Message: fmt.Sprintf("method not found: %s", method)}
	}
}

// ToolJSONResult wraps a structured payload as both text JSON and structuredContent.
func ToolJSONResult(payload any) (CallToolResult, error) {
	encoded, err := json.MarshalIndent(payload, "", "  ")
	if err != nil {
		return CallToolResult{}, fmt.Errorf("marshal tool result: %w", err)
	}
	return CallToolResult{
		Content:           []ContentBlock{{Type: "text", Text: string(encoded)}},
		StructuredContent: payload,
	}, nil
}

// ToolErrorResult constructs an MCP tool error result (`isError: true`).
func ToolErrorResult(message string) CallToolResult {
	return CallToolResult{
		Content: []ContentBlock{{Type: "text", Text: message}},
		IsError: true,
	}
}

func decodeToolArgs(raw json.RawMessage, dst any) error {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		return nil
	}
	dec := json.NewDecoder(bytes.NewReader(trimmed))
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		return err
	}
	if err := dec.Decode(&struct{}{}); err != nil && !errors.Is(err, io.EOF) {
		// Allow trailing EOF only.
		return fmt.Errorf("unexpected trailing JSON data: %w", err)
	}
	return nil
}

func errorResponse(id json.RawMessage, code int, message string) Response {
	return Response{
		JSONRPC: JSONRPCVersion,
		ID:      id,
		Error: &RPCError{
			Code:    code,
			Message: message,
		},
	}
}

func marshalErrorResponse(id json.RawMessage, code int, message string) []byte {
	encoded, _ := json.Marshal(errorResponse(id, code, message))
	return encoded
}
