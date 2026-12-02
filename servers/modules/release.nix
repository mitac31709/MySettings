# Server-only milestone label (independent of desktop modules/nixos/release.nix).
{ ... }:

{
  system.nixos.tags = [ "ubuntu-restic-pgdump" ];
}
