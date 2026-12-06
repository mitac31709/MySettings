package main

import (
	"context"
	_ "embed"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"strings"
	"time"
)

//go:embed ui/index.html
var indexHTML []byte

const defaultListenAddr = "127.0.0.1:18745"

type Server struct {
	client *Client
	addr   string
}

func NewServer(client *Client, addr string) *Server {
	if strings.TrimSpace(addr) == "" {
		addr = defaultListenAddr
	}
	return &Server{client: client, addr: addr}
}

func (s *Server) routes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/", s.handleIndex)
	mux.HandleFunc("/api/health", s.handleHealth)
	mux.HandleFunc("/api/session", s.handleSession)
	mux.HandleFunc("/api/auth/otp/start", s.handleOTPStart)
	mux.HandleFunc("/api/auth/otp/verify", s.handleOTPVerify)
	mux.HandleFunc("/api/auth/token", s.handleManualToken)
	mux.HandleFunc("/api/auth/refresh", s.handleRefresh)
	mux.HandleFunc("/api/auth/logout", s.handleLogout)
	mux.HandleFunc("/api/dashboard", s.handleDashboard)
	mux.HandleFunc("/api/oasis/claim", s.handleOasisClaim)
	mux.HandleFunc("/api/promo/apply", s.handlePromoApply)
	mux.HandleFunc("/api/spots/nearby", s.handleSpotsNearby)
	mux.HandleFunc("/api/spots/search", s.handleSpotsSearch)
	mux.HandleFunc("/api/config/location", s.handleConfigLocation)
	mux.HandleFunc("/api/config/spots", s.handleConfigSpots)
	return s.csrfGuard(mux)
}

func (s *Server) csrfGuard(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet && r.Method != http.MethodHead && r.Method != http.MethodOptions {
			if origin := r.Header.Get("Origin"); origin != "" {
				if !strings.HasPrefix(origin, "http://127.0.0.1:") &&
					!strings.HasPrefix(origin, "http://localhost:") &&
					origin != "http://127.0.0.1" &&
					origin != "http://localhost" {
					writeJSON(w, http.StatusForbidden, map[string]any{"ok": false, "error": "forbidden origin"})
					return
				}
			}
		}
		next.ServeHTTP(w, r)
	})
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func decodeBody(r *http.Request, dst any) error {
	defer r.Body.Close()
	dec := json.NewDecoder(http.MaxBytesReader(nil, r.Body, 1<<20))
	return dec.Decode(dst)
}

func (s *Server) handleIndex(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != "/" {
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	_, _ = w.Write(indexHTML)
}

func (s *Server) handleHealth(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":      true,
		"service": "povo-oasis",
		"version": appVersion,
	})
}

func (s *Server) handleSession(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method not allowed"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":      true,
		"session": s.client.SessionInfo(),
	})
}

func (s *Server) handleOTPStart(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method not allowed"})
		return
	}
	var req struct {
		Email string `json:"email"`
	}
	if err := decodeBody(r, &req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "不正なリクエスト"})
		return
	}
	if err := s.client.SendEmailOTP(r.Context(), req.Email); err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "email": strings.TrimSpace(strings.ToLower(req.Email))})
}

func (s *Server) handleOTPVerify(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method not allowed"})
		return
	}
	var req struct {
		Email string `json:"email"`
		OTP   string `json:"otp"`
	}
	if err := decodeBody(r, &req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "不正なリクエスト"})
		return
	}
	if err := s.client.VerifyEmailOTP(r.Context(), req.Email, req.OTP); err != nil {
		writeJSON(w, http.StatusUnauthorized, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":      true,
		"session": s.client.SessionInfo(),
	})
}

func (s *Server) handleManualToken(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method not allowed"})
		return
	}
	var req struct {
		AccessToken  string `json:"access_token"`
		RefreshToken string `json:"refresh_token"`
		Email        string `json:"email"`
	}
	if err := decodeBody(r, &req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "不正なリクエスト"})
		return
	}
	if err := s.client.SetManualToken(req.AccessToken, req.RefreshToken, req.Email); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":      true,
		"session": s.client.SessionInfo(),
	})
}

func (s *Server) handleRefresh(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method not allowed"})
		return
	}
	if err := s.client.RefreshSession(r.Context()); err != nil {
		writeJSON(w, http.StatusUnauthorized, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":      true,
		"session": s.client.SessionInfo(),
	})
}

func (s *Server) handleLogout(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method not allowed"})
		return
	}
	if err := s.client.Logout(); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":      true,
		"session": s.client.SessionInfo(),
	})
}

func (s *Server) handleDashboard(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method not allowed"})
		return
	}
	data, err := s.client.FetchDashboard(r.Context())
	if err != nil {
		status := http.StatusBadGateway
		if errors.Is(err, errNotLoggedIn) {
			status = http.StatusUnauthorized
		}
		writeJSON(w, status, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":        true,
		"dashboard": data,
		"session":   s.client.SessionInfo(),
	})
}

func (s *Server) handleOasisClaim(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method not allowed"})
		return
	}
	var req struct {
		Lat         float64 `json:"lat"`
		Lng         float64 `json:"lng"`
		PromotionID string  `json:"promotion_id"`
		SpotLabel   string  `json:"spot_label"`
	}
	if err := decodeBody(r, &req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "不正なリクエスト"})
		return
	}
	if req.SpotLabel != "" {
		_, _ = s.client.UpdateLocation(req.Lat, req.Lng, req.SpotLabel)
	}
	resp, err := s.client.ClaimOasis(r.Context(), req.PromotionID, req.Lat, req.Lng)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, errNotLoggedIn) {
			status = http.StatusUnauthorized
		}
		writeJSON(w, status, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	out := map[string]any{
		"ok":      resp.OK,
		"claim":   resp,
		"session": s.client.SessionInfo(),
	}
	if !resp.OK {
		out["error"] = resp.Error
	}
	writeJSON(w, http.StatusOK, out)
}

func (s *Server) handlePromoApply(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method not allowed"})
		return
	}
	var req struct {
		Code string `json:"code"`
	}
	if err := decodeBody(r, &req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "不正なリクエスト"})
		return
	}
	resp, err := s.client.ApplyPromoCode(r.Context(), req.Code)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, errNotLoggedIn) {
			status = http.StatusUnauthorized
		}
		writeJSON(w, status, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	out := map[string]any{
		"ok":     resp.OK,
		"result": resp,
	}
	if !resp.OK {
		out["error"] = resp.Error
	}
	writeJSON(w, http.StatusOK, out)
}

func (s *Server) handleSpotsNearby(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method not allowed"})
		return
	}
	var req struct {
		Lat float64 `json:"lat"`
		Lng float64 `json:"lng"`
	}
	if err := decodeBody(r, &req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "不正なリクエスト"})
		return
	}
	spots, err := s.client.SearchNearbySpots(r.Context(), req.Lat, req.Lng)
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "spots": spots})
}

func (s *Server) handleSpotsSearch(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method not allowed"})
		return
	}
	var req struct {
		Query string `json:"query"`
	}
	if err := decodeBody(r, &req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "不正なリクエスト"})
		return
	}
	places, err := s.client.GeocodePlace(r.Context(), req.Query)
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	if len(places) == 0 {
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":     true,
			"places": places,
			"spots":  []SpotCandidate{},
		})
		return
	}
	spots, err := s.client.SearchNearbySpots(r.Context(), places[0].Lat, places[0].Lng)
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{
			"ok":     false,
			"places": places,
			"error":  err.Error(),
		})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":     true,
		"places": places,
		"spots":  spots,
	})
}

func (s *Server) handleConfigLocation(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method not allowed"})
		return
	}
	var req struct {
		Lat   float64 `json:"lat"`
		Lng   float64 `json:"lng"`
		Label string  `json:"label"`
	}
	if err := decodeBody(r, &req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "不正なリクエスト"})
		return
	}
	cfg, err := s.client.UpdateLocation(req.Lat, req.Lng, req.Label)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "config": cfg})
}

func (s *Server) handleConfigSpots(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodPost:
		var spot SavedSpot
		if err := decodeBody(r, &spot); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "不正なリクエスト"})
			return
		}
		cfg, err := s.client.SaveFavoriteSpot(spot)
		if err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "config": cfg})
	case http.MethodDelete:
		id := strings.TrimSpace(r.URL.Query().Get("id"))
		if id == "" {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "id が必要です"})
			return
		}
		cfg, err := s.client.DeleteFavoriteSpot(id)
		if err != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]any{"ok": false, "error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "config": cfg})
	default:
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method not allowed"})
	}
}

func (s *Server) ListenAndServe(ctx context.Context) error {
	ln, err := net.Listen("tcp", s.addr)
	if err != nil {
		return fmt.Errorf("listen %s: %w", s.addr, err)
	}
	srv := &http.Server{
		Handler:           s.routes(),
		ReadHeaderTimeout: 10 * time.Second,
	}
	go func() {
		<-ctx.Done()
		shutCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		_ = srv.Shutdown(shutCtx)
	}()
	err = srv.Serve(ln)
	if errors.Is(err, http.ErrServerClosed) {
		return nil
	}
	return err
}
