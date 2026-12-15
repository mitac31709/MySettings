package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestStripJSONC(t *testing.T) {
	input := `{
  // line comment
  "url": "https://example.com/*not-a-comment*/",
  "escaped": "quote\"//still-string",
  /* block
     comment */
  "arr": [1, 2, ],
  "nested": {
    "a": true,
  },
}`
	cleaned := stripJSONC(input)
	obj, err := decodeObject([]byte(cleaned))
	if err != nil {
		t.Fatalf("decode failed: %v\ncleaned:\n%s", err, cleaned)
	}
	if got := obj["url"]; got != "https://example.com/*not-a-comment*/" {
		t.Fatalf("url mismatch: %v", got)
	}
	if got := obj["escaped"]; got != `quote"//still-string` {
		t.Fatalf("escaped mismatch: %v", got)
	}
}

func TestSyncFileDeepMergeAndIdempotent(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "sub", "settings.json")
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	initial := `{
  // user comment
  "existing": 1,
  "[typst]": {
    "editor.tabSize": 2,
    "editor.wordWrap": "off",
  },
}`
	if err := os.WriteFile(path, []byte(initial), 0o644); err != nil {
		t.Fatal(err)
	}

	overlay := `{"[typst]":{"editor.wordWrap":"on","editor.formatOnSave":true},"html":"<a>&b</a>"}`
	if err := run([]string{path, overlay}); err != nil {
		t.Fatalf("first run failed: %v", err)
	}

	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	text := string(raw)
	if !strings.Contains(text, `"html": "<a>&b</a>"`) {
		t.Fatalf("expected unescaped HTML in output:\n%s", text)
	}
	obj, err := decodeObject(raw)
	if err != nil {
		t.Fatal(err)
	}
	typst := obj["[typst]"].(map[string]any)
	if typst["editor.tabSize"].(interface{ String() string }).String() != "2" {
		t.Fatalf("lost existing nested key: %#v", typst)
	}
	if typst["editor.wordWrap"] != "on" || typst["editor.formatOnSave"] != true {
		t.Fatalf("overlay not applied: %#v", typst)
	}

	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("expected mode 0600, got %o", info.Mode().Perm())
	}

	// Second run must be a no-op (preserve mtime).
	oldTime := time.Now().Add(-time.Hour).Truncate(time.Second)
	if err := os.Chtimes(path, oldTime, oldTime); err != nil {
		t.Fatal(err)
	}
	if err := run([]string{path, overlay}); err != nil {
		t.Fatalf("second run failed: %v", err)
	}
	info2, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if !info2.ModTime().Equal(oldTime) {
		t.Fatalf("expected no-op rewrite; mtime changed %v -> %v", oldTime, info2.ModTime())
	}
}

func TestSyncFileSkipsSymlink(t *testing.T) {
	dir := t.TempDir()
	target := filepath.Join(dir, "target.json")
	if err := os.WriteFile(target, []byte(`{"a":1}`), 0o600); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(dir, "settings.json")
	if err := os.Symlink(target, link); err != nil {
		t.Fatal(err)
	}
	if err := run([]string{link, `{"b":2}`}); err != nil {
		t.Fatalf("symlink run failed: %v", err)
	}
	raw, err := os.ReadFile(target)
	if err != nil {
		t.Fatal(err)
	}
	if string(raw) != `{"a":1}` {
		t.Fatalf("symlink target was modified: %s", raw)
	}
}

func TestRunContinuesAfterFileError(t *testing.T) {
	dir := t.TempDir()
	broken := filepath.Join(dir, "broken.json")
	if err := os.WriteFile(broken, []byte(`{not valid json`), 0o600); err != nil {
		t.Fatal(err)
	}
	good := filepath.Join(dir, "good.json")

	err := run([]string{broken, `{"a":1}`, good, `{"b":2}`})
	if err == nil {
		t.Fatal("expected error for broken file, got nil")
	}
	raw, readErr := os.ReadFile(good)
	if readErr != nil {
		t.Fatalf("expected subsequent file to be synced despite earlier error: %v", readErr)
	}
	obj, decErr := decodeObject(raw)
	if decErr != nil {
		t.Fatal(decErr)
	}
	if obj["b"].(interface{ String() string }).String() != "2" {
		t.Fatalf("unexpected good.json content: %#v", obj)
	}
}
