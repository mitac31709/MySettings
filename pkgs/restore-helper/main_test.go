package main

import (
	"archive/zip"
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
)

func TestMoveTreeSameAndCrossFS(t *testing.T) {
	for _, forceExdev := range []string{"0", "1"} {
		t.Run("exdev="+forceExdev, func(t *testing.T) {
			t.Setenv("_RESTORE_TEST_FORCE_EXDEV", forceExdev)
			root := t.TempDir()
			src := filepath.Join(root, "src")
			dst := filepath.Join(root, "dst")
			_ = os.MkdirAll(src, 0o755)
			_ = os.MkdirAll(dst, 0o755)

			// Protected path in dst must survive
			prot := filepath.Join(dst, ".restore-KEEP")
			_ = os.MkdirAll(prot, 0o755)
			_ = os.WriteFile(filepath.Join(prot, "ok.txt"), []byte("keep"), 0o644)
			_ = os.MkdirAll(filepath.Join(src, ".restore-KEEP"), 0o755)
			_ = os.WriteFile(filepath.Join(src, ".restore-KEEP", "bad.txt"), []byte("drop"), 0o644)

			// Zero-mode file and readonly dir
			_ = os.WriteFile(filepath.Join(src, "zero.bin"), []byte("secret"), 0o000)
			roDir := filepath.Join(src, "ro")
			_ = os.MkdirAll(roDir, 0o755)
			_ = os.WriteFile(filepath.Join(roDir, "a.txt"), []byte("inside"), 0o400)
			_ = os.Chmod(roDir, 0o500)

			// Hardlinks
			_ = os.WriteFile(filepath.Join(src, "h1"), []byte("hl"), 0o644)
			_ = os.Link(filepath.Join(src, "h1"), filepath.Join(src, "h2"))

			// FIFO
			_ = syscall.Mkfifo(filepath.Join(src, "p.fifo"), 0o600)

			if err := runMoveTree(src, dst, prot); err != nil {
				t.Fatalf("runMoveTree failed: %v", err)
			}
			// Make ro writable for t.TempDir cleanup
			t.Cleanup(func() {
				_ = os.Chmod(filepath.Join(dst, "ro"), 0o755)
				_ = os.Chmod(filepath.Join(dst, "zero.bin"), 0o644)
			})

			if _, err := os.Stat(filepath.Join(prot, "ok.txt")); err != nil {
				t.Fatalf("protected file lost: %v", err)
			}
			var st1, st2 syscall.Stat_t
			if err := syscall.Lstat(filepath.Join(dst, "h1"), &st1); err != nil {
				t.Fatal(err)
			}
			if err := syscall.Lstat(filepath.Join(dst, "h2"), &st2); err != nil {
				t.Fatal(err)
			}
			if st1.Ino != st2.Ino || st1.Nlink != 2 {
				t.Fatalf("hardlinks not preserved: ino1=%d ino2=%d nlink=%d", st1.Ino, st2.Ino, st1.Nlink)
			}
			var stFifo syscall.Stat_t
			if err := syscall.Lstat(filepath.Join(dst, "p.fifo"), &stFifo); err != nil || (stFifo.Mode&syscall.S_IFMT) != syscall.S_IFIFO {
				t.Fatalf("fifo not preserved: err=%v mode=%o", err, stFifo.Mode)
			}
		})
	}
}

func TestRepairVivaldiCRX(t *testing.T) {
	root := t.TempDir()
	cache := filepath.Join(root, "extensions_crx_cache")
	extRoot := filepath.Join(root, "Default", "Extensions")
	_ = os.MkdirAll(cache, 0o755)
	_ = os.MkdirAll(filepath.Join(root, "Default"), 0o755)

	var zbuf bytes.Buffer
	zw := zip.NewWriter(&zbuf)
	w, _ := zw.Create("manifest.json")
	_, _ = w.Write([]byte(`{"version":"1.2.3","name":"Demo"}`))
	_ = zw.Close()

	crxBytes := append([]byte("Cr24\x03\x00\x00\x00fakehdr"), zbuf.Bytes()...)
	_ = os.WriteFile(filepath.Join(cache, "deadbeef"), crxBytes, 0o644)
	metaPath := filepath.Join(cache, "metadata.json")
	_ = os.WriteFile(metaPath, []byte(`{"hashes":{"deadbeef":{"appid":"abcdefgh"}}}`), 0o644)
	prefPath := filepath.Join(root, "Default", "Preferences")
	_ = os.WriteFile(prefPath, []byte(`{"extensions":{"settings":{}}}`), 0o644)

	if err := runRepairVivaldiCRX(prefPath, cache, extRoot, metaPath); err != nil {
		t.Fatalf("runRepairVivaldiCRX: %v", err)
	}
	if _, err := os.Stat(filepath.Join(extRoot, "abcdefgh", "1.2.3_0", "manifest.json")); err != nil {
		t.Fatalf("manifest not extracted: %v", err)
	}
	b, _ := os.ReadFile(prefPath)
	var pref map[string]any
	_ = json.Unmarshal(b, &pref)
	p := pref["extensions"].(map[string]any)["settings"].(map[string]any)["abcdefgh"].(map[string]any)["path"]
	if p != "abcdefgh/1.2.3_0" {
		t.Fatalf("unexpected pref path: %v", p)
	}
}

func TestScrubSteamConfigVDF(t *testing.T) {
	tmp := t.TempDir()
	vdfPath := filepath.Join(tmp, "config.vdf")
	sample := "\"InstallConfigStore\"\n{\n\t\"Software\"\n\t{\n\t\t\"Valve\"\n\t\t{\n\t\t\t\"Steam\"\n\t\t\t{\n\t\t\t\t\"Accounts\"\n\t\t\t\t{\n\t\t\t\t\t\"alice\"\n\t\t\t\t\t{\n\t\t\t\t\t\t\"SteamID\"\t\"123\"\n\t\t\t\t\t}\n\t\t\t\t}\n\t\t\t\t\"ConnectCache\"\t\"secret\"\n\t\t\t\t\"ShaderCacheManager\"\n\t\t\t\t{\n\t\t\t\t\t\"depots\"\t\"ok\"\n\t\t\t\t}\n\t\t\t}\n\t\t}\n\t}\n}\n"
	_ = os.WriteFile(vdfPath, []byte(sample), 0o644)
	if err := scrubSteamConfigVDF(vdfPath); err != nil {
		t.Fatalf("scrubSteamConfigVDF: %v", err)
	}
	outBytes, _ := os.ReadFile(vdfPath)
	out := string(outBytes)
	if strings.Contains(out, `"Accounts"`) || strings.Contains(out, `"ConnectCache"`) {
		t.Fatalf("failed to scrub Accounts/ConnectCache:\n%s", out)
	}
	if !strings.Contains(out, `"ShaderCacheManager"`) || !strings.Contains(out, `"depots"`) {
		t.Fatalf("lost preserved fields:\n%s", out)
	}
}
