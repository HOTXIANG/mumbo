package observability

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/livekit"
)

var errProbePanic = errors.New("readiness probe panicked")

const (
	// StatusOK indicates a healthy, ready component or server.
	StatusOK = "ok"
	// StatusDegraded indicates an optional dependency is unhealthy while core dependencies remain up.
	StatusDegraded = "degraded"
	// StatusNotReady indicates a required dependency is unhealthy or unreachable.
	StatusNotReady = "not_ready"
	// StatusNotConfigured indicates an optional dependency or storage backend is disabled.
	StatusNotConfigured = "not_configured"

	// DefaultCheckTimeout bounds each individual dependency readiness probe.
	DefaultCheckTimeout = 2 * time.Second
)

// RoomLister is the narrow LiveKit capability required for readiness probing.
// It is satisfied by livekit.RoomManager and *livekit.TwirpRoomManager.
type RoomLister interface {
	ListRooms(ctx context.Context) ([]livekit.RoomSnapshot, error)
}

// HealthChecker evaluates runtime dependency readiness.
type HealthChecker interface {
	Check(ctx context.Context) ReadinessReport
}

// ComponentHealth reports redacted readiness status for a single dependency.
// It intentionally excludes error strings, URLs, credentials, and stack traces.
type ComponentHealth struct {
	Status    string `json:"status"`
	Ready     bool   `json:"ready"`
	LatencyMS int64  `json:"latency_ms"`
}

// ReadinessReport summarizes overall and per-component readiness.
type ReadinessReport struct {
	Status     string                     `json:"status"`
	Ready      bool                       `json:"ready"`
	CheckedAt  time.Time                  `json:"checked_at"`
	Components map[string]ComponentHealth `json:"components"`
}

// CheckerOptions configures a bounded-timeout dependency Checker.
type CheckerOptions struct {
	Timeout          time.Duration
	DataPath         string
	LiveKit          RoomLister
	RedisAddr        string
	PersistenceProbe func(ctx context.Context) error
	RedisProbe       func(ctx context.Context, addr string) error
	Now              func() time.Time
	Metrics          *Metrics
	Logger           *slog.Logger
}

// Checker runs concurrent bounded-timeout readiness probes for persistence,
// LiveKit SFU Twirp reachability, and optional Redis PING.
type Checker struct {
	timeout          time.Duration
	dataPath         string
	livekit          RoomLister
	redisAddr        string
	persistenceProbe func(ctx context.Context) error
	redisProbe       func(ctx context.Context, addr string) error
	now              func() time.Time
	metrics          *Metrics
	logger           *slog.Logger
}

// NewChecker constructs a Checker with safe defaults.
func NewChecker(opts CheckerOptions) *Checker {
	timeout := opts.Timeout
	if timeout <= 0 {
		timeout = DefaultCheckTimeout
	}
	now := opts.Now
	if now == nil {
		now = func() time.Time { return time.Now().UTC() }
	}
	return &Checker{
		timeout:          timeout,
		dataPath:         strings.TrimSpace(opts.DataPath),
		livekit:          opts.LiveKit,
		redisAddr:        strings.TrimSpace(opts.RedisAddr),
		persistenceProbe: opts.PersistenceProbe,
		redisProbe:       opts.RedisProbe,
		now:              now,
		metrics:          opts.Metrics,
		logger:           opts.Logger,
	}
}

// Check executes all configured dependency probes concurrently, each bounded
// by the checker timeout, and returns a redacted ReadinessReport.
func (c *Checker) Check(ctx context.Context) ReadinessReport {
	if c == nil {
		return ReadinessReport{
			Status:     StatusNotReady,
			Ready:      false,
			CheckedAt:  time.Now().UTC(),
			Components: map[string]ComponentHealth{},
		}
	}
	if ctx == nil {
		ctx = context.Background()
	}

	var (
		wg          sync.WaitGroup
		persistence ComponentHealth
		lkHealth    ComponentHealth
		redisHealth ComponentHealth
	)

	wg.Add(3)
	go func() {
		defer wg.Done()
		persistence = c.safeCheckProbe(StatusNotReady, func() ComponentHealth {
			return c.checkPersistence(ctx)
		})
	}()
	go func() {
		defer wg.Done()
		lkHealth = c.safeCheckProbe(StatusNotReady, func() ComponentHealth {
			return c.checkLiveKit(ctx)
		})
	}()
	go func() {
		defer wg.Done()
		redisHealth = c.safeCheckProbe(StatusDegraded, func() ComponentHealth {
			return c.checkRedis(ctx)
		})
	}()
	wg.Wait()

	components := map[string]ComponentHealth{
		"persistence": persistence,
		"livekit":     lkHealth,
		"redis":       redisHealth,
	}

	overall := StatusOK
	ready := true
	if !persistence.Ready || !lkHealth.Ready {
		overall = StatusNotReady
		ready = false
	} else if !redisHealth.Ready {
		overall = StatusDegraded
		ready = false
	}

	return ReadinessReport{
		Status:     overall,
		Ready:      ready,
		CheckedAt:  c.now().UTC(),
		Components: components,
	}
}

func (c *Checker) safeCheckProbe(failStatus string, fn func() ComponentHealth) (health ComponentHealth) {
	defer func() {
		if rec := recover(); rec != nil {
			LogRecoveredPanic(c.logger, c.metrics, "health_probe", rec)
			health = ComponentHealth{
				Status:    failStatus,
				Ready:     false,
				LatencyMS: 0,
			}
		}
	}()
	return fn()
}

func (c *Checker) checkPersistence(ctx context.Context) ComponentHealth {
	if c.persistenceProbe != nil {
		return runProbe(ctx, c.timeout, StatusNotReady, c.logger, c.metrics, func(pCtx context.Context) error {
			return c.persistenceProbe(pCtx)
		})
	}
	if c.dataPath == "" {
		return ComponentHealth{Status: StatusNotConfigured, Ready: true, LatencyMS: 0}
	}
	return runProbe(ctx, c.timeout, StatusNotReady, c.logger, c.metrics, func(pCtx context.Context) error {
		return probePersistencePath(pCtx, c.dataPath)
	})
}

func (c *Checker) checkLiveKit(ctx context.Context) ComponentHealth {
	if c.livekit == nil {
		return ComponentHealth{Status: StatusNotConfigured, Ready: true, LatencyMS: 0}
	}
	return runProbe(ctx, c.timeout, StatusNotReady, c.logger, c.metrics, func(pCtx context.Context) error {
		_, err := c.livekit.ListRooms(pCtx)
		return err
	})
}

func (c *Checker) checkRedis(ctx context.Context) ComponentHealth {
	if c.redisAddr == "" {
		return ComponentHealth{Status: StatusNotConfigured, Ready: true, LatencyMS: 0}
	}
	probe := c.redisProbe
	if probe == nil {
		probe = pingRedis
	}
	return runProbe(ctx, c.timeout, StatusDegraded, c.logger, c.metrics, func(pCtx context.Context) error {
		return probe(pCtx, c.redisAddr)
	})
}

func runProbe(ctx context.Context, timeout time.Duration, failStatus string, logger *slog.Logger, metrics *Metrics, fn func(context.Context) error) ComponentHealth {
	pCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	start := time.Now()
	errCh := make(chan error, 1)
	go func() {
		defer func() {
			if rec := recover(); rec != nil {
				LogRecoveredPanic(logger, metrics, "health_probe", rec)
				errCh <- errProbePanic
			}
		}()
		errCh <- fn(pCtx)
	}()

	var err error
	select {
	case err = <-errCh:
	case <-pCtx.Done():
		err = pCtx.Err()
	}
	latency := time.Since(start).Milliseconds()
	if latency < 0 {
		latency = 0
	}
	if err != nil {
		return ComponentHealth{
			Status:    failStatus,
			Ready:     false,
			LatencyMS: latency,
		}
	}
	return ComponentHealth{
		Status:    StatusOK,
		Ready:     true,
		LatencyMS: latency,
	}
}

func probePersistencePath(ctx context.Context, path string) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if info, err := os.Stat(path); err == nil {
		if info.IsDir() {
			return errors.New("persistence path is a directory")
		}
		f, err := os.Open(path)
		if err != nil {
			return err
		}
		if err := f.Close(); err != nil {
			return err
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}

	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	if err := ctx.Err(); err != nil {
		return err
	}

	tmp, err := os.CreateTemp(dir, ".mumbo-readyz-*.tmp")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	closeErr := tmp.Close()
	removeErr := os.Remove(tmpName)
	if closeErr != nil {
		return closeErr
	}
	return removeErr
}

func pingRedis(ctx context.Context, addr string) error {
	dialer := net.Dialer{}
	conn, err := dialer.DialContext(ctx, "tcp", addr)
	if err != nil {
		return err
	}
	defer func() {
		_ = conn.Close()
	}()

	if deadline, ok := ctx.Deadline(); ok {
		if err := conn.SetDeadline(deadline); err != nil {
			return err
		}
	}

	if _, err := conn.Write([]byte("*1\r\n$4\r\nPING\r\n")); err != nil {
		return err
	}

	reader := bufio.NewReader(conn)
	line, err := reader.ReadString('\n')
	if err != nil {
		return err
	}
	trimmed := strings.TrimSpace(line)
	if !strings.HasPrefix(trimmed, "+PONG") {
		return fmt.Errorf("unexpected redis ping response")
	}
	return nil
}
