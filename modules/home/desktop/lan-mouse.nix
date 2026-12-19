# Lan Mouse: software KVM across Windows (galleria-mitac) and vaio -> chromebook.
#
# This home-manager pin has no programs.lan-mouse module, and runtime pairing
# writes ~/.config/lan-mouse/config.toml (authorized_fingerprints / clients).
# Per-host private keys (lan-mouse.pem) live in agenix (`secrets/lan-mouse-<host>.pem.age`)
# and are symlinked via modules/home/core/secrets.nix; activation ensures the declared
# authorized_fingerprints and [[clients]] entries exist while keeping config.toml
# writable for GUI adjustments.
{
  lib,
  pkgs,
  flakeTarget ? "chromebook",
  ...
}:

let
  lanMouse = import ../../../lib/lan-mouse.nix;
  desiredFingerprints = lanMouse.authorizedFingerprints;
  desiredClients = lanMouse.clientsByHost.${flakeTarget} or [ ];

  ensureScript = pkgs.writeShellApplication {
    name = "lan-mouse-ensure-config";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gawk
      pkgs.jq
      pkgs.yq-go
    ];
    text = ''
      cfg="''${XDG_CONFIG_HOME:-$HOME/.config}/lan-mouse/config.toml"
      desired_fps='${builtins.toJSON desiredFingerprints}'
      desired_clients='${builtins.toJSON desiredClients}'

      parsed='{}'
      text_fps_json='[]'
      if [[ -f "$cfg" && -s "$cfg" ]]; then
        if raw_json="$(yq -p toml -o json '.' "$cfg" 2>/dev/null | jq -c 'if type == "object" then . else {} end' 2>/dev/null)" && [[ -n "$raw_json" ]]; then
          parsed="$raw_json"
        fi
        text_fps_json="$(
          awk '
            /^[[:space:]]*\[+[^\]]+\]+[[:space:]]*(#.*)?$/ {
              sec = $0
              sub(/^[[:space:]]*\[+/, "", sec)
              sub(/\]+[[:space:]]*(#.*)?$/, "", sec)
              gsub(/^[[:space:]]+|[[:space:]]+$/, "", sec)
              in_fp = (sec == "authorized_fingerprints")
              next
            }
            in_fp && /^[[:space:]]*"[^"]+"[[:space:]]*=/ {
              line = $0
              sub(/^[[:space:]]*"/, "", line)
              sub(/".*$/, "", line)
              print tolower(line)
            }
          ' "$cfg" | jq -Rsc 'split("\n") | map(select(length > 0))'
        )"
      fi

      missing_fps="$(
        jq -rn \
          --argjson desired "$desired_fps" \
          --argjson parsed "$parsed" \
          --argjson text_fps "$text_fps_json" \
          '
            (
              ((($parsed.authorized_fingerprints // {}) | if type == "object" then keys else [] end) | map(ascii_downcase))
              + $text_fps
            ) as $existing |
            $desired
            | to_entries[]
            | select((.key | ascii_downcase) as $k | ($existing | index($k)) == null)
            | "\"\(.key)\" = \(.value | tojson)"
          '
      )"

      missing_clients_toml="$(
        jq -rn \
          --argjson desired "$desired_clients" \
          --argjson parsed "$parsed" \
          '
            def fmt_toml:
              if type == "boolean" or type == "number" then tostring
              elif type == "string" then tojson
              elif type == "array" then "[ " + (map(fmt_toml) | join(", ")) + " ]"
              else error("Unsupported TOML value type: \(type)")
              end;
            def matches($ec; $t):
              if ($ec | type) != "object" then false
              elif ($t.hostname // "") != "" and ($ec.hostname // "") == $t.hostname then true
              else
                (($t.ips // []) as $tips | ($ec.ips // []) as $eips |
                  any($tips[]; . as $ip | ($eips | index($ip)) != null))
              end;
            (["hostname", "position", "ips", "port", "activate_on_startup"]) as $order |
            (($parsed.clients // []) | if type == "array" then . else [] end) as $existing |
            [
              $desired[]
              | . as $c
              | select(any($existing[]; matches(.; $c)) | not)
              | [
                  "[[clients]]",
                  ($order[] as $k | select($c | has($k)) | "\($k) = \($c[$k] | fmt_toml)"),
                  ($c | to_entries[] | select(.key as $k | ($order | index($k)) == null) | "\(.key) = \(.value | fmt_toml)")
                ]
              | join("\n")
            ]
            | join("\n\n")
          '
      )"

      if [[ -z "$missing_fps" && -z "$missing_clients_toml" ]]; then
        exit 0
      fi

      dir="$(dirname "$cfg")"
      mkdir -p "$dir"
      tmp="$(mktemp "$dir/.config.toml.XXXXXX")"
      trap 'rm -f "$tmp"' EXIT

      if [[ -f "$cfg" ]]; then
        cp "$cfg" "$tmp"
      else
        : >"$tmp"
      fi

      if [[ -n "$missing_fps" ]]; then
        tmp2="$(mktemp "$dir/.config.toml.XXXXXX")"
        if ! MISSING_FPS="$missing_fps" awk '
          BEGIN {
            n = 0
            section_start = 0
            section_end = 0
            in_fp = 0
          }
          {
            lines[++n] = $0
            if ($0 ~ /^[[:space:]]*\[+[^\]]+\]+[[:space:]]*(#.*)?$/) {
              sec = $0
              sub(/^[[:space:]]*\[+/, "", sec)
              sub(/\]+[[:space:]]*(#.*)?$/, "", sec)
              gsub(/^[[:space:]]+|[[:space:]]+$/, "", sec)
              if (in_fp && section_end == 0) {
                section_end = n - 1
              }
              in_fp = (sec == "authorized_fingerprints")
              if (in_fp && section_start == 0) {
                section_start = n
              }
            }
          }
          END {
            if (section_start == 0) {
              for (i = 1; i <= n; i++) print lines[i]
              if (n > 0 && lines[n] ~ /[^[:space:]]/) print ""
              print "[authorized_fingerprints]"
              print ENVIRON["MISSING_FPS"]
            } else {
              if (section_end == 0) section_end = n
              insert_after = section_end
              while (insert_after > section_start && lines[insert_after] !~ /[^[:space:]]/) {
                insert_after--
              }
              for (i = 1; i <= insert_after; i++) print lines[i]
              print ENVIRON["MISSING_FPS"]
              for (i = insert_after + 1; i <= n; i++) print lines[i]
            }
          }
        ' "$tmp" >"$tmp2"; then
          rm -f "$tmp2"
          exit 1
        fi
        mv "$tmp2" "$tmp"
      fi

      if [[ -n "$missing_clients_toml" ]]; then
        if [[ -s "$tmp" ]] && tail -n 1 "$tmp" | awk 'NF { exit 0 } { exit 1 }'; then
          printf '\n' >>"$tmp"
        fi
        printf '%s\n' "$missing_clients_toml" >>"$tmp"
      fi

      if [[ -f "$cfg" ]] && cmp -s "$cfg" "$tmp"; then
        exit 0
      fi

      chmod 0600 "$tmp"
      mv "$tmp" "$cfg"
      trap - EXIT
    '';
  };
in
{
  home.packages = [ pkgs.lan-mouse ];

  home.activation.ensureLanMouseConfig = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    ${ensureScript}/bin/lan-mouse-ensure-config || true
  '';

  # On-demand only: no Install.WantedBy so lan-mouse does not auto-start or arm
  # xdg-desktop-portal-hyprland input-capture barriers until explicitly started
  # (`systemctl --user start lan-mouse` or the Hyprland menu).
  systemd.user.services.lan-mouse = {
    Unit = {
      Description = "Lan Mouse (software KVM)";
      After = [ "graphical-session.target" ];
      BindsTo = [ "graphical-session.target" ];
      StartLimitIntervalSec = 30;
      StartLimitBurst = 3;
    };
    Service = {
      ExecStart = "${pkgs.lan-mouse}/bin/lan-mouse daemon";
      Restart = "on-failure";
      RestartSec = 2;
    };
  };
}
