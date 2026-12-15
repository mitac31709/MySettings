// jsonc-merge deep-merges JSON overlays into writable JSON/JSONC files atomically.
// Usage: jsonc-merge <path> <overlay-json> [<path> <overlay-json> ...]
package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
)

// stripJSONC removes // and /* */ comments and trailing commas outside strings.
func stripJSONC(text string) string {
	var noComments strings.Builder
	noComments.Grow(len(text))

	inStr := false
	for i := 0; i < len(text); {
		c := text[i]
		if inStr {
			noComments.WriteByte(c)
			if c == '\\' && i+1 < len(text) {
				noComments.WriteByte(text[i+1])
				i += 2
				continue
			}
			if c == '"' {
				inStr = false
			}
			i++
			continue
		}
		if c == '"' {
			inStr = true
			noComments.WriteByte(c)
			i++
			continue
		}
		if c == '/' && i+1 < len(text) && text[i+1] == '/' {
			i += 2
			for i < len(text) && text[i] != '\r' && text[i] != '\n' {
				i++
			}
			continue
		}
		if c == '/' && i+1 < len(text) && text[i+1] == '*' {
			i += 2
			for i+1 < len(text) && !(text[i] == '*' && text[i+1] == '/') {
				i++
			}
			if i+1 < len(text) {
				i += 2
			} else {
				i = len(text)
			}
			continue
		}
		noComments.WriteByte(c)
		i++
	}

	s := noComments.String()
	var res strings.Builder
	res.Grow(len(s))

	inStr = false
	for i := 0; i < len(s); {
		c := s[i]
		if inStr {
			res.WriteByte(c)
			if c == '\\' && i+1 < len(s) {
				res.WriteByte(s[i+1])
				i += 2
				continue
			}
			if c == '"' {
				inStr = false
			}
			i++
			continue
		}
		if c == '"' {
			inStr = true
			res.WriteByte(c)
			i++
			continue
		}
		if c == ',' {
			j := i + 1
			for j < len(s) && (s[j] == ' ' || s[j] == '\t' || s[j] == '\r' || s[j] == '\n') {
				j++
			}
			if j < len(s) && (s[j] == '}' || s[j] == ']') {
				i++
				continue
			}
		}
		res.WriteByte(c)
		i++
	}

	return res.String()
}

func deepMerge(base, overlay map[string]any) map[string]any {
	merged := make(map[string]any, len(base)+len(overlay))
	for k, v := range base {
		merged[k] = v
	}
	for k, v := range overlay {
		vMap, vIsMap := v.(map[string]any)
		bMap, bIsMap := merged[k].(map[string]any)
		if vIsMap && bIsMap {
			merged[k] = deepMerge(bMap, vMap)
		} else {
			merged[k] = v
		}
	}
	return merged
}

func decodeObject(raw []byte) (map[string]any, error) {
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	var obj map[string]any
	if err := dec.Decode(&obj); err != nil {
		return nil, err
	}
	if obj == nil {
		return map[string]any{}, nil
	}
	return obj, nil
}

func encodeIndent4(obj map[string]any) ([]byte, error) {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	enc.SetIndent("", "    ")
	if err := enc.Encode(obj); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

func syncFile(path string, overlay map[string]any) error {
	info, err := os.Lstat(path)
	fileExists := false
	if err == nil {
		if info.Mode()&os.ModeSymlink != 0 {
			return nil
		}
		fileExists = info.Mode().IsRegular()
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}

	existing := map[string]any{}
	if fileExists {
		raw, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		cleaned := strings.TrimSpace(stripJSONC(string(raw)))
		if cleaned != "" {
			existing, err = decodeObject([]byte(cleaned))
			if err != nil {
				return fmt.Errorf("parse %s: %w", path, err)
			}
		}
	}

	merged := deepMerge(existing, overlay)
	if fileExists && reflect.DeepEqual(merged, existing) {
		return nil
	}

	out, err := encodeIndent4(merged)
	if err != nil {
		return err
	}

	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, "."+filepath.Base(path)+".*")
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

	if _, err := tmp.Write(out); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Chmod(tmpName, 0o600); err != nil {
		return err
	}
	if err := os.Rename(tmpName, path); err != nil {
		return err
	}
	cleanup = false
	return nil
}

func run(args []string) error {
	if len(args) == 0 || len(args)%2 != 0 {
		return errors.New("usage: jsonc-merge <path> <overlay-json> [...]")
	}
	var errs []error
	for i := 0; i < len(args); i += 2 {
		overlay, err := decodeObject([]byte(args[i+1]))
		if err != nil {
			errs = append(errs, fmt.Errorf("parse overlay for %s: %w", args[i], err))
			continue
		}
		if err := syncFile(args[i], overlay); err != nil {
			errs = append(errs, err)
		}
	}
	return errors.Join(errs...)
}

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintf(os.Stderr, "jsonc-merge: %v\n", err)
		os.Exit(1)
	}
}
