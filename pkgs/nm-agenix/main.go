// nm-agenix manages NetworkManager keyfile bundles encrypted with agenix:
//   - deploy:      unpack /run/agenix/nm-connections into /run/NetworkManager/system-connections
//   - sync:        merge local Wi-Fi profiles back into secrets/nm-connections.age
//   - import-wifi: interactively select local profiles into a bundle file
package main

import (
	"bufio"
	"bytes"
	"errors"
	"flag"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"syscall"
)

var (
	headerRe = regexp.MustCompile(`^\s*#\s*===\s*(.+?)\s*===\s*$`)
	slugRe   = regexp.MustCompile(`[^A-Za-z0-9._-]+`)
)

type iniData map[string]map[string]string

func parseINI(text string) iniData {
	res := make(iniData)
	curSection := ""
	for _, rawLine := range strings.Split(text, "\n") {
		line := strings.TrimSpace(strings.TrimRight(rawLine, "\r"))
		if line == "" || strings.HasPrefix(line, "#") || strings.HasPrefix(line, ";") {
			continue
		}
		if strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]") {
			curSection = strings.TrimSpace(line[1 : len(line)-1])
			if _, ok := res[curSection]; !ok {
				res[curSection] = make(map[string]string)
			}
			continue
		}
		if curSection == "" {
			continue
		}
		if k, v, ok := strings.Cut(line, "="); ok {
			res[curSection][strings.TrimSpace(k)] = strings.TrimSpace(v)
		}
	}
	return res
}

func (d iniData) get(section, key string) string {
	if s, ok := d[section]; ok {
		return s[key]
	}
	return ""
}

func (d iniData) hasSection(section string) bool {
	_, ok := d[section]
	return ok
}

type profileEntry struct {
	name    string
	rawBody string
	ctype   string
	uuid    string
	cid     string
	ssid    string
	keyMgmt string
}

func isWifiType(ctype string) bool {
	c := strings.ToLower(strings.TrimSpace(ctype))
	return c == "wifi" || c == "802-11-wireless"
}

func (p profileEntry) ctypeNorm() string {
	if isWifiType(p.ctype) {
		return "wifi"
	}
	return p.ctype
}

func cleanKeyfile(text string, dropPrefixes []string) string {
	var b strings.Builder
	for _, line := range strings.Split(text, "\n") {
		line = strings.TrimRight(line, "\r")
		trimmedLeft := strings.TrimLeft(line, " \t")
		drop := false
		for _, pref := range dropPrefixes {
			if strings.HasPrefix(trimmedLeft, pref) {
				drop = true
				break
			}
		}
		if drop {
			continue
		}
		b.WriteString(line)
		b.WriteByte('\n')
	}
	content := strings.TrimSpace(b.String())
	if content == "" {
		return ""
	}
	return content + "\n"
}

func (p profileEntry) signature() string {
	cleaned := cleanKeyfile(p.rawBody, []string{"interface-name=", "mac-address=", "timestamp="})
	ini := parseINI(cleaned)
	if len(ini) == 0 {
		return "__raw__=" + strings.TrimSpace(cleaned)
	}
	secNames := make([]string, 0, len(ini))
	for s := range ini {
		secNames = append(secNames, s)
	}
	sort.Strings(secNames)
	var b strings.Builder
	for _, s := range secNames {
		b.WriteString("[")
		b.WriteString(s)
		b.WriteString("]\n")
		keys := make([]string, 0, len(ini[s]))
		for k := range ini[s] {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		for _, k := range keys {
			b.WriteString(k)
			b.WriteByte('=')
			b.WriteString(ini[s][k])
			b.WriteByte('\n')
		}
	}
	return b.String()
}

func parseNMMetadata(name, body string) profileEntry {
	ini := parseINI(body)
	ssid := ini.get("wifi", "ssid")
	if ssid == "" {
		ssid = ini.get("802-11-wireless", "ssid")
	}
	trimmed := strings.TrimSpace(body)
	if trimmed != "" {
		trimmed += "\n"
	}
	return profileEntry{
		name:    name,
		rawBody: trimmed,
		ctype:   ini.get("connection", "type"),
		uuid:    ini.get("connection", "uuid"),
		cid:     ini.get("connection", "id"),
		ssid:    ssid,
		keyMgmt: ini.get("wifi-security", "key-mgmt"),
	}
}

type rawSection struct {
	name string
	body string
}

func splitBundle(raw string) []rawSection {
	var sections []rawSection
	curName := ""
	var curLines []string

	for _, line := range strings.Split(raw, "\n") {
		if m := headerRe.FindStringSubmatch(line); m != nil {
			if len(curLines) > 0 {
				sections = append(sections, rawSection{name: curName, body: strings.Join(curLines, "\n")})
			}
			curName = strings.TrimSpace(m[1])
			curLines = nil
		} else {
			curLines = append(curLines, line)
		}
	}
	if len(curLines) > 0 {
		sections = append(sections, rawSection{name: curName, body: strings.Join(curLines, "\n")})
	}
	if len(sections) == 0 && strings.Contains(raw, "[connection]") {
		sections = []rawSection{{name: "default", body: raw}}
	}
	return sections
}

func parseBundle(raw string) []profileEntry {
	sections := splitBundle(raw)
	var entries []profileEntry
	for idx, sec := range sections {
		if !strings.Contains(sec.body, "[connection]") {
			continue
		}
		name := sec.name
		if name == "" {
			name = fmt.Sprintf("profile-%d.nmconnection", idx+1)
		}
		entries = append(entries, parseNMMetadata(name, sec.body))
	}
	return entries
}

// --- deploy subcommand (replaces nm-agenix-profiles) ---

func cmdDeploy(argv []string) int {
	fs := flag.NewFlagSet("deploy", flag.ContinueOnError)
	srcPath := fs.String("src", "/run/agenix/nm-connections", "Decrypted bundle path")
	destDir := fs.String("dest-dir", "/run/NetworkManager/system-connections", "Runtime NM directory")
	localDir := fs.String("local-dir", "/etc/NetworkManager/system-connections", "Persistent NM directory")
	nmcliBin := fs.String("nmcli", "nmcli", "nmcli executable path (empty to skip reload)")
	if err := fs.Parse(argv); err != nil {
		return 2
	}

	rawBytes, err := os.ReadFile(*srcPath)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			fmt.Fprintf(os.Stderr, "nm-agenix-profiles: %s not found, skipping\n", *srcPath)
			return 0
		}
		fmt.Fprintf(os.Stderr, "nm-agenix-profiles: read %s: %v\n", *srcPath, err)
		return 1
	}

	sections := splitBundle(string(rawBytes))

	if err := os.MkdirAll(*destDir, 0o700); err != nil {
		fmt.Fprintf(os.Stderr, "nm-agenix-profiles: mkdir %s: %v\n", *destDir, err)
		return 1
	}
	_ = os.Chmod(*destDir, 0o700)

	oldFiles, _ := filepath.Glob(filepath.Join(*destDir, "agenix-*.nmconnection"))
	for _, old := range oldFiles {
		_ = os.Remove(old)
	}

	written := 0
	deployedUUIDs := make(map[string]bool)
	type wifiKey struct{ cid, ssid string }
	deployedKeys := make(map[wifiKey]bool)

	for i, sec := range sections {
		idx := i + 1
		cleaned := cleanKeyfile(sec.body, []string{"interface-name=", "mac-address="})
		if cleaned == "" || !strings.Contains(cleaned, "[connection]") {
			continue
		}
		base := sec.name
		if base == "" {
			base = fmt.Sprintf("profile-%d", idx)
		}
		base = strings.TrimSuffix(base, ".nmconnection")
		slug := strings.Trim(slugRe.ReplaceAllString(base, "_"), "_")
		if slug == "" {
			slug = fmt.Sprintf("profile-%d", idx)
		}
		outPath := filepath.Join(*destDir, fmt.Sprintf("agenix-%02d-%s.nmconnection", idx, slug))
		tmpPath := filepath.Join(*destDir, fmt.Sprintf(".agenix-%02d-%s.tmp", idx, slug))

		f, err := os.OpenFile(tmpPath, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o600)
		if err != nil {
			fmt.Fprintf(os.Stderr, "nm-agenix-profiles: open %s: %v\n", tmpPath, err)
			return 1
		}
		if _, err := f.WriteString(cleaned); err != nil {
			_ = f.Close()
			_ = os.Remove(tmpPath)
			fmt.Fprintf(os.Stderr, "nm-agenix-profiles: write %s: %v\n", tmpPath, err)
			return 1
		}
		_ = f.Close()
		if os.Geteuid() == 0 {
			_ = os.Chown(tmpPath, 0, 0)
		}
		_ = os.Chmod(tmpPath, 0o600)
		if err := os.Rename(tmpPath, outPath); err != nil {
			_ = os.Remove(tmpPath)
			fmt.Fprintf(os.Stderr, "nm-agenix-profiles: rename %s: %v\n", outPath, err)
			return 1
		}
		written++

		meta := parseNMMetadata(base, cleaned)
		if isWifiType(meta.ctype) {
			if meta.uuid != "" {
				deployedUUIDs[meta.uuid] = true
			}
			if meta.cid != "" && meta.ssid != "" {
				deployedKeys[wifiKey{meta.cid, meta.ssid}] = true
			}
		}
	}

	removedDups := 0
	if len(deployedUUIDs) > 0 || len(deployedKeys) > 0 {
		localMatches, _ := filepath.Glob(filepath.Join(*localDir, "*.nmconnection"))
		sort.Strings(localMatches)
		for _, lf := range localMatches {
			info, err := os.Lstat(lf)
			if err != nil || !info.Mode().IsRegular() {
				continue
			}
			b, err := os.ReadFile(lf)
			if err != nil {
				continue
			}
			meta := parseNMMetadata(filepath.Base(lf), string(b))
			if !isWifiType(meta.ctype) {
				continue
			}
			dup := (meta.uuid != "" && deployedUUIDs[meta.uuid]) ||
				(meta.cid != "" && meta.ssid != "" && deployedKeys[wifiKey{meta.cid, meta.ssid}])
			if dup {
				if err := os.Remove(lf); err != nil {
					fmt.Fprintf(os.Stderr, "nm-agenix-profiles: warning: could not remove duplicate %s: %v\n", lf, err)
				} else {
					removedDups++
				}
			}
		}
	}

	if *nmcliBin != "" {
		_ = exec.Command(*nmcliBin, "connection", "reload").Run()
	}
	fmt.Printf("nm-agenix-profiles: loaded %d declarative profile(s) (removed %d duplicate local Wi-Fi file(s))\n",
		written, removedDups)
	return 0
}

// --- sync subcommand (replaces scripts/nm-agenix-sync.py) ---

func readPubkeys(path string) []string {
	b, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	var keys []string
	for _, line := range strings.Split(string(b), "\n") {
		s := strings.TrimSpace(line)
		if s != "" && !strings.HasPrefix(s, "#") {
			keys = append(keys, s)
		}
	}
	return keys
}

func readExistingBundle(ageFile, masterKey, fallbackDecrypted string) (bool, string, error) {
	if _, err := os.Stat(ageFile); errors.Is(err, os.ErrNotExist) {
		return false, "", nil
	}
	if f, err := os.Open(masterKey); err == nil {
		_ = f.Close()
		var stdout, stderr bytes.Buffer
		cmd := exec.Command("age", "-d", "-i", masterKey, ageFile)
		cmd.Stdout = &stdout
		cmd.Stderr = &stderr
		if err := cmd.Run(); err != nil {
			return false, "", fmt.Errorf("failed to decrypt %s with %s: %s", ageFile, masterKey, strings.TrimSpace(stderr.String()))
		}
		return true, stdout.String(), nil
	}
	if b, err := os.ReadFile(fallbackDecrypted); err == nil {
		return true, string(b), nil
	}
	return false, "", fmt.Errorf("%s exists, but neither %s nor %s is readable", ageFile, masterKey, fallbackDecrypted)
}

func loadLocalProfiles(nmDir string, includeAll bool) []profileEntry {
	matches, err := filepath.Glob(filepath.Join(nmDir, "*.nmconnection"))
	if err != nil {
		return nil
	}
	sort.Strings(matches)
	var profiles []profileEntry
	for _, p := range matches {
		info, err := os.Stat(p)
		if err != nil || !info.Mode().IsRegular() {
			continue
		}
		rawBytes, err := os.ReadFile(p)
		if err != nil {
			continue
		}
		raw := string(rawBytes)
		if !strings.Contains(raw, "[connection]") {
			continue
		}
		cleaned := cleanKeyfile(raw, []string{"interface-name=", "mac-address=", "timestamp="})
		entry := parseNMMetadata(filepath.Base(p), cleaned)
		if !includeAll && !isWifiType(entry.ctype) {
			continue
		}
		profiles = append(profiles, entry)
	}
	return profiles
}

func findMatchingIndex(entries []profileEntry, cand profileEntry) int {
	if cand.uuid != "" {
		for i, item := range entries {
			if item.uuid != "" && item.uuid == cand.uuid {
				return i
			}
		}
	}
	if cand.cid != "" {
		for i, item := range entries {
			if item.ctypeNorm() == cand.ctypeNorm() && item.cid == cand.cid && item.ssid == cand.ssid {
				return i
			}
		}
	}
	return -1
}

func mergeProfiles(existing, local []profileEntry) ([]profileEntry, bool) {
	merged := make([]profileEntry, len(existing))
	copy(merged, existing)
	changed := false
	for _, loc := range local {
		idx := findMatchingIndex(merged, loc)
		if idx < 0 {
			merged = append(merged, loc)
			changed = true
			continue
		}
		prev := merged[idx]
		if prev.signature() != loc.signature() {
			name := prev.name
			if name == "" {
				name = loc.name
			}
			uuid := loc.uuid
			if uuid == "" {
				uuid = prev.uuid
			}
			merged[idx] = profileEntry{
				name:    name,
				rawBody: loc.rawBody,
				ctype:   loc.ctype,
				uuid:    uuid,
				cid:     loc.cid,
				ssid:    loc.ssid,
			}
			changed = true
		}
	}
	return merged, changed
}

func renderBundle(entries []profileEntry) string {
	parts := make([]string, len(entries))
	for i, e := range entries {
		parts[i] = fmt.Sprintf("# === %s ===\n%s\n", e.name, strings.TrimSpace(e.rawBody))
	}
	return strings.Join(parts, "\n")
}

func writeEncryptedBundle(plaintext, dest string, recipients []string) error {
	args := []string{"-e"}
	for _, r := range recipients {
		args = append(args, "-r", r)
	}
	var stdout, stderr bytes.Buffer
	cmd := exec.Command("age", args...)
	cmd.Stdin = strings.NewReader(plaintext)
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("age encryption failed: %s", strings.TrimSpace(stderr.String()))
	}

	dir := filepath.Dir(dest)
	parentInfo, err := os.Stat(dir)
	if err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, "."+filepath.Base(dest)+".*")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpName)
		}
	}()
	if _, err := tmp.Write(stdout.Bytes()); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Chmod(tmpName, 0o644); err != nil {
		return err
	}
	if os.Geteuid() == 0 {
		if st, ok := parentInfo.Sys().(*syscall.Stat_t); ok {
			_ = os.Chown(tmpName, int(st.Uid), int(st.Gid))
		}
	}
	if err := os.Rename(tmpName, dest); err != nil {
		return err
	}
	cleanup = false
	return nil
}

func acquireLock(lockPath string) (*os.File, error) {
	openTarget := func(p string) (*os.File, error) {
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			return nil, err
		}
		return os.OpenFile(p, os.O_CREATE|os.O_APPEND|os.O_RDWR, 0o644)
	}
	f, err := openTarget(lockPath)
	if err != nil {
		rt := os.Getenv("XDG_RUNTIME_DIR")
		if rt == "" {
			rt = "/tmp"
		}
		f, err = openTarget(filepath.Join(rt, filepath.Base(lockPath)))
		if err != nil {
			return nil, err
		}
	}
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX); err != nil {
		_ = f.Close()
		return nil, err
	}
	return f, nil
}

func cmdSync(argv []string) int {
	fs := flag.NewFlagSet("sync", flag.ContinueOnError)
	secretsDir := fs.String("secrets-dir", "", "Path to secrets directory (required)")
	nmDir := fs.String("nm-dir", "/etc/NetworkManager/system-connections", "Local NM connections dir")
	masterKey := fs.String("master-key", "/etc/agenix/master.key", "Agenix master key path")
	fallbackDecrypted := fs.String("fallback-decrypted", "/run/agenix/nm-connections", "Fallback decrypted bundle")
	lockFile := fs.String("lock-file", "/run/nm-agenix-sync.lock", "Lock file path")
	includeAll := fs.Bool("include-all", false, "Include non-Wi-Fi connections")
	skipIfLocked := fs.Bool("skip-if-locked", false, "Exit 0 if pubkey/key unavailable")
	dryRun := fs.Bool("dry-run", false, "Check changes without writing")
	if err := fs.Parse(argv); err != nil {
		return 2
	}
	if *secretsDir == "" {
		fmt.Fprintln(os.Stderr, "nm-agenix-sync: --secrets-dir is required")
		return 2
	}

	pubkeyPath := filepath.Join(*secretsDir, "master-pubkey.txt")
	pubkeys := readPubkeys(pubkeyPath)
	if len(pubkeys) == 0 {
		fmt.Fprintf(os.Stderr, "nm-agenix-sync: 公開鍵が見つからないためスキップします (%s)\n", pubkeyPath)
		if *skipIfLocked {
			return 0
		}
		return 1
	}

	ageFile := filepath.Join(*secretsDir, "nm-connections.age")
	lockFH, err := acquireLock(*lockFile)
	if err != nil {
		fmt.Fprintf(os.Stderr, "nm-agenix-sync: lock failed: %v\n", err)
		return 1
	}
	defer func() {
		_ = syscall.Flock(int(lockFH.Fd()), syscall.LOCK_UN)
		_ = lockFH.Close()
	}()

	exists, existingRaw, err := readExistingBundle(ageFile, *masterKey, *fallbackDecrypted)
	if err != nil {
		if *skipIfLocked {
			fmt.Fprintf(os.Stderr, "nm-agenix-sync: スキップ (%v)\n", err)
			return 0
		}
		fmt.Fprintf(os.Stderr, "エラー: %v\n", err)
		return 1
	}

	var existingEntries []profileEntry
	if exists {
		existingEntries = parseBundle(existingRaw)
	}
	localEntries := loadLocalProfiles(*nmDir, *includeAll)
	if len(localEntries) == 0 {
		fmt.Println("nm-agenix-sync: 同期対象のローカル Wi-Fi プロファイルはありません。")
		return 0
	}

	merged, changed := mergeProfiles(existingEntries, localEntries)
	if !changed {
		fmt.Println("nm-agenix-sync: 変更なし（secrets/nm-connections.age は最新です）。")
		return 0
	}

	if *dryRun {
		fmt.Printf("nm-agenix-sync: 更新予定 (合計 %d 件のプロファイル / %s)\n", len(merged), ageFile)
		return 0
	}

	bundleText := renderBundle(merged)
	if err := writeEncryptedBundle(bundleText, ageFile, pubkeys); err != nil {
		fmt.Fprintf(os.Stderr, "エラー: %v\n", err)
		return 1
	}
	fmt.Printf("nm-agenix-sync: 更新完了 (%d 件のプロファイルを %s へ暗号化保存しました)。\n", len(merged), ageFile)
	return 0
}

// --- import-wifi subcommand (replaces inline Python in scripts/secrets-tool.sh) ---

func cmdImportWifi(argv []string) int {
	fs := flag.NewFlagSet("import-wifi", flag.ContinueOnError)
	outPath := fs.String("out", "", "Output bundle path (required)")
	nmDir := fs.String("nm-dir", "/etc/NetworkManager/system-connections", "Local NM connections dir")
	if err := fs.Parse(argv); err != nil {
		return 2
	}
	if *outPath == "" {
		fmt.Fprintln(os.Stderr, "import-wifi: --out is required")
		return 2
	}

	info, err := os.Stat(*nmDir)
	if err != nil || !info.IsDir() {
		fmt.Fprintf(os.Stderr, "エラー: %s がありません。\n", *nmDir)
		return 1
	}

	matches, _ := filepath.Glob(filepath.Join(*nmDir, "*.nmconnection"))
	sort.Strings(matches)
	var entries []profileEntry
	for _, p := range matches {
		b, err := os.ReadFile(p)
		if err != nil {
			continue
		}
		meta := parseNMMetadata(filepath.Base(p), string(b))
		if meta.ctype == "" {
			meta.ctype = "?"
		}
		if meta.cid == "" {
			meta.cid = strings.TrimSuffix(filepath.Base(p), ".nmconnection")
		}
		if meta.keyMgmt == "" {
			meta.keyMgmt = "open/none"
		}
		entries = append(entries, meta)
	}

	if len(entries) == 0 {
		fmt.Fprintln(os.Stderr, "保存済み .nmconnection が見つかりませんでした。")
		return 1
	}

	fmt.Println("暗号化対象のネットワークプロファイルを選択してください（秘密値は表示しません）:")
	for i, e := range entries {
		extra := e.keyMgmt
		if e.ssid != "" {
			extra = fmt.Sprintf("ssid=%s, %s", e.ssid, e.keyMgmt)
		}
		fmt.Printf("  %2d) %s [%s; %s] (%s)\n", i+1, e.cid, e.ctype, extra, e.name)
	}
	fmt.Println("入力例: all / wifi / 1,3,5 / q(中止)")
	fmt.Print("選択 [wifi]: ")

	tty, err := os.Open("/dev/tty")
	if err != nil {
		fmt.Fprintf(os.Stderr, "エラー: 端末から選択を読めません: %v\n", err)
		return 1
	}
	defer tty.Close()
	choiceRaw, readErr := bufio.NewReader(tty).ReadString('\n')
	if choiceRaw == "" && readErr != nil {
		fmt.Fprintln(os.Stderr, "エラー: 選択入力が空です（非対話実行では番号を渡せません）。")
		return 1
	}
	choice := strings.TrimSpace(choiceRaw)
	if choice == "" {
		choice = "wifi"
	}
	switch strings.ToLower(choice) {
	case "q", "quit":
		return 2
	}

	var selected []profileEntry
	switch strings.ToLower(choice) {
	case "all":
		selected = entries
	case "wifi":
		for _, e := range entries {
			if isWifiType(e.ctype) {
				selected = append(selected, e)
			}
		}
	default:
		seen := make(map[int]bool)
		var idxs []int
		for _, part := range strings.Split(choice, ",") {
			part = strings.TrimSpace(part)
			i, err := strconv.Atoi(part)
			if err != nil || part == "" {
				fmt.Fprintf(os.Stderr, "エラー: 不正な番号です: %s\n", part)
				return 1
			}
			if i < 1 || i > len(entries) {
				fmt.Fprintf(os.Stderr, "エラー: 範囲外の番号です: %d\n", i)
				return 1
			}
			if !seen[i] {
				seen[i] = true
				idxs = append(idxs, i)
			}
		}
		sort.Ints(idxs)
		for _, i := range idxs {
			selected = append(selected, entries[i-1])
		}
	}

	if len(selected) == 0 {
		fmt.Fprintln(os.Stderr, "選択されたプロファイルが 0 件でした。")
		return 1
	}

	parts := make([]string, len(selected))
	for i, e := range selected {
		body := strings.TrimSpace(cleanKeyfile(e.rawBody, []string{"interface-name=", "mac-address="}))
		parts[i] = fmt.Sprintf("# === %s ===\n%s\n", e.name, body)
	}
	if err := os.WriteFile(*outPath, []byte(strings.Join(parts, "\n")), 0o600); err != nil {
		fmt.Fprintf(os.Stderr, "エラー: 出力書き込み失敗: %v\n", err)
		return 1
	}
	_ = os.Chmod(*outPath, 0o600)
	fmt.Printf("%d 件のプロファイルをバンドルしました（interface-name/mac-address 除去済み）。\n", len(selected))
	return 0
}

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: nm-agenix {deploy|sync|import-wifi} [flags...]")
		os.Exit(2)
	}
	switch os.Args[1] {
	case "deploy":
		os.Exit(cmdDeploy(os.Args[2:]))
	case "sync":
		os.Exit(cmdSync(os.Args[2:]))
	case "import-wifi":
		os.Exit(cmdImportWifi(os.Args[2:]))
	default:
		fmt.Fprintf(os.Stderr, "nm-agenix: unknown subcommand %q\n", os.Args[1])
		os.Exit(2)
	}
}
