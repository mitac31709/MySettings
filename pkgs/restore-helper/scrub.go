package main

import (
	"archive/zip"
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
)

func runRepairVivaldiCRX(prefPath, cacheDir, extRoot, metaPath string) error {
	prefBytes, err := os.ReadFile(prefPath)
	if err != nil {
		return err
	}
	var pref map[string]any
	if err := json.Unmarshal(prefBytes, &pref); err != nil {
		return err
	}
	exts, ok := pref["extensions"].(map[string]any)
	if !ok {
		exts = map[string]any{}
		pref["extensions"] = exts
	}
	settings, ok := exts["settings"].(map[string]any)
	if !ok {
		settings = map[string]any{}
		exts["settings"] = settings
	}

	metaBytes, err := os.ReadFile(metaPath)
	if err != nil {
		return err
	}
	var meta struct {
		Hashes map[string]map[string]any `json:"hashes"`
	}
	if err := json.Unmarshal(metaBytes, &meta); err != nil {
		return err
	}

	digests := make([]string, 0, len(meta.Hashes))
	for d := range meta.Hashes {
		digests = append(digests, d)
	}
	sort.Strings(digests)

	restored := 0
	for _, digest := range digests {
		info := meta.Hashes[digest]
		eid, _ := info["appid"].(string)
		if eid == "" {
			continue
		}
		crxPath := filepath.Join(cacheDir, digest)
		st, err := os.Stat(crxPath)
		if err != nil || st.IsDir() {
			continue
		}

		ent, _ := settings[eid].(map[string]any)
		rel, _ := ent["path"].(string)
		if rel == "" || strings.HasPrefix(rel, "/") {
			data, err := os.ReadFile(crxPath)
			if err != nil {
				continue
			}
			idx := bytes.Index(data, []byte("PK\x03\x04"))
			if idx < 0 {
				continue
			}
			zr, err := zip.NewReader(bytes.NewReader(data[idx:]), int64(len(data)-idx))
			if err != nil {
				continue
			}
			ver := "0"
			for _, f := range zr.File {
				if f.Name == "manifest.json" {
					rc, err := f.Open()
					if err == nil {
						mb, _ := io.ReadAll(rc)
						_ = rc.Close()
						var man map[string]any
						if json.Unmarshal(mb, &man) == nil {
							if v, ok := man["version"].(string); ok && v != "" {
								ver = v
							}
						}
					}
					break
				}
			}
			rel = fmt.Sprintf("%s/%s_0", eid, ver)
			if ent == nil {
				ent = map[string]any{}
				settings[eid] = ent
			}
			ent["path"] = rel
		}

		dest := filepath.Join(extRoot, rel)
		if dstSt, err := os.Stat(filepath.Join(dest, "manifest.json")); err == nil && !dstSt.IsDir() {
			continue
		}

		data, err := os.ReadFile(crxPath)
		if err != nil {
			continue
		}
		idx := bytes.Index(data, []byte("PK\x03\x04"))
		if idx < 0 {
			continue
		}
		zr, err := zip.NewReader(bytes.NewReader(data[idx:]), int64(len(data)-idx))
		if err != nil {
			continue
		}
		_ = os.RemoveAll(dest)
		if err := os.MkdirAll(dest, 0o755); err != nil {
			return err
		}
		cleanDest := filepath.Clean(dest) + string(os.PathSeparator)
		for _, f := range zr.File {
			outPath := filepath.Join(dest, f.Name)
			if !strings.HasPrefix(filepath.Clean(outPath)+string(os.PathSeparator), cleanDest) && filepath.Clean(outPath) != filepath.Clean(dest) {
				continue
			}
			if f.FileInfo().IsDir() {
				_ = os.MkdirAll(outPath, 0o755)
				continue
			}
			if err := os.MkdirAll(filepath.Dir(outPath), 0o755); err != nil {
				return err
			}
			rc, err := f.Open()
			if err != nil {
				return err
			}
			outF, err := os.OpenFile(outPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, f.Mode()|0o644)
			if err != nil {
				_ = rc.Close()
				return err
			}
			_, cerr := io.Copy(outF, rc)
			_ = outF.Close()
			_ = rc.Close()
			if cerr != nil {
				return cerr
			}
		}
		restored++
		fmt.Printf("  %s → %s\n", eid, rel)
	}

	if restored > 0 {
		outBytes, err := json.Marshal(pref)
		if err != nil {
			return err
		}
		if err := os.WriteFile(prefPath, outBytes, 0o644); err != nil {
			return err
		}
	}
	fmt.Printf("Vivaldi extensions repaired from CRX cache: %d\n", restored)
	return nil
}

func ensureWritableMode(path string) (os.FileMode, error) {
	st, err := os.Stat(path)
	if err != nil {
		return 0, err
	}
	mode := st.Mode().Perm()
	if mode&0o200 == 0 {
		if err := os.Chmod(path, mode|0o200); err != nil {
			return mode, err
		}
	}
	return mode, nil
}

func writeAtomicBytes(path string, data []byte, mode os.FileMode) error {
	tmp, err := os.CreateTemp(filepath.Dir(path), "."+filepath.Base(path)+".scrub-*")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		_ = os.Remove(tmpName)
		return err
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmpName)
		return err
	}
	if err := os.Chmod(tmpName, mode); err != nil {
		_ = os.Remove(tmpName)
		return err
	}
	if err := os.Rename(tmpName, path); err != nil {
		_ = os.Remove(tmpName)
		return err
	}
	return nil
}

func isRegularNonSymlink(path string) bool {
	st, err := os.Lstat(path)
	return err == nil && st.Mode().IsRegular()
}

func scrubJSONFile(path string, mutator func(map[string]any) bool) error {
	if !isRegularNonSymlink(path) {
		return nil
	}
	mode, err := ensureWritableMode(path)
	if err != nil {
		return err
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		fmt.Fprintf(os.Stderr, "警告: JSON の読み込みに失敗したためスキップします (%s): %v\n", path, err)
		return nil
	}
	var data map[string]any
	if err := json.Unmarshal(raw, &data); err != nil {
		fmt.Fprintf(os.Stderr, "警告: JSON の解析に失敗したためスキップします (%s): %v\n", path, err)
		return nil
	}
	if data == nil {
		return nil
	}
	if mutator(data) {
		var buf bytes.Buffer
		enc := json.NewEncoder(&buf)
		enc.SetEscapeHTML(false)
		if err := enc.Encode(data); err != nil {
			return err
		}
		out := bytes.TrimSuffix(buf.Bytes(), []byte("\n"))
		return writeAtomicBytes(path, out, mode)
	}
	return nil
}

func scrubVivaldiLocalState(data map[string]any) bool {
	changed := false
	for _, k := range []string{"user_experience_metrics", "signin"} {
		if _, ok := data[k]; ok {
			delete(data, k)
			changed = true
		}
	}
	if viv, ok := data["vivaldi"].(map[string]any); ok {
		for _, k := range []string{"unique_user_id", "CrashReportLastUuidSeen", "stats"} {
			if _, exists := viv[k]; exists {
				delete(viv, k)
				changed = true
			}
		}
	}
	return changed
}

func scrubVivaldiPreferences(data map[string]any) bool {
	changed := false
	for _, k := range []string{
		"sync", "invalidation", "gcm", "gaia_cookie",
		"account_info", "account_values", "signin", "google",
		"enterprise_profile_guid", "account_tracker_service_last_update",
	} {
		if _, ok := data[k]; ok {
			delete(data, k)
			changed = true
		}
	}
	if viv, ok := data["vivaldi"].(map[string]any); ok {
		if _, exists := viv["vivaldi_account"]; exists {
			delete(viv, "vivaldi_account")
			changed = true
		}
	}
	return changed
}

func scrubCursorStorageJSON(data map[string]any) bool {
	changed := false
	for k := range data {
		if strings.HasPrefix(k, "telemetry.") {
			delete(data, k)
			changed = true
		}
	}
	return changed
}

func scrubGeminiConfigJSON(data map[string]any) bool {
	if us, ok := data["userSettings"].(map[string]any); ok {
		if _, exists := us["cliRemoteControlHostname"]; exists {
			delete(us, "cliRemoteControlHostname")
			return true
		}
	}
	return false
}

func scrubCursorStateDB(dbPath string) error {
	if !isRegularNonSymlink(dbPath) {
		return nil
	}
	if _, err := ensureWritableMode(dbPath); err != nil {
		return err
	}
	for _, suffix := range []string{"-wal", "-shm"} {
		side := dbPath + suffix
		if isRegularNonSymlink(side) {
			_, _ = ensureWritableMode(side)
		}
	}
	sqliteBin, err := exec.LookPath("sqlite3")
	if err != nil {
		return fmt.Errorf("sqlite3 binary not found on PATH")
	}
	checkCmd := exec.Command(sqliteBin, dbPath, "SELECT 1 FROM sqlite_master WHERE type='table' AND name='ItemTable';")
	out, err := checkCmd.Output()
	if err != nil {
		return err
	}
	if strings.TrimSpace(string(out)) != "1" {
		return nil
	}
	sql := `DELETE FROM ItemTable
WHERE key LIKE 'cursorAuth/%'
   OR key LIKE 'secret://%'
   OR key LIKE 'mcpOAuth.%'
   OR key LIKE 'remoteAgentHost.%'
   OR key LIKE 'cloudAgentRepository.%'
   OR key LIKE 'agentData.cacheStorage.%'
   OR key LIKE 'glass.cloudRepo%'
   OR key LIKE 'cursor/glass.%'
   OR key LIKE 'cursor/localLastActivity%'
   OR key IN ('adminSettings.cached', 'adminSettings.cachedAuthId', 'glass.lastSignedInAuthId');
PRAGMA wal_checkpoint(TRUNCATE);`
	delCmd := exec.Command(sqliteBin, dbPath, sql)
	delCmd.Stderr = os.Stderr
	return delCmd.Run()
}

func countUnquotedBraces(line string) (int, int) {
	opens, closes := 0, 0
	inQuotes := false
	escaped := false
	for i := 0; i < len(line); i++ {
		ch := line[i]
		if escaped {
			escaped = false
			continue
		}
		if ch == '\\' && inQuotes {
			escaped = true
			continue
		}
		if ch == '"' {
			inQuotes = !inQuotes
		} else if !inQuotes {
			if ch == '{' {
				opens++
			} else if ch == '}' {
				closes++
			}
		}
	}
	return opens, closes
}

var (
	vdfBlockRe  = regexp.MustCompile(`^\s*"(?:Accounts|ConnectCache)"\s*(\{?)\s*$`)
	vdfInlineRe = regexp.MustCompile(`^\s*"(?:Accounts|ConnectCache)"\s+"[^"]*"\s*$`)
)

func scrubSteamConfigVDF(vdfPath string) error {
	if !isRegularNonSymlink(vdfPath) {
		return nil
	}
	mode, err := ensureWritableMode(vdfPath)
	if err != nil {
		return err
	}
	raw, err := os.ReadFile(vdfPath)
	if err != nil {
		return err
	}

	var lines []string
	start := 0
	for i := 0; i < len(raw); i++ {
		if raw[i] == '\n' {
			lines = append(lines, string(raw[start:i+1]))
			start = i + 1
		}
	}
	if start < len(raw) {
		lines = append(lines, string(raw[start:]))
	}

	var out bytes.Buffer
	depth := 0
	skipActive := false
	skipTargetDepth := 0
	waitingOpen := false
	changed := false

	for _, line := range lines {
		opens, closes := countUnquotedBraces(line)
		if skipActive {
			depth += opens - closes
			if waitingOpen && opens > 0 {
				waitingOpen = false
			}
			if !waitingOpen && depth <= skipTargetDepth {
				skipActive = false
			}
			continue
		}
		if depth == 4 {
			if m := vdfBlockRe.FindStringSubmatch(line); len(m) == 2 {
				changed = true
				skipActive = true
				skipTargetDepth = depth
				depth += opens - closes
				waitingOpen = m[1] == ""
				if !waitingOpen && depth <= skipTargetDepth {
					skipActive = false
				}
				continue
			}
			if vdfInlineRe.MatchString(line) {
				changed = true
				depth += opens - closes
				continue
			}
		}
		out.WriteString(line)
		depth += opens - closes
	}

	if changed {
		return writeAtomicBytes(vdfPath, out.Bytes(), mode)
	}
	return nil
}

func runScrubNewDevice(_ string, stageHome string) error {
	st, err := os.Stat(stageHome)
	if err != nil || !st.IsDir() {
		return nil
	}
	vivaldiDir := filepath.Join(stageHome, ".config", "vivaldi")
	if err := scrubJSONFile(filepath.Join(vivaldiDir, "Local State"), scrubVivaldiLocalState); err != nil {
		return err
	}
	if err := scrubJSONFile(filepath.Join(vivaldiDir, "Default", "Preferences"), scrubVivaldiPreferences); err != nil {
		return err
	}
	cursorGS := filepath.Join(stageHome, ".config", "Cursor", "User", "globalStorage")
	if err := scrubJSONFile(filepath.Join(cursorGS, "storage.json"), scrubCursorStorageJSON); err != nil {
		return err
	}
	if err := scrubCursorStateDB(filepath.Join(cursorGS, "state.vscdb")); err != nil {
		return err
	}
	if err := scrubJSONFile(filepath.Join(stageHome, ".gemini", "config", "config.json"), scrubGeminiConfigJSON); err != nil {
		return err
	}
	if err := scrubSteamConfigVDF(filepath.Join(stageHome, ".local", "share", "Steam", "config", "config.vdf")); err != nil {
		return err
	}
	return nil
}
