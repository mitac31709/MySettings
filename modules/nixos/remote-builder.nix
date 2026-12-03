# Offload Nix builds to WSL2 on the LAN Windows box (Tailscale: galleria-mitac).
# Disabled by default (`distributedBuilds = false`) so ordinary builds stay
# local and never stall waiting on a powered-off host. `/etc/nix/machines`,
# the SSH Host entry, and the agenix key stay wired up so builds can opt in
# explicitly via `rebuild --remote` or `--builders @/etc/nix/machines`.
#
# One-time on the builder: Nix + sshd (port 2222), this host's pubkey in
# authorized_keys, user in trusted-users. Key is decrypted via agenix at
# `/run/agenix/id-wsl-builder-{root,user}` (passphrase-less; nix-daemon cannot prompt).
#
# nix.conf `connect-timeout` applies only to HTTP substituters (curl), not to
# SSH builders (NixOS/nix#7459). The Host block and NIX_SSHOPTS cap each SSH
# attempt so an opted-in build fails over in seconds if GALLERIA is offline.

{ config, ... }:

let
  rootBuilderKey = config.age.secrets."id-wsl-builder-root".path or null;
  userBuilderKey = config.age.secrets."id-wsl-builder-user".path or null;
  # Keep extraConfig and the daemon's ssh opts in lockstep.
  sshTimeoutOpts = {
    ConnectTimeout = 5;
    ConnectionAttempts = 1;
    ServerAliveInterval = 5;
    ServerAliveCountMax = 3;
  };
  nixSshOpts = builtins.concatStringsSep " " (
    map (name: "-o ${name}=${toString sshTimeoutOpts.${name}}") (builtins.attrNames sshTimeoutOpts)
  );
in
{
  # Tailscale MagicDNS is unreliable while Cloudflare WARP owns resolv.conf;
  # pin the stable CGNAT address (galleria-mitac). Include the IP in Host so
  # a direct ssh to 100.102.102.53 also gets the timeout.
  programs.ssh.extraConfig = ''
    Host wsl-builder galleria-mitac 100.102.102.53
      HostName 100.102.102.53
      Port 2222
      User mitac
      ConnectTimeout ${toString sshTimeoutOpts.ConnectTimeout}
      ConnectionAttempts ${toString sshTimeoutOpts.ConnectionAttempts}
      ServerAliveInterval ${toString sshTimeoutOpts.ServerAliveInterval}
      ServerAliveCountMax ${toString sshTimeoutOpts.ServerAliveCountMax}
      ${
        if userBuilderKey != null then
          "IdentityFile ${userBuilderKey}\n  IdentitiesOnly yes"
        else
          "# (waiting for secrets/id-wsl-builder.age)"
      }
  '';

  # nix-daemon SSHes as root; NIX_SSHOPTS is appended even if Host matching misses.
  systemd.services.nix-daemon.environment.NIX_SSHOPTS = nixSshOpts;

  nix = {
    # Opt-in only: NixOS writes `builders =` in nix.conf while still generating
    # `/etc/nix/machines`, so callers can enable it per invocation with
    # `--builders @/etc/nix/machines` (e.g. `rebuild --remote`).
    distributedBuilds = false;
    settings = {
      # Allow wheel users (e.g. `nh` / `nix build` via `rebuild --remote`) to
      # pass `--builders @/etc/nix/machines` to nix-daemon.
      trusted-users = [ "@wheel" ];
      builders-use-substitutes = true;
      # Fail over to local builds quickly when WSL is asleep / offline.
      # Affects substituters (curl) only; SSH timeouts are set above.
      connect-timeout = 5;
      # If a substituter cannot be reached, build from source instead of failing.
      fallback = true;
    };

    buildMachines =
      if rootBuilderKey != null then
        [
          {
            hostName = "wsl-builder";
            sshUser = "mitac";
            sshKey = rootBuilderKey;
            system = "x86_64-linux";
            # WSL is not NixOS; ssh-ng often breaks on non-interactive PATH.
            protocol = "ssh";
            maxJobs = 8;
            speedFactor = 2;
            # Omit kvm: nested virt in WSL is hit-or-miss.
            supportedFeatures = [
              "big-parallel"
              "nixos-test"
            ];
            # ssh-keyscan -p 2222 -t ed25519 galleria-mitac
            publicHostKey = "AAAAC3NzaC1lZDI1NTE5AAAAID+Dgx7oDIHOa5CPTkDbeGqIjGsCf2evYSI/pRIjz7H0";
          }
        ]
      else
        [ ];
  };
}
