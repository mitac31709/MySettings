package main

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
)

type serverConfig struct {
	port         int
	phonePort    int
	backend      string // "auto", "phone", "local"
	model        string // "qwen3.5:4b", "loyal-puli-1.5-30b"
	portExplicit bool
	idleTimeout  int
	ctxSize      int
	threads      int
	reasoning    string // "", "on", "off", "auto"
	quiet        bool
}

type cliOptions struct {
	cfg           serverConfig
	command       string
	daemonReason  string
	system        string
	maxTokens     int
	temperature   float64
	direct        bool
	lines         int
	follow        bool
	acpMaxTokens  int
	promptArgs    []string
	showHelp      bool
	showVersion   bool
}

func defaultCLIOptions() cliOptions {
	return cliOptions{
		cfg: serverConfig{
			port:        defaultPort,
			phonePort:   defaultPhonePort,
			backend:     defaultBackend,
			model:       normalizeModel(defaultModel),
			idleTimeout: defaultIdleSeconds,
			ctxSize:     defaultCtxSize,
		},
		daemonReason: defaultReasoning,
		maxTokens:    2048,
		temperature:  0.7,
		lines:        50,
		acpMaxTokens: 2048,
	}
}

func printUsage(w io.Writer) {
	fmt.Fprintf(w, `usage: local-llm [-h] [-V] [-m MODEL] [--port PORT] [--backend auto|phone|local]
                 [--idle-timeout SEC] [--ctx-size N] [--threads N] [-q]
                 [--thinking | --no-thinking]
                 {ensure,web,ui,stop,status,daemon,ask,chat,logs,bench,acp} ...

On-demand local LLM server + CLI (Qwen3.5-4B llama.cpp & Loyal Puli 1.5 30B Vulkan iGPU)

Models (-m / --model, or LOCAL_LLM_MODEL):
  qwen3.5:4b      Qwen3.5-4B Q4_K_M via llama-server (default)
  loyal-puli-1.5-30b  Loyal Puli 1.5 30B ternary via Vulkan iGPU (alias: puli)

Commands:
  ensure          Download model if needed and start local server on demand
  web, ui         Start local server and open WebUI in browser
  stop            Stop background local server immediately (free RAM/VRAM)
  status          Show model, API URL, server status, and RAM usage
  daemon          Internal foreground supervisor
  ask             One-shot prompt (args or stdin)
  chat            Interactive terminal chat
  logs            Show server logs
  bench           Benchmark selected model backend (e.g. local-llm -m puli bench)
  acp             Run Agent Client Protocol (ACP) stdio server (for T3 Code)
`)
}

func isTTY(f *os.File) bool {
	st, err := f.Stat()
	if err != nil {
		return false
	}
	return (st.Mode() & os.ModeCharDevice) != 0
}

func parseArgs(rawArgv []string, stdinIsTTY bool) (cliOptions, error) {
	opts := defaultCLIOptions()

	knownCmds := map[string]bool{
		"ensure": true, "web": true, "ui": true, "stop": true,
		"status": true, "daemon": true, "ask": true, "chat": true,
		"logs": true, "bench": true, "acp": true, "-h": true, "--help": true,
		"-V": true, "--version": true,
	}

	argv := append([]string{}, rawArgv...)
	hasKnown := false
	for _, tok := range argv {
		if knownCmds[tok] {
			hasKnown = true
			break
		}
	}
	if len(argv) > 0 && !hasKnown {
		argv = append([]string{"ask"}, argv...)
	} else if len(argv) == 0 && !stdinIsTTY {
		argv = []string{"ask"}
	} else if len(argv) == 0 {
		opts.showHelp = true
		return opts, nil
	}

	needVal := func(i int, flag string) (string, error) {
		if i+1 >= len(argv) {
			return "", fmt.Errorf("option %s requires an argument", flag)
		}
		return argv[i+1], nil
	}

	parseFlagVal := func(tok string) (string, string, bool) {
		if idx := strings.IndexByte(tok, '='); idx > 0 {
			return tok[:idx], tok[idx+1:], true
		}
		return tok, "", false
	}

	for i := 0; i < len(argv); i++ {
		tok := argv[i]
		if tok == "--" {
			opts.promptArgs = append(opts.promptArgs, argv[i+1:]...)
			break
		}
		if opts.command == "" && !strings.HasPrefix(tok, "-") {
			if knownCmds[tok] {
				opts.command = tok
				continue
			}
			return opts, fmt.Errorf("unknown command: %s", tok)
		}

		flag, inlineVal, hasInline := parseFlagVal(tok)
		getVal := func() (string, error) {
			if hasInline {
				return inlineVal, nil
			}
			v, err := needVal(i, flag)
			if err == nil {
				i++
			}
			return v, err
		}

		switch flag {
		case "-h", "--help":
			opts.showHelp = true
			return opts, nil
		case "-V", "--version":
			opts.showVersion = true
			return opts, nil
		case "--port":
			v, err := getVal()
			if err != nil {
				return opts, err
			}
			n, err := strconv.Atoi(v)
			if err != nil {
				return opts, fmt.Errorf("invalid --port: %s", v)
			}
			opts.cfg.port = n
			opts.cfg.portExplicit = true
		case "-m", "--model":
			v, err := getVal()
			if err != nil {
				return opts, err
			}
			opts.cfg.model = normalizeModel(v)
			if strings.HasSuffix(strings.ToLower(strings.TrimSpace(v)), "-thinking") {
				opts.cfg.reasoning = "on"
			}
		case "--backend":
			v, err := getVal()
			if err != nil {
				return opts, err
			}
			if v != "auto" && v != "phone" && v != "local" {
				return opts, fmt.Errorf("invalid --backend: %s (expected auto|phone|local)", v)
			}
			opts.cfg.backend = v
		case "--idle-timeout":
			v, err := getVal()
			if err != nil {
				return opts, err
			}
			n, err := strconv.Atoi(v)
			if err != nil {
				return opts, fmt.Errorf("invalid --idle-timeout: %s", v)
			}
			opts.cfg.idleTimeout = n
		case "--ctx-size":
			v, err := getVal()
			if err != nil {
				return opts, err
			}
			n, err := strconv.Atoi(v)
			if err != nil {
				return opts, fmt.Errorf("invalid --ctx-size: %s", v)
			}
			opts.cfg.ctxSize = n
		case "--threads":
			v, err := getVal()
			if err != nil {
				return opts, err
			}
			n, err := strconv.Atoi(v)
			if err != nil {
				return opts, fmt.Errorf("invalid --threads: %s", v)
			}
			opts.cfg.threads = n
		case "-q", "--quiet":
			opts.cfg.quiet = true
		case "--thinking":
			opts.cfg.reasoning = "on"
		case "--no-thinking":
			opts.cfg.reasoning = "off"
		case "--reasoning":
			v, err := getVal()
			if err != nil {
				return opts, err
			}
			if v != "on" && v != "off" && v != "auto" {
				return opts, fmt.Errorf("invalid --reasoning: %s (expected on|off|auto)", v)
			}
			opts.daemonReason = v
			opts.cfg.reasoning = v
		case "-s", "--system":
			v, err := getVal()
			if err != nil {
				return opts, err
			}
			opts.system = v
		case "--max-tokens":
			v, err := getVal()
			if err != nil {
				return opts, err
			}
			n, err := strconv.Atoi(v)
			if err != nil {
				return opts, fmt.Errorf("invalid --max-tokens: %s", v)
			}
			opts.maxTokens = n
			opts.acpMaxTokens = n
		case "--temperature":
			v, err := getVal()
			if err != nil {
				return opts, err
			}
			f, err := strconv.ParseFloat(v, 64)
			if err != nil {
				return opts, fmt.Errorf("invalid --temperature: %s", v)
			}
			opts.temperature = f
		case "--direct":
			opts.direct = true
		case "-n", "--lines":
			v, err := getVal()
			if err != nil {
				return opts, err
			}
			n, err := strconv.Atoi(v)
			if err != nil {
				return opts, fmt.Errorf("invalid --lines: %s", v)
			}
			opts.lines = n
		case "-f", "--follow":
			opts.follow = true
		default:
			if opts.command == "ask" {
				opts.promptArgs = append(opts.promptArgs, tok)
			} else {
				return opts, fmt.Errorf("unrecognized argument: %s", tok)
			}
		}
	}
	return opts, nil
}

func cmdWeb(opts cliOptions) int {
	activePort, backend, err := ensureActiveServer(opts.cfg)
	if err != nil {
		fmt.Fprintf(os.Stderr, "%v\n", err)
		return 1
	}
	url := fmt.Sprintf("http://127.0.0.1:%d/", activePort)
	modelID := normalizeModel(opts.cfg.model)
	fmt.Printf("Backend: %s\n", backend)
	fmt.Printf("WebUI: %s\n", url)
	fmt.Printf("OpenAI API: http://127.0.0.1:%d/v1 (model: %s)\n", activePort, modelID)
	if opener, err := exec.LookPath("xdg-open"); err == nil {
		if os.Getenv("DISPLAY") != "" || os.Getenv("WAYLAND_DISPLAY") != "" {
			cmd := exec.Command(opener, url)
			cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
			_ = cmd.Start()
		}
	}
	return 0
}

func cmdAsk(opts cliOptions) int {
	var prompt string
	if len(opts.promptArgs) > 0 {
		prompt = strings.TrimSpace(strings.Join(opts.promptArgs, " "))
	} else {
		b, _ := io.ReadAll(os.Stdin)
		prompt = strings.TrimSpace(string(b))
	}
	if prompt == "" {
		return 0
	}
	activePort, _, err := ensureActiveServer(opts.cfg)
	if err != nil {
		fmt.Fprintf(os.Stderr, "%v\n", err)
		return 1
	}
	var messages []chatMessage
	if opts.system != "" {
		messages = append(messages, chatMessage{Role: "system", Content: opts.system})
	}
	messages = append(messages, chatMessage{Role: "user", Content: prompt})
	if _, err := streamChatCompletion(context.Background(), activePort, normalizeModel(opts.cfg.model), messages, opts.maxTokens, opts.temperature, opts.cfg.reasoning == "on"); err != nil {
		fmt.Fprintf(os.Stderr, "Request error: %v\n", err)
		return 1
	}
	return 0
}

func cmdChat(opts cliOptions) int {
	if opts.direct {
		cacheDir, err := getCacheDir()
		if err != nil {
			fmt.Fprintf(os.Stderr, "%v\n", err)
			return 1
		}
		modelPath, err := downloadModelIfMissing(cacheDir, opts.cfg.quiet)
		if err != nil {
			fmt.Fprintf(os.Stderr, "%v\n", err)
			return 1
		}
		llamaCLI, err := findBinary("LOCAL_LLM_LLAMA_CLI", "llama-cli")
		if err != nil {
			fmt.Fprintf(os.Stderr, "%v\n", err)
			return 1
		}
		threads := opts.cfg.threads
		if threads <= 0 {
			threads = detectPhysicalCores()
		}
		reasoning := opts.cfg.reasoning
		if reasoning == "" {
			reasoning = defaultReasoning
		}
		args := []string{
			"-m", modelPath,
			"-c", strconv.Itoa(opts.cfg.ctxSize),
			"-t", strconv.Itoa(threads),
			"-fa", "auto",
			"-ctk", "q8_0",
			"-ctv", "q8_0",
			"--reasoning", reasoning,
		}
		if opts.system != "" {
			args = append(args, "-sys", opts.system)
		}
		cmd := exec.Command(llamaCLI, args...)
		cmd.Stdin = os.Stdin
		cmd.Stdout = os.Stdout
		cmd.Stderr = os.Stderr
		if err := cmd.Run(); err != nil {
			var exitErr *exec.ExitError
			if errors.As(err, &exitErr) {
				return exitErr.ExitCode()
			}
			return 1
		}
		return 0
	}

	activePort, backend, err := ensureActiveServer(opts.cfg)
	if err != nil {
		fmt.Fprintf(os.Stderr, "%v\n", err)
		return 1
	}
	var messages []chatMessage
	if opts.system != "" {
		messages = append(messages, chatMessage{Role: "system", Content: opts.system})
	}
	modelID := normalizeModel(opts.cfg.model)
	fmt.Fprintf(os.Stderr, "Connected to %s [%s] (127.0.0.1:%d). Commands: /clear, /stop, exit\n", modelID, backend, activePort)

	reader := bufio.NewReader(os.Stdin)
	for {
		fmt.Fprint(os.Stdout, "\n> ")
		line, err := reader.ReadString('\n')
		if err != nil && line == "" {
			fmt.Fprintln(os.Stderr)
			break
		}
		userInput := strings.TrimSpace(line)
		if userInput == "" {
			if err != nil {
				break
			}
			continue
		}
		if userInput == "exit" || userInput == "quit" || userInput == "/exit" || userInput == "/quit" {
			break
		}
		if userInput == "/clear" {
			messages = nil
			if opts.system != "" {
				messages = append(messages, chatMessage{Role: "system", Content: opts.system})
			}
			fmt.Fprintln(os.Stderr, "Conversation cleared.")
			continue
		}
		if userInput == "/stop" {
			stopServer(opts.cfg.port, false)
			break
		}
		messages = append(messages, chatMessage{Role: "user", Content: userInput})
		ctx, stopSig := signal.NotifyContext(context.Background(), syscall.SIGINT)
		reply, rerr := streamChatCompletion(ctx, activePort, modelID, messages, opts.maxTokens, opts.temperature, opts.cfg.reasoning == "on")
		stopSig()
		if rerr != nil {
			if errors.Is(rerr, context.Canceled) {
				fmt.Fprintln(os.Stderr, "\n[interrupted]")
			} else {
				fmt.Fprintf(os.Stderr, "Request error: %v\n", rerr)
			}
			messages = messages[:len(messages)-1]
			continue
		}
		messages = append(messages, chatMessage{Role: "assistant", Content: reply})
	}
	return 0
}

func cmdLogs(opts cliOptions) int {
	cacheDir, err := getCacheDir()
	if err != nil {
		fmt.Fprintf(os.Stderr, "%v\n", err)
		return 1
	}
	logPath := filepath.Join(cacheDir, "llama-server.log")
	if _, err := os.Stat(logPath); err != nil {
		fmt.Printf("No log file yet: %s\n", logPath)
		return 0
	}
	if opts.follow {
		cmd := exec.Command("tail", "-n", strconv.Itoa(opts.lines), "-f", logPath)
		cmd.Stdin = os.Stdin
		cmd.Stdout = os.Stdout
		cmd.Stderr = os.Stderr
		if err := cmd.Run(); err != nil {
			var exitErr *exec.ExitError
			if errors.As(err, &exitErr) {
				return exitErr.ExitCode()
			}
			return 1
		}
		return 0
	}
	tail := readLogTail(logPath, opts.lines)
	if tail != "" {
		fmt.Println(tail)
	}
	return 0
}

func cmdBench(opts cliOptions) int {
	if isPuliModel(opts.cfg.model) {
		puliBin, err := findBinary("LOCAL_LLM_PULI_BIN", "puli-local")
		if err != nil {
			fmt.Fprintf(os.Stderr, "%v\n", err)
			return 1
		}
		cmd := exec.Command(puliBin, "bench")
		cmd.Stdout = os.Stdout
		cmd.Stderr = os.Stderr
		if err := cmd.Run(); err != nil {
			var exitErr *exec.ExitError
			if errors.As(err, &exitErr) {
				return exitErr.ExitCode()
			}
			return 1
		}
		return 0
	}
	fmt.Fprintln(os.Stderr, "For Qwen3.5-4B, run `llama-bench -m ~/.cache/local-llm/Qwen3.5-4B-Q4_K_M.gguf`. For Loyal Puli 1.5 30B (Vulkan iGPU), run `local-llm -m puli bench`.")
	return 0
}

func cmdACP(opts cliOptions) int {
	// Reserve real stdout exclusively for line-delimited JSON-RPC 2.0 frames.
	rpcOut := os.Stdout
	os.Stdout = os.Stderr
	srv, err := newACPServer(opts.cfg, opts.acpMaxTokens, os.Stdin, rpcOut)
	if err != nil {
		fmt.Fprintf(os.Stderr, "acp init error: %v\n", err)
		return 1
	}
	return srv.serve()
}

func main() {
	opts, err := parseArgs(os.Args[1:], isTTY(os.Stdin))
	if err != nil {
		fmt.Fprintf(os.Stderr, "local-llm: %v\n", err)
		os.Exit(2)
	}
	if opts.showVersion {
		fmt.Printf("local-llm %s\n", acpVersion)
		return
	}
	if opts.showHelp {
		printUsage(os.Stdout)
		return
	}

	var code int
	switch opts.command {
	case "daemon":
		code = runDaemon(opts.cfg, opts.daemonReason)
	case "ensure":
		if _, _, err := ensureActiveServer(opts.cfg); err != nil {
			fmt.Fprintf(os.Stderr, "%v\n", err)
			code = 1
		}
	case "web", "ui":
		code = cmdWeb(opts)
	case "stop":
		code = stopServer(opts.cfg.port, opts.cfg.quiet)
	case "status":
		code = statusServer(opts.cfg)
	case "ask":
		code = cmdAsk(opts)
	case "chat":
		code = cmdChat(opts)
	case "logs":
		code = cmdLogs(opts)
	case "bench":
		code = cmdBench(opts)
	case "acp":
		code = cmdACP(opts)
	default:
		printUsage(os.Stdout)
	}
	os.Exit(code)
}
