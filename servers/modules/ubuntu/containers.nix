# Host `ubuntu` Docker: daemon defaults and the containers managed by Nix
# (znc, ArchiveTeam Warrior, watchtower). docker compose stacks
# under ~/ (immich, dawarich, ntopng, FindSenryu4Discord, dosei-syncthing) are not managed here.
_:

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

      archiveteam-warrior = {
        image = "atdr.meo.ws/archiveteam/warrior-dockerfile:latest";
        environment = {
          DOWNLOADER = "mitac";
          SELECTED_PROJECT = "auto";
          CONCURRENT_ITEMS = "5";
        };
        ports = [ "8001:8001" ]; # Web UI.
        labels."com.centurylinklabs.watchtower.enable" = "true";
        # The journald driver stores container stderr at priority err, so routine
        # DEBUG chatter filled `journalctl -p err` (about 9,000 lines in 3 days).
        # With "local", docker keeps the logs (`docker logs`), and the attached
        # `docker run` output still reaches the unit journal at normal priority.
        log-driver = "local";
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
