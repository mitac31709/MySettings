# Host `ubuntu` Docker: daemon defaults and the containers managed by Nix
# (znc, Tailscale sidecar, ArchiveTeam Warriors, watchtower). docker compose stacks
# under ~/ (immich, dawarich, ntopng, FindSenryu4Discord, dosei-syncthing) are not managed here.
_:

let
  warriorBase = {
    image = "atdr.meo.ws/archiveteam/warrior-dockerfile:latest";
    environment = {
      DOWNLOADER = "mitac";
      SELECTED_PROJECT = "auto";
      CONCURRENT_ITEMS = "5";
    };
    labels."com.centurylinklabs.watchtower.enable" = "true";
    # The journald driver stores container stderr at priority err, so routine
    # DEBUG chatter filled `journalctl -p err` (about 9,000 lines in 3 days).
    # With "local", docker keeps the logs (`docker logs`), and the attached
    # `docker run` output still reaches the unit journal at normal priority.
    log-driver = "local";
  };
in
{
  # Docker + standalone `docker run` containers (compose stacks ~/ntopng and
  # ~/FindSenryu4Discord stay on `docker compose`; stopped apps stay backup-only).
  virtualisation.docker.enable = true;
  # Default log driver for containers started outside Nix (docker compose:
  # immich, dawarich, ntopng, ...). With journald, their stderr landed in
  # `journalctl -p err` (immich_postgres checkpoints every 5 minutes). "local"
  # keeps `docker logs` working with rotation (5 x 20MB per container).
  # Takes effect for a container the next time it is recreated.
  virtualisation.docker.daemon.settings.log-driver = "local";
  virtualisation.oci-containers = {
    backend = "docker";
    containers = {
      znc = {
        image = "znc:latest";
        user = "1000:1000";
        ports = [ "100.124.196.22:6697:6697/tcp" ];
        volumes = [ "/home/mitac/znc:/znc-data" ];
      };

      ts-ubuntu-at-exit = {
        image = "tailscale/tailscale:latest";
        # tailscaled logs every line to stderr; with journald that became about
        # 20,000 "err" lines in 3 days. See warriorBase.log-driver.
        log-driver = "local";
        ports = [ "8002:8001" ]; # Web UI for archiveteam-warrior-pi sharing this netns.
        capabilities = {
          NET_ADMIN = true;
          NET_RAW = true;
        };
        devices = [ "/dev/net/tun:/dev/net/tun" ];
        entrypoint = "/entrypoint.sh";
        volumes = [
          "/home/mitac/ts-ubuntu-at-exit/entrypoint.sh:/entrypoint.sh:ro"
          "ts-ubuntu-at-exit-state:/var/lib/tailscale"
        ];
      };

      archiveteam-warrior = warriorBase // {
        ports = [ "8001:8001" ];
      };

      archiveteam-warrior-pi = warriorBase // {
        extraOptions = [ "--network=container:ts-ubuntu-at-exit" ];
        dependsOn = [ "ts-ubuntu-at-exit" ];
      };

      watchtower = {
        image = "nickfedor/watchtower";
        cmd = [
          "--label-enable"
          "--cleanup"
          "--interval"
          "3600"
          "--include-restarting"
        ];
        volumes = [ "/var/run/docker.sock:/var/run/docker.sock" ];
        labels."com.centurylinklabs.watchtower.enable" = "true";
      };
    };
  };
}
