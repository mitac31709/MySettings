package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net/http"
	"net/http/cookiejar"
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
	auth0Base       = "https://pjp-povo.jp.auth0.com"
	povoClientID    = "XEmOoDzmj3Uo6TPGHkU7ChignFq8h7xg"
	povoAudience    = "https://pjp-povo.jp.povo.com/api/v2"
	povoRedirectURI = "https://shop.povo.jp"
	povoScope       = "openid profile email offline_access"
	povoAPIBase     = "https://app.povo.jp"
	povoOrigin      = "https://kddi-openapi-web.povo.jp"
	povoReferer     = "https://kddi-openapi-web.povo.jp/"
	defaultPromoID  = "670f9fbb4af32b0012ce9d8a"
	povoShopWebURL  = "https://shop.povo.jp/dashboard/povo-segment-1?clientid=" + povoClientID
	userAgentStr    = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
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
	// Matches Auth0 Classic Universal Login embedded config: window.atob("...")
	auth0AtobRe = regexp.MustCompile(`window\.atob\("([A-Za-z0-9+/=]+)"\)`)
)

var errNotLoggedIn = errors.New("未ログインです")

type StoredCookie struct {
	Name    string    `json:"name"`
	Value   string    `json:"value"`
	Path    string    `json:"path,omitempty"`
	Expires time.Time `json:"expires,omitempty"`
}

type Session struct {
	Email        string         `json:"email,omitempty"`
	AccessToken  string         `json:"access_token,omitempty"`
	RefreshToken string         `json:"refresh_token,omitempty"`
	IDToken      string         `json:"id_token,omitempty"`
	DeviceID     string         `json:"device_id,omitempty"`
	Auth0Cookies []StoredCookie `json:"auth0_cookies,omitempty"`
	ExpiresAt    time.Time      `json:"expires_at,omitempty"`
	UpdatedAt    time.Time      `json:"updated_at,omitempty"`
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

type pendingAuth struct {
	Email         string
	CodeVerifier  string
	CodeChallenge string
	Nonce         string
	State         string
	CSRF          string
	IntState      string
	Jar           *cookiejar.Jar
	CreatedAt     time.Time
}

type Client struct {
	mu       sync.Mutex
	stateDir string
	http     *http.Client
	session  Session
	config   Config
	pending  *pendingAuth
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

	loggedIn := c.session.AccessToken != "" || c.session.RefreshToken != "" || len(c.session.Auth0Cookies) > 0
	var expStr string
	expired := false
	if !c.session.ExpiresAt.IsZero() {
		expStr = c.session.ExpiresAt.Format(time.RFC3339)
		expired = time.Now().After(c.session.ExpiresAt)
	}
	return SessionInfo{
		LoggedIn:        loggedIn,
		Email:           c.session.Email,
		HasRefreshToken: c.session.RefreshToken != "" || len(c.session.Auth0Cookies) > 0,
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
	c.pending = nil
	err := os.Remove(c.sessionPath())
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	return err
}

func randomBase64URL(n int) string {
	b := make([]byte, n)
	_, _ = rand.Read(b)
	return base64.RawURLEncoding.EncodeToString(b)
}

func generatePKCE() (verifier, challenge string) {
	verifier = randomBase64URL(32)
	sum := sha256.Sum256([]byte(verifier))
	challenge = base64.RawURLEncoding.EncodeToString(sum[:])
	return verifier, challenge
}

type auth0LoginConfig struct {
	ExtraParams struct {
		State    string `json:"state"`
		CSRF     string `json:"_csrf"`
		IntState string `json:"_intstate"`
	} `json:"extraParams"`
	InternalOptions struct {
		State    string `json:"state"`
		CSRF     string `json:"_csrf"`
		IntState string `json:"_intstate"`
	} `json:"internalOptions"`
}

func parseAuth0LoginConfig(html []byte) (state, csrf, intState string, err error) {
	matches := auth0AtobRe.FindAllSubmatch(html, -1)
	for _, m := range matches {
		decoded, derr := base64.StdEncoding.DecodeString(string(m[1]))
		if derr != nil {
			continue
		}
		var cfg auth0LoginConfig
		if jerr := json.Unmarshal(decoded, &cfg); jerr != nil {
			continue
		}
		st := cfg.ExtraParams.State
		if st == "" {
			st = cfg.InternalOptions.State
		}
		cs := cfg.ExtraParams.CSRF
		if cs == "" {
			cs = cfg.InternalOptions.CSRF
		}
		is := cfg.ExtraParams.IntState
		if is == "" {
			is = cfg.InternalOptions.IntState
		}
		if st != "" {
			if is == "" {
				is = "deprecated"
			}
			return st, cs, is, nil
		}
	}
	return "", "", "", errors.New("Auth0 ログインページから state を取得できませんでした")
}

func snapshotAuth0Cookies(jar *cookiejar.Jar) []StoredCookie {
	if jar == nil {
		return nil
	}
	u, err := url.Parse(auth0Base + "/")
	if err != nil {
		return nil
	}
	raw := jar.Cookies(u)
	out := make([]StoredCookie, 0, len(raw))
	for _, ck := range raw {
		if ck.Name == "" || ck.Value == "" {
			continue
		}
		out = append(out, StoredCookie{
			Name:    ck.Name,
			Value:   ck.Value,
			Path:    ck.Path,
			Expires: ck.Expires,
		})
	}
	return out
}

func restoreAuth0Cookies(cookies []StoredCookie) *cookiejar.Jar {
	jar, _ := cookiejar.New(nil)
	if len(cookies) == 0 {
		return jar
	}
	u, err := url.Parse(auth0Base + "/")
	if err != nil {
		return jar
	}
	list := make([]*http.Cookie, 0, len(cookies))
	for _, sc := range cookies {
		p := sc.Path
		if p == "" {
			p = "/"
		}
		list = append(list, &http.Cookie{
			Name:    sc.Name,
			Value:   sc.Value,
			Path:    p,
			Expires: sc.Expires,
			Secure:  true,
		})
	}
	jar.SetCookies(u, list)
	return jar
}

func (c *Client) initAuth0Login(ctx context.Context, email string) (*pendingAuth, error) {
	verifier, challenge := generatePKCE()
	clientState := randomBase64URL(16)
	nonce := randomBase64URL(16)

	jar, err := cookiejar.New(nil)
	if err != nil {
		return nil, err
	}
	authHTTP := &http.Client{
		Timeout: 25 * time.Second,
		Jar:     jar,
	}

	q := url.Values{
		"client_id":             {povoClientID},
		"redirect_uri":          {povoRedirectURI},
		"response_type":         {"code"},
		"scope":                 {povoScope},
		"audience":              {povoAudience},
		"code_challenge":        {challenge},
		"code_challenge_method": {"S256"},
		"state":                 {clientState},
		"nonce":                 {nonce},
		"user_lang":             {"ja"},
		"user_action":           {"dataonly_login"},
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, auth0Base+"/authorize?"+q.Encode(), nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", userAgentStr)
	req.Header.Set("Accept", "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8")
	req.Header.Set("Accept-Language", "ja,en-US;q=0.9,en;q=0.8")

	res, err := authHTTP.Do(req)
	if err != nil {
		return nil, fmt.Errorf("Auth0 認証初期化失敗: %w", err)
	}
	defer res.Body.Close()
	body, err := io.ReadAll(io.LimitReader(res.Body, 2<<20))
	if err != nil {
		return nil, err
	}
	if res.StatusCode < 200 || res.StatusCode >= 300 {
		return nil, fmt.Errorf("Auth0 ログイン画面取得失敗 (HTTP %d)", res.StatusCode)
	}
	state, csrf, intState, err := parseAuth0LoginConfig(body)
	if err != nil {
		return nil, err
	}
	return &pendingAuth{
		Email:         email,
		CodeVerifier:  verifier,
		CodeChallenge: challenge,
		Nonce:         nonce,
		State:         state,
		CSRF:          csrf,
		IntState:      intState,
		Jar:           jar,
		CreatedAt:     time.Now(),
	}, nil
}

func doJSONWithClient(ctx context.Context, cli *http.Client, method, rawURL string, payload any, headers map[string]string) (*APIResponse, error) {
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
	res, err := cli.Do(req)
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

func (c *Client) SendEmailOTP(ctx context.Context, email string) error {
	email = strings.TrimSpace(strings.ToLower(email))
	if email == "" || !strings.Contains(email, "@") {
		return errors.New("メールアドレスを入力してください")
	}
	pending, err := c.initAuth0Login(ctx, email)
	if err != nil {
		return err
	}

	authHTTP := &http.Client{
		Timeout: 25 * time.Second,
		Jar:     pending.Jar,
	}
	payload := map[string]any{
		"client_id":  povoClientID,
		"connection": "email",
		"email":      email,
		"send":       "code",
		"authParams": map[string]any{
			"scope":                 povoScope,
			"redirect_uri":          povoRedirectURI,
			"response_type":         "code",
			"audience":              povoAudience,
			"code_challenge":        pending.CodeChallenge,
			"code_challenge_method": "S256",
			"state":                 pending.State,
			"_csrf":                 pending.CSRF,
			"_intstate":             pending.IntState,
			"nonce":                 pending.Nonce,
			"protocol":              "oauth2",
		},
	}
	headers := map[string]string{
		"Origin":             auth0Base,
		"Referer":            auth0Base + "/login",
		"x-request-language": "ja",
	}
	resp, err := doJSONWithClient(ctx, authHTTP, http.MethodPost, auth0Base+"/passwordless/start", payload, headers)
	if err != nil {
		return err
	}
	if !resp.OK {
		return fmt.Errorf("OTP 送信失敗 (%d): %s", resp.Status, extractErrMsg(resp))
	}

	c.mu.Lock()
	c.pending = pending
	c.mu.Unlock()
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

func isShopCallbackHost(host string) bool {
	h := strings.ToLower(strings.TrimSpace(host))
	return h == "shop.povo.jp" || h == "www.shop.povo.jp"
}

func extractAuthCodeFromRedirect(ctx context.Context, jar *cookiejar.Jar, startURL string) (string, error) {
	var capturedURL *url.URL
	cli := &http.Client{
		Timeout: 25 * time.Second,
		Jar:     jar,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if isShopCallbackHost(req.URL.Host) {
				capturedURL = req.URL
				return http.ErrUseLastResponse
			}
			if len(via) >= 12 {
				return errors.New("リダイレクト回数が上限を超えました")
			}
			return nil
		},
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, startURL, nil)
	if err != nil {
		return "", err
	}
	req.Header.Set("User-Agent", userAgentStr)
	req.Header.Set("Referer", auth0Base+"/login")

	res, err := cli.Do(req)
	if err != nil {
		return "", err
	}
	defer res.Body.Close()

	if capturedURL == nil && res.StatusCode >= 300 && res.StatusCode < 400 {
		if loc := res.Header.Get("Location"); loc != "" {
			if u, perr := res.Request.URL.Parse(loc); perr == nil && isShopCallbackHost(u.Host) {
				capturedURL = u
			}
		}
	}
	if capturedURL == nil {
		return "", fmt.Errorf("認証コードのリダイレクトを取得できませんでした (HTTP %d, url=%s)", res.StatusCode, res.Request.URL.Path)
	}
	q := capturedURL.Query()
	if authErr := q.Get("error"); authErr != "" {
		desc := q.Get("error_description")
		if desc != "" {
			return "", fmt.Errorf("%s: %s", authErr, desc)
		}
		return "", errors.New(authErr)
	}
	code := q.Get("code")
	if code == "" {
		return "", errors.New("コールバック URL に code が含まれていません")
	}
	return code, nil
}

func (c *Client) exchangeAuthCode(ctx context.Context, code, codeVerifier string) (*tokenResponse, error) {
	form := url.Values{
		"grant_type":    {"authorization_code"},
		"client_id":     {povoClientID},
		"redirect_uri":  {povoRedirectURI},
		"code":          {code},
		"code_verifier": {codeVerifier},
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, auth0Base+"/oauth/token", strings.NewReader(form.Encode()))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	req.Header.Set("Accept", "application/json")
	req.Header.Set("Origin", povoRedirectURI)
	req.Header.Set("Referer", povoRedirectURI+"/")
	req.Header.Set("User-Agent", userAgentStr)

	res, err := c.http.Do(req)
	if err != nil {
		return nil, err
	}
	defer res.Body.Close()
	data, err := io.ReadAll(io.LimitReader(res.Body, 2<<20))
	if err != nil {
		return nil, err
	}
	var tr tokenResponse
	_ = json.Unmarshal(data, &tr)
	if res.StatusCode < 200 || res.StatusCode >= 300 || tr.AccessToken == "" {
		msg := tr.ErrorDescription
		if msg == "" {
			msg = tr.Error
		}
		if msg == "" {
			msg = string(bytes.TrimSpace(data))
		}
		return nil, fmt.Errorf("トークン交換失敗 (%d): %s", res.StatusCode, msg)
	}
	return &tr, nil
}

func (c *Client) VerifyEmailOTP(ctx context.Context, email, otp string) error {
	email = strings.TrimSpace(strings.ToLower(email))
	otp = strings.TrimSpace(otp)
	if email == "" || otp == "" {
		return errors.New("メールアドレスと認証コードを入力してください")
	}

	c.mu.Lock()
	pending := c.pending
	c.mu.Unlock()
	if pending == nil || pending.Email != email || time.Since(pending.CreatedAt) > 15*time.Minute {
		return errors.New("認証セッションが見つかりません。もう一度「コード送信」を押してから新しいコードを入力してください")
	}

	authHTTP := &http.Client{
		Timeout: 25 * time.Second,
		Jar:     pending.Jar,
	}

	// Step 1: Validate OTP via Auth0 Lock's /passwordless/verify.
	verifyPayload := map[string]any{
		"client_id":         povoClientID,
		"connection":        "email",
		"email":             email,
		"verification_code": otp,
	}
	verifyHeaders := map[string]string{
		"Origin":  auth0Base,
		"Referer": auth0Base + "/login",
	}
	vResp, err := doJSONWithClient(ctx, authHTTP, http.MethodPost, auth0Base+"/passwordless/verify", verifyPayload, verifyHeaders)
	if err != nil {
		return err
	}
	if !vResp.OK {
		return fmt.Errorf("認証コード確認失敗 (%d): %s", vResp.Status, extractErrMsg(vResp))
	}

	// Step 2: Follow /passwordless/verify_redirect until redirect to shop.povo.jp?code=...
	q := url.Values{
		"client_id":             {povoClientID},
		"connection":            {"email"},
		"email":                 {email},
		"verification_code":     {otp},
		"redirect_uri":          {povoRedirectURI},
		"response_type":         {"code"},
		"scope":                 {povoScope},
		"audience":              {povoAudience},
		"state":                 {pending.State},
		"_csrf":                 {pending.CSRF},
		"_intstate":             {pending.IntState},
		"protocol":              {"oauth2"},
		"nonce":                 {pending.Nonce},
		"code_challenge":        {pending.CodeChallenge},
		"code_challenge_method": {"S256"},
	}
	code, err := extractAuthCodeFromRedirect(ctx, pending.Jar, auth0Base+"/passwordless/verify_redirect?"+q.Encode())
	if err != nil {
		return fmt.Errorf("認証失敗: %w", err)
	}

	// Step 3: Exchange authorization_code + PKCE verifier for access_token / refresh_token.
	tr, err := c.exchangeAuthCode(ctx, code, pending.CodeVerifier)
	if err != nil {
		return err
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
	c.session.Auth0Cookies = snapshotAuth0Cookies(pending.Jar)
	if tr.ExpiresIn > 0 {
		c.session.ExpiresAt = time.Now().Add(time.Duration(tr.ExpiresIn) * time.Second)
	} else {
		c.session.ExpiresAt = time.Now().Add(55 * time.Minute)
	}
	c.pending = nil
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

func (c *Client) silentRefreshWithCookies(ctx context.Context, cookies []StoredCookie) (*tokenResponse, []StoredCookie, error) {
	if len(cookies) == 0 {
		return nil, nil, errors.New("Auth0 セッション Cookie がありません")
	}
	jar := restoreAuth0Cookies(cookies)
	verifier, challenge := generatePKCE()
	q := url.Values{
		"client_id":             {povoClientID},
		"redirect_uri":          {povoRedirectURI},
		"response_type":         {"code"},
		"prompt":                {"none"},
		"scope":                 {povoScope},
		"audience":              {povoAudience},
		"code_challenge":        {challenge},
		"code_challenge_method": {"S256"},
		"state":                 {randomBase64URL(16)},
		"nonce":                 {randomBase64URL(16)},
	}
	code, err := extractAuthCodeFromRedirect(ctx, jar, auth0Base+"/authorize?"+q.Encode())
	if err != nil {
		return nil, nil, err
	}
	tr, err := c.exchangeAuthCode(ctx, code, verifier)
	if err != nil {
		return nil, nil, err
	}
	return tr, snapshotAuth0Cookies(jar), nil
}

func (c *Client) RefreshSession(ctx context.Context) error {
	c.mu.Lock()
	_ = c.loadSessionLocked()
	rt := c.session.RefreshToken
	cookies := append([]StoredCookie(nil), c.session.Auth0Cookies...)
	c.mu.Unlock()

	var tr *tokenResponse
	var nextCookies []StoredCookie
	var lastErr error

	if rt != "" {
		payload := map[string]any{
			"grant_type":    "refresh_token",
			"client_id":     povoClientID,
			"refresh_token": rt,
		}
		resp, err := c.doJSON(ctx, http.MethodPost, auth0Base+"/oauth/token", payload, nil)
		if err == nil {
			var parsed tokenResponse
			_ = json.Unmarshal(resp.Body, &parsed)
			if resp.OK && parsed.AccessToken != "" {
				tr = &parsed
			} else {
				lastErr = fmt.Errorf("refresh_token 更新失敗 (%d): %s", resp.Status, extractErrMsg(resp))
			}
		} else {
			lastErr = err
		}
	}

	if tr == nil && len(cookies) > 0 {
		silentTR, updatedCookies, err := c.silentRefreshWithCookies(ctx, cookies)
		if err == nil {
			tr = silentTR
			nextCookies = updatedCookies
		} else {
			lastErr = fmt.Errorf("サイレント認証失敗: %w", err)
		}
	}

	if tr == nil {
		if lastErr != nil {
			return lastErr
		}
		return errors.New("自動更新用のトークン／セッションがありません（再ログインしてください）")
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
	if len(nextCookies) > 0 {
		c.session.Auth0Cookies = nextCookies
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
	canRefresh := c.session.RefreshToken != "" || len(c.session.Auth0Cookies) > 0
	exp := c.session.ExpiresAt
	c.mu.Unlock()

	if tok == "" && !canRefresh {
		return "", errNotLoggedIn
	}
	needsRefresh := tok == "" || (!exp.IsZero() && time.Now().Add(2*time.Minute).After(exp))
	if needsRefresh && canRefresh {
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
