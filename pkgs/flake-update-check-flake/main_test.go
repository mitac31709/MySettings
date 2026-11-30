package main

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestParseGitHubTokenFromHostsYAML(t *testing.T) {
	yml := `
# comment
example.com:
    oauth_token: wrong
github.com:
    git_protocol: https
    user: mitac
    oauth_token: "gho_secret123"
`
	if got := parseGitHubTokenFromHostsYAML(yml); got != "gho_secret123" {
		t.Fatalf("got %q, want gho_secret123", got)
	}
}

func TestResolveInputSource(t *testing.T) {
	gh := resolveInputSource(lockNode{
		Original: &lockRef{Type: "github", Owner: "NixOS", Repo: "nixpkgs", Ref: "nixos-unstable"},
		Locked:   &lockRef{Type: "github", Owner: "NixOS", Repo: "nixpkgs", Rev: "abc"},
	})
	if gh == nil || gh.Kind != "github" || gh.Target != "NixOS" || gh.Repo != "nixpkgs" || gh.Ref != "nixos-unstable" {
		t.Fatalf("unexpected github source: %#v", gh)
	}

	gitSrc := resolveInputSource(lockNode{
		Locked: &lockRef{Type: "git", URL: "https://codeberg.org/wvhulle/bootvine", Rev: "def"},
	})
	if gitSrc == nil || gitSrc.Kind != "git" || gitSrc.Target != "https://codeberg.org/wvhulle/bootvine" || gitSrc.Ref != "HEAD" {
		t.Fatalf("unexpected git source: %#v", gitSrc)
	}
}

func TestAPITipSHAAnnotatedTag(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/repos/o/r/git/ref/heads/v1.0":
			http.NotFound(w, r)
		case "/repos/o/r/git/ref/tags/v1.0":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"object": map[string]any{"type": "tag", "sha": "tagobj123"},
			})
		case "/repos/o/r/git/tags/tagobj123":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"object": map[string]any{"sha": "commit999"},
			})
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	c := newChecker("")
	c.apiBase = srv.URL
	got, err := c.apiTipSHA("o", "r", "v1.0")
	if err != nil {
		t.Fatalf("apiTipSHA error: %v", err)
	}
	if got != "commit999" {
		t.Fatalf("got %q, want commit999", got)
	}
}

func TestRunCompareAndGraphQLFallback(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case strings.HasPrefix(r.URL.Path, "/repos/NixOS/nixpkgs/compare/"):
			_ = json.NewEncoder(w).Encode(map[string]any{
				"status":   "ahead",
				"ahead_by": 100,
				"files": []map[string]string{
					{"filename": "pkgs/by-name/gh/ghostty/package.nix"},
				},
			})
		case r.URL.Path == "/graphql":
			// Simulate GraphQL detecting a second changed app (neovim)
			var req map[string]string
			_ = json.NewDecoder(r.Body).Decode(&req)
			repo := map[string]any{}
			if strings.Contains(req["query"], "pkgs/applications/editors/neovim") {
				// Find neovim's alias pair by returning distinct OIDs for index 3 (neovim is 4th in watchTable["nixpkgs"])
				repo["b3"] = map[string]string{"oid": "old"}
				repo["h3"] = map[string]string{"oid": "new"}
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"data": map[string]any{"repository": repo},
			})
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	lockPath := filepath.Join(t.TempDir(), "flake.lock")
	lockJSON := `{
  "nodes": {
    "root": {
      "inputs": {
        "nixpkgs": "nixpkgs",
        "bootvine": "bootvine",
        "unchanged": "unchanged"
      }
    },
    "nixpkgs": {
      "original": {"type": "github", "owner": "NixOS", "repo": "nixpkgs", "ref": "nixos-unstable"},
      "locked": {"type": "github", "owner": "NixOS", "repo": "nixpkgs", "rev": "base111"}
    },
    "bootvine": {
      "locked": {"type": "git", "url": "https://codeberg.org/wvhulle/bootvine", "rev": "oldbv"}
    },
    "unchanged": {
      "locked": {"type": "github", "owner": "a", "repo": "b", "rev": "same"}
    }
  }
}`
	if err := os.WriteFile(lockPath, []byte(lockJSON), 0o600); err != nil {
		t.Fatal(err)
	}

	c := newChecker("tok")
	c.apiBase = srv.URL

	lsRemote := func(repoURL, ref string) string {
		switch {
		case strings.Contains(repoURL, "NixOS/nixpkgs"):
			return "head222"
		case strings.Contains(repoURL, "bootvine"):
			return "newbv"
		default:
			return "same"
		}
	}

	var buf bytes.Buffer
	if err := run(lockPath, &buf, c, lsRemote); err != nil {
		t.Fatalf("run failed: %v", err)
	}
	out := buf.String()
	if !strings.Contains(out, "REC\t\uf1bb\tvine\tbootvine tip 更新\n") {
		t.Fatalf("missing bootvine REC in:\n%s", out)
	}
	if !strings.Contains(out, "REC\t\uf120\tgsty\tghostty (nixpkgs, +100 commit)\n") {
		t.Fatalf("missing ghostty REC in:\n%s", out)
	}
	if !strings.Contains(out, "REC\t\ue62b\tnvim\tneovim (nixpkgs, +100 commit)\n") {
		t.Fatalf("missing neovim GraphQL REC in:\n%s", out)
	}
}
