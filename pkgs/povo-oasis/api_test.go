package main

import (
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestClassifySpot(t *testing.T) {
	cases := []struct {
		name     string
		tags     map[string]string
		wantOK   bool
		wantKind string
	}{
		{
			name:     "lawson brand",
			tags:     map[string]string{"brand": "ローソン", "name": "ローソン 渋谷道玄坂店", "shop": "convenience"},
			wantOK:   true,
			wantKind: "ローソン",
		},
		{
			name:     "tokyo metro station",
			tags:     map[string]string{"railway": "station", "name": "表参道", "operator": "東京地下鉄"},
			wantOK:   true,
			wantKind: "対象駅",
		},
		{
			name:   "jr station excluded",
			tags:   map[string]string{"railway": "station", "name": "新宿", "operator": "東日本旅客鉄道"},
			wantOK: false,
		},
		{
			name:   "seven eleven excluded",
			tags:   map[string]string{"brand": "セブン-イレブン", "name": "セブン-イレブン", "shop": "convenience"},
			wantOK: false,
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			kind, _, ok := classifySpot(tc.tags)
			if ok != tc.wantOK {
				t.Fatalf("ok=%v, want %v", ok, tc.wantOK)
			}
			if ok && kind != tc.wantKind {
				t.Fatalf("kind=%q, want %q", kind, tc.wantKind)
			}
		})
	}
}

func TestParseOasisStatus(t *testing.T) {
	t.Run("active with promo id", func(t *testing.T) {
		resp := &APIResponse{
			OK:     true,
			Status: 200,
			Body:   json.RawMessage(`{"result":{"promotion_id":"abc123"}}`),
		}
		st := parseOasisStatus(resp)
		if st.State != "active" || st.PromotionID != "abc123" {
			t.Fatalf("got %+v", st)
		}
	})

	t.Run("used today", func(t *testing.T) {
		resp := &APIResponse{
			OK:     false,
			Status: 400,
			Body:   json.RawMessage(`{"error":{"message_code":"inactive_banner_used_today_url"}}`),
		}
		st := parseOasisStatus(resp)
		if st.State != "used_today" {
			t.Fatalf("got %+v", st)
		}
	})

	t.Run("used month", func(t *testing.T) {
		resp := &APIResponse{
			OK:     false,
			Status: 400,
			Body:   json.RawMessage(`{"error":{"message_code":"inactive_banner_used_month_url"}}`),
		}
		st := parseOasisStatus(resp)
		if st.State != "used_month" {
			t.Fatalf("got %+v", st)
		}
	})
}

func TestServerHealthAndCSRF(t *testing.T) {
	t.Setenv("POVO_OASIS_STATE_DIR", t.TempDir())
	cli, err := NewClient()
	if err != nil {
		t.Fatal(err)
	}
	srv := NewServer(cli, "127.0.0.1:0")
	h := srv.routes()

	req := httptest.NewRequest(http.MethodGet, "/api/health", nil)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("health status=%d", rec.Code)
	}

	reqBad := httptest.NewRequest(http.MethodPost, "/api/auth/logout", nil)
	reqBad.Header.Set("Origin", "https://evil.example")
	recBad := httptest.NewRecorder()
	h.ServeHTTP(recBad, reqBad)
	if recBad.Code != http.StatusForbidden {
		t.Fatalf("csrf status=%d, want 403", recBad.Code)
	}
}

func TestParseAuth0LoginConfig(t *testing.T) {
	rawCfg := `{"extraParams":{"state":"hKFo2TestState","nonce":"n1","_csrf":"csrfTok123","_intstate":"deprecated"}}`
	encoded := base64.StdEncoding.EncodeToString([]byte(rawCfg))
	html := []byte(`<script>var config = JSON.parse(decodeURIComponent(escape(window.atob("` + encoded + `"))));</script>`)
	st, csrf, intSt, err := parseAuth0LoginConfig(html)
	if err != nil {
		t.Fatalf("unexpected err: %v", err)
	}
	if st != "hKFo2TestState" || csrf != "csrfTok123" || intSt != "deprecated" {
		t.Fatalf("got state=%q csrf=%q intState=%q", st, csrf, intSt)
	}
}

func TestGeneratePKCE(t *testing.T) {
	v, ch := generatePKCE()
	if len(v) < 40 || len(ch) < 40 || v == ch {
		t.Fatalf("unexpected pkce verifier=%q challenge=%q", v, ch)
	}
}
