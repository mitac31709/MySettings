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
  lib,
  pkgs,
  flakeTarget ? "chromebook",
  ...
}:

let
  hyprctlBin = "${pkgs.hyprland}/bin/hyprctl";
  hyprlockBin = "${pkgs.hyprlock}/bin/hyprlock";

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
  ];

  # Reference list of the Vivaldi extensions installed on the Windows
  # source machine (ID<TAB>name), for restoring/verifying them on
  # galleria. 24 entries were found on disk; the last-but-one is the
  # Vivaldi-bundled "Device Recovery Utility", and one ID's manifest
  # could not be read (ACL denied on the source machine).
  xdg.configFile."galleria/vivaldi-extensions.txt".text = ''
    agjnjboanicjcpenljmaaigopkgdnihi	PreMiD
    apepechijpaheieelimdgbnjcecobhpp	Misstter
    cclelndahbckbenkjhflpdbgdldlbecc	Get cookies.txt LOCALLY
    chpodcedholiggcllnmmjlnghllddgmj	YouTubeLiveClock
    cofdbpoegempjloogbagkncekinflcnj	(unreadable name on source machine)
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
