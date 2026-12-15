# galleria desktop layer: 3-monitor Hyprland layout, Windows-matched
# input/idle behaviour, mpv + Anime4K, OBS, browsers/media/creative
# packages, and a Vivaldi extension reference list.
#
# Gated on `flakeTarget == "galleria"` (see galleria.nix): no effect on
# chromebook/vaio. Monitor rendering: in the pinned Home Manager,
# `settings.monitor` as a list renders one `hl.monitor(...)` call per
# entry (same mechanism as the `animation` list in hyprland.nix), while
# a single attrset renders exactly one call.
{
  config,
  lib,
  pkgs,
  flakeTarget ? "chromebook",
  ...
}:

let
  hyprctlBin = "${pkgs.hyprland}/bin/hyprctl";
  hyprlockBin = "${pkgs.hyprlock}/bin/hyprlock";
  snipOverlayPkg = pkgs.callPackage ../../../pkgs/snip-overlay { };
  tesseractJpn = pkgs.tesseract.override {
    enableLanguages = [
      "eng"
      "jpn"
    ];
  };

  # PowerToys TextExtractor equivalent: snip a screen region via the repo's
  # snip-overlay, OCR with Tesseract (Japanese + English), and copy to clipboard.
  textExtractor = pkgs.writeShellApplication {
    name = "galleria-text-extractor";
    runtimeInputs = [
      snipOverlayPkg
      tesseractJpn
      pkgs.coreutils
      pkgs.gnused
      pkgs.wl-clipboard
      pkgs.libnotify
    ];
    text = ''
      tmp="$(mktemp --suffix=.png)"
      trap 'rm -f "$tmp"' EXIT

      snip-overlay --mode region --quick --output "$tmp" >/dev/null || exit 0
      [ -s "$tmp" ] || exit 0

      lang="''${OCR_LANG:-jpn+eng}"
      text="$(tesseract "$tmp" stdout -l "$lang" --psm 6 2>/dev/null | sed -e 's/[[:space:]]*$//' || true)"
      if [[ -z "''${text//[[:space:]]/}" ]]; then
        notify-send "TextExtractor (OCR)" "テキストを認識できませんでした" >/dev/null 2>&1 || true
        exit 0
      fi

      printf '%s' "$text" | wl-copy
      preview="$(printf '%s' "$text" | tr '\n' ' ' | cut -c1-120)"
      notify-send "TextExtractor (OCR) — コピーしました" "$preview" >/dev/null 2>&1 || true
    '';
  };

  # PLaMo Translate desktop replacement: translates selected/clipboard text
  # (or CLI args / stdin) via local LM Studio (`mmnga/plamo-2-translate-gguf`
  # on http://127.0.0.1:1234/v1), copies the result to the clipboard, and
  # notifies on Wayland.
  plamoTranslate = pkgs.writeShellApplication {
    name = "galleria-plamo-translate";
    runtimeInputs = [
      pkgs.python3
      pkgs.wl-clipboard
      pkgs.libnotify
    ];
    text = ''
            python3 - "$@" <<'PY'
      import json
      import os
      import re
      import subprocess
      import sys
      import urllib.error
      import urllib.request

      API_BASE = os.environ.get("PLAMO_API_BASE", "http://127.0.0.1:1234/v1").rstrip("/")
      MODEL_OVERRIDE = os.environ.get("PLAMO_MODEL", "").strip()


      def notify(title, body):
          try:
              subprocess.run(["notify-send", title, body[:300]], check=False)
          except OSError:
              pass


      def read_clipboard(primary=False):
          cmd = ["wl-paste", "--no-newline"]
          if primary:
              cmd.append("--primary")
          try:
              r = subprocess.run(cmd, capture_output=True, text=True, timeout=2)
              if r.returncode == 0:
                  return r.stdout
          except Exception:
              pass
          return ""


      def pick_model():
          if MODEL_OVERRIDE:
              return MODEL_OVERRIDE
          try:
              with urllib.request.urlopen(f"{API_BASE}/models", timeout=3) as resp:
                  data = json.loads(resp.read().decode("utf-8"))
              ids = [m.get("id", "") for m in data.get("data", []) if m.get("id")]
              for mid in ids:
                  if "plamo" in mid.lower():
                      return mid
              if ids:
                  return ids[0]
          except Exception:
              return None
          return None


      def main():
          args = sys.argv[1:]
          target = "auto"
          if len(args) >= 2 and args[0] == "--to":
              target = args[1].lower()
              args = args[2:]

          if args:
              src = " ".join(args)
          elif not sys.stdin.isatty():
              src = sys.stdin.read()
          else:
              src = read_clipboard(primary=True) or read_clipboard(primary=False)

          src = src.strip()
          if not src:
              notify("PLaMo 翻訳", "翻訳対象のテキストが選択／コピーされていません")
              sys.exit(0)

          if target == "auto":
              has_ja = bool(re.search(r"[\u3040-\u30ff\u4e00-\u9fff]", src))
              target_lang = "English" if has_ja else "Japanese"
          elif target in ("ja", "japanese"):
              target_lang = "Japanese"
          elif target in ("en", "english"):
              target_lang = "English"
          else:
              target_lang = target

          model = pick_model()
          if not model:
              msg = f"LM Studio ({API_BASE}) に接続できません。galleria-ai-stack lmstudio で plamo-2-translate をロードしてください。"
              sys.stderr.write(msg + "\n")
              notify("PLaMo 翻訳", msg)
              sys.exit(1)

          payload = json.dumps(
              {
                  "model": model,
                  "temperature": 0.1,
                  "messages": [
                      {
                          "role": "system",
                          "content": f"Translate the user's text faithfully into natural {target_lang}. Output only the translation with no commentary.",
                      },
                      {"role": "user", "content": src},
                  ],
              }
          ).encode("utf-8")

          req = urllib.request.Request(
              f"{API_BASE}/chat/completions",
              data=payload,
              headers={"Content-Type": "application/json"},
              method="POST",
          )
          try:
              with urllib.request.urlopen(req, timeout=60) as resp:
                  out = json.loads(resp.read().decode("utf-8"))
              translated = out["choices"][0]["message"]["content"].strip()
          except Exception as ex:
              msg = f"翻訳リクエスト失敗 ({model}): {ex}"
              sys.stderr.write(msg + "\n")
              notify("PLaMo 翻訳エラー", msg)
              sys.exit(1)

          print(translated)
          try:
              subprocess.run(["wl-copy"], input=translated, text=True, check=False, timeout=2)
          except Exception:
              pass
          notify(f"PLaMo 翻訳 → {target_lang}（コピー済み）", translated)


      if __name__ == "__main__":
          main()
      PY
    '';
  };

  # Safe helper to import Windows user fonts from Disk 0 (`AppData\Local\Microsoft\Windows\Fonts`,
  # 5,507 files / 17.46 GiB incl. 852 `_0` duplicates = 3.0 GiB).
  # Default `--hiragino-only` extracts Hiragino OTFs into `~/.local/share/fonts/hiragino-otf/`
  # so `rebuild` automatically enables `pkgs/hiragino`. `--all-dedup` also imports deduplicated
  # non-Hiragino fonts into `~/.local/share/fonts/windows-imported/` (verify LETS license terms!).
  importWindowsFonts = pkgs.writeShellApplication {
    name = "galleria-import-windows-fonts";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.fontconfig
      pkgs.python3
    ];
    text = ''
            python3 - "$@" <<'PY'
      import argparse
      import os
      import re
      import shutil
      import subprocess
      import sys

      DUP_RX = re.compile(r"^(.*)_0(\.[^.]+)$", re.IGNORECASE)
      FONT_EXTS = {".otf", ".ttf", ".ttc"}


      def is_hiragino(name):
          low = name.lower()
          return low.endswith(".otf") and (
              low.startswith("hiragino") or name.startswith("ヒラギノ") or "hiragin" in low
          )


      def main():
          p = argparse.ArgumentParser(
              description="Import Hiragino / deduplicated Windows user fonts on galleria"
          )
          p.add_argument(
              "source",
              nargs="?",
              default="/mnt/windows-c/Users/Mitac/AppData/Local/Microsoft/Windows/Fonts",
              help="Path to Windows user Fonts directory",
          )
          p.add_argument(
              "--all-dedup",
              action="store_true",
              help="Also copy non-Hiragino fonts (deduplicating _0 copies; verify LETS license terms first!)",
          )
          p.add_argument("--dry-run", action="store_true", help="Report counts/sizes without copying")
          a = p.parse_args()

          if not os.path.isdir(a.source):
              sys.stderr.write(f"Source directory not found: {a.source}\n")
              sys.stderr.write(
                  "Mount Windows C: read-only first (e.g. sudo mount -o ro /dev/disk/by-uuid/... /mnt/windows-c)\n"
              )
              sys.exit(1)

          home = os.path.expanduser("~")
          hira_dst = os.path.join(home, ".local", "share", "fonts", "hiragino-otf")
          other_dst = os.path.join(home, ".local", "share", "fonts", "windows-imported")

          entries = {}
          for fn in os.listdir(a.source):
              full = os.path.join(a.source, fn)
              if not os.path.isfile(full):
                  continue
              ext = os.path.splitext(fn)[1].lower()
              if ext not in FONT_EXTS:
                  continue
              entries[fn] = os.path.getsize(full)

          skipped_dup = 0
          skipped_dup_bytes = 0
          hira_files = []
          other_files = []
          for fn, sz in sorted(entries.items()):
              m = DUP_RX.match(fn)
              if m:
                  base = m.group(1) + m.group(2)
                  if base in entries and entries[base] == sz:
                      skipped_dup += 1
                      skipped_dup_bytes += sz
                      continue
              if is_hiragino(fn):
                  hira_files.append((fn, sz))
              else:
                  other_files.append((fn, sz))

          print(f"Source: {a.source}")
          print(f"Total font files: {len(entries)} (skipped _0 duplicates: {skipped_dup}, {skipped_dup_bytes / (1024**3):.2f} GiB)")
          print(f"Hiragino OTFs -> {hira_dst}: {len(hira_files)} files ({sum(s for _, s in hira_files) / (1024**2):.1f} MiB)")
          if a.all_dedup:
              print(f"Other fonts   -> {other_dst}: {len(other_files)} files ({sum(s for _, s in other_files) / (1024**3):.2f} GiB)")
              print("NOTE: Verify Fontworks LETS / Morisawa license terms before using subscription fonts on Linux.")
          else:
              print(f"Other fonts skipped (pass --all-dedup to include {len(other_files)} deduplicated files)")

          if a.dry_run:
              return

          os.makedirs(hira_dst, exist_ok=True)
          for fn, _ in hira_files:
              dst = os.path.join(hira_dst, fn)
              if not os.path.exists(dst):
                  shutil.copy2(os.path.join(a.source, fn), dst)

          if a.all_dedup:
              os.makedirs(other_dst, exist_ok=True)
              for fn, _ in other_files:
                  dst = os.path.join(other_dst, fn)
                  if not os.path.exists(dst):
                      shutil.copy2(os.path.join(a.source, fn), dst)

          subprocess.run(["fc-cache", "-f"], check=False)
          print("Done. Run `rebuild galleria` to activate pkgs/hiragino if Hiragino OTFs were newly added.")


      if __name__ == "__main__":
          main()
      PY
    '';
  };

  # Screenpipe resident launcher (replaces Windows Windrecorder): stores
  # continuous screen/OCR data on Disk 1 (/mnt/data-d/screenpipe) whenever
  # mounted so recordings never exhaust the 128 GB NixOS SSD.
  screenpipeStart = pkgs.writeShellApplication {
    name = "galleria-screenpipe-start";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.screenpipe
    ];
    text = ''
      if [[ -d /mnt/data-d ]] && [[ -w /mnt/data-d ]]; then
        export SCREENPIPE_DATA_DIR="/mnt/data-d/screenpipe"
      else
        export SCREENPIPE_DATA_DIR="''${XDG_DATA_HOME:-$HOME/.local/share}/screenpipe"
      fi
      mkdir -p "$SCREENPIPE_DATA_DIR"
      exec screenpipe
    '';
  };

  # Seed writable OBS Studio config matching Windows `%APPDATA%\obs-studio`
  # (Simple output, NVENC p5, 2500 kbps, 160 kbps AAC, mkv, 1920x1080@60,
  # 48 kHz stereo, ~/Videos). Only written when absent so GUI edits persist.
  seedObsScript = pkgs.writeShellApplication {
    name = "galleria-seed-obs-config";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
            obs_dir="''${XDG_CONFIG_HOME:-$HOME/.config}/obs-studio"
            user_ini="$obs_dir/user.ini"
            profile_dir="$obs_dir/basic/profiles/Untitled"
            basic_ini="$profile_dir/basic.ini"
            videos_dir="''${XDG_VIDEOS_DIR:-$HOME/Videos}"

            if [[ ! -e "$user_ini" ]]; then
              mkdir -p "$obs_dir"
              cat >"$user_ini" <<'EOF'
      [General]
      ConfirmOnExit=true
      HotkeyFocusType=NeverDisableHotkeys

      [BasicWindow]
      PreviewEnabled=true
      SysTrayEnabled=true
      SysTrayWhenStarted=false
      RecordWhenStreaming=false
      KeepRecordingWhenStreamStops=false

      [Basic]
      Profile=Untitled
      ProfileDir=Untitled
      SceneCollection=Untitled
      SceneCollectionFile=Untitled.json
      ConfigOnNewProfile=true
      EOF
            fi

            if [[ ! -e "$basic_ini" ]]; then
              mkdir -p "$profile_dir"
              cat >"$basic_ini" <<EOF
      [General]
      Name=Untitled

      [Output]
      Mode=Simple
      FilenameFormatting=%CCYY-%MM-%DD %hh-%mm-%ss
      DelayEnable=false
      DelaySec=20
      DelayPreserve=true
      Reconnect=true
      RetryDelay=2
      MaxRetries=25
      BindIP=default
      IPFamily=IPv4+IPv6

      [SimpleOutput]
      FilePath=$videos_dir
      RecFormat2=mkv
      VBitrate=2500
      ABitrate=160
      UseAdvanced=false
      Preset=veryfast
      NVENCPreset2=p5
      RecQuality=Stream
      RecRB=false
      RecRBTime=20
      RecRBSize=512
      RecRBPrefix=Replay
      StreamAudioEncoder=aac
      RecAudioEncoder=aac
      RecTracks=1
      StreamEncoder=nvenc
      RecEncoder=nvenc

      [Video]
      BaseCX=1920
      BaseCY=1080
      OutputCX=1920
      OutputCY=1080
      FPSType=0
      FPSCommon=60
      FPSInt=30
      FPSNum=30
      FPSDen=1
      ScaleType=bicubic
      ColorFormat=NV12
      ColorSpace=709
      ColorRange=Partial
      SdrWhiteLevel=300
      HdrNominalPeakLevel=1000

      [Audio]
      MonitoringDeviceId=default
      SampleRate=48000
      ChannelSetup=Stereo
      MeterDecayRate=23.53
      PeakMeterType=0
      EOF
            fi
    '';
  };

  # Same helper shape as modules/home/desktop/hyprland.nix (those are
  # local to that module, so they are reproduced here for galleria).
  lockOnceCmd = pkgs.writeShellScript "galleria-hypr-lock-once" ''
    if ${pkgs.procps}/bin/pgrep -x hyprlock >/dev/null 2>&1; then
      exit 0
    fi
    exec ${hyprlockBin} "$@"
  '';
  idleLockCmd = pkgs.writeShellScript "galleria-hypr-idle-lock" ''
    if [ -e "''${XDG_RUNTIME_DIR}/hypr-keep-screen-on" ] || [ -e "''${XDG_RUNTIME_DIR}/capsomnia/keep-display-awake" ]; then
      exit 0
    fi
    exec ${lockOnceCmd} --grace 5
  '';
  idleLockDpmsOffCmd = pkgs.writeShellScript "galleria-hypr-idle-lock-dpms-off" ''
    if [ -e "''${XDG_RUNTIME_DIR}/hypr-keep-screen-on" ] || [ -e "''${XDG_RUNTIME_DIR}/capsomnia/keep-display-awake" ]; then
      exit 0
    fi
    if ${pkgs.procps}/bin/pgrep -x hyprlock >/dev/null 2>&1; then
      exec ${hyprctlBin} dispatch 'hl.dsp.dpms({ action = "off" })'
    fi
  '';
  idleDpmsOffCmd = pkgs.writeShellScript "galleria-hypr-idle-dpms-off" ''
    if [ -e "''${XDG_RUNTIME_DIR}/hypr-keep-screen-on" ] || [ -e "''${XDG_RUNTIME_DIR}/capsomnia/keep-display-awake" ]; then
      exit 0
    fi
    exec ${hyprctlBin} dispatch 'hl.dsp.dpms({ action = "off" })'
  '';
  idleDpmsOnCmd = pkgs.writeShellScript "galleria-hypr-idle-dpms-on" ''
    ${hyprctlBin} dispatch 'hl.dsp.dpms({ action = "on" })' >/dev/null 2>&1 || true
  '';
  idleSuspendCmd = pkgs.writeShellScript "galleria-hypr-idle-suspend" ''
    if [ -e "''${XDG_RUNTIME_DIR}/hypr-keep-screen-on" ] || [ -e "''${XDG_RUNTIME_DIR}/capsomnia/keep-display-awake" ]; then
      exit 0
    fi
    exec ${pkgs.systemd}/bin/systemctl suspend
  '';

  # Anime4K shaders ship directly at the package root.
  a4k = "${pkgs.anime4k}";
  anime4kChain =
    chain:
    lib.concatStringsSep ":" (
      map (name: "${a4k}/${name}") (
        [
          "Anime4K_Clamp_Highlights.glsl"
        ]
        ++ chain
      )
    );
  # Exact 1:1 Anime4K HQ presets from Windows `%APPDATA%\mpv\input.conf`.
  modeA = anime4kChain [
    "Anime4K_Restore_CNN_VL.glsl"
    "Anime4K_Upscale_CNN_x2_VL.glsl"
    "Anime4K_AutoDownscalePre_x2.glsl"
    "Anime4K_AutoDownscalePre_x4.glsl"
    "Anime4K_Upscale_CNN_x2_M.glsl"
  ];
  modeB = anime4kChain [
    "Anime4K_Restore_CNN_Soft_VL.glsl"
    "Anime4K_Upscale_CNN_x2_VL.glsl"
    "Anime4K_AutoDownscalePre_x2.glsl"
    "Anime4K_AutoDownscalePre_x4.glsl"
    "Anime4K_Upscale_CNN_x2_M.glsl"
  ];
  modeC = anime4kChain [
    "Anime4K_Upscale_Denoise_CNN_x2_VL.glsl"
    "Anime4K_AutoDownscalePre_x2.glsl"
    "Anime4K_AutoDownscalePre_x4.glsl"
    "Anime4K_Upscale_CNN_x2_M.glsl"
  ];
  modeAA = anime4kChain [
    "Anime4K_Restore_CNN_VL.glsl"
    "Anime4K_Upscale_CNN_x2_VL.glsl"
    "Anime4K_Restore_CNN_M.glsl"
    "Anime4K_AutoDownscalePre_x2.glsl"
    "Anime4K_AutoDownscalePre_x4.glsl"
    "Anime4K_Upscale_CNN_x2_M.glsl"
  ];
  modeBB = anime4kChain [
    "Anime4K_Restore_CNN_Soft_VL.glsl"
    "Anime4K_Upscale_CNN_x2_VL.glsl"
    "Anime4K_AutoDownscalePre_x2.glsl"
    "Anime4K_AutoDownscalePre_x4.glsl"
    "Anime4K_Restore_CNN_Soft_M.glsl"
    "Anime4K_Upscale_CNN_x2_M.glsl"
  ];
  modeCA = anime4kChain [
    "Anime4K_Upscale_Denoise_CNN_x2_VL.glsl"
    "Anime4K_AutoDownscalePre_x2.glsl"
    "Anime4K_AutoDownscalePre_x4.glsl"
    "Anime4K_Restore_CNN_M.glsl"
    "Anime4K_Upscale_CNN_x2_M.glsl"
  ];
  mpvModeBinding =
    chain: label: "no-osd change-list glsl-shaders set \"${chain}\"; show-text \"${label}\"";
in
lib.mkIf (flakeTarget == "galleria") {
  # 3-monitor layout matching live Windows logical positions (3840/1.5=2560;
  # Xiaomi P24FBA-RAGL placed at logical 1916x-1080), replacing the shared
  # single-monitor fallback from hyprland.nix. Note: verify `desc:` strings
  # with `hyprctl monitors` on first boot.
  wayland.windowManager.hyprland.settings.monitor = lib.mkForce [
    {
      output = "desc:LHC P275MV-A";
      mode = "3840x2160@144";
      position = "0x0";
      scale = 1.5;
      # Fullscreen-only Adaptive Sync / G-SYNC Compatible (avoids desktop flicker).
      vrr = 2;
    }
    {
      output = "desc:ASUSTek COMPUTER INC VG258";
      mode = "1920x1080@144";
      position = "2560x0";
      scale = 1;
    }
    {
      output = "desc:Xiaomi P24FBA-RAGL";
      mode = "1920x1080@60";
      position = "1916x-1080";
      scale = 1;
    }
    {
      output = "";
      mode = "preferred";
      position = "auto";
      scale = 1;
    }
  ];

  # Windows-matched keyboard repeat (Delay=1/Speed=31), pointer
  # acceleration (Enhance Pointer Precision) and sensitivity (7/20).
  wayland.windowManager.hyprland.settings.config.input = {
    repeat_delay = 250;
    repeat_rate = 35;
    accel_profile = "adaptive";
    sensitivity = lib.mkForce (-0.3);
  };

  # Windows Balanced plan: keep the shared 45s locked-DPMS-off, then
  # 3m DPMS off, 5m lock, 10m suspend.
  services.hypridle.settings.listener = lib.mkForce [
    {
      timeout = 45;
      on-timeout = "${idleLockDpmsOffCmd}";
      on-resume = "${idleDpmsOnCmd}";
    }
    {
      timeout = 180;
      on-timeout = "${idleDpmsOffCmd}";
      on-resume = "${idleDpmsOnCmd}";
    }
    {
      timeout = 300;
      on-timeout = "${idleLockCmd}";
    }
    {
      timeout = 600;
      on-timeout = "${idleSuspendCmd}";
    }
  ];

  programs.mpv = {
    enable = true;
    config = {
      profile = "gpu-hq";
      vo = "gpu-next";
      gpu-api = "vulkan";
      hwdec = "auto-safe";
      glsl-shaders = modeA;
    };
    bindings = {
      "Ctrl+1" = mpvModeBinding modeA "Anime4K: Mode A (HQ)";
      "Ctrl+2" = mpvModeBinding modeB "Anime4K: Mode B (HQ)";
      "Ctrl+3" = mpvModeBinding modeC "Anime4K: Mode C (HQ)";
      "Ctrl+4" = mpvModeBinding modeAA "Anime4K: Mode A+A (HQ)";
      "Ctrl+5" = mpvModeBinding modeBB "Anime4K: Mode B+B (HQ)";
      "Ctrl+6" = mpvModeBinding modeCA "Anime4K: Mode C+A (HQ)";
      "Ctrl+0" = "no-osd change-list glsl-shaders clr \"\"; show-text \"GLSL shaders cleared\"";
    };
  };

  programs.obs-studio = {
    enable = true;
    plugins = with pkgs.obs-studio-plugins; [
      obs-pipewire-audio-capture
      obs-vkcapture
      obs-vaapi
      obs-backgroundremoval
      obs-wayland-hotkeys
    ];
  };

  home.packages = with pkgs; [
    # Browsers (Vivaldi/Helium/Tor Browser are already in programs.nix).
    google-chrome
    firefox

    # Creative / media.
    davinci-resolve
    blender
    gimp
    digikam
    musescore
    openutau
    vlc
    mkvtoolnix
    makemkv
    upscayl
    qbittorrent
    freetube
    spotify
    hydrus
    pear-desktop

    # Productivity / communication / utilities.
    obsidian
    slack
    bitwarden-desktop
    rpi-imager
    qdirstat
    anydesk
    cpu-x
    hardinfo2
    krename
    textExtractor
    plamoTranslate
    importWindowsFonts
  ];

  # Resident autostart equivalents of Windows `shell:startup`:
  # - screenpipe replaces Windrecorder (stores data on /mnt/data-d when mounted).
  # - Discord launches minimized to tray.
  # Touch `~/.config/galleria/disable-screenpipe` or `disable-discord-autostart`
  # to opt out without rebuilding.
  systemd.user.services = {
    screenpipe = {
      Unit = {
        Description = "Screenpipe continuous screen/OCR timeline (Windrecorder equivalent)";
        PartOf = [ "graphical-session.target" ];
        After = [ "graphical-session.target" ];
        ConditionPathExists = "!${config.xdg.configHome}/galleria/disable-screenpipe";
      };
      Service = {
        Type = "simple";
        ExecStart = "${screenpipeStart}/bin/galleria-screenpipe-start";
        Restart = "on-failure";
        RestartSec = 10;
      };
      Install.WantedBy = [ "graphical-session.target" ];
    };

    discord = {
      Unit = {
        Description = "Discord minimized autostart (Windows shell:startup equivalent)";
        PartOf = [ "graphical-session.target" ];
        After = [
          "graphical-session.target"
          "network-online.target"
        ];
        ConditionPathExists = "!${config.xdg.configHome}/galleria/disable-discord-autostart";
      };
      Service = {
        Type = "simple";
        ExecStart = "${pkgs.discord}/bin/Discord --start-minimized";
        Restart = "on-failure";
        RestartSec = 15;
      };
      Install.WantedBy = [ "graphical-session.target" ];
    };
  };

  # Galleria-only Hyprland binds for PowerToys TextExtractor (OCR) and
  # local PLaMo Translate (both verified conflict-free against hyprland.nix).
  wayland.windowManager.hyprland.extraConfig = lib.mkAfter ''
    -- PowerToys TextExtractor (region OCR -> clipboard) & local PLaMo Translate
    hl.bind("SUPER + SHIFT + T", hl.dsp.exec_cmd(${builtins.toJSON "${textExtractor}/bin/galleria-text-extractor"}), { dont_inhibit = true })
    hl.bind("SUPER + SHIFT + Y", hl.dsp.exec_cmd(${builtins.toJSON "${plamoTranslate}/bin/galleria-plamo-translate"}), { dont_inhibit = true })
  '';

  home.activation.seedGalleriaObsConfig = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    ${seedObsScript}/bin/galleria-seed-obs-config || true
  '';

  # Reference list of the Vivaldi extensions installed on the Windows
  # source machine (ID<TAB>name), for restoring/verifying them on
  # galleria. 24 entries were found on disk; the last-but-one is the
  # Vivaldi-bundled "Device Recovery Utility".
  xdg.configFile."galleria/vivaldi-extensions.txt".text = ''
    agjnjboanicjcpenljmaaigopkgdnihi	PreMiD
    apepechijpaheieelimdgbnjcecobhpp	Misstter
    cclelndahbckbenkjhflpdbgdldlbecc	Get cookies.txt LOCALLY
    chpodcedholiggcllnmmjlnghllddgmj	YouTubeLiveClock
    cofdbpoegempjloogbagkncekinflcnj	DeepL
    dapjbgnjinbpoindlpdmhochffioedbn	BuiltWith Technology Profiler
    dhdgffkkebhmkfjojejmpbldmpobfkfo	Tampermonkey
    ecanpcehffngcegjmadlcijfolapggal	IPvFoo
    eeanibgekifamcnnieknbhjcoocnpipe	コメント増量
    enlganfikppbjhabhkkilafmkhifadjd	Shadowban Scanner for Twitter / X
    fdpohaocaechififmbbbbbknoalclacl	GoFullPage - Full Page Screen Capture
    fngmhnnpilhplaeedifhccceomclgfbg	EditThisCookie
    fpnmgdkabkmnadcjpehmlllkndpkmiak	Wayback Machine
    gppongmhjkpfnbhagpmjfkannfbllamg	Wappalyzer - Technology profiler
    hoombieeljmmljlkjmnheibnpciblicm	Language Reactor
    ioijepjbllchodiajdakejdbjmdgggoj	PLaMo Translate - AI Browser Translator
    kdbmhfkmnlmbkgbabkdealhhbfhlmmon	SteamDB
    mhkngabolhbckfjpmjclhockpdclfppc	Return Tweet Source Label
    mjcecbpccklceljomllkhilglcdcncbh	Holodex Plus
    naipgebhooiiccifflecbffmnjbabdbh	HyperChat [Improved YouTube Chat]
    nngceckbapebfimnlniiiahkandclblb	Bitwarden Password Manager
    pachckjkecffpdphbpmfolblodfkgbhl	vidIQ Vision for YouTube
    pocpnlppkickgojjlmhdmidojbmbodfm	Device Recovery Utility (bundled with Vivaldi)
    ppgpbdnncfccljjkgfednccihjbakahd	DetailedTime
  '';
}
