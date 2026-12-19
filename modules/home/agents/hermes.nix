# Hermes Agent CLI + Desktop (Nous Research).
# State lives in ~/.local/share/hermes; Desktop defaults to GMKTek over SSH.
{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:
let
  hermesHome = "${config.xdg.dataHome}/hermes";
  gmktekEntry = builtins.toJSON {
    id = "gmktek";
    kind = "ssh";
    label = "GMKTek";
    host = "gmktek.tail60de67.ts.net";
    user = "mitac";
    port = 22;
    keyPath = "${config.home.homeDirectory}/.ssh/id_wsl_builder";
    remoteHermesPath = "/run/current-system/sw/bin/hermes";
  };
in
{
  imports = [ inputs.hermes-agent.homeManagerModules.default ];

  programs.hermes-agent = {
    enable = true;
    desktop.enable = true;
  };

  services.hermes-agent.hermesHome = hermesHome;
  # Export HERMES_HOME to systemd --user / GUI apps (e.g. T3 Code launching `hermes acp`).
  systemd.user.sessionVariables.HERMES_HOME = config.services.hermes-agent.hermesHome;

  # ACP extra so `hermes acp` / `hermes-acp` work with T3 Code.
  services.hermes-agent.extraDependencyGroups = [ "acp" ];

  # Ensure Hermes Desktop's saved-gateways registry includes GMKTek (SSH via id_wsl_builder)
  # and sets it as primary when no remote primary is configured yet.
  home.activation.hermesDesktopGmktekConnection = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    _hermes_home=${lib.escapeShellArg hermesHome}
    _store="$_hermes_home/gateway-connections.json"
    _gmktek=${lib.escapeShellArg gmktekEntry}
    mkdir -p "$_hermes_home"
    if [ ! -f "$_store" ]; then
      _tmp="$(mktemp "$_hermes_home/.gateway-connections.XXXXXX")"
      ${pkgs.jq}/bin/jq -n --argjson gmk "$_gmktek" '{
        version: 2,
        revision: 1,
        primary: "gmktek",
        launchMode: "primary",
        lastUsed: "gmktek",
        connections: [
          { id: "local", kind: "local", label: "This device" },
          $gmk
        ]
      }' > "$_tmp"
      chmod 0600 "$_tmp"
      mv "$_tmp" "$_store"
    elif ! ${pkgs.jq}/bin/jq -e 'any(.connections[]?; .id == "gmktek")' "$_store" >/dev/null 2>&1; then
      _tmp="$(mktemp "$_hermes_home/.gateway-connections.XXXXXX")"
      if ${pkgs.jq}/bin/jq --argjson gmk "$_gmktek" '
        .revision = ((.revision // 0) + 1)
        | .connections = ((.connections // []) + [$gmk])
        | if (.primary // "local") == "local" then
            .primary = "gmktek" | .lastUsed = "gmktek"
          else . end
      ' "$_store" > "$_tmp"; then
        chmod 0600 "$_tmp"
        mv "$_tmp" "$_store"
      else
        rm -f "$_tmp"
      fi
    fi
  '';
}
