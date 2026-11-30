package main

import (
	"encoding/json"
	"errors"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"syscall"
)

type serverRuntime struct {
	PID           int
	Origin        string
	HTTP          string
	Port          int
	StartedAt     string
	ServerVersion string
	Path          string
}

func isAlive(pid int) bool {
	if pid <= 0 {
		return false
	}
	err := syscall.Kill(pid, 0)
	if err == nil {
		return true
	}
	return errors.Is(err, syscall.EPERM)
}

func candidateRuntimePaths(env map[string]string, home string) []string {
	var roots []string
	if fromEnv := strings.TrimSpace(env["T3CODE_HOME"]); fromEnv != "" {
		roots = append(roots, fromEnv)
	}
	fallback := filepath.Join(home, ".t3")
	if !slices.Contains(roots, fallback) {
		roots = append(roots, fallback)
	}
	var paths []string
	for _, root := range roots {
		paths = append(paths,
			filepath.Join(root, "userdata", "server-runtime.json"),
			filepath.Join(root, "dev", "server-runtime.json"),
		)
	}
	return paths
}

// loopbackOrigin keeps bearer tokens on loopback and rewrites wildcard binds to 127.0.0.1.
func loopbackOrigin(origin string) string {
	u, err := url.Parse(origin)
	if err != nil {
		return ""
	}
	if u.Scheme != "http" && u.Scheme != "https" {
		return ""
	}
	hostname := u.Hostname()
	if hostname == "0.0.0.0" || hostname == "::" {
		port := u.Port()
		if port != "" {
			u.Host = "127.0.0.1:" + port
		} else {
			u.Host = "127.0.0.1"
		}
		hostname = "127.0.0.1"
	}
	if hostname != "127.0.0.1" && hostname != "localhost" && hostname != "::1" {
		return ""
	}
	u.Path = ""
	u.RawPath = ""
	u.RawQuery = ""
	u.Fragment = ""
	return strings.TrimSuffix(u.String(), "/")
}

func websocketURL(httpOrigin, ticket string) string {
	u, err := url.Parse(httpOrigin)
	if err != nil {
		return ""
	}
	if u.Scheme == "https" {
		u.Scheme = "wss"
	} else {
		u.Scheme = "ws"
	}
	u.Path = "/ws"
	q := url.Values{}
	q.Set("wsTicket", ticket)
	q.Set("orchestrationProtocol", orchestrationProtocol)
	u.RawQuery = q.Encode()
	return u.String()
}

func readRuntimeFile(path string) *serverRuntime {
	b, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	var raw struct {
		Version       int    `json:"version"`
		PID           int    `json:"pid"`
		Origin        string `json:"origin"`
		Port          int    `json:"port"`
		StartedAt     string `json:"startedAt"`
		ServerVersion string `json:"serverVersion"`
	}
	if err := json.Unmarshal(b, &raw); err != nil {
		return nil
	}
	if raw.Version != 1 || raw.Origin == "" || raw.PID <= 0 {
		return nil
	}
	if !isAlive(raw.PID) {
		return nil
	}
	httpOrigin := loopbackOrigin(raw.Origin)
	if httpOrigin == "" {
		return nil
	}
	return &serverRuntime{
		PID:           raw.PID,
		Origin:        raw.Origin,
		HTTP:          httpOrigin,
		Port:          raw.Port,
		StartedAt:     raw.StartedAt,
		ServerVersion: raw.ServerVersion,
		Path:          path,
	}
}

func currentEnvMap() map[string]string {
	m := make(map[string]string)
	for _, kv := range os.Environ() {
		if k, v, ok := strings.Cut(kv, "="); ok {
			m[k] = v
		}
	}
	return m
}

func discoverServer(env map[string]string, home string) *serverRuntime {
	if env == nil {
		env = currentEnvMap()
	}
	if home == "" {
		home, _ = os.UserHomeDir()
	}
	var found []*serverRuntime
	for _, p := range candidateRuntimePaths(env, home) {
		if st := readRuntimeFile(p); st != nil {
			found = append(found, st)
		}
	}
	if len(found) == 0 {
		return nil
	}
	sort.Slice(found, func(i, j int) bool {
		return found[i].StartedAt > found[j].StartedAt
	})
	return found[0]
}

func readEnvironmentID(runtime *serverRuntime) string {
	if runtime == nil || runtime.Path == "" {
		return ""
	}
	b, err := os.ReadFile(filepath.Join(filepath.Dir(runtime.Path), "environment-id"))
	if err != nil {
		return ""
	}
	text := strings.TrimSpace(string(b))
	if text == "" || len(text) > 200 || strings.ContainsAny(text, " \t\r\n/") {
		return ""
	}
	return text
}
