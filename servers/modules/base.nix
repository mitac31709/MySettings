# Shared NixOS base for headless server hosts in `servers/`.
# Intentionally decoupled from the desktop flake (`../modules/nixos/*`).
{
  config,
  pkgs,
  lib,
  flakeTarget ? "ubuntu",
  ...
}:
let
  hasBtrfs = lib.any (fs: (fs.fsType or null) == "btrfs") (lib.attrValues config.fileSystems);
in
{
  imports = [
    ./secrets.nix
  ];

  boot.loader.limine = {
    enable = true;
    efiSupport = true;
    maxGenerations = 10;
  };
  boot.loader.efi.canTouchEfiVariables = true;

  services.btrfs.autoScrub = lib.mkIf hasBtrfs {
    enable = true;
    interval = "monthly";
  };

  networking.hostName = lib.mkDefault flakeTarget;

  systemd.oomd = {
    enable = true;
    enableRootSlice = true;
    enableSystemSlice = true;
    enableUserSlices = true;
  };

  services.journald.settings.Journal = {
    SystemMaxUse = "1G";
    RuntimeMaxUse = "100M";
  };

  time.timeZone = "Asia/Tokyo";
  services.timesyncd.enable = true;

  i18n.defaultLocale = lib.mkDefault "en_US.UTF-8";

  nix.settings = {
    experimental-features = [
      "nix-command"
      "flakes"
    ];
  };

  users.users.mitac = {
    isNormalUser = true;
    description = "mitac";
    linger = true;
    extraGroups = [
      "wheel"
      "systemd-journal"
    ];
  };

  environment.systemPackages =
    with pkgs;
    [
      vim
      git
      wget
      curl
      iperf3
    ]
    ++ lib.optionals hasBtrfs [ compsize ];

  services.tailscale = {
    enable = true;
    extraSetFlags = lib.mkDefault [ "--operator=mitac" ];
  };

  hardware.enableRedistributableFirmware = true;

  programs.ssh.knownHosts =
    let
      knownHostSpecs = {
        galleria-mitac-wsl = {
          hostNames = [
            "[galleria-mitac]:2222"
            "[100.102.102.53]:2222"
          ];
          keys = {
            ed25519 = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAID+Dgx7oDIHOa5CPTkDbeGqIjGsCf2evYSI/pRIjz7H0";
            ecdsa = "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBFLPfYzIfOIyrYtT8tObRvQO1vb/XMCTkcNUs4PnviQ4iVJ6BRxLScfMAYikqlyeVTcCzNEy+FQ3/kFTBd92LSY=";
            rsa = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQDfpApYB38avxk4++jCX2neAP6Yv4/oKafbO2ROlTVilSXGookWRRv5TM7W2bq0TstgKd0P7Jvg/Q1U9WzssAGNzdgWsCAYKeMItcxsx2V6WRTs/GFaduPCnPSlqovFjLG6gHzXUXAnaWc2eT78tPfFsLPCVscv1s3jrakHcUMOJDcX1IaThlrPsSNVRJ/IZC4SUi2M3JWWNi16y/LX5WHLV9YTFBy9D6pJnf8+/llDK3Q0J/5daOHscTTrVuP/6i1eAK9dlcUJqcGyW0qcnPCH5RfPaY5ezBYjhjHefgjOS8P9nK3lqD0r4dEKX2wupZ2GFF8TDAYAqncAozjx+9LJCo5VMTbcqkSqUFFfIOqybg3wCv8UvIdVjlKQf98v4POPWhPuyijgsHCO0+ICuiLoHs/7P8/yKs3GpEC/W/7jZqbYao0X2jRxmSUjER1YolYiUegR6a/Tye4QwUjSDWxK2DmTSonF1rfyAugY7MyJE+h2Zte49Jb1JYxmdPLJ07k=";
          };
        };
        ubuntu = {
          hostNames = [
            "100.124.196.22"
            "ubuntu"
          ];
          keys = {
            ed25519 = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHSTbPRFFlZw/Lc0o4CPsaSZpFNnP2/+B67QuwcWkSEH";
            ecdsa = "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBOy8Dq6p16YoLs701NKMCp3p9vWeWyn+t97uJMTOdcH+K/qIRPxlY5mjCgDJK4Vxt3Fgap6tZZldbRCGECDGfTA=";
            rsa = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQCy0KxAon1lH6rjQKYFzPM9eOQ+y9Rd+aNlSiq7JhwrUd9qhxRpl0yRJA1DfC/Vbt9EgpWFAgSlh+NW9hdzYfr80jS8h/xrUUsMwoP4Sxb1FLtdqW3DTt3c/uuMdkNjpG0PDNdomHyfxU5HZUBwRmWU7Kyfx1whYQEF+RPJxI/BiXxmyfbQ97HlOG+oggaufH7Amoeqv3UXgfggA9xLONjmyeo7/TXYZKzvjyEN6yElgjI0zAzigz79OzQsqLHYllMTYsoTlY9v1oDjU8yGACDbUsYOqN08g0tTsPIDRDb4e81HdQJ3T/tNw2JvwcjR+wZJLjK1D9HbzpIIEiIqnDIg2PTuFAQBu9Prlm63QnLFytSbEGBhUWqkFYZv+3HjSuwSJxGVZozaTMG4LpyFGql+Iv2ZJASqMBgMd/U56JXc+yAPdx0pg65coHRYcqfjH9+3RlHYW62V1x/ShLuMTyKx4/BE8Uy9B2+jcqGBfbuYLR+Mk1RBiI4A59JdYvl8tAc=";
          };
        };
        raspberrypi = {
          hostNames = [
            "100.71.240.112"
            "raspberrypi"
            "172.18.46.146"
          ];
          keys = {
            ed25519 = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJvCFYDYl5bZWqCpJzrjKzrnJSk2mjGQJ/1xHad1PvsN";
            ecdsa = "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBBeL6WwcmX4K/r5aY6Lhh2kyj3ri82rqjlWvYEmNTIQq/JZIjE8ra2+0gm38cG99LwdVDAXtBV6tsJb8vhCKJLw=";
            rsa = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQCcPNwgD4BRwMxXcBEWxyXMvMH18IQPXhQ1x4xt0mruJYfH7i0ZB0bwWeKXpLL0tvCcfRFtMRV+JJa2ilyLE8W3SVu1WXhpQab1F/uFqa+Ck6pY3XWj+kb42nkpRxXNVmmv3RFYLPQTaWeuq71lD5WXa4RsIvHsM4RxvlxdojNxYz8dxc3HM58onAZLHYZ6JfZxDwAuXV6zM5+m6L+jbZi1jipsLOSa/pDm1/JlZYNwsLlbCavp50r+fGZjSGCexXgfHiR0D5GuLYV7jw+VIewuWzEHff7SwUyyojrUSdThbWpQs1QLMxe9ecUxzBQfTavEHecL19DnpzMRSc21SUUGdfOI56I8rhcIZGmtx14d+th3cesxp6ToM4Ehn8+cAvP21JRlxbkKKI5lOKcwSwsWtYa6XnPf2n9NfMPO/NUknu/12K7eZhrIskTv44YuYhcUCeNE/HQNgQ7r1cgG+thmLxU6s8Jnfs72jIBc7MEPgHnrdWgC7KgjCOwCioeOBG0=";
          };
        };
      };
    in
    pkgs.lib.concatMapAttrs (
      host: spec:
      pkgs.lib.mapAttrs' (algo: key: {
        name = "${host}-${algo}";
        value = {
          inherit (spec) hostNames;
          publicKey = key;
        };
      }) spec.keys
    ) knownHostSpecs;
}
