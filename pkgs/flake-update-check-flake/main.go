// flake-update-check-flake emits REC lines for outdated flake inputs (GitHub + git)
// and watched nixpkgs / nixpkgs-cursor apps.
package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"
)

type watchEntry struct {
	ID            string
	Short         string
	Icon          string
	ExplicitPaths []string
}

type flakeMeta struct {
	Icon  string
	Short string
	Label string
}

type appHit struct {
	ID    string
	Short string
	Icon  string
}

type inputSource struct {
	Kind   string // "github" or "git"
	Target string // owner (github) or url (git)
	Repo   string
	Ref    string
}

var watchTable = map[string][]watchEntry{
	"nixpkgs": {
		{"ghostty", "gsty", "\uf120", nil},
		{"vivaldi", "viv", "\uf27c", nil},
		{"firefox", "ff", "\uf269", []string{"pkgs/applications/networking/browsers/firefox"}},
		{"neovim", "nvim", "\ue62b", []string{"pkgs/applications/editors/neovim"}},
		{"zed-editor", "zed", "\uf121", nil},
		{"claude-code", "clde", "\U000f06a9", nil},
		{"opencode", "opcd", "\uf121", nil},
		{"chatgpt", "gpt", "\uf075", nil},
		{"btop", "btop", "\uf080", nil},
		{"yazi", "yazi", "\uf07b", nil},
		{"tmux", "tmux", "\uf489", nil},
		{"peazip", "pea", "\uf1c6", nil},
		{"_7zip-zstd", "7z", "\uf1c6", nil},
		{"bottles", "botl", "\uf0c3", nil},
		{"discord", "disc", "\uf086", nil},
		{"hyprland", "hypr", "\ue615", nil},
		{"hyprlock", "lock", "\uf023", nil},
		{"hypridle", "idle", "\uf06e", nil},
		{"hyprpaper", "wall", "\uf03e", nil},
		{"hyprsunset", "suns", "\uf186", nil},
		{"cage", "cage", "\uf2d1", nil},
		{"rofi", "rofi", "\uf0c9", nil},
		{"tor-browser", "tor", "\uf06e", nil},
		{"trayscale", "tsui", "\uf0e8", nil},
		{"tailscale", "ts", "\uf0e8", nil},
		{"cloudflare-warp", "warp", "\uf0e7", nil},
		{"onlyoffice-desktopeditors", "oof", "\uf15c", nil},
		{"orca-slicer", "orca", "\uf1b2", nil},
		{"parsec-bin", "prsc", "\uf11b", nil},
		{"steam", "stm", "\uf1b6", nil},
		{"localsend", "lsnd", "\uf1d8", nil},
		{"rquickshare", "qs", "\uf1e0", nil},
		{"lan-mouse", "lmse", "\uf245", nil},
		{"fcitx5", "ime", "\uf1ab", nil},
		{"showmethekey", "smtk", "\uf11c", nil},
		{"cliphist", "clip", "\uf0c5", nil},
		{"wl-clipboard", "wlcp", "\uf0ea", nil},
		{"rbw", "rbw", "\uf023", nil},
		{"restic", "rstc", "\uf1c0", nil},
		{"rclone", "rcln", "\uf0c2", nil},
		{"age", "age", "\uf084", nil},
		{"aria2", "aria", "\uf019", nil},
		{"yt-dlp", "ytdl", "\uf16a", nil},
		{"mpv", "mpv", "\uf144", nil},
		{"ffmpeg", "ffmp", "\uf008", []string{"pkgs/development/libraries/ffmpeg"}},
		{"mediainfo", "mifo", "\uf008", nil},
		{"bat", "bat", "\uf1c9", nil},
		{"nix-output-monitor", "nom", "\uf1de", nil},
		{"qtscrcpy", "scpy", "\uf10b", nil},
		{"android-tools", "adb", "\uf10b", []string{"pkgs/tools/misc/android-tools"}},
		{"arduino-cli", "ard", "\uf2db", nil},
		{"esptool", "esp", "\uf2db", nil},
		{"nodejs", "node", "\uf121", []string{"pkgs/development/web/nodejs"}},
		{"pnpm", "pnpm", "\uf466", []string{"pkgs/development/tools/pnpm"}},
		{"typst", "typs", "\uf15c", nil},
		{"tinymist", "tmst", "\uf15c", nil},
		{"typstyle", "tyst", "\uf15c", nil},
		{"git", "git", "\uf126", nil},
		{"gh", "gh", "\uf09b", nil},
		{"t3code", "t3", "\uf121", nil},
		{"llama-cpp", "llam", "\U000f06a9", nil},
		{"activitywatch", "aw", "\uf017", nil},
		{"awatcher", "awat", "\uf017", nil},
		{"qalculate-qt", "qalc", "\uf1ec", nil},
		{"chawan", "cha", "\uf0ac", nil},
	},
	"nixpkgs-cursor": {
		{"code-cursor", "curs", "\ue795", nil},
		{"cursor-cli", "ccli", "\uf120", nil},
	},
}

var flakeMetaTable = map[string]flakeMeta{
	"home-manager":       {"\uf015", "hm", "home-manager"},
	"alsa-ucm-conf-cros": {"\uf028", "alsa", "alsa-ucm-conf-cros"},
	"bootvine":           {"\uf1bb", "vine", "bootvine"},
	"agenix":             {"\uf084", "age", "agenix"},
	"colorshell":         {"\uf53f", "csh", "colorshell"},
	"hermes-agent":       {"\uf0e0", "hrms", "hermes-agent"},
}

var oauthTokenRe = regexp.MustCompile(`^\s*oauth_token:\s*(\S+)`)

type httpStatusError struct {
	Code int
	URL  string
}

func (e *httpStatusError) Error() string {
	return fmt.Sprintf("HTTP %d for %s", e.Code, e.URL)
}

type checker struct {
	token      string
	apiBase    string
	httpClient *http.Client
}

func newChecker(token string) *checker {
	return &checker{
		token:   token,
		apiBase: "https://api.github.com",
		httpClient: &http.Client{
			Timeout: 25 * time.Second,
		},
	}
}

func parseGitHubTokenFromHostsYAML(text string) string {
	inGitHub := false
	for _, rawLine := range strings.Split(text, "\n") {
		rawLine = strings.TrimRight(rawLine, "\r")
		trimmed := strings.TrimSpace(rawLine)
		if trimmed == "" || strings.HasPrefix(trimmed, "#") {
			continue
		}
		if !strings.HasPrefix(rawLine, " ") && !strings.HasPrefix(rawLine, "\t") {
			inGitHub = strings.TrimSuffix(trimmed, ":") == "github.com"
			continue
		}
		if inGitHub {
			if m := oauthTokenRe.FindStringSubmatch(rawLine); m != nil {
				return strings.Trim(m[1], `'"`)
			}
		}
	}
	return ""
}

func loadGitHubToken() string {
	for _, envKey := range []string{"GH_TOKEN", "GITHUB_TOKEN"} {
		if tok := strings.TrimSpace(os.Getenv(envKey)); tok != "" {
			return tok
		}
	}
	home, _ := os.UserHomeDir()
	candidates := []string{
		filepath.Join(home, ".config", "gh", "hosts.yml"),
		"/run/agenix/gh-hosts.yml",
	}
	for _, p := range candidates {
		b, err := os.ReadFile(p)
		if err != nil {
			continue
		}
		if tok := parseGitHubTokenFromHostsYAML(string(b)); tok != "" {
			return tok
		}
	}
	return ""
}

func (c *checker) httpJSON(url string, body any, out any) error {
	var bodyReader io.Reader
	method := http.MethodGet
	if body != nil {
		method = http.MethodPost
		payload, err := json.Marshal(body)
		if err != nil {
			return err
		}
		bodyReader = bytes.NewReader(payload)
	}
	req, err := http.NewRequest(method, url, bodyReader)
	if err != nil {
		return err
	}
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("User-Agent", "flake-update-check")
	if c.token != "" {
		req.Header.Set("Authorization", "Bearer "+c.token)
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}

	resp, err := c.httpClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()

	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return &httpStatusError{Code: resp.StatusCode, URL: url}
	}
	return json.NewDecoder(resp.Body).Decode(out)
}

func byNameDir(attr string) string {
	prefix := attr
	if len(prefix) > 2 {
		prefix = prefix[:2]
	}
	return fmt.Sprintf("pkgs/by-name/%s/%s", strings.ToLower(prefix), attr)
}

func watchPaths(w watchEntry) []string {
	if len(w.ExplicitPaths) > 0 {
		return w.ExplicitPaths
	}
	return []string{byNameDir(w.ID)}
}

func gitLsRemoteTip(repoURL, ref string) string {
	ref = strings.TrimSpace(ref)
	if ref == "" {
		ref = "HEAD"
	}
	var candidates []string
	switch {
	case ref == "HEAD":
		candidates = []string{"HEAD"}
	case strings.HasPrefix(ref, "refs/"):
		candidates = []string{ref + "^{}", ref}
	default:
		candidates = []string{
			"refs/heads/" + ref,
			"refs/tags/" + ref + "^{}",
			"refs/tags/" + ref,
			ref,
		}
	}

	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	defer cancel()

	args := append([]string{"ls-remote", repoURL}, candidates...)
	cmd := exec.CommandContext(ctx, "git", args...)
	out, err := cmd.Output()
	if err != nil || len(bytes.TrimSpace(out)) == 0 {
		return ""
	}

	byRef := make(map[string]string)
	var firstSHA string
	for _, line := range strings.Split(string(out), "\n") {
		sha, r, ok := strings.Cut(line, "\t")
		if !ok {
			continue
		}
		sha = strings.TrimSpace(sha)
		r = strings.TrimSpace(r)
		if firstSHA == "" {
			firstSHA = sha
		}
		byRef[r] = sha
	}
	for _, cand := range candidates {
		if sha, ok := byRef[cand]; ok {
			return sha
		}
	}
	return firstSHA
}

func (c *checker) apiTipSHA(owner, repo, ref string) (string, error) {
	refClean := strings.TrimPrefix(strings.TrimPrefix(ref, "refs/heads/"), "refs/tags/")
	candidates := []string{
		fmt.Sprintf("%s/repos/%s/%s/git/ref/heads/%s", c.apiBase, owner, repo, refClean),
		fmt.Sprintf("%s/repos/%s/%s/git/ref/tags/%s", c.apiBase, owner, repo, refClean),
		fmt.Sprintf("%s/repos/%s/%s/commits/%s", c.apiBase, owner, repo, refClean),
	}
	if ref == "HEAD" {
		candidates = []string{
			fmt.Sprintf("%s/repos/%s/%s/commits/HEAD", c.apiBase, owner, repo),
		}
	}

	for _, url := range candidates {
		var data struct {
			SHA    string `json:"sha"`
			Object *struct {
				SHA  string `json:"sha"`
				Type string `json:"type"`
			} `json:"object"`
		}
		err := c.httpJSON(url, nil, &data)
		if err != nil {
			var statusErr *httpStatusError
			if errors.As(err, &statusErr) && statusErr.Code == http.StatusNotFound {
				continue
			}
			return "", err
		}
		if data.Object != nil {
			sha := data.Object.SHA
			if data.Object.Type == "tag" {
				var tagData struct {
					Object *struct {
						SHA string `json:"sha"`
					} `json:"object"`
				}
				tagURL := fmt.Sprintf("%s/repos/%s/%s/git/tags/%s", c.apiBase, owner, repo, sha)
				if err := c.httpJSON(tagURL, nil, &tagData); err != nil {
					return "", err
				}
				if tagData.Object != nil && tagData.Object.SHA != "" {
					return tagData.Object.SHA, nil
				}
			}
			return sha, nil
		}
		if data.SHA != "" {
			return data.SHA, nil
		}
	}
	return "", nil
}

func (c *checker) changedAppsViaCompare(owner, repo, base, head string, watch []watchEntry) ([]appHit, bool, int, error) {
	url := fmt.Sprintf("%s/repos/%s/%s/compare/%s...%s", c.apiBase, owner, repo, base, head)
	var data struct {
		Status  string `json:"status"`
		AheadBy int    `json:"ahead_by"`
		Files   []struct {
			Filename string `json:"filename"`
		} `json:"files"`
	}
	if err := c.httpJSON(url, nil, &data); err != nil {
		return nil, false, 0, err
	}

	changedPaths := make([]string, len(data.Files))
	for i, f := range data.Files {
		changedPaths[i] = strings.ToLower(f.Filename)
	}

	var hits []appHit
	for _, w := range watch {
		matched := false
		for _, p := range watchPaths(w) {
			pl := strings.ToLower(strings.TrimSuffix(p, "/"))
			prefix := pl + "/"
			for _, fp := range changedPaths {
				if fp == pl || strings.HasPrefix(fp, prefix) {
					matched = true
					break
				}
			}
			if matched {
				hits = append(hits, appHit{ID: w.ID, Short: w.Short, Icon: w.Icon})
				break
			}
		}
	}

	truncated := len(data.Files) >= 300
	if (data.Status == "ahead" || data.Status == "diverged") && len(data.Files) == 0 {
		truncated = true
	}
	return hits, truncated, data.AheadBy, nil
}

func (c *checker) changedAppsViaGraphQL(owner, repo, base, head string, watch []watchEntry) ([]appHit, error) {
	if c.token == "" {
		return nil, errors.New("no GitHub token for GraphQL")
	}

	type aliasPair struct {
		bAlias string
		hAlias string
	}
	type mappedWatch struct {
		entry   watchEntry
		aliases []aliasPair
	}

	var hits []appHit
	const chunkSize = 35
	ownerJSON, _ := json.Marshal(owner)
	repoJSON, _ := json.Marshal(repo)

	for idx := 0; idx < len(watch); idx += chunkSize {
		end := idx + chunkSize
		if end > len(watch) {
			end = len(watch)
		}
		chunk := watch[idx:end]

		var fields []string
		var mapping []mappedWatch
		aliasNum := 0

		for _, w := range chunk {
			var pairs []aliasPair
			for _, p := range watchPaths(w) {
				bAlias := fmt.Sprintf("b%d", aliasNum)
				hAlias := fmt.Sprintf("h%d", aliasNum)
				aliasNum++
				bExpr, _ := json.Marshal(base + ":" + p)
				hExpr, _ := json.Marshal(head + ":" + p)
				fields = append(fields,
					fmt.Sprintf("%s: object(expression: %s) { oid }", bAlias, bExpr),
					fmt.Sprintf("%s: object(expression: %s) { oid }", hAlias, hExpr),
				)
				pairs = append(pairs, aliasPair{bAlias: bAlias, hAlias: hAlias})
			}
			mapping = append(mapping, mappedWatch{entry: w, aliases: pairs})
		}

		query := fmt.Sprintf("query { repository(owner: %s, name: %s) { %s } }",
			ownerJSON, repoJSON, strings.Join(fields, " "))

		var res struct {
			Errors []any `json:"errors"`
			Data   *struct {
				Repository map[string]*struct {
					OID string `json:"oid"`
				} `json:"repository"`
			} `json:"data"`
		}
		if err := c.httpJSON(c.apiBase+"/graphql", map[string]string{"query": query}, &res); err != nil {
			return nil, err
		}
		if len(res.Errors) > 0 && res.Data == nil {
			return nil, fmt.Errorf("graphql errors: %v", res.Errors)
		}
		if res.Data == nil || res.Data.Repository == nil {
			continue
		}
		repoData := res.Data.Repository
		for _, m := range mapping {
			for _, pair := range m.aliases {
				bObj := repoData[pair.bAlias]
				hObj := repoData[pair.hAlias]
				if bObj == nil && hObj == nil {
					continue
				}
				var bOID, hOID string
				if bObj != nil {
					bOID = bObj.OID
				}
				if hObj != nil {
					hOID = hObj.OID
				}
				if bOID != hOID {
					hits = append(hits, appHit{ID: m.entry.ID, Short: m.entry.Short, Icon: m.entry.Icon})
					break
				}
			}
		}
	}
	return hits, nil
}

func (c *checker) fetchTreeMap(owner, repo, ref, path string) (map[string]string, error) {
	url := fmt.Sprintf("%s/repos/%s/%s/git/trees/%s:%s", c.apiBase, owner, repo, ref, path)
	var data struct {
		Tree []struct {
			Path string `json:"path"`
			SHA  string `json:"sha"`
		} `json:"tree"`
	}
	err := c.httpJSON(url, nil, &data)
	if err != nil {
		var statusErr *httpStatusError
		if errors.As(err, &statusErr) && statusErr.Code == http.StatusNotFound {
			return map[string]string{}, nil
		}
		return nil, err
	}
	out := make(map[string]string, len(data.Tree))
	for _, entry := range data.Tree {
		out[entry.Path] = entry.SHA
	}
	return out, nil
}

func (c *checker) contentSHA(owner, repo, path, ref string) (string, bool, error) {
	url := fmt.Sprintf("%s/repos/%s/%s/contents/%s?ref=%s", c.apiBase, owner, repo, path, ref)
	var raw json.RawMessage
	err := c.httpJSON(url, nil, &raw)
	if err != nil {
		var statusErr *httpStatusError
		if errors.As(err, &statusErr) && statusErr.Code == http.StatusNotFound {
			return "", false, nil
		}
		return "", false, err
	}
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) > 0 && trimmed[0] == '[' {
		var list []struct {
			SHA string `json:"sha"`
		}
		if err := json.Unmarshal(trimmed, &list); err != nil {
			return "", false, err
		}
		shas := make([]string, len(list))
		for i, item := range list {
			shas[i] = item.SHA
		}
		sort.Strings(shas)
		return strings.Join(shas, ","), true, nil
	}
	var obj struct {
		SHA string `json:"sha"`
	}
	if err := json.Unmarshal(trimmed, &obj); err != nil {
		return "", false, err
	}
	return obj.SHA, true, nil
}

func (c *checker) changedAppsViaTreesUnauth(owner, repo, base, head string, watch []watchEntry) ([]appHit, error) {
	baseBuckets, err := c.fetchTreeMap(owner, repo, base, "pkgs/by-name")
	if err != nil {
		return nil, err
	}
	headBuckets, err := c.fetchTreeMap(owner, repo, head, "pkgs/by-name")
	if err != nil {
		return nil, err
	}

	type bucketPair struct {
		base map[string]string
		head map[string]string
	}
	prefixCache := make(map[string]bucketPair)

	var hits []appHit
	for _, w := range watch {
		changed := false
		if len(w.ExplicitPaths) == 0 {
			prefix := w.ID
			if len(prefix) > 2 {
				prefix = prefix[:2]
			}
			prefix = strings.ToLower(prefix)
			if baseBuckets[prefix] == headBuckets[prefix] {
				continue
			}
			pair, ok := prefixCache[prefix]
			if !ok {
				bDir, err := c.fetchTreeMap(owner, repo, base, "pkgs/by-name/"+prefix)
				if err != nil {
					return nil, err
				}
				hDir, err := c.fetchTreeMap(owner, repo, head, "pkgs/by-name/"+prefix)
				if err != nil {
					return nil, err
				}
				pair = bucketPair{base: bDir, head: hDir}
				prefixCache[prefix] = pair
			}
			changed = pair.base[w.ID] != pair.head[w.ID]
		} else {
			for _, p := range w.ExplicitPaths {
				bSHA, bOK, err := c.contentSHA(owner, repo, p, base)
				if err != nil {
					return nil, err
				}
				hSHA, hOK, err := c.contentSHA(owner, repo, p, head)
				if err != nil {
					return nil, err
				}
				if bOK != hOK || bSHA != hSHA {
					changed = true
					break
				}
			}
		}
		if changed {
			hits = append(hits, appHit{ID: w.ID, Short: w.Short, Icon: w.Icon})
		}
	}
	return hits, nil
}

type lockRef struct {
	Type  string `json:"type"`
	Owner string `json:"owner"`
	Repo  string `json:"repo"`
	Ref   string `json:"ref"`
	Rev   string `json:"rev"`
	URL   string `json:"url"`
}

type lockNode struct {
	Inputs   map[string]any `json:"inputs"`
	Original *lockRef       `json:"original"`
	Locked   *lockRef       `json:"locked"`
}

type flakeLock struct {
	Nodes map[string]lockNode `json:"nodes"`
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if v != "" {
			return v
		}
	}
	return ""
}

func resolveInputSource(node lockNode) *inputSource {
	var orig, locked lockRef
	if node.Original != nil {
		orig = *node.Original
	}
	if node.Locked != nil {
		locked = *node.Locked
	}
	kind := firstNonEmpty(locked.Type, orig.Type)
	switch kind {
	case "github":
		owner := firstNonEmpty(locked.Owner, orig.Owner)
		repo := firstNonEmpty(locked.Repo, orig.Repo)
		ref := firstNonEmpty(orig.Ref, locked.Ref, "HEAD")
		if owner != "" && repo != "" {
			return &inputSource{Kind: "github", Target: owner, Repo: repo, Ref: ref}
		}
	case "git":
		url := firstNonEmpty(locked.URL, orig.URL)
		ref := firstNonEmpty(orig.Ref, locked.Ref, "HEAD")
		if url != "" {
			return &inputSource{Kind: "git", Target: url, Ref: ref}
		}
	}
	return nil
}

func run(lockPath string, out io.Writer, c *checker, lsRemote func(string, string) string) error {
	raw, err := os.ReadFile(lockPath)
	if err != nil {
		return err
	}
	var lock flakeLock
	if err := json.Unmarshal(raw, &lock); err != nil {
		return err
	}
	rootInputs := lock.Nodes["root"].Inputs
	names := make([]string, 0, len(rootInputs))
	for name := range rootInputs {
		names = append(names, name)
	}
	sort.Strings(names)

	for _, name := range names {
		nodeKey, ok := rootInputs[name].(string)
		if !ok {
			continue
		}
		node, exists := lock.Nodes[nodeKey]
		if !exists {
			continue
		}
		rev := ""
		if node.Locked != nil {
			rev = node.Locked.Rev
		}
		src := resolveInputSource(node)
		if rev == "" || src == nil {
			continue
		}

		repoURL := src.Target
		if src.Kind == "github" {
			repoURL = fmt.Sprintf("https://github.com/%s/%s.git", src.Target, src.Repo)
		}

		tip := lsRemote(repoURL, src.Ref)
		if tip == "" && src.Kind == "github" {
			var err error
			tip, err = c.apiTipSHA(src.Target, src.Repo, src.Ref)
			if err != nil {
				fmt.Fprintf(out, "__FAIL__%s\n", name)
				continue
			}
		}
		if tip == "" {
			fmt.Fprintf(out, "__FAIL__%s\n", name)
			continue
		}
		if tip == rev {
			continue
		}

		if watch, watched := watchTable[name]; src.Kind == "github" && watched {
			hits, truncated, ahead, err := c.changedAppsViaCompare(src.Target, src.Repo, rev, tip, watch)
			if err != nil {
				hits = nil
				truncated = true
				ahead = 0
			}

			if truncated || (ahead > 50 && len(hits) < 2) {
				var probed []appHit
				if c.token != "" {
					if p, err := c.changedAppsViaGraphQL(src.Target, src.Repo, rev, tip, watch); err == nil {
						probed = p
					}
				}
				if len(probed) == 0 && c.token == "" {
					p, err := c.changedAppsViaTreesUnauth(src.Target, src.Repo, rev, tip, watch)
					if err != nil {
						var statusErr *httpStatusError
						if errors.As(err, &statusErr) && statusErr.Code == http.StatusForbidden && len(hits) == 0 {
							fmt.Fprintf(out, "__FAIL__%s\n", name)
							continue
						}
					} else {
						probed = p
					}
				}
				seen := make(map[string]struct{}, len(hits))
				for _, h := range hits {
					seen[h.ID] = struct{}{}
				}
				for _, item := range probed {
					if _, dup := seen[item.ID]; !dup {
						hits = append(hits, item)
						seen[item.ID] = struct{}{}
					}
				}
			}

			aheadNote := "更新あり"
			if ahead > 0 {
				aheadNote = fmt.Sprintf("+%d commit", ahead)
			}
			if len(hits) > 0 {
				for _, h := range hits {
					fmt.Fprintf(out, "REC\t%s\t%s\t%s (%s, %s)\n", h.Icon, h.Short, h.ID, name, aheadNote)
				}
			} else {
				icon, short := "\uf313", "nix"
				if name == "nixpkgs-cursor" {
					icon, short = "\ue795", "cur"
				}
				fmt.Fprintf(out, "REC\t%s\t%s\t%s tip 更新（監視アプリに差分なし / %s）\n", icon, short, name, aheadNote)
			}
			continue
		}

		if meta, ok := flakeMetaTable[name]; ok {
			fmt.Fprintf(out, "REC\t%s\t%s\t%s tip 更新\n", meta.Icon, meta.Short, meta.Label)
			continue
		}

		short := name
		if len(short) > 4 {
			short = short[:4]
		}
		fmt.Fprintf(out, "REC\t\uf126\t%s\t%s tip 更新\n", short, name)
	}
	return nil
}

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: flake-update-check-flake <flake.lock>")
		os.Exit(2)
	}
	c := newChecker(loadGitHubToken())
	if err := run(os.Args[1], os.Stdout, c, gitLsRemoteTip); err != nil {
		fmt.Fprintf(os.Stderr, "flake-update-check-flake: %v\n", err)
		os.Exit(1)
	}
}
