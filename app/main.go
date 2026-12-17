package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promhttp"
)

type Config struct {
	Port            string
	Version         string
	ShutdownTimeout time.Duration
	MaxWorkMS       int
}

type Metrics struct {
	requestsTotal   *prometheus.CounterVec
	errorsTotal     *prometheus.CounterVec
	requestDuration *prometheus.HistogramVec
	buildInfo       *prometheus.GaugeVec
}

func loadConfig() Config {
	port := getEnv("PORT", "8080")
	version := getEnv("APP_VERSION", "0.1.0")

	shutdownSec, err := strconv.Atoi(getEnv("SHUTDOWN_TIMEOUT_SEC", "15"))
	if err != nil || shutdownSec <= 0 {
		shutdownSec = 15
	}

	maxWorkMS, err := strconv.Atoi(getEnv("MAX_WORK_MS", "2000"))
	if err != nil || maxWorkMS <= 0 {
		maxWorkMS = 2000
	}

	return Config{
		Port:            port,
		Version:         version,
		ShutdownTimeout: time.Duration(shutdownSec) * time.Second,
		MaxWorkMS:       maxWorkMS,
	}
}

func getEnv(key, fallback string) string {
	if v, ok := os.LookupEnv(key); ok && v != "" {
		return v
	}
	return fallback
}

func newMetrics(reg prometheus.Registerer, version string) *Metrics {
	m := &Metrics{
		requestsTotal: prometheus.NewCounterVec(
			prometheus.CounterOpts{
				Name: "app_http_requests_total",
				Help: "Total number of HTTP requests handled.",
			},
			[]string{"method", "path", "status", "version"},
		),
		errorsTotal: prometheus.NewCounterVec(
			prometheus.CounterOpts{
				Name: "app_http_errors_total",
				Help: "Total number of HTTP 5xx responses returned.",
			},
			[]string{"method", "path", "version"},
		),
		requestDuration: prometheus.NewHistogramVec(
			prometheus.HistogramOpts{
				Name:    "app_http_request_duration_seconds",
				Help:    "HTTP request duration in seconds.",
				Buckets: []float64{0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5},
			},
			[]string{"method", "path", "version"},
		),
		buildInfo: prometheus.NewGaugeVec(
			prometheus.GaugeOpts{
				Name: "app_build_info",
				Help: "Build metadata for the running application instance.",
			},
			[]string{"version"},
		),
	}

	reg.MustRegister(m.requestsTotal, m.errorsTotal, m.requestDuration, m.buildInfo)
	m.buildInfo.WithLabelValues(version).Set(1)
	return m
}

func generateRequestID() string {
	b := make([]byte, 8)
	if _, err := rand.Read(b); err != nil {
		return fmt.Sprintf("req-%d", time.Now().UnixNano())
	}
	return hex.EncodeToString(b)
}

type statusRecorder struct {
	http.ResponseWriter
	status int
}

func (sr *statusRecorder) WriteHeader(code int) {
	sr.status = code
	sr.ResponseWriter.WriteHeader(code)
}

func burnCPU(d time.Duration) {
	deadline := time.Now().Add(d)
	var acc uint64
	for time.Now().Before(deadline) {
		for i := 0; i < 10000; i++ {
			acc += uint64(i)*2654435761 ^ (acc >> 3)
		}
	}
	_ = acc
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}

func main() {
	cfg := loadConfig()

	logger := slog.New(slog.NewJSONHandler(os.Stdout, &slog.HandlerOptions{
		Level: slog.LevelInfo,
	}))
	slog.SetDefault(logger)

	hostname, _ := os.Hostname()
	var shuttingDown atomic.Bool
	var inflight sync.WaitGroup

	reg := prometheus.NewRegistry()
	metrics := newMetrics(reg, cfg.Version)

	mux := http.NewServeMux()

	mux.HandleFunc("/health", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet {
			writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
			return
		}
		if shuttingDown.Load() {
			writeJSON(w, http.StatusServiceUnavailable, map[string]string{
				"status":  "shutting_down",
				"version": cfg.Version,
				"host":    hostname,
			})
			return
		}
		writeJSON(w, http.StatusOK, map[string]string{
			"status":  "ok",
			"version": cfg.Version,
			"host":    hostname,
		})
	})

	mux.HandleFunc("/work", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet {
			writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
			return
		}
		msParam := r.URL.Query().Get("ms")
		if msParam == "" {
			msParam = "50"
		}
		ms, err := strconv.Atoi(msParam)
		if err != nil || ms < 0 {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "ms must be a non-negative integer"})
			return
		}
		if ms > cfg.MaxWorkMS {
			ms = cfg.MaxWorkMS
		}

		burnCPU(time.Duration(ms) * time.Millisecond)
		writeJSON(w, http.StatusOK, map[string]any{
			"status":    "completed",
			"worked_ms": ms,
			"version":   cfg.Version,
			"host":      hostname,
		})
	})

	mux.HandleFunc("/error", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, http.StatusInternalServerError, map[string]any{
			"error":   "simulated internal server error",
			"version": cfg.Version,
			"host":    hostname,
		})
	})

	mux.Handle("/metrics", promhttp.HandlerFor(reg, promhttp.HandlerOpts{}))

	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		inflight.Add(1)
		defer inflight.Done()

		start := time.Now()
		reqID := r.Header.Get("X-Request-Id")
		if reqID == "" {
			reqID = generateRequestID()
		}
		w.Header().Set("X-Request-Id", reqID)

		rec := &statusRecorder{
			ResponseWriter: w,
			status:         http.StatusOK,
		}

		mux.ServeHTTP(rec, r)

		duration := time.Since(start)
		routeLabel := r.URL.Path
		switch routeLabel {
		case "/health", "/work", "/error", "/metrics":
		default:
			routeLabel = "other"
		}
		statusStr := strconv.Itoa(rec.status)

		metrics.requestsTotal.WithLabelValues(r.Method, routeLabel, statusStr, cfg.Version).Inc()
		metrics.requestDuration.WithLabelValues(r.Method, routeLabel, cfg.Version).Observe(duration.Seconds())
		if rec.status >= http.StatusInternalServerError {
			metrics.errorsTotal.WithLabelValues(r.Method, routeLabel, cfg.Version).Inc()
		}

		logger.Info("http_request",
			"request_id", reqID,
			"method", r.Method,
			"path", r.URL.Path,
			"status", rec.status,
			"duration_ms", float64(duration.Microseconds())/1000.0,
			"version", cfg.Version,
			"host", hostname,
		)
	})

	srv := &http.Server{
		Addr:              ":" + cfg.Port,
		Handler:           handler,
		ReadHeaderTimeout: 5 * time.Second,
		WriteTimeout:      30 * time.Second,
		IdleTimeout:       60 * time.Second,
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()

	go func() {
		logger.Info("server_starting",
			"port", cfg.Port,
			"version", cfg.Version,
			"host", hostname,
		)
		if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			logger.Error("server_failed", "error", err.Error(), "version", cfg.Version)
			os.Exit(1)
		}
	}()

	<-ctx.Done()
	shuttingDown.Store(true)
	logger.Info("shutdown_initiated",
		"timeout_sec", cfg.ShutdownTimeout.Seconds(),
		"version", cfg.Version,
	)

	shutdownCtx, cancel := context.WithTimeout(context.Background(), cfg.ShutdownTimeout)
	defer cancel()

	if err := srv.Shutdown(shutdownCtx); err != nil {
		logger.Error("server_shutdown_error", "error", err.Error(), "version", cfg.Version)
	}

	doneInflight := make(chan struct{})
	go func() {
		inflight.Wait()
		close(doneInflight)
	}()

	select {
	case <-doneInflight:
		logger.Info("shutdown_complete", "version", cfg.Version)
	case <-shutdownCtx.Done():
		logger.Warn("shutdown_timeout_reached", "version", cfg.Version)
	}
}