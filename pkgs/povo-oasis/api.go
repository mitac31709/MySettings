package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"
	"time"
)

const (
	auth0Base      = "https://pjp-povo.jp.auth0.com"
	povoClientID   = "XEmOoDzmj3Uo6TPGHkU7ChignFq8h7xg"
	povoAudience   = "https://pjp-povo.jp.povo.com/api/v2"
	povoScope      = "openid profile email offline_access read:users read:users_app_metadata read:device_credentials"
	povoAPIBase    = "https://app.povo.jp"
	povoOrigin     = "https://kddi-openapi-web.povo.jp"
	povoReferer    = "https://kddi-openapi-web.povo.jp/"
	defaultPromoID = "670f9fbb4af32b0012ce9d8a"
	povoShopWebURL = "https://shop.povo.jp/dashboard/povo-segment-1?clientid=" + povoClientID
	userAgentStr   = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
)

var (
	overpassEndpoints = []string{
		"https://overpass-api.de/api/interpreter",
		"https://overpass.kumi.systems/api/interpreter",
		"https://maps.mail.ru/osm/tools/overpass/api/interpreter",
	}
	// Matches mitac31709/oasis-lite spot classification (nationwide Lawson + eligible Kanto private rail stations, excluding JR).
	lawsonRe    = regexp.MustCompile(`(?i)ローソン|lawson|ナチュラルローソン|natural\s*lawson|ストア\s*100|store\s*100`)
	stationOkRe = regexp.MustCompile(`(?i)東京メトロ|東京地下鉄|tokyo\s*metro|京成|keisei|相鉄|相模鉄道|sotetsu|小田急|odakyu|京王|keio|東急|tokyu|ゆりかもめ|yurikamome|みなとみらい|横浜高速|伊豆箱根|関東鉄道|秩父|埼玉高速|つくばエクスプレス|\btx\b|首都圏新都市|西武|seibu|多摩都市モノレール|千葉都市モノレール|都営|東京都交通局|toei|東葉|北総|横浜市交通局|横浜市営`)
	stationNgRe = regexp.MustCompile(`(?i)\bjr\b|東日本旅客|西日本旅客|東海旅客|九州旅客|北海道旅客|四国旅客|ｊｒ`)
)

var errNotLoggedIn = errors.New("未ログインです")

type Session struct {
	Email        string    `json:"email,omitempty"`
	AccessToken  string    `json:"access_token,omitempty"`
	RefreshToken string    `json:"refresh_token,omitempty"`
	IDToken      string    `json:"id_token,omitempty"`
	DeviceID     string    `json:"device_id,omitempty"`
	ExpiresAt    time.Time `json:"expires_at,omitempty"`
	UpdatedAt    time.Time `json:"updated_at,omitempty"`
}

type SavedSpot struct {
	ID   string  `json:"id"`
	Name string  `json:"name"`
	Kind string  `json:"kind,omitempty"`
	Lat  float64 `json:"lat"`
	Lng  float64 `json:"lng"`
}

type Config struct {
	Lat        *float64    `json:"lat,omitempty"`
	Lng        *float64    `json:"lng,omitempty"`
	SpotLabel  string      `json:"spot_label,omitempty"`
	SavedSpots []SavedSpot `json:"saved_spots,omitempty"`
}

type SpotCandidate struct {
	Kind     string  `json:"kind"`
	Name     string  `json:"name"`
	Lat      float64 `json:"lat"`
	Lng      float64 `json:"lng"`
	Distance float64 `json:"distance_m"`
}

type PlaceHit struct {
	DisplayName string  `json:"display_name"`
	Lat         float64 `json:"lat"`
	Lng         float64 `json:"lng"`
}

type APIResponse struct {
	OK     bool            `json:"ok"`
	Status int             `json:"status"`
	Body   json.RawMessage `json:"body,omitempty"`
	Raw    string          `json:"raw,omitempty"`
	Error  string          `json:"error,omitempty"`
}

type OasisStatus struct {
	State       string `json:"state"` // active | used_today | used_month | not_exist | unknown | error
	Label       string `json:"label"`
	MessageCode string `json:"message_code,omitempty"`
	PromotionID string `json:"promotion_id"`
}

type DashboardData struct {
	FetchedAt time.Time    `json:"fetched_at"`
	Usage     *APIResponse `json:"usage"`
	Profile   *APIResponse `json:"profile"`
	Validate  *APIResponse `json:"validate"`
	Oasis     OasisStatus  `json:"oasis"`
	Toppings  *APIResponse `json:"toppings"`
}

type Client struct {
	mu       sync.Mutex
	stateDir string
	http     *http.Client
	session  Session
	config   Config
}

func NewClient() (*Client, error) {
	stateDir := resolveStateDir()
	if err := os.MkdirAll(stateDir, 0o700); err != nil {
		return nil, fmt.Errorf("create state dir: %w", err)
	}
	c := &Client{
		stateDir: stateDir,
		http: &http.Client{
			Timeout: 25 * time.Second,
		},
	}
	_ = c.loadSessionLocked()
	_ = c.loadConfigLocked()
	return c, nil
}

func resolveStateDir() string {
	if d := strings.TrimSpace(os.Getenv("POVO_OASIS_STATE_DIR")); d != "" {
		return d
	}
	if xdg := strings.TrimSpace(os.Getenv("XDG_STATE_HOME")); xdg != "" {
		return filepath.Join(xdg, "povo-oasis")
	}
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return filepath.Join(os.TempDir(), "povo-oasis")
	}
	return filepath.Join(home, ".local", "state", "povo-oasis")
}

func (c *Client) sessionPath() string { return filepath.Join(c.stateDir, "session.json") }
func (c *Client) configPath() string  { return filepath.Join(c.stateDir, "config.json") }

func writeAtomicJSON(path string, v any) error {
	data, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return err
	}
	data = append(data, '\n')
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".tmp-*")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	if err := tmp.Chmod(0o600); err != nil {
		_ = tmp.Close()
		_ = os.Remove(tmpName)
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		_ = os.Remove(tmpName)
		return err
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmpName)
		return err
	}
	return os.Rename(tmpName, path)
}

func (c *Client) loadSessionLocked() error {
	raw, err := os.ReadFile(c.sessionPath())
	if err != nil {
		return err
	}
	var s Session
	if err := json.Unmarshal(raw, &s); err != nil {
		return err
	}
	c.session = s
	return nil
}

func (c *Client) saveSessionLocked() error {
	c.session.UpdatedAt = time.Now()
	return writeAtomicJSON(c.sessionPath(), c.session)
}

func (c *Client) loadConfigLocked() error {
	raw, err := os.ReadFile(c.configPath())
	if err != nil {
		return err
	}
	var cfg Config
	if err := json.Unmarshal(raw, &cfg); err != nil {
		return err
	}
	c.config = cfg
	return nil
}

func (c *Client) saveConfigLocked() error {
	return writeAtomicJSON(c.configPath(), c.config)
}

func (c *Client) ensureDeviceIDLocked() string {
	if c.session.DeviceID != "" {
		return c.session.DeviceID
	}
	var b [12]byte
	_, _ = rand.Read(b[:])
	c.session.DeviceID = "povo-linux-" + hex.EncodeToString(b[:])
	return c.session.DeviceID
}

type SessionInfo struct {
	LoggedIn        bool      `json:"logged_in"`
	Email           string    `json:"email,omitempty"`
	HasRefreshToken bool      `json:"has_refresh_token"`
	ExpiresAt       string    `json:"expires_at,omitempty"`
	Expired         bool      `json:"expired"`
	Config          Config    `json:"config"`
	ShopURL         string    `json:"shop_url"`
	DefaultPromoID  string    `json:"default_promo_id"`
	StateDir        string    `json:"state_dir"`
	Now             time.Time `json:"now"`
}

func (c *Client) SessionInfo() SessionInfo {
	c.mu.Lock()
	defer c.mu.Unlock()
	_ = c.loadSessionLocked()
	_ = c.loadConfigLocked()

	loggedIn := c.session.AccessToken != "" || c.session.RefreshToken != ""
	var expStr string
	expired := false
	if !c.session.ExpiresAt.IsZero() {
		expStr = c.session.ExpiresAt.Format(time.RFC3339)
		expired = time.Now().After(c.session.ExpiresAt)
	}
	return SessionInfo{
		LoggedIn:        loggedIn,
		Email:           c.session.Email,
		HasRefreshToken: c.session.RefreshToken != "",
		ExpiresAt:       expStr,
		Expired:         expired,
		Config:          c.config,
		ShopURL:         povoShopWebURL,
		DefaultPromoID:  defaultPromoID,
		StateDir:        c.stateDir,
		Now:             time.Now(),
	}
}

func (c *Client) UpdateLocation(lat, lng float64, label string) (Config, error) {
	if math.IsNaN(lat) || math.IsNaN(lng) || lat < -90 || lat > 90 || lng < -180 || lng > 180 {
		return Config{}, errors.New("緯度・経度が範囲外です")
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	_ = c.loadConfigLocked()
	c.config.Lat = &lat
	c.config.Lng = &lng
	c.config.SpotLabel = strings.TrimSpace(label)
	if err := c.saveConfigLocked(); err != nil {
		return Config{}, err
	}
	return c.config, nil
}

func (c *Client) SaveFavoriteSpot(spot SavedSpot) (Config, error) {
	spot.Name = strings.TrimSpace(spot.Name)
	if spot.Name == "" {
		return Config{}, errors.New("スポット名を入力してください")
	}
	if math.IsNaN(spot.Lat) || math.IsNaN(spot.Lng) || spot.Lat < -90 || spot.Lat > 90 || spot.Lng < -180 || spot.Lng > 180 {
		return Config{}, errors.New("緯度・経度が範囲外です")
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	_ = c.loadConfigLocked()
	if spot.ID == "" {
		var b [6]byte
		_, _ = rand.Read(b[:])
		spot.ID = hex.EncodeToString(b[:])
	}
	replaced := false
	for i := range c.config.SavedSpots {
		if c.config.SavedSpots[i].ID == spot.ID {
			c.config.SavedSpots[i] = spot
			replaced = true
			break
		}
	}
	if !replaced {
		c.config.SavedSpots = append(c.config.SavedSpots, spot)
	}
	if err := c.saveConfigLocked(); err != nil {
		return Config{}, err
	}
	return c.config, nil
}

func (c *Client) DeleteFavoriteSpot(id string) (Config, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	_ = c.loadConfigLocked()
	next := make([]SavedSpot, 0, len(c.config.SavedSpots))
	for _, s := range c.config.SavedSpots {
		if s.ID != id {
			next = append(next, s)
		}
	}
	c.config.SavedSpots = next
	if err := c.saveConfigLocked(); err != nil {
		return Config{}, err
	}
	return c.config, nil
}

func (c *Client) Logout() error {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.session = Session{}
	err := os.Remove(c.sessionPath())
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	return err
}

func (c *Client) SendEmailOTP(ctx context.Context, email string) error {
	email = strings.TrimSpace(strings.ToLower(email))
	if email == "" || !strings.Contains(email, "@") {
		return errors.New("メールアドレスを入力してください")
	}
	payload := map[string]any{
		"client_id":  povoClientID,
		"connection": "email",
		"email":      email,
		"send":       "code",
	}
	resp, err := c.doJSON(ctx, http.MethodPost, auth0Base+"/passwordless/start", payload, nil)
	if err != nil {
		return err
	}
	if !resp.OK {
		return fmt.Errorf("OTP 送信失敗 (%d): %s", resp.Status, extractErrMsg(resp))
	}
	return nil
}

type tokenResponse struct {
	AccessToken      string `json:"access_token"`
	RefreshToken     string `json:"refresh_token"`
	IDToken          string `json:"id_token"`
	ExpiresIn        int    `json:"expires_in"`
	Error            string `json:"error"`
	ErrorDescription string `json:"error_description"`
}

func (c *Client) VerifyEmailOTP(ctx context.Context, email, otp string) error {
	email = strings.TrimSpace(strings.ToLower(email))
	otp = strings.TrimSpace(otp)
	if email == "" || otp == "" {
		return errors.New("メールアドレスと認証コードを入力してください")
	}
	c.mu.Lock()
	deviceID := c.ensureDeviceIDLocked()
	c.mu.Unlock()

	payload := map[string]any{
		"grant_type":  "http://auth0.com/oauth/grant-type/passwordless/otp",
		"client_id":   povoClientID,
		"username":    email,
		"otp":         otp,
		"realm":       "email",
		"scope":       povoScope,
		"audience":    povoAudience,
		"device_id":   deviceID,
		"user_lang":   "ja",
		"user_action": "dataonly",
	}
	resp, err := c.doJSON(ctx, http.MethodPost, auth0Base+"/oauth/token?user_action=dataonly", payload, nil)
	if err != nil {
		return err
	}
	var tr tokenResponse
	_ = json.Unmarshal(resp.Body, &tr)
	if !resp.OK || tr.AccessToken == "" {
		msg := tr.ErrorDescription
		if msg == "" {
			msg = tr.Error
		}
		if msg == "" {
			msg = extractErrMsg(resp)
		}
		return fmt.Errorf("認証失敗 (%d): %s", resp.Status, msg)
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	c.session.Email = email
	c.session.AccessToken = tr.AccessToken
	if tr.RefreshToken != "" {
		c.session.RefreshToken = tr.RefreshToken
	}
	if tr.IDToken != "" {
		c.session.IDToken = tr.IDToken
	}
	if tr.ExpiresIn > 0 {
		c.session.ExpiresAt = time.Now().Add(time.Duration(tr.ExpiresIn) * time.Second)
	} else {
		c.session.ExpiresAt = time.Now().Add(55 * time.Minute)
	}
	return c.saveSessionLocked()
}

func (c *Client) SetManualToken(accessToken, refreshToken, email string) error {
	accessToken = strings.TrimSpace(accessToken)
	refreshToken = strings.TrimSpace(refreshToken)
	if accessToken == "" && refreshToken == "" {
		return errors.New("access_token または refresh_token を入力してください")
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	_ = c.loadSessionLocked()
	if email = strings.TrimSpace(email); email != "" {
		c.session.Email = email
	}
	if accessToken != "" {
		c.session.AccessToken = accessToken
		c.session.ExpiresAt = time.Now().Add(55 * time.Minute)
	}
	if refreshToken != "" {
		c.session.RefreshToken = refreshToken
	}
	return c.saveSessionLocked()
}

func (c *Client) RefreshSession(ctx context.Context) error {
	c.mu.Lock()
	_ = c.loadSessionLocked()
	rt := c.session.RefreshToken
	c.mu.Unlock()
	if rt == "" {
		return errors.New("refresh_token がありません（再ログインしてください）")
	}

	payload := map[string]any{
		"grant_type":    "refresh_token",
		"client_id":     povoClientID,
		"refresh_token": rt,
	}
	resp, err := c.doJSON(ctx, http.MethodPost, auth0Base+"/oauth/token", payload, nil)
	if err != nil {
		return err
	}
	var tr tokenResponse
	_ = json.Unmarshal(resp.Body, &tr)
	if !resp.OK || tr.AccessToken == "" {
		msg := tr.ErrorDescription
		if msg == "" {
			msg = tr.Error
		}
		if msg == "" {
			msg = extractErrMsg(resp)
		}
		return fmt.Errorf("トークン更新失敗 (%d): %s", resp.Status, msg)
	}

	c.mu.Lock()
	defer c.mu.Unlock()
	c.session.AccessToken = tr.AccessToken
	if tr.RefreshToken != "" {
		c.session.RefreshToken = tr.RefreshToken
	}
	if tr.IDToken != "" {
		c.session.IDToken = tr.IDToken
	}
	if tr.ExpiresIn > 0 {
		c.session.ExpiresAt = time.Now().Add(time.Duration(tr.ExpiresIn) * time.Second)
	} else {
		c.session.ExpiresAt = time.Now().Add(55 * time.Minute)
	}
	return c.saveSessionLocked()
}

func (c *Client) ensureAccessToken(ctx context.Context) (string, error) {
	c.mu.Lock()
	_ = c.loadSessionLocked()
	tok := c.session.AccessToken
	rt := c.session.RefreshToken
	exp := c.session.ExpiresAt
	c.mu.Unlock()

	if tok == "" && rt == "" {
		return "", errNotLoggedIn
	}
	needsRefresh := tok == "" || (!exp.IsZero() && time.Now().Add(2*time.Minute).After(exp))
	if needsRefresh && rt != "" {
		if err := c.RefreshSession(ctx); err == nil {
			c.mu.Lock()
			tok = c.session.AccessToken
			c.mu.Unlock()
		} else if tok == "" {
			return "", err
		}
	}
	if tok == "" {
		return "", errNotLoggedIn
	}
	return tok, nil
}

func (c *Client) doPovoAPI(ctx context.Context, method, path string, body any, extraHeaders map[string]string) (*APIResponse, error) {
	tok, err := c.ensureAccessToken(ctx)
	if err != nil {
		return nil, err
	}
	fullURL := povoAPIBase + path
	call := func(bearer string) (*APIResponse, error) {
		headers := map[string]string{
			"Origin":          povoOrigin,
			"Referer":         povoReferer,
			"Authorization":   "Bearer " + bearer,
			"Accept-Language": "ja-JP",
		}
		for k, v := range extraHeaders {
			headers[k] = v
		}
		return c.doJSON(ctx, method, fullURL, body, headers)
	}

	resp, err := call(tok)
	if err != nil {
		return nil, err
	}
	if resp.Status == http.StatusUnauthorized {
		if rerr := c.RefreshSession(ctx); rerr == nil {
			c.mu.Lock()
			newTok := c.session.AccessToken
			c.mu.Unlock()
			if newTok != "" && newTok != tok {
				return call(newTok)
			}
		}
	}
	return resp, nil
}

func (c *Client) doJSON(ctx context.Context, method, rawURL string, payload any, headers map[string]string) (*APIResponse, error) {
	var bodyReader io.Reader
	if payload != nil {
		b, err := json.Marshal(payload)
		if err != nil {
			return nil, err
		}
		bodyReader = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, rawURL, bodyReader)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("User-Agent", userAgentStr)
	if payload != nil {
		req.Header.Set("Content-Type", "application/json; charset=utf-8")
	}
	for k, v := range headers {
		req.Header.Set(k, v)
	}

	res, err := c.http.Do(req)
	if err != nil {
		return nil, err
	}
	defer res.Body.Close()
	data, err := io.ReadAll(io.LimitReader(res.Body, 4<<20))
	if err != nil {
		return nil, err
	}
	out := &APIResponse{
		OK:     res.StatusCode >= 200 && res.StatusCode < 300,
		Status: res.StatusCode,
	}
	trimmed := bytes.TrimSpace(data)
	if len(trimmed) > 0 && json.Valid(trimmed) {
		out.Body = json.RawMessage(trimmed)
	} else {
		out.Raw = string(trimmed)
	}
	if !out.OK {
		out.Error = extractErrMsg(out)
	}
	return out, nil
}

func extractErrMsg(resp *APIResponse) string {
	if resp == nil {
		return "unknown error"
	}
	if len(resp.Body) > 0 {
		var m map[string]any
		if json.Unmarshal(resp.Body, &m) == nil {
			if e, ok := m["error"].(map[string]any); ok {
				if mc, ok := e["message_code"].(string); ok && mc != "" {
					if msg, ok := e["message"].(string); ok && msg != "" && msg != mc {
						return mc + ": " + msg
					}
					return mc
				}
				if msg, ok := e["message"].(string); ok && msg != "" {
					return msg
				}
			}
			for _, k := range []string{"error_description", "message_code", "message", "error"} {
				if s, ok := m[k].(string); ok && s != "" {
					return s
				}
			}
		}
		raw := string(resp.Body)
		if len(raw) > 200 {
			raw = raw[:200]
		}
		return raw
	}
	if resp.Raw != "" {
		if len(resp.Raw) > 200 {
			return resp.Raw[:200]
		}
		return resp.Raw
	}
	return fmt.Sprintf("HTTP %d", resp.Status)
}

func (c *Client) FetchUsageDetails(ctx context.Context) (*APIResponse, error) {
	return c.doPovoAPI(ctx, http.MethodGet, "/api/v1/quilt/openapi/usage-details", nil, nil)
}

func (c *Client) FetchProfile(ctx context.Context) (*APIResponse, error) {
	return c.doPovoAPI(ctx, http.MethodGet, "/user-service/v6/jp/ja/mobile/users/profile?include_telco=true", nil, nil)
}

func (c *Client) FetchEligibleToppings(ctx context.Context) (*APIResponse, error) {
	path := "/v2/jp/ja/mobile/shop/orders/eligible_toppings?partner_client_id=" + url.QueryEscape(povoClientID)
	return c.doPovoAPI(ctx, http.MethodGet, path, nil, nil)
}

func (c *Client) ValidateOasis(ctx context.Context) (*APIResponse, OasisStatus, error) {
	resp, err := c.doPovoAPI(ctx, http.MethodGet, "/rewards/v5/jp/ja/webfront/system/lawson_oasis/validate", nil, nil)
	if err != nil {
		return nil, OasisStatus{State: "error", Label: err.Error(), PromotionID: defaultPromoID}, err
	}
	return resp, parseOasisStatus(resp), nil
}

func parseOasisStatus(resp *APIResponse) OasisStatus {
	st := OasisStatus{
		State:       "unknown",
		Label:       "状態不明",
		PromotionID: defaultPromoID,
	}
	if resp == nil || len(resp.Body) == 0 {
		if resp != nil && !resp.OK {
			st.State = "error"
			st.Label = fmt.Sprintf("確認失敗 (%d)", resp.Status)
		}
		return st
	}
	var root map[string]any
	if err := json.Unmarshal(resp.Body, &root); err != nil {
		return st
	}

	// Extract promotion_id recursively if present.
	if pid := findStringField(root, "promotion_id"); pid != "" {
		st.PromotionID = pid
	}
	mc := findStringField(root, "message_code")
	st.MessageCode = mc

	switch mc {
	case "inactive_banner_used_today_url":
		st.State = "used_today"
		st.Label = "本日は利用済み"
		return st
	case "inactive_banner_used_month_url":
		st.State = "used_month"
		st.Label = "今月の上限到達"
		return st
	case "PROMOTION_NOT_EXIST":
		st.State = "not_exist"
		st.Label = "対象プロモーションなし"
		return st
	}

	if resp.OK {
		if result, ok := root["result"].(map[string]any); ok {
			if pid, ok := result["promotion_id"].(string); ok && pid != "" {
				st.PromotionID = pid
				st.State = "active"
				st.Label = "チャージ可能"
				return st
			}
			if len(result) > 0 {
				st.State = "active"
				st.Label = "チャージ可能"
				return st
			}
		}
		if arr, ok := root["result"].([]any); ok && len(arr) > 0 {
			st.State = "active"
			st.Label = "チャージ可能"
			return st
		}
		st.State = "active"
		st.Label = "チャージ可能"
		return st
	}

	st.State = "error"
	st.Label = extractErrMsg(resp)
	return st
}

func findStringField(v any, key string) string {
	switch t := v.(type) {
	case map[string]any:
		if s, ok := t[key].(string); ok && s != "" {
			return s
		}
		for _, child := range t {
			if found := findStringField(child, key); found != "" {
				return found
			}
		}
	case []any:
		for _, child := range t {
			if found := findStringField(child, key); found != "" {
				return found
			}
		}
	}
	return ""
}

func (c *Client) ClaimOasis(ctx context.Context, promoID string, lat, lng float64) (*APIResponse, error) {
	promoID = strings.TrimSpace(promoID)
	if promoID == "" {
		promoID = defaultPromoID
	}
	if math.IsNaN(lat) || math.IsNaN(lng) || lat < -90 || lat > 90 || lng < -180 || lng > 180 {
		return nil, errors.New("緯度・経度が範囲外です")
	}
	// Persist last used coordinates.
	c.mu.Lock()
	_ = c.loadConfigLocked()
	c.config.Lat = &lat
	c.config.Lng = &lng
	_ = c.saveConfigLocked()
	c.mu.Unlock()

	path := "/rewards/v5/jp/ja/webfront/actions/claim/system_wide_promotion/" + url.PathEscape(promoID)
	// povo rewards API expects [longitude, latitude].
	payload := map[string]any{
		"location": []float64{lng, lat},
	}
	return c.doPovoAPI(ctx, http.MethodPost, path, payload, nil)
}

func (c *Client) ApplyPromoCode(ctx context.Context, code string) (*APIResponse, error) {
	code = strings.TrimSpace(code)
	if code == "" {
		return nil, errors.New("プロモコードを入力してください")
	}
	payload := map[string]any{
		"code": code,
	}
	return c.doPovoAPI(ctx, http.MethodPost, "/rewards/v5/jp/ja/openapiweb/promotions/code/set", payload, nil)
}

func (c *Client) FetchDashboard(ctx context.Context) (*DashboardData, error) {
	if _, err := c.ensureAccessToken(ctx); err != nil {
		return nil, err
	}
	out := &DashboardData{
		FetchedAt: time.Now(),
	}
	var wg sync.WaitGroup
	wg.Add(4)

	go func() {
		defer wg.Done()
		resp, err := c.FetchUsageDetails(ctx)
		if err != nil {
			out.Usage = &APIResponse{Error: err.Error()}
			return
		}
		out.Usage = resp
	}()

	go func() {
		defer wg.Done()
		resp, err := c.FetchProfile(ctx)
		if err != nil {
			out.Profile = &APIResponse{Error: err.Error()}
			return
		}
		out.Profile = resp
	}()

	go func() {
		defer wg.Done()
		resp, status, err := c.ValidateOasis(ctx)
		if err != nil {
			out.Validate = &APIResponse{Error: err.Error()}
			out.Oasis = status
			return
		}
		out.Validate = resp
		out.Oasis = status
	}()

	go func() {
		defer wg.Done()
		resp, err := c.FetchEligibleToppings(ctx)
		if err != nil {
			out.Toppings = &APIResponse{Error: err.Error()}
			return
		}
		out.Toppings = resp
	}()

	wg.Wait()
	return out, nil
}

// --- Overpass & Nominatim spot search ---

func haversineM(lat1, lng1, lat2, lng2 float64) float64 {
	const earthR = 6371000.0
	toR := func(d float64) float64 { return d * math.Pi / 180.0 }
	dLat := toR(lat2 - lat1)
	dLng := toR(lng2 - lng1)
	a := math.Pow(math.Sin(dLat/2), 2) +
		math.Cos(toR(lat1))*math.Cos(toR(lat2))*math.Pow(math.Sin(dLng/2), 2)
	return 2 * earthR * math.Asin(math.Sqrt(a))
}

func classifySpot(tags map[string]string) (kind, name string, ok bool) {
	if len(tags) == 0 {
		return "", "", false
	}
	blob := strings.Join([]string{
		tags["name"], tags["brand"], tags["brand:en"],
		tags["operator"], tags["operator:en"], tags["network"],
	}, " | ")
	if lawsonRe.MatchString(blob) || lawsonRe.MatchString(tags["name"]) || lawsonRe.MatchString(tags["brand"]) {
		n := tags["name"]
		if n == "" {
			n = tags["brand"]
		}
		if n == "" {
			n = "ローソン"
		}
		return "ローソン", n, true
	}
	isStation := tags["railway"] == "station" || tags["railway"] == "halt" ||
		tags["public_transport"] == "station" || tags["station"] == "subway"
	if !isStation {
		return "", "", false
	}
	if stationNgRe.MatchString(blob) || !stationOkRe.MatchString(blob) {
		return "", "", false
	}
	n := tags["name"]
	if n == "" {
		n = "対象駅"
	}
	return "対象駅", n, true
}

type overpassResponse struct {
	Elements []struct {
		Lat    *float64          `json:"lat"`
		Lon    *float64          `json:"lon"`
		Center *struct {
			Lat float64 `json:"lat"`
			Lon float64 `json:"lon"`
		} `json:"center"`
		Tags map[string]string `json:"tags"`
	} `json:"elements"`
}

func (c *Client) overpassQuery(ctx context.Context, lat, lng float64, radiusM int) ([]SpotCandidate, error) {
	q := fmt.Sprintf(`[out:json][timeout:10];
(
  nw["brand"~"Lawson|ローソン",i](around:%d,%.6f,%.6f);
  nw["name"~"ローソン|LAWSON|Lawson"]["shop"="convenience"](around:%d,%.6f,%.6f);
  nw["railway"="station"](around:%d,%.6f,%.6f);
);
out center tags;`, radiusM, lat, lng, radiusM, lat, lng, radiusM, lat, lng)

	form := "data=" + url.QueryEscape(q)
	overpassClient := &http.Client{Timeout: 12 * time.Second}
	var lastErr error
	for _, ep := range overpassEndpoints {
		req, err := http.NewRequestWithContext(ctx, http.MethodPost, ep, strings.NewReader(form))
		if err != nil {
			lastErr = err
			continue
		}
		req.Header.Set("Content-Type", "application/x-www-form-urlencoded;charset=UTF-8")
		req.Header.Set("User-Agent", "povo-oasis-linux/1.0")
		res, err := overpassClient.Do(req)
		if err != nil {
			lastErr = err
			continue
		}
		raw, rerr := io.ReadAll(io.LimitReader(res.Body, 8<<20))
		_ = res.Body.Close()
		if rerr != nil {
			lastErr = rerr
			continue
		}
		if res.StatusCode < 200 || res.StatusCode >= 300 {
			lastErr = fmt.Errorf("Overpass HTTP %d", res.StatusCode)
			continue
		}
		var parsed overpassResponse
		if err := json.Unmarshal(raw, &parsed); err != nil {
			lastErr = err
			continue
		}

		seen := make(map[string]struct{})
		candidates := make([]SpotCandidate, 0, len(parsed.Elements))
		for _, el := range parsed.Elements {
			var elat, elng float64
			switch {
			case el.Lat != nil && el.Lon != nil:
				elat, elng = *el.Lat, *el.Lon
			case el.Center != nil:
				elat, elng = el.Center.Lat, el.Center.Lon
			default:
				continue
			}
			kind, name, ok := classifySpot(el.Tags)
			if !ok {
				continue
			}
			dedupeKey := fmt.Sprintf("%s|%s|%.4f|%.4f", kind, name, elat, elng)
			if _, exists := seen[dedupeKey]; exists {
				continue
			}
			seen[dedupeKey] = struct{}{}
			candidates = append(candidates, SpotCandidate{
				Kind:     kind,
				Name:     name,
				Lat:      elat,
				Lng:      elng,
				Distance: haversineM(lat, lng, elat, elng),
			})
		}
		sort.Slice(candidates, func(i, j int) bool {
			return candidates[i].Distance < candidates[j].Distance
		})
		if len(candidates) > 15 {
			candidates = candidates[:15]
		}
		return candidates, nil
	}
	if lastErr == nil {
		lastErr = errors.New("Overpass 検索に失敗しました")
	}
	return nil, lastErr
}

func (c *Client) nominatimLawsonFallback(ctx context.Context, lat, lng float64) ([]SpotCandidate, error) {
	// ~3km bounding box around the center point.
	const dLat = 0.027
	const dLng = 0.034
	viewbox := fmt.Sprintf("%.6f,%.6f,%.6f,%.6f", lng-dLng, lat+dLat, lng+dLng, lat-dLat)
	u := "https://nominatim.openstreetmap.org/search?format=json&countrycodes=jp&accept-language=ja&limit=12&bounded=1&viewbox=" +
		url.QueryEscape(viewbox) + "&q=" + url.QueryEscape("ローソン")
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", "povo-oasis-linux/1.0 (https://github.com/mitac31709/MySettings)")
	req.Header.Set("Accept", "application/json")
	res, err := c.http.Do(req)
	if err != nil {
		return nil, err
	}
	defer res.Body.Close()
	if res.StatusCode < 200 || res.StatusCode >= 300 {
		return nil, fmt.Errorf("Nominatim HTTP %d", res.StatusCode)
	}
	var raw []struct {
		Name        string  `json:"name"`
		DisplayName string  `json:"display_name"`
		Lat         float64 `json:"lat,string"`
		Lon         float64 `json:"lon,string"`
	}
	if err := json.NewDecoder(io.LimitReader(res.Body, 1<<20)).Decode(&raw); err != nil {
		return nil, err
	}
	out := make([]SpotCandidate, 0, len(raw))
	for _, r := range raw {
		name := strings.TrimSpace(r.Name)
		if name == "" {
			name = strings.Split(r.DisplayName, ",")[0]
		}
		if !lawsonRe.MatchString(name) && !lawsonRe.MatchString(r.DisplayName) {
			continue
		}
		out = append(out, SpotCandidate{
			Kind:     "ローソン",
			Name:     name,
			Lat:      r.Lat,
			Lng:      r.Lon,
			Distance: haversineM(lat, lng, r.Lat, r.Lon),
		})
	}
	sort.Slice(out, func(i, j int) bool {
		return out[i].Distance < out[j].Distance
	})
	return out, nil
}

func (c *Client) SearchNearbySpots(ctx context.Context, lat, lng float64) ([]SpotCandidate, error) {
	if math.IsNaN(lat) || math.IsNaN(lng) || lat < -90 || lat > 90 || lng < -180 || lng > 180 {
		return nil, errors.New("緯度・経度が範囲外です")
	}
	var lastErr error
	for _, r := range []int{600, 1800, 5000} {
		spots, err := c.overpassQuery(ctx, lat, lng, r)
		if err != nil {
			lastErr = err
			break
		}
		if len(spots) > 0 {
			return spots, nil
		}
	}
	if spots, err := c.nominatimLawsonFallback(ctx, lat, lng); err == nil && len(spots) > 0 {
		return spots, nil
	}
	if lastErr != nil {
		return nil, lastErr
	}
	return []SpotCandidate{}, nil
}

func (c *Client) GeocodePlace(ctx context.Context, query string) ([]PlaceHit, error) {
	query = strings.TrimSpace(query)
	if query == "" {
		return nil, errors.New("地名または駅名を入力してください")
	}
	u := "https://nominatim.openstreetmap.org/search?format=json&countrycodes=jp&accept-language=ja&limit=5&q=" + url.QueryEscape(query)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", "povo-oasis-linux/1.0 (https://github.com/mitac31709/MySettings)")
	req.Header.Set("Accept", "application/json")
	res, err := c.http.Do(req)
	if err != nil {
		return nil, err
	}
	defer res.Body.Close()
	if res.StatusCode < 200 || res.StatusCode >= 300 {
		return nil, fmt.Errorf("地名検索失敗 (HTTP %d)", res.StatusCode)
	}
	var raw []struct {
		DisplayName string  `json:"display_name"`
		Lat         float64 `json:"lat,string"`
		Lon         float64 `json:"lon,string"`
	}
	if err := json.NewDecoder(io.LimitReader(res.Body, 1<<20)).Decode(&raw); err != nil {
		return nil, err
	}
	hits := make([]PlaceHit, 0, len(raw))
	for _, r := range raw {
		hits = append(hits, PlaceHit{
			DisplayName: r.DisplayName,
			Lat:         r.Lat,
			Lng:         r.Lon,
		})
	}
	return hits, nil
}
