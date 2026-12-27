# OpenClaw desktop client (Tauri companion app + remote CLI/TUI).
# Local OpenClaw Gateway is NOT run on desktop hosts; clients connect remotely
# to the always-on GMKTek Gateway over Tailscale Serve HTTPS (:8445).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  openclawDir = "${config.home.homeDirectory}/.openclaw";
  openclawConfig = "${openclawDir}/openclaw.json";
  remoteUrl = "wss://gmktek.tail60de67.ts.net:8445";
in
{
  home.packages = [
    pkgs.openclaw-desktop
    pkgs.openclaw
  ];

  # Seed remote Gateway defaults in ~/.openclaw/openclaw.json without overwriting
  # user-configured tokens, credentials, or local overrides.
  home.activation.syncOpenClawRemoteConfig = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    _dir=${lib.escapeShellArg openclawDir}
    _cfg=${lib.escapeShellArg openclawConfig}
    _url=${lib.escapeShellArg remoteUrl}
    if [ ! -L "$_cfg" ]; then
      mkdir -p "$_dir"
      _existing='{}'
      if [ -f "$_cfg" ] && [ -s "$_cfg" ]; then
        _existing="$(${pkgs.jq}/bin/jq -c '.' "$_cfg" 2>/dev/null || echo '{}')"
      fi
      _merged="$(
        ${pkgs.jq}/bin/jq -c --arg url "$_url" '
          .gateway = (.gateway // {})
          | if (.gateway.mode // "") == "" then .gateway.mode = "remote" else . end
          | .gateway.remote = (.gateway.remote // {})
          | if (.gateway.remote.transport // "") == "" then .gateway.remote.transport = "direct" else . end
          | if (.gateway.remote.url // "") == "" then .gateway.remote.url = $url else . end
        ' <<<"$_existing"
      )"
      if [ ! -f "$_cfg" ] || ! ${pkgs.jq}/bin/jq -ne --argjson a "$_existing" --argjson b "$_merged" '$a == $b' >/dev/null; then
        _tmp="$(mktemp "$_dir/.openclaw.json.XXXXXX")"
        ${pkgs.jq}/bin/jq --indent 2 '.' <<<"$_merged" > "$_tmp"
        chmod 0600 "$_tmp"
        mv "$_tmp" "$_cfg"
      fi
    fi
  '';
}
