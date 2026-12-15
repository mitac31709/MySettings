# NDL sign-in relay for ndl-mcp (https://github.com/mitac31709/ndl-mcp, Cloudflare Workers).
#
# NDL Digital Collections' AWS WAF challenges sign-in requests from data-center IPs (Workers), but not
# from this home line (checked 2026-12-15). ndl-mcp therefore sends only its two sign-in requests
# (login, e-mailed-code check) through this service; tokens, page images and search stay on Workers.
#
# - Listens on 127.0.0.1:9130 only. It is published with Tailscale Funnel by hand (see
#   docs/ndl-login-relay.md); this module does not open any port or enable Funnel.
# - The NDL user ID / password and the HMAC key shared with Workers come from agenix through systemd
#   LoadCredential, so the DynamicUser service can read them and nothing else can.
# - The whole module is a no-op until all three .age files exist, so rebuilding before the secrets are
#   added keeps working.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  secretsDir = ../../../secrets;
  port = 9130;

  # agenix secret name -> systemd credential name read by relay.mjs
  credentials = {
    "ndl-relay-user-id" = "ndl-user-id";
    "ndl-relay-password" = "ndl-password";
    "ndl-relay-hmac-key" = "hmac-key";
  };
  hasAll = lib.all (n: builtins.pathExists (secretsDir + "/${n}.age")) (lib.attrNames credentials);
in
lib.mkIf hasAll {
  age.secrets = lib.mapAttrs (n: _: {
    file = secretsDir + "/${n}.age";
    owner = "root";
    group = "root";
    mode = "0400";
  }) credentials;

  systemd.services.ndl-login-relay = {
    description = "NDL sign-in relay for ndl-mcp (login and e-mailed code only)";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    environment = {
      RELAY_HOST = "127.0.0.1";
      RELAY_PORT = toString port;
      # NDL sends at most a few codes a day; these caps protect the account from lock-out.
      RELAY_LOGIN_LIMIT = "5";
      RELAY_VERIFY_LIMIT = "10";
    };
    serviceConfig = {
      ExecStart = "${lib.getExe pkgs.nodejs} ${./relay.mjs}";
      LoadCredential = lib.mapAttrsToList (n: c: "${c}:${config.age.secrets.${n}.path}") credentials;
      DynamicUser = true;
      StateDirectory = "ndl-login-relay"; # usage.json (daily counters)
      Restart = "on-failure";
      RestartSec = 5;
      UMask = "0077";

      # Hardening (Node's JIT needs writable+executable memory, so MemoryDenyWriteExecute stays off).
      NoNewPrivileges = true;
      CapabilityBoundingSet = "";
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectKernelLogs = true;
      ProtectControlGroups = true;
      ProtectClock = true;
      ProtectHostname = true;
      ProtectProc = "invisible";
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
        "AF_UNIX"
      ];
      RestrictNamespaces = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      LockPersonality = true;
      SystemCallArchitectures = "native";
    };
  };
}
