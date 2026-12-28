package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const (
	modelFilename    = "Qwen3.5-4B-Q4_K_M.gguf"
	modelURL         = "https://huggingface.co/unsloth/Qwen3.5-4B-GGUF/resolve/main/" + modelFilename
	modelSize        = int64(2740937888)
	modelSHA256      = "00fe7986ff5f6b463e62455821146049db6f9313603938a70800d1fb69ef11a4"
	puliModelID      = "loyal-puli-1.5-30b"
	puliModelDirName = "Loyal-Puli-1.5-30B"
	acpVersion       = "1.0.0"
)

var (
	defaultPort        = envInt("LOCAL_LLM_PORT", 18922)
	defaultPhonePort   = envInt("LOCAL_LLM_PHONE_PORT", 18923)
	defaultBackend     = envStr("LOCAL_LLM_BACKEND", "auto")
	defaultIdleSeconds = envInt("LOCAL_LLM_IDLE_SECONDS", 600)
	defaultCtxSize     = envInt("LOCAL_LLM_CTX_SIZE", 8192)
	defaultModelAlias  = envStr("LOCAL_LLM_ALIAS", "qwen3.5:4b")
	defaultModel       = envStr("LOCAL_LLM_MODEL", defaultModelAlias)
	defaultReasoning   = envStr("LOCAL_LLM_REASONING", "off")
)

func normalizeModel(raw string) string {
	s := strings.ToLower(strings.TrimSpace(raw))
	switch s {
	case "puli", "loyal-puli-1.5-30b", "loyal-puli-1.5-30b-thinking", "loyalai/loyal-puli-1.5-30b", "loyal-puli-30b", "loyal-puli-30b-thinking", "loyalai/loyal-puli-30b":
		return puliModelID
	default:
		return defaultModelAlias
	}
}

func isPuliModel(model string) bool {
	return normalizeModel(model) == puliModelID
}

func puliModelDir(cacheDir string) string {
	if custom := strings.TrimSpace(os.Getenv("PULI_MODEL_DIR")); custom != "" {
		return expandUser(custom)
	}
	return filepath.Join(cacheDir, puliModelDirName)
}

func isPuliModelReady(cacheDir string) bool {
	dir := puliModelDir(cacheDir)
	for _, f := range []string{"config.json", "embedding.st", "head.st", "scales.st", "layer-51.st", "tokenizer.json"} {
		st, err := os.Stat(filepath.Join(dir, f))
		if err != nil || st.IsDir() {
			return false
		}
	}
	return true
}

func downloadPuliIfMissing(cacheDir string, quiet bool) (string, error) {
	dir := puliModelDir(cacheDir)
	if isPuliModelReady(cacheDir) {
		return dir, nil
	}
	puliBin, err := findBinary("LOCAL_LLM_PULI_BIN", "puli-local")
	if err != nil {
		return "", err
	}
	cmd := exec.Command(puliBin, "--model-dir", dir, "download")
	if !quiet {
		cmd.Stdout = os.Stderr
		cmd.Stderr = os.Stderr
	}
	if err := cmd.Run(); err != nil {
		return "", fmt.Errorf("puli-local download failed: %w", err)
	}
	return dir, nil
}

func envInt(key string, fallback int) int {
	v := strings.TrimSpace(os.Getenv(key))
	if v == "" {
		return fallback
	}
	n, err := strconv.Atoi(v)
	if err != nil {
		return fallback
	}
	return n
}

func envStr(key, fallback string) string {
	if v, ok := os.LookupEnv(key); ok {
		return v
	}
	return fallback
}

func getCacheDir() (string, error) {
	base := os.Getenv("LOCAL_LLM_CACHE_DIR")
	if base == "" {
		home, err := os.UserHomeDir()
		if err != nil {
			return "", err
		}
		base = filepath.Join(home, ".cache", "local-llm")
	}
	if err := os.MkdirAll(base, 0o755); err != nil {
		return "", err
	}
	return base, nil
}

func expandUser(p string) string {
	if p == "~" || strings.HasPrefix(p, "~/") {
		if home, err := os.UserHomeDir(); err == nil {
			if p == "~" {
				return home
			}
			return filepath.Join(home, p[2:])
		}
	}
	return p
}

func getCustomModelPath() string {
	p := strings.TrimSpace(os.Getenv("LOCAL_LLM_MODEL_PATH"))
	if p == "" {
		return ""
	}
	return expandUser(p)
}

func detectPhysicalCores() int {
	if s := strings.TrimSpace(os.Getenv("LOCAL_LLM_THREADS")); s != "" {
		if n, err := strconv.Atoi(s); err == nil && n > 0 {
			return n
		}
	}
	matches, err := filepath.Glob("/sys/devices/system/cpu/cpu[0-9]*/topology")
	if err == nil && len(matches) > 0 {
		pairs := make(map[string]struct{})
		for _, topo := range matches {
			coreBytes, err1 := os.ReadFile(filepath.Join(topo, "core_id"))
			pkgBytes, err2 := os.ReadFile(filepath.Join(topo, "physical_package_id"))
			if err1 == nil && err2 == nil {
				key := strings.TrimSpace(string(pkgBytes)) + ":" + strings.TrimSpace(string(coreBytes))
				pairs[key] = struct{}{}
			}
		}
		if len(pairs) > 0 {
			n := len(pairs)
			if n < 2 {
				n = 2
			}
			if n > 8 {
				n = 8
			}
			return n
		}
	}
	n := runtime.NumCPU() / 2
	if n < 2 {
		n = 2
	}
	if n > 4 {
		n = 4
	}
	return n
}

func findBinary(envKey, cmdName string) (string, error) {
	if envBin := strings.TrimSpace(os.Getenv(envKey)); envBin != "" {
		if info, err := os.Stat(envBin); err == nil && !info.IsDir() && info.Mode()&0o111 != 0 {
			return envBin, nil
		}
	}
	found, err := exec.LookPath(cmdName)
	if err == nil {
		return found, nil
	}
	return "", fmt.Errorf("%s binary not found on PATH (set %s)", cmdName, envKey)
}

func atomicWriteFile(path string, data []byte, perm os.FileMode) error {
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, data, perm); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

func touchLastUsed(cacheDir string) {
	path := filepath.Join(cacheDir, "server.last_used")
	nowSec := float64(time.Now().UnixNano()) / 1e9
	_ = atomicWriteFile(path, []byte(fmt.Sprintf("%.3f\n", nowSec)), 0o644)
}

func readLastUsed(cacheDir string) float64 {
	b, err := os.ReadFile(filepath.Join(cacheDir, "server.last_used"))
	if err != nil {
		return 0
	}
	v, err := strconv.ParseFloat(strings.TrimSpace(string(b)), 64)
	if err != nil {
		return 0
	}
	return v
}

func serverURL(port int, endpoint string) string {
	return fmt.Sprintf("http://127.0.0.1:%d%s", port, endpoint)
}

func isServerHealthy(port int, timeout time.Duration) bool {
	if timeout <= 0 {
		timeout = 600 * time.Millisecond
	}
	client := &http.Client{Timeout: timeout}
	resp, err := client.Get(serverURL(port, "/health"))
	if err != nil {
		return false
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return false
	}
	var data struct {
		Status string `json:"status"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&data); err != nil {
		return false
	}
	return data.Status == "ok"
}

func anySlotProcessing(port int) bool {
	client := &http.Client{Timeout: 800 * time.Millisecond}
	resp, err := client.Get(serverURL(port, "/slots"))
	if err != nil {
		return false
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return false
	}
	var slots []map[string]any
	if err := json.NewDecoder(resp.Body).Decode(&slots); err != nil {
		return false
	}
	for _, s := range slots {
		if v, ok := s["is_processing"].(bool); ok && v {
			return true
		}
	}
	return false
}

func isDefaultModelReady(cacheDir string) bool {
	modelPath := filepath.Join(cacheDir, modelFilename)
	if _, err := os.Stat(modelPath + ".aria2"); err == nil {
		return false
	}
	info, err := os.Stat(modelPath)
	return err == nil && !info.IsDir() && info.Size() == modelSize
}

func httpClientWithEnvCA(timeout time.Duration) *http.Client {
	tr := http.DefaultTransport.(*http.Transport).Clone()
	if caFile := strings.TrimSpace(os.Getenv("SSL_CERT_FILE")); caFile != "" {
		if pemBytes, err := os.ReadFile(caFile); err == nil {
			pool := x509.NewCertPool()
			if pool.AppendCertsFromPEM(pemBytes) {
				tr.TLSClientConfig = &tls.Config{RootCAs: pool}
			}
		}
	}
	return &http.Client{
		Transport: tr,
		Timeout:   timeout,
	}
}

func downloadModelIfMissing(cacheDir string, quiet bool) (string, error) {
	if custom := getCustomModelPath(); custom != "" {
		info, err := os.Stat(custom)
		if err != nil || info.IsDir() {
			return "", fmt.Errorf("LOCAL_LLM_MODEL_PATH not found: %s", custom)
		}
		return custom, nil
	}

	modelPath := filepath.Join(cacheDir, modelFilename)
	if isDefaultModelReady(cacheDir) {
		return modelPath, nil
	}

	lockFile, err := os.OpenFile(filepath.Join(cacheDir, "download.lock"), os.O_CREATE|os.O_RDWR, 0o644)
	if err != nil {
		return "", err
	}
	defer lockFile.Close()
	if err := syscall.Flock(int(lockFile.Fd()), syscall.LOCK_EX); err != nil {
		return "", err
	}
	defer syscall.Flock(int(lockFile.Fd()), syscall.LOCK_UN)

	if isDefaultModelReady(cacheDir) {
		return modelPath, nil
	}

	partPath := modelPath + ".part"
	if !quiet {
		fmt.Fprintf(os.Stderr, "Downloading %s (~2.55 GiB) to %s ...\n", modelFilename, modelPath)
	}

	req, err := http.NewRequest(http.MethodGet, modelURL, nil)
	if err != nil {
		return "", err
	}
	req.Header.Set("User-Agent", "nixos-local-llm/1.0")

	// No overall client timeout for large download; rely on transport dial/header timeouts.
	client := httpClientWithEnvCA(0)
	resp, err := client.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return "", fmt.Errorf("download failed: HTTP %s", resp.Status)
	}

	out, err := os.Create(partPath)
	if err != nil {
		return "", err
	}
	cleanup := func() {
		_ = out.Close()
		_ = os.Remove(partPath)
	}

	total := resp.ContentLength
	if total <= 0 {
		total = modelSize
	}
	h := sha256.New()
	buf := make([]byte, 1024*1024)
	var downloaded int64
	lastReport := time.Time{}

	for {
		n, rerr := resp.Body.Read(buf)
		if n > 0 {
			if _, werr := out.Write(buf[:n]); werr != nil {
				cleanup()
				return "", werr
			}
			_, _ = h.Write(buf[:n])
			downloaded += int64(n)
			now := time.Now()
			if !quiet && (lastReport.IsZero() || now.Sub(lastReport) >= 1500*time.Millisecond || downloaded >= total) {
				pct := 0.0
				if total > 0 {
					pct = float64(downloaded) * 100.0 / float64(total)
				}
				fmt.Fprintf(os.Stderr, "\r  %.1f / %.1f MiB (%.1f%%)", float64(downloaded)/(1024*1024), float64(total)/(1024*1024), pct)
				lastReport = now
			}
		}
		if errors.Is(rerr, io.EOF) {
			break
		}
		if rerr != nil {
			cleanup()
			return "", rerr
		}
	}
	if !quiet {
		fmt.Fprintln(os.Stderr)
	}
	if err := out.Close(); err != nil {
		_ = os.Remove(partPath)
		return "", err
	}
	digest := hex.EncodeToString(h.Sum(nil))
	if digest != modelSHA256 {
		_ = os.Remove(partPath)
		return "", fmt.Errorf("SHA-256 mismatch for %s: expected %s, got %s", modelFilename, modelSHA256, digest)
	}
	if err := os.Rename(partPath, modelPath); err != nil {
		_ = os.Remove(partPath)
		return "", err
	}
	return modelPath, nil
}

type pidInfo struct {
	SupervisorPID int     `json:"supervisor_pid"`
	LlamaPID      int     `json:"llama_pid"`
	Port          int     `json:"port"`
	CtxSize       int     `json:"ctx_size"`
	Reasoning     string  `json:"reasoning"`
	Model         string  `json:"model"`
	ModelAlias    string  `json:"model_alias,omitempty"`
	StartedAt     float64 `json:"started_at"`
}

func writePidFile(cacheDir string, info pidInfo) error {
	b, err := json.Marshal(info)
	if err != nil {
		return err
	}
	b = append(b, '\n')
	return atomicWriteFile(filepath.Join(cacheDir, "server.pid.json"), b, 0o644)
}

func readPidFile(cacheDir string) *pidInfo {
	b, err := os.ReadFile(filepath.Join(cacheDir, "server.pid.json"))
	if err != nil {
		return nil
	}
	var info pidInfo
	if err := json.Unmarshal(b, &info); err != nil {
		return nil
	}
	return &info
}

func clearPidFile(cacheDir string) {
	_ = os.Remove(filepath.Join(cacheDir, "server.pid.json"))
}

func pidAlive(pid int) bool {
	if pid <= 0 {
		return false
	}
	err := syscall.Kill(pid, 0)
	return err == nil || errors.Is(err, syscall.EPERM)
}

func readRssMiB(pid int) (float64, bool) {
	if pid <= 0 {
		return 0, false
	}
	b, err := os.ReadFile(fmt.Sprintf("/proc/%d/statm", pid))
	if err != nil {
		return 0, false
	}
	fields := strings.Fields(string(b))
	if len(fields) < 2 {
		return 0, false
	}
	pages, err := strconv.ParseInt(fields[1], 10, 64)
	if err != nil {
		return 0, false
	}
	return float64(pages*int64(os.Getpagesize())) / (1024 * 1024), true
}

func runDaemon(cfg serverConfig, reasoning string) int {
	cacheDir, err := getCacheDir()
	if err != nil {
		fmt.Fprintf(os.Stderr, "cache dir error: %v\n", err)
		return 1
	}
	modelAlias := normalizeModel(cfg.model)
	logPath := filepath.Join(cacheDir, "llama-server.log")
	touchLastUsed(cacheDir)

	var modelPath string
	var cmd *exec.Cmd
	if isPuliModel(modelAlias) {
		modelPath, err = downloadPuliIfMissing(cacheDir, true)
		if err != nil {
			fmt.Fprintf(os.Stderr, "puli model error: %v\n", err)
			return 1
		}
		puliBin, err := findBinary("LOCAL_LLM_PULI_BIN", "puli-local")
		if err != nil {
			fmt.Fprintf(os.Stderr, "%v\n", err)
			return 1
		}
		ctxSize := cfg.ctxSize
		if ctxSize <= 0 || ctxSize > 4096 {
			ctxSize = 4096
		}
		strength := "low"
		if reasoning == "on" {
			strength = "medium"
		}
		cmd = exec.Command(
			puliBin,
			"--model-dir", modelPath,
			"--ctx-size", strconv.Itoa(ctxSize),
			"serve",
			"--port", strconv.Itoa(cfg.port),
			"--strength", strength,
		)
	} else {
		modelPath, err = downloadModelIfMissing(cacheDir, true)
		if err != nil {
			fmt.Fprintf(os.Stderr, "model error: %v\n", err)
			return 1
		}
		llamaBin, err := findBinary("LOCAL_LLM_LLAMA_SERVER", "llama-server")
		if err != nil {
			fmt.Fprintf(os.Stderr, "%v\n", err)
			return 1
		}
		threads := cfg.threads
		if threads <= 0 {
			threads = detectPhysicalCores()
		}
		cmd = exec.Command(
			llamaBin,
			"-m", modelPath,
			"-c", strconv.Itoa(cfg.ctxSize),
			"-np", "1",
			"-t", strconv.Itoa(threads),
			"-fa", "auto",
			"-ctk", "q8_0",
			"-ctv", "q8_0",
			"--host", "127.0.0.1",
			"--port", strconv.Itoa(cfg.port),
			"--alias", defaultModelAlias,
			"--jinja",
			"--reasoning", reasoning,
		)
	}

	llamaLog, err := os.Create(logPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "open log failed: %v\n", err)
		return 1
	}
	cmd.Stdin = nil
	cmd.Stdout = llamaLog
	cmd.Stderr = llamaLog

	if err := cmd.Start(); err != nil {
		_ = llamaLog.Close()
		fmt.Fprintf(os.Stderr, "failed to start local server (%s): %v\n", modelAlias, err)
		return 1
	}
	_ = llamaLog.Close()

	_ = writePidFile(cacheDir, pidInfo{
		SupervisorPID: os.Getpid(),
		LlamaPID:      cmd.Process.Pid,
		Port:          cfg.port,
		CtxSize:       cfg.ctxSize,
		Reasoning:     reasoning,
		Model:         modelPath,
		ModelAlias:    modelAlias,
		StartedAt:     float64(time.Now().UnixNano()) / 1e9,
	})

	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGTERM, syscall.SIGINT)

	waitCh := make(chan error, 1)
	go func() {
		waitCh <- cmd.Wait()
	}()

	defer clearPidFile(cacheDir)

	terminateChild := func() {
		_ = cmd.Process.Signal(syscall.SIGTERM)
		select {
		case <-waitCh:
		case <-time.After(5 * time.Second):
			_ = cmd.Process.Kill()
			select {
			case <-waitCh:
			case <-time.After(2 * time.Second):
			}
		}
	}

	ticker := time.NewTicker(2 * time.Second)
	defer ticker.Stop()

	for {
		select {
		case err := <-waitCh:
			if err == nil {
				return 0
			}
			var exitErr *exec.ExitError
			if errors.As(err, &exitErr) {
				return exitErr.ExitCode()
			}
			return 1
		case <-sigCh:
			terminateChild()
			return 0
		case <-ticker.C:
			if cfg.idleTimeout > 0 {
				lastUsed := readLastUsed(cacheDir)
				nowSec := float64(time.Now().UnixNano()) / 1e9
				if lastUsed > 0 && (nowSec-lastUsed) >= float64(cfg.idleTimeout) {
					if !anySlotProcessing(cfg.port) {
						terminateChild()
						return 0
					}
				}
			}
		}
	}
}

func readLogTail(path string, n int) string {
	b, err := os.ReadFile(path)
	if err != nil {
		return ""
	}
	lines := strings.Split(strings.TrimRight(string(b), "\n"), "\n")
	if len(lines) > n {
		lines = lines[len(lines)-n:]
	}
	return strings.Join(lines, "\n")
}

func resolveActiveBackend(cfg serverConfig) (int, string) {
	backend := cfg.backend
	if backend == "" {
		backend = defaultBackend
	}
	phonePort := cfg.phonePort
	if phonePort <= 0 {
		phonePort = defaultPhonePort
	}
	switch backend {
	case "phone":
		return phonePort, "phone"
	case "local":
		return cfg.port, "local"
	default:
		if isPuliModel(cfg.model) {
			return cfg.port, "local"
		}
		if !cfg.portExplicit && phonePort > 0 && isServerHealthy(phonePort, 300*time.Millisecond) {
			return phonePort, "phone"
		}
		return cfg.port, "local"
	}
}

func ensureActiveServer(cfg serverConfig) (int, string, error) {
	port, backend := resolveActiveBackend(cfg)
	if backend == "phone" {
		if !isServerHealthy(port, 600*time.Millisecond) {
			return port, backend, fmt.Errorf("phone LLM server is not healthy on 127.0.0.1:%d (run: phone llm start)", port)
		}
		return port, backend, nil
	}
	if err := ensureServer(cfg); err != nil {
		return cfg.port, "local", err
	}
	return cfg.port, "local", nil
}

func ensureServer(cfg serverConfig) error {
	cacheDir, err := getCacheDir()
	if err != nil {
		return err
	}
	desiredModel := normalizeModel(cfg.model)
	if isServerHealthy(cfg.port, 600*time.Millisecond) {
		info := readPidFile(cacheDir)
		runningModel := defaultModelAlias
		if info != nil && info.ModelAlias != "" {
			runningModel = normalizeModel(info.ModelAlias)
		}
		needRestart := false
		if info != nil && runningModel != desiredModel {
			if !cfg.quiet {
				fmt.Fprintf(os.Stderr, "Restarting local-llm server to switch model (%s -> %s) ...\n", runningModel, desiredModel)
			}
			needRestart = true
		} else if cfg.reasoning != "" && info != nil && info.Reasoning != cfg.reasoning {
			if !cfg.quiet {
				fmt.Fprintf(os.Stderr, "Restarting local-llm server to switch reasoning mode (%s -> %s) ...\n", info.Reasoning, cfg.reasoning)
			}
			needRestart = true
		}
		if needRestart {
			stopServer(cfg.port, true)
		} else {
			touchLastUsed(cacheDir)
			return nil
		}
	}

	desiredReasoning := cfg.reasoning
	if desiredReasoning == "" {
		desiredReasoning = defaultReasoning
	}
	if isPuliModel(desiredModel) {
		if _, err := downloadPuliIfMissing(cacheDir, cfg.quiet); err != nil {
			return err
		}
	} else {
		if _, err := downloadModelIfMissing(cacheDir, cfg.quiet); err != nil {
			return err
		}
	}

	lockFile, err := os.OpenFile(filepath.Join(cacheDir, "server.lock"), os.O_CREATE|os.O_RDWR, 0o644)
	if err != nil {
		return err
	}
	defer lockFile.Close()
	if err := syscall.Flock(int(lockFile.Fd()), syscall.LOCK_EX); err != nil {
		return err
	}
	defer syscall.Flock(int(lockFile.Fd()), syscall.LOCK_UN)

	if isServerHealthy(cfg.port, 600*time.Millisecond) {
		touchLastUsed(cacheDir)
		return nil
	}

	if old := readPidFile(cacheDir); old != nil && !pidAlive(old.LlamaPID) {
		clearPidFile(cacheDir)
	}

	daemonLogPath := filepath.Join(cacheDir, "daemon.log")
	touchLastUsed(cacheDir)

	selfExe, err := os.Executable()
	if err != nil {
		return err
	}
	args := []string{
		"daemon",
		"--model", desiredModel,
		"--port", strconv.Itoa(cfg.port),
		"--idle-timeout", strconv.Itoa(cfg.idleTimeout),
		"--ctx-size", strconv.Itoa(cfg.ctxSize),
		"--reasoning", desiredReasoning,
	}
	if cfg.threads > 0 {
		args = append(args, "--threads", strconv.Itoa(cfg.threads))
	}

	if !cfg.quiet {
		backendLabel := "llama-server"
		if isPuliModel(desiredModel) {
			backendLabel = "puli-vulkan (iGPU)"
		}
		fmt.Fprintf(os.Stderr, "Starting %s (%s, ctx=%d, reasoning=%s) ...\n", backendLabel, desiredModel, cfg.ctxSize, desiredReasoning)
	}

	logFh, err := os.Create(daemonLogPath)
	if err != nil {
		return err
	}
	cmd := exec.Command(selfExe, args...)
	cmd.Stdin = nil
	cmd.Stdout = logFh
	cmd.Stderr = logFh
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := cmd.Start(); err != nil {
		_ = logFh.Close()
		return err
	}
	_ = logFh.Close()

	doneCh := make(chan error, 1)
	go func() {
		doneCh <- cmd.Wait()
	}()

	waitDur := 90 * time.Second
	if isPuliModel(desiredModel) {
		waitDur = 180 * time.Second
	}
	deadline := time.Now().Add(waitDur)
	for time.Now().Before(deadline) {
		if isServerHealthy(cfg.port, 600*time.Millisecond) {
			touchLastUsed(cacheDir)
			return nil
		}
		select {
		case werr := <-doneCh:
			code := 0
			var exitErr *exec.ExitError
			if errors.As(werr, &exitErr) {
				code = exitErr.ExitCode()
			} else if werr != nil {
				code = 1
			}
			tail := readLogTail(filepath.Join(cacheDir, "llama-server.log"), 20)
			if strings.TrimSpace(tail) == "" {
				tail = readLogTail(daemonLogPath, 20)
			}
			return fmt.Errorf("llama-server exited prematurely (code %d):\n%s", code, tail)
		case <-time.After(250 * time.Millisecond):
		}
	}
	return fmt.Errorf("Timed out waiting for llama-server on 127.0.0.1:%d", cfg.port)
}

func stopServer(port int, quiet bool) int {
	cacheDir, err := getCacheDir()
	if err != nil {
		fmt.Fprintf(os.Stderr, "%v\n", err)
		return 1
	}
	info := readPidFile(cacheDir)
	if info == nil {
		if !isServerHealthy(port, 600*time.Millisecond) {
			if !quiet {
				fmt.Println("local-llm server is not running.")
			}
			return 0
		}
		fmt.Fprintf(os.Stderr, "Warning: server responds on port %d without server.pid.json\n", port)
		return 1
	}

	if pidAlive(info.SupervisorPID) {
		_ = syscall.Kill(info.SupervisorPID, syscall.SIGTERM)
	} else if pidAlive(info.LlamaPID) {
		_ = syscall.Kill(info.LlamaPID, syscall.SIGTERM)
	}

	deadline := time.Now().Add(8 * time.Second)
	for time.Now().Before(deadline) {
		if !pidAlive(info.SupervisorPID) && !pidAlive(info.LlamaPID) {
			clearPidFile(cacheDir)
			if !quiet {
				fmt.Println("Stopped local-llm server (RAM freed).")
			}
			return 0
		}
		time.Sleep(150 * time.Millisecond)
	}

	for _, pid := range []int{info.LlamaPID, info.SupervisorPID} {
		if pidAlive(pid) {
			_ = syscall.Kill(pid, syscall.SIGKILL)
		}
	}
	clearPidFile(cacheDir)
	if !quiet {
		fmt.Println("Killed local-llm server.")
	}
	return 0
}

func statusServer(cfg serverConfig) int {
	idleTimeout := cfg.idleTimeout
	cacheDir, err := getCacheDir()
	if err != nil {
		fmt.Fprintf(os.Stderr, "%v\n", err)
		return 1
	}
	custom := getCustomModelPath()
	modelPath := custom
	ready := false
	if custom != "" {
		if st, err := os.Stat(custom); err == nil && !st.IsDir() {
			ready = true
		}
	} else {
		modelPath = filepath.Join(cacheDir, modelFilename)
		ready = isDefaultModelReady(cacheDir)
	}
	info := readPidFile(cacheDir)
	activePort, activeBackend := resolveActiveBackend(cfg)
	healthy := isServerHealthy(activePort, 600*time.Millisecond)
	phonePort := cfg.phonePort
	if phonePort <= 0 {
		phonePort = defaultPhonePort
	}
	phoneHealthy := phonePort > 0 && isServerHealthy(phonePort, 300*time.Millisecond)

	stateLabel := "not downloaded"
	if ready {
		stateLabel = "ready"
	} else if custom == "" {
		if _, err := os.Stat(filepath.Join(cacheDir, modelFilename+".aria2")); err == nil {
			stateLabel = "downloading (aria2)"
		}
	}

	healthyPy := "False"
	if healthy {
		healthyPy = "True"
	}
	phoneState := "offline"
	if phoneHealthy {
		phoneState = "healthy"
	}
	selectedModel := normalizeModel(cfg.model)
	puliState := "not downloaded"
	if isPuliModelReady(cacheDir) {
		puliState = "ready"
	}
	fmt.Printf("backend: %s (127.0.0.1:%d)\n", activeBackend, activePort)
	fmt.Printf("phone:   %s (127.0.0.1:%d)\n", phoneState, phonePort)
	fmt.Printf("model:   %s (%s)\n", modelPath, stateLabel)
	fmt.Printf("puli:    %s (%s)\n", puliModelDir(cacheDir), puliState)
	fmt.Printf("alias:   %s\n", selectedModel)
	fmt.Printf("webui:   http://127.0.0.1:%d/\n", activePort)
	fmt.Printf("api:     http://127.0.0.1:%d/v1\n", activePort)
	fmt.Printf("healthy: %s\n", healthyPy)
	if info != nil {
		rssStr := "n/a"
		if rss, ok := readRssMiB(info.LlamaPID); ok && rss > 0 {
			rssStr = fmt.Sprintf("%.1f MiB", rss)
		}
		lastUsed := readLastUsed(cacheDir)
		idleFor := 0.0
		if lastUsed > 0 {
			nowSec := float64(time.Now().UnixNano()) / 1e9
			if diff := nowSec - lastUsed; diff > 0 {
				idleFor = diff
			}
		}
		supAlive := "False"
		if pidAlive(info.SupervisorPID) {
			supAlive = "True"
		}
		llamaAlive := "False"
		if pidAlive(info.LlamaPID) {
			llamaAlive = "True"
		}
		timeoutStr := "disabled"
		if idleTimeout > 0 {
			timeoutStr = fmt.Sprintf("%ds", idleTimeout)
		}
		fmt.Printf("ctx:     %d | reasoning: %s\n", info.CtxSize, info.Reasoning)
		fmt.Printf("sup_pid: %d (alive=%s)\n", info.SupervisorPID, supAlive)
		fmt.Printf("llama:   %d (alive=%s, rss=%s)\n", info.LlamaPID, llamaAlive, rssStr)
		fmt.Printf("idle:    %.0fs / %s\n", idleFor, timeoutStr)
	} else {
		fmt.Println("daemon:  stopped (0 MiB RAM)")
	}
	return 0
}

type chatMessage struct {
	Role       string           `json:"role"`
	Content    string           `json:"content,omitempty"`
	ToolCalls  []openAIToolCall `json:"tool_calls,omitempty"`
	ToolCallID string           `json:"tool_call_id,omitempty"`
}

type openAIToolCall struct {
	ID       string `json:"id"`
	Type     string `json:"type"`
	Function struct {
		Name      string `json:"name"`
		Arguments string `json:"arguments"`
	} `json:"function"`
}

type sseChunk struct {
	Choices []struct {
		Delta struct {
			Content          string `json:"content"`
			ReasoningContent string `json:"reasoning_content"`
			ToolCalls        []struct {
				Index    int    `json:"index"`
				ID       string `json:"id"`
				Type     string `json:"type"`
				Function struct {
					Name      string `json:"name"`
					Arguments string `json:"arguments"`
				} `json:"function"`
			} `json:"tool_calls"`
		} `json:"delta"`
	} `json:"choices"`
}

func streamChatCompletion(ctx context.Context, port int, modelID string, messages []chatMessage, maxTokens int, temperature float64, showReasoning bool) (string, error) {
	cacheDir, err := getCacheDir()
	if err != nil {
		return "", err
	}
	touchLastUsed(cacheDir)

	if modelID == "" {
		modelID = defaultModelAlias
	}
	payload := map[string]any{
		"model":       modelID,
		"messages":    messages,
		"temperature": temperature,
		"max_tokens":  maxTokens,
		"stream":      true,
	}
	body, err := json.Marshal(payload)
	if err != nil {
		return "", err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, serverURL(port, "/v1/chat/completions"), bytes.NewReader(body))
	if err != nil {
		return "", err
	}
	req.Header.Set("Content-Type", "application/json")

	client := &http.Client{Timeout: 300 * time.Second}
	resp, err := client.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		errBody, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		return "", fmt.Errorf("HTTP %s: %s", resp.Status, strings.TrimSpace(string(errBody)))
	}

	var out strings.Builder
	inThinking := false
	scanner := bufio.NewScanner(resp.Body)
	scanner.Buffer(make([]byte, 0, 64*1024), 4*1024*1024)
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if !strings.HasPrefix(line, "data:") {
			continue
		}
		dataStr := strings.TrimSpace(line[5:])
		if dataStr == "[DONE]" {
			break
		}
		var evt sseChunk
		if err := json.Unmarshal([]byte(dataStr), &evt); err != nil || len(evt.Choices) == 0 {
			continue
		}
		delta := evt.Choices[0].Delta
		if delta.ReasoningContent != "" && showReasoning {
			if !inThinking {
				fmt.Fprint(os.Stderr, "[thinking] ")
				inThinking = true
			}
			fmt.Fprint(os.Stderr, delta.ReasoningContent)
		}
		if delta.Content != "" {
			if inThinking {
				fmt.Fprintln(os.Stderr)
				inThinking = false
			}
			fmt.Fprint(os.Stdout, delta.Content)
			out.WriteString(delta.Content)
		}
	}
	if err := scanner.Err(); err != nil && !errors.Is(err, context.Canceled) {
		return out.String(), err
	}
	if inThinking {
		fmt.Fprintln(os.Stderr)
	}
	touchLastUsed(cacheDir)
	result := out.String()
	if result != "" && !strings.HasSuffix(result, "\n") {
		fmt.Fprintln(os.Stdout)
	}
	return result, nil
}
