package main

import (
	"archive/zip"
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

func buildFakeCRX(t *testing.T, ver string) []byte {
	t.Helper()
	var buf bytes.Buffer
	buf.WriteString("Cr24\x03\x00\x00\x00\x04\x00\x00\x00HDR!")
	zw := zip.NewWriter(&buf)
	w, err := zw.Create("manifest.json")
	if err != nil {
		t.Fatal(err)
	}
	_, _ = w.Write([]byte(`{"name":"TestExt","version":"` + ver + `"}`))
	w2, err := zw.Create("bg.js")
	if err != nil {
		t.Fatal(err)
	}
	_, _ = w2.Write([]byte("console.log('ok');"))
	if err := zw.Close(); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func TestRepairFromLocalCRXCache(t *testing.T) {
	vdir := t.TempDir()
	cacheDir := filepath.Join(vdir, "extensions_crx_cache")
	defDir := filepath.Join(vdir, "Default")
	_ = os.MkdirAll(cacheDir, 0o755)
	_ = os.MkdirAll(defDir, 0o755)

	crx := buildFakeCRX(t, "1.2.3")
	sum := sha256.Sum256(crx)
	digest := hex.EncodeToString(sum[:])
	_ = os.WriteFile(filepath.Join(cacheDir, digest), crx, 0o644)
	_ = os.WriteFile(filepath.Join(cacheDir, "metadata.json"),
		[]byte(`{"hashes":{"`+digest+`":{"appid":"abcdefghijklmnop"}}}`), 0o644)
	_ = os.WriteFile(filepath.Join(defDir, "Preferences"),
		[]byte(`{"extensions":{"settings":{"abcdefghijklmnop":{"path":"abcdefghijklmnop/1.0.0_0","manifest":{"name":"TestExt","version":"1.0.0"}}}}}`), 0o600)

	restored, err := repairVivaldi(vdir, func(string) ([]byte, error) {
		t.Fatal("should not fetch from web store when cached")
		return nil, nil
	})
	if err != nil || restored != 1 {
		t.Fatalf("restored=%d err=%v", restored, err)
	}

	manPath := filepath.Join(defDir, "Extensions", "abcdefghijklmnop", "1.2.3_0", "manifest.json")
	if _, err := os.Stat(manPath); err != nil {
		t.Fatalf("expected extracted manifest at %s: %v", manPath, err)
	}

	rawPref, _ := os.ReadFile(filepath.Join(defDir, "Preferences"))
	var pref map[string]any
	_ = json.Unmarshal(rawPref, &pref)
	ent := pref["extensions"].(map[string]any)["settings"].(map[string]any)["abcdefghijklmnop"].(map[string]any)
	if ent["path"] != "abcdefghijklmnop/1.2.3_0" {
		t.Fatalf("expected updated path, got %v", ent["path"])
	}
}
