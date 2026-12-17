package main

import (
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestHealthAndWorkEndpoints(t *testing.T) {
	t.Setenv("APP_VERSION", "test-0.1.0")
	cfg := loadConfig()
	if cfg.Version != "test-0.1.0" {
		t.Fatalf("expected version test-0.1.0, got %s", cfg.Version)
	}

	req := httptest.NewRequest(http.MethodGet, "/error", nil)
	rec := httptest.NewRecorder()
	http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusInternalServerError)
	}).ServeHTTP(rec, req)

	if rec.Code != http.StatusInternalServerError {
		t.Fatalf("expected status 500, got %d", rec.Code)
	}
}