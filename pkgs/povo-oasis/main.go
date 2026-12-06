package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const appVersion = "1.1.0"

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintf(os.Stderr, "povo-oasis: %v\n", err)
		os.Exit(1)
	}
}

func listenAddr() string {
	if v := strings.TrimSpace(os.Getenv("POVO_OASIS_ADDR")); v != "" {
		return v
	}
	return defaultListenAddr
}

func run(args []string) error {
	cmd := "web"
	var rest []string
	if len(args) > 0 {
		cmd = args[0]
		rest = args[1:]
	}

	switch cmd {
	case "web", "open", "ui":
		return cmdWeb(rest)
	case "serve":
		return cmdServe(rest)
	case "stop":
		return cmdStop()
	case "login":
		return cmdLogin()
	case "logout":
		return cmdLogout()
	case "status":
		return cmdStatus(rest)
	case "claim":
		return cmdClaim(rest)
	case "promo":
		return cmdPromo(rest)
	case "spots":
		return cmdSpots(rest)
	case "version", "-v", "--version":
		fmt.Printf("povo-oasis %s\n", appVersion)
		return nil
	case "help", "-h", "--help":
		printUsage()
		return nil
	default:
		return fmt.Errorf("不明なコマンド %q (povo-oasis help を参照)", cmd)
	}
}

func printUsage() {
	fmt.Print(`povo-oasis — povo Data Oasis & データ管理クライアント

使い方:
  povo-oasis [web] [--tab] [--addr HOST:PORT]  ローカル Web UI を起動して開く（既定）
  povo-oasis serve [--addr HOST:PORT]          ローカル HTTP サーバーをフォアグラウンド実行
  povo-oasis stop                              バックグラウンドのローカルサーバーを停止
  povo-oasis login                             端末からメール OTP でログイン
  povo-oasis logout                            保存済みセッションを削除
  povo-oasis status [--json]                   残データ・契約・Data Oasis 状態を表示
  povo-oasis claim [--lat LAT --lng LNG]       Data Oasis (0.1GB) を取得
  povo-oasis promo <CODE>                      プロモコード／ギガチャージカードを適用
  povo-oasis spots <地名/駅名>                  周辺のローソン・対象私鉄駅を検索
  povo-oasis version                           バージョン表示
`)
}

func pidFilePath() string {
	return filepath.Join(resolveStateDir(), "server.pid")
}

type healthStatus struct {
	OK      bool   `json:"ok"`
	Service string `json:"service"`
	Version string `json:"version"`
}

func probeServer(addr string) (healthStatus, bool) {
	cli := &http.Client{Timeout: 800 * time.Millisecond}
	resp, err := cli.Get("http://" + addr + "/api/health")
	if err != nil {
		return healthStatus{}, false
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return healthStatus{}, false
	}
	var st healthStatus
	if err := json.NewDecoder(resp.Body).Decode(&st); err != nil {
		return healthStatus{}, false
	}
	return st, st.OK && st.Service == "povo-oasis"
}

func isServerHealthy(addr string) bool {
	st, ok := probeServer(addr)
	return ok && st.Version == appVersion
}

func ensureServerRunning(addr string) error {
	if st, ok := probeServer(addr); ok {
		if st.Version == appVersion {
			return nil
		}
		// Restart outdated background server after an upgrade.
		_ = cmdStop()
		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			if _, alive := probeServer(addr); !alive {
				break
			}
			time.Sleep(100 * time.Millisecond)
		}
	}
	exe, err := os.Executable()
	if err != nil {
		return fmt.Errorf("resolve executable: %w", err)
	}
	stateDir := resolveStateDir()
	if err := os.MkdirAll(stateDir, 0o700); err != nil {
		return err
	}
	logFile, err := os.OpenFile(filepath.Join(stateDir, "server.log"), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		return err
	}
	defer logFile.Close()

	c := exec.Command(exe, "serve", "--addr", addr)
	c.Stdout = logFile
	c.Stderr = logFile
	c.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := c.Start(); err != nil {
		return fmt.Errorf("start background server: %w", err)
	}
	_ = os.WriteFile(pidFilePath(), []byte(strconv.Itoa(c.Process.Pid)+"\n"), 0o600)
	_ = c.Process.Release()

	deadline := time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		if isServerHealthy(addr) {
			return nil
		}
		time.Sleep(100 * time.Millisecond)
	}
	return fmt.Errorf("ローカルサーバー (%s) の起動確認がタイムアウトしました", addr)
}

func launchBrowser(targetURL string, openInTab bool) error {
	if custom := strings.TrimSpace(os.Getenv("POVO_OASIS_BROWSER")); custom != "" {
		var cmd *exec.Cmd
		if openInTab || !strings.Contains(filepath.Base(custom), "vivaldi") {
			cmd = exec.Command(custom, targetURL)
		} else {
			cmd = exec.Command(custom, "--profile-directory=Default", "--app="+targetURL)
		}
		cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
		return cmd.Start()
	}

	if vivaldi, err := exec.LookPath("vivaldi"); err == nil {
		args := []string{"--profile-directory=Default"}
		if openInTab {
			args = append(args, targetURL)
		} else {
			args = append(args, "--app="+targetURL)
		}
		cmd := exec.Command(vivaldi, args...)
		cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
		return cmd.Start()
	}

	if xdgOpen, err := exec.LookPath("xdg-open"); err == nil {
		cmd := exec.Command(xdgOpen, targetURL)
		cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
		return cmd.Start()
	}

	fmt.Printf("ブラウザが見つかりません。手動で開いてください: %s\n", targetURL)
	return nil
}

func cmdWeb(args []string) error {
	fs := flag.NewFlagSet("web", flag.ContinueOnError)
	addr := fs.String("addr", listenAddr(), "listen address")
	openTab := fs.Bool("tab", false, "open in a normal browser tab instead of --app window")
	noOpen := fs.Bool("no-open", false, "start server without opening a browser")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if err := ensureServerRunning(*addr); err != nil {
		return err
	}
	targetURL := "http://" + *addr + "/"
	if *noOpen {
		fmt.Println(targetURL)
		return nil
	}
	return launchBrowser(targetURL, *openTab)
}

func cmdServe(args []string) error {
	fs := flag.NewFlagSet("serve", flag.ContinueOnError)
	addr := fs.String("addr", listenAddr(), "listen address")
	if err := fs.Parse(args); err != nil {
		return err
	}
	client, err := NewClient()
	if err != nil {
		return err
	}
	_ = os.WriteFile(pidFilePath(), []byte(strconv.Itoa(os.Getpid())+"\n"), 0o600)
	defer os.Remove(pidFilePath())

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	srv := NewServer(client, *addr)
	fmt.Fprintf(os.Stderr, "povo-oasis listening on http://%s/\n", *addr)
	return srv.ListenAndServe(ctx)
}

func cmdStop() error {
	raw, err := os.ReadFile(pidFilePath())
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			fmt.Println("povo-oasis サーバーは起動していません")
			return nil
		}
		return err
	}
	pid, err := strconv.Atoi(strings.TrimSpace(string(raw)))
	if err != nil || pid <= 0 {
		_ = os.Remove(pidFilePath())
		return nil
	}
	proc, err := os.FindProcess(pid)
	if err == nil {
		_ = proc.Signal(syscall.SIGTERM)
	}
	_ = os.Remove(pidFilePath())
	fmt.Printf("povo-oasis サーバー (PID %d) を停止しました\n", pid)
	return nil
}

func cmdLogin() error {
	client, err := NewClient()
	if err != nil {
		return err
	}
	reader := bufio.NewReader(os.Stdin)
	fmt.Print("povo 登録メールアドレス: ")
	email, err := reader.ReadString('\n')
	if err != nil {
		return err
	}
	email = strings.TrimSpace(email)
	ctx := context.Background()
	fmt.Println("認証コードを送信中...")
	if err := client.SendEmailOTP(ctx, email); err != nil {
		return err
	}
	fmt.Println("メールに届いた認証コード（6桁）を入力してください。")
	fmt.Print("認証コード: ")
	otp, err := reader.ReadString('\n')
	if err != nil {
		return err
	}
	if err := client.VerifyEmailOTP(ctx, email, otp); err != nil {
		return err
	}
	fmt.Println("ログイン完了しました。")
	return nil
}

func cmdLogout() error {
	client, err := NewClient()
	if err != nil {
		return err
	}
	if err := client.Logout(); err != nil {
		return err
	}
	fmt.Println("ログアウトしました。")
	return nil
}

func cmdStatus(args []string) error {
	fs := flag.NewFlagSet("status", flag.ContinueOnError)
	asJSON := fs.Bool("json", false, "output raw JSON")
	if err := fs.Parse(args); err != nil {
		return err
	}
	client, err := NewClient()
	if err != nil {
		return err
	}
	dash, err := client.FetchDashboard(context.Background())
	if err != nil {
		return err
	}
	if *asJSON {
		enc := json.NewEncoder(os.Stdout)
		enc.SetIndent("", "  ")
		return enc.Encode(dash)
	}

	info := client.SessionInfo()
	fmt.Printf("アカウント: %s\n", fallbackStr(info.Email, "(未記録)"))
	if dash.Usage != nil && dash.Usage.OK && len(dash.Usage.Body) > 0 {
		var u map[string]any
		if json.Unmarshal(dash.Usage.Body, &u) == nil {
			title := findStringField(u, "title")
			subtitle := findStringField(u, "subtitle")
			desc := findStringField(u, "description")
			if title != "" || subtitle != "" {
				fmt.Printf("データ残量: %s %s\n", title, subtitle)
			}
			if desc != "" {
				fmt.Printf("詳細: %s\n", desc)
			}
		}
	} else if dash.Usage != nil {
		fmt.Printf("データ残量: 取得失敗 (%s)\n", dash.Usage.Error)
	}
	fmt.Printf("Data Oasis: %s (promo_id=%s)\n", dash.Oasis.Label, dash.Oasis.PromotionID)
	if info.Config.Lat != nil && info.Config.Lng != nil {
		fmt.Printf("保存座標: %.6f, %.6f", *info.Config.Lat, *info.Config.Lng)
		if info.Config.SpotLabel != "" {
			fmt.Printf(" (%s)", info.Config.SpotLabel)
		}
		fmt.Println()
	}
	return nil
}

func cmdClaim(args []string) error {
	fs := flag.NewFlagSet("claim", flag.ContinueOnError)
	latStr := fs.String("lat", "", "latitude")
	lngStr := fs.String("lng", "", "longitude")
	promoID := fs.String("promo", "", "promotion ID override")
	if err := fs.Parse(args); err != nil {
		return err
	}
	client, err := NewClient()
	if err != nil {
		return err
	}
	info := client.SessionInfo()
	var lat, lng float64
	if *latStr != "" && *lngStr != "" {
		lat, err = strconv.ParseFloat(*latStr, 64)
		if err != nil {
			return fmt.Errorf("不正な lat: %w", err)
		}
		lng, err = strconv.ParseFloat(*lngStr, 64)
		if err != nil {
			return fmt.Errorf("不正な lng: %w", err)
		}
	} else if info.Config.Lat != nil && info.Config.Lng != nil {
		lat, lng = *info.Config.Lat, *info.Config.Lng
	} else {
		return errors.New("座標が未設定です。--lat / --lng を指定するか、Web UI でスポットを設定してください")
	}

	ctx := context.Background()
	pid := strings.TrimSpace(*promoID)
	if pid == "" {
		_, st, _ := client.ValidateOasis(ctx)
		pid = st.PromotionID
	}
	resp, err := client.ClaimOasis(ctx, pid, lat, lng)
	if err != nil {
		return err
	}
	if !resp.OK {
		return fmt.Errorf("データ取得失敗 (%d): %s", resp.Status, resp.Error)
	}
	fmt.Printf("Data Oasis 取得成功 (HTTP %d): %s\n", resp.Status, string(resp.Body))
	return nil
}

func cmdPromo(args []string) error {
	if len(args) < 1 {
		return errors.New("使い方: povo-oasis promo <CODE>")
	}
	client, err := NewClient()
	if err != nil {
		return err
	}
	resp, err := client.ApplyPromoCode(context.Background(), args[0])
	if err != nil {
		return err
	}
	if !resp.OK {
		return fmt.Errorf("プロモコード適用失敗 (%d): %s", resp.Status, resp.Error)
	}
	fmt.Printf("適用成功 (HTTP %d): %s\n", resp.Status, string(resp.Body))
	return nil
}

func cmdSpots(args []string) error {
	if len(args) < 1 {
		return errors.New("使い方: povo-oasis spots <地名/駅名>")
	}
	client, err := NewClient()
	if err != nil {
		return err
	}
	q := strings.Join(args, " ")
	ctx := context.Background()
	places, err := client.GeocodePlace(ctx, q)
	if err != nil {
		return err
	}
	if len(places) == 0 {
		fmt.Println("該当する場所が見つかりませんでした。")
		return nil
	}
	fmt.Printf("基準地: %s (%.6f, %.6f)\n", places[0].DisplayName, places[0].Lat, places[0].Lng)
	spots, err := client.SearchNearbySpots(ctx, places[0].Lat, places[0].Lng)
	if err != nil {
		return err
	}
	if len(spots) == 0 {
		fmt.Println("周辺に対象スポット（ローソン／対象私鉄駅）が見つかりませんでした。")
		return nil
	}
	for i, sp := range spots {
		dist := fmt.Sprintf("%.0fm", sp.Distance)
		if sp.Distance >= 1000 {
			dist = fmt.Sprintf("%.1fkm", sp.Distance/1000)
		}
		fmt.Printf("%2d. [%s] %s (%s)  lat=%.6f lng=%.6f\n", i+1, sp.Kind, sp.Name, dist, sp.Lat, sp.Lng)
	}
	return nil
}

func fallbackStr(s, def string) string {
	if strings.TrimSpace(s) == "" {
		return def
	}
	return s
}
