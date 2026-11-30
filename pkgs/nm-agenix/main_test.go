package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestDeployUnpacksAndRemovesDuplicateLocalWifi(t *testing.T) {
	tmp := t.TempDir()
	src := filepath.Join(tmp, "nm-connections")
	dest := filepath.Join(tmp, "run-nm")
	local := filepath.Join(tmp, "etc-nm")
	if err := os.MkdirAll(local, 0o700); err != nil {
		t.Fatal(err)
	}

	bundle := `# === HomeWiFi.nmconnection ===
[connection]
id=HomeWiFi
uuid=1111-2222
type=wifi
interface-name=wlp0s20f3

[wifi]
ssid=HomeSSID
mac-address=AA:BB:CC:DD:EE:FF

[wifi-security]
key-mgmt=wpa-psk
psk=secret
`
	if err := os.WriteFile(src, []byte(bundle), 0o600); err != nil {
		t.Fatal(err)
	}
	// Duplicate local Wi-Fi (same UUID) should be removed
	if err := os.WriteFile(filepath.Join(local, "HomeWiFi.nmconnection"), []byte(bundle), 0o600); err != nil {
		t.Fatal(err)
	}
	// Unrelated local Wi-Fi should be preserved
	other := "[connection]\nid=Cafe\nuuid=9999\ntype=wifi\n[wifi]\nssid=CafeSSID\n"
	if err := os.WriteFile(filepath.Join(local, "Cafe.nmconnection"), []byte(other), 0o600); err != nil {
		t.Fatal(err)
	}

	rc := cmdDeploy([]string{"--src", src, "--dest-dir", dest, "--local-dir", local, "--nmcli", ""})
	if rc != 0 {
		t.Fatalf("deploy rc=%d", rc)
	}

	deployed := filepath.Join(dest, "agenix-01-HomeWiFi.nmconnection")
	raw, err := os.ReadFile(deployed)
	if err != nil {
		t.Fatalf("expected deployed file: %v", err)
	}
	if strings.Contains(string(raw), "interface-name=") || strings.Contains(string(raw), "mac-address=") {
		t.Fatalf("host-specific lines were not stripped:\n%s", raw)
	}
	if _, err := os.Stat(filepath.Join(local, "HomeWiFi.nmconnection")); !os.IsNotExist(err) {
		t.Fatalf("duplicate local wifi should have been removed")
	}
	if _, err := os.Stat(filepath.Join(local, "Cafe.nmconnection")); err != nil {
		t.Fatalf("unrelated local wifi should remain: %v", err)
	}
}

func TestMergeProfilesIgnoresVolatileFields(t *testing.T) {
	existing := parseBundle(`# === Home.nmconnection ===
[connection]
id=Home
uuid=u1
type=wifi
timestamp=100

[wifi]
ssid=HomeSSID
`)
	localSame := parseBundle(`# === Home.nmconnection ===
[connection]
id=Home
uuid=u1
type=wifi
timestamp=999
interface-name=wlan0

[wifi]
ssid=HomeSSID
`)
	merged, changed := mergeProfiles(existing, localSame)
	if changed || len(merged) != 1 {
		t.Fatalf("volatile timestamp/interface-name should not trigger change: changed=%v len=%d", changed, len(merged))
	}

	localNew := parseBundle(`# === Office.nmconnection ===
[connection]
id=Office
uuid=u2
type=wifi

[wifi]
ssid=OfficeSSID
`)
	merged, changed = mergeProfiles(existing, localNew)
	if !changed || len(merged) != 2 {
		t.Fatalf("new wifi should be appended: changed=%v len=%d", changed, len(merged))
	}
}
