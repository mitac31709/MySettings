// Repair Vivaldi Web Store extensions when Default/Extensions is missing but
// Preferences (+ optionally extensions_crx_cache) remain.
package main

import (
	"archive/zip"
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

const prodVersion = "131.0.0.0"

var zipMagic = []byte{'P', 'K', 0x03, 0x04}

func isProcessRunning(comm string) bool {
	entries, err := os.ReadDir("/proc")
	if err != nil {
		return false
	}
	for _, ent := range entries {
		if !ent.IsDir() {
			continue
		}
		name := ent.Name()
		if len(name) == 0 || name[0] < '0' || name[0] > '9' {
			continue
		}
		b, err := os.ReadFile(filepath.Join("/proc", name, "comm"))
		if err == nil && strings.TrimSpace(string(b)) == comm {
			return true
		}
	}
	return false
}

func unzipCRXBytes(data []byte, dest string) (map[string]any, error) {
	idx := bytes.Index(data, zipMagic)
	if idx < 0 {
		return nil, errors.New("no zip payload in CRX")
	}
	payload := data[idx:]
	zr, err := zip.NewReader(bytes.NewReader(payload), int64(len(payload)))
	if err != nil {
		return nil, err
	}

	if err := os.RemoveAll(dest); err != nil {
		return nil, err
	}
	if err := os.MkdirAll(dest, 0o755); err != nil {
		return nil, err
	}

	cleanDest := filepath.Clean(dest) + string(os.PathSeparator)
	var manifest map[string]any

	for _, f := range zr.File {
		target := filepath.Join(dest, f.Name)
		if !strings.HasPrefix(filepath.Clean(target)+string(os.PathSeparator), cleanDest) && filepath.Clean(target) != filepath.Clean(dest) {
			return nil, fmt.Errorf("unsafe zip entry path: %s", f.Name)
		}
		if f.FileInfo().IsDir() {
			if err := os.MkdirAll(target, 0o755); err != nil {
				return nil, err
			}
			continue
		}
		if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
			return nil, err
		}
		rc, err := f.Open()
		if err != nil {
			return nil, err
		}
		content, readErr := io.ReadAll(rc)
		_ = rc.Close()
		if readErr != nil {
			return nil, readErr
		}
		if f.Name == "manifest.json" {
			_ = json.Unmarshal(content, &manifest)
		}
		mode := f.Mode()
		if mode == 0 {
			mode = 0o644
		}
		if err := os.WriteFile(target, content, mode); err != nil {
			return nil, err
		}
	}

	if manifest == nil {
		return nil, errors.New("manifest.json missing in CRX")
	}
	return manifest, nil
}

func readCRXManifestVersion(data []byte) (string, error) {
	idx := bytes.Index(data, zipMagic)
	if idx < 0 {
		return "", errors.New("no zip payload in CRX")
	}
	payload := data[idx:]
	zr, err := zip.NewReader(bytes.NewReader(payload), int64(len(payload)))
	if err != nil {
		return "", err
	}
	for _, f := range zr.File {
		if f.Name == "manifest.json" {
			rc, err := f.Open()
			if err != nil {
				return "", err
			}
			raw, readErr := io.ReadAll(rc)
			_ = rc.Close()
			if readErr != nil {
				return "", readErr
			}
			var man map[string]any
			if err := json.Unmarshal(raw, &man); err != nil {
				return "", err
			}
			if ver, ok := man["version"].(string); ok && ver != "" {
				return ver, nil
			}
			return "0", nil
		}
	}
	return "", errors.New("manifest.json missing in CRX")
}

func ensureMap(parent map[string]any, key string) map[string]any {
	if existing, ok := parent[key].(map[string]any); ok {
		return existing
	}
	m := map[string]any{}
	parent[key] = m
	return m
}

func marshalCompact(v any) ([]byte, error) {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(v); err != nil {
		return nil, err
	}
	return bytes.TrimSuffix(buf.Bytes(), []byte("\n")), nil
}

func repairVivaldi(vivaldiDir string, fetchCRX func(eid string) ([]byte, error)) (int, error) {
	cacheDir := filepath.Join(vivaldiDir, "extensions_crx_cache")
	extRoot := filepath.Join(vivaldiDir, "Default", "Extensions")
	prefPath := filepath.Join(vivaldiDir, "Default", "Preferences")

	rawPref, err := os.ReadFile(prefPath)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			fmt.Printf("No Vivaldi Preferences at %s\n", prefPath)
			return 0, nil
		}
		return 0, err
	}

	var pref map[string]any
	if err := json.Unmarshal(rawPref, &pref); err != nil {
		return 0, fmt.Errorf("parse Preferences: %w", err)
	}
	exts := ensureMap(pref, "extensions")
	settings := ensureMap(exts, "settings")

	if err := os.MkdirAll(cacheDir, 0o755); err != nil {
		return 0, err
	}
	metaPath := filepath.Join(cacheDir, "metadata.json")
	meta := map[string]any{"hashes": map[string]any{}}
	if rawMeta, err := os.ReadFile(metaPath); err == nil {
		var parsed map[string]any
		if json.Unmarshal(rawMeta, &parsed) == nil && parsed != nil {
			meta = parsed
		}
	}
	hashes := ensureMap(meta, "hashes")

	installCRX := func(eid string, data []byte) (string, error) {
		sum := sha256.Sum256(data)
		digest := hex.EncodeToString(sum[:])
		crxFile := filepath.Join(cacheDir, digest)
		if _, err := os.Stat(crxFile); errors.Is(err, os.ErrNotExist) {
			if err := os.WriteFile(crxFile, data, 0o644); err != nil {
				return "", err
			}
		}
		hashes[digest] = map[string]any{"appid": eid}

		ver, err := readCRXManifestVersion(data)
		if err != nil {
			return "", err
		}
		rel := fmt.Sprintf("%s/%s_0", eid, ver)
		dest := filepath.Join(extRoot, rel)
		if _, err := unzipCRXBytes(data, dest); err != nil {
			return "", err
		}
		if ent, ok := settings[eid].(map[string]any); ok {
			ent["path"] = rel
			if man, ok := ent["manifest"].(map[string]any); ok {
				man["version"] = ver
			}
		}
		return rel, nil
	}

	restored := 0

	// 1) Local CRX cache
	digestKeys := make([]string, 0, len(hashes))
	for k := range hashes {
		digestKeys = append(digestKeys, k)
	}
	sort.Strings(digestKeys)

	for _, digest := range digestKeys {
		info, ok := hashes[digest].(map[string]any)
		if !ok {
			continue
		}
		eid, _ := info["appid"].(string)
		if eid == "" {
			continue
		}
		crxPath := filepath.Join(cacheDir, digest)
		crxData, err := os.ReadFile(crxPath)
		if err != nil {
			continue
		}
		var rel string
		if ent, ok := settings[eid].(map[string]any); ok {
			rel, _ = ent["path"].(string)
		}
		if rel != "" && !strings.HasPrefix(rel, "/") {
			dest := filepath.Join(extRoot, rel)
			if _, err := os.Stat(filepath.Join(dest, "manifest.json")); err == nil {
				fmt.Printf("ok  %s (cache, already present)\n", eid)
				continue
			}
		}
		outRel, err := installCRX(eid, crxData)
		if err != nil {
			fmt.Printf("FAIL %s (cache: %v)\n", eid, err)
			continue
		}
		restored++
		fmt.Printf("fix %s → %s (cache)\n", eid, outRel)
	}

	// 2) Chrome Web Store for remaining Preferences paths
	type missingExt struct {
		eid  string
		name string
	}
	var missing []missingExt
	for eid, rawEnt := range settings {
		ent, ok := rawEnt.(map[string]any)
		if !ok {
			continue
		}
		p, _ := ent["path"].(string)
		if p == "" || strings.HasPrefix(p, "/") {
			continue
		}
		if _, err := os.Stat(filepath.Join(extRoot, p)); errors.Is(err, os.ErrNotExist) {
			name := eid
			if man, ok := ent["manifest"].(map[string]any); ok {
				if n, ok := man["name"].(string); ok && n != "" {
					name = n
				}
			}
			missing = append(missing, missingExt{eid: eid, name: name})
		}
	}
	sort.Slice(missing, func(i, j int) bool { return missing[i].eid < missing[j].eid })

	for _, m := range missing {
		fmt.Printf("fetch %s (%s) … ", m.name, m.eid)
		data, err := fetchCRX(m.eid)
		if err != nil || len(data) < 1000 {
			if err != nil {
				fmt.Printf("FAIL (%v)\n", err)
			} else {
				fmt.Println("FAIL (empty)")
			}
			continue
		}
		outRel, err := installCRX(m.eid, data)
		if err != nil {
			fmt.Printf("FAIL (%v)\n", err)
			continue
		}
		restored++
		fmt.Printf("OK → %s\n", outRel)
	}

	prefBytes, err := marshalCompact(pref)
	if err != nil {
		return restored, err
	}
	if err := os.WriteFile(prefPath, prefBytes, 0o600); err != nil {
		return restored, err
	}
	metaBytes, err := marshalCompact(meta)
	if err != nil {
		return restored, err
	}
	if err := os.WriteFile(metaPath, metaBytes, 0o644); err != nil {
		return restored, err
	}
	fmt.Printf("Restored/updated %d extension tree(s) under %s\n", restored, extRoot)
	return restored, nil
}

func httpFetchCRX(eid string) ([]byte, error) {
	u := fmt.Sprintf(
		"https://clients2.google.com/service/update2/crx?response=redirect&prodversion=%s&acceptformat=crx3&x=id%%3D%s%%26installsource%%3Dondemand%%26uc",
		prodVersion, eid,
	)
	client := &http.Client{Timeout: 120 * time.Second}
	resp, err := client.Get(u)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	return io.ReadAll(resp.Body)
}

func main() {
	if isProcessRunning("vivaldi-bin") {
		fmt.Fprintln(os.Stderr, "Vivaldi is running; quit it first, then re-run.")
		os.Exit(1)
	}
	home, err := os.UserHomeDir()
	if err != nil {
		fmt.Fprintf(os.Stderr, "vivaldi-extensions-repair: %v\n", err)
		os.Exit(1)
	}
	vivaldiDir := filepath.Join(home, ".config", "vivaldi")
	if _, err := repairVivaldi(vivaldiDir, httpFetchCRX); err != nil {
		fmt.Fprintf(os.Stderr, "vivaldi-extensions-repair: %v\n", err)
		os.Exit(1)
	}
}
