#!/usr/bin/env bash
# Print the toplevel .drv of every host without building anything.
# Use it before and after a refactor: the same .drv means the same system.
# configurationRevision (the git commit) is pinned so commits alone do not count as a change.
#
#   scripts/eval-hosts.sh > /tmp/before.txt   # on the old commit
#   scripts/eval-hosts.sh > /tmp/after.txt    # on the new commit
#   diff /tmp/before.txt /tmp/after.txt
#
# For a host whose .drv changed, `nix run nixpkgs#nix-diff -- OLD.drv NEW.drv` shows why.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

evalHost() {
  local url=$1 host=$2
  nix eval --impure --raw --expr "
    let
      flake = builtins.getFlake \"$url\";
      sys = flake.nixosConfigurations.$host.extendModules {
        modules = [ ({ lib, ... }: { system.configurationRevision = lib.mkForce \"pinned\"; }) ];
      };
    in sys.config.system.build.toplevel.drvPath"
}

for host in $(nix eval --json "path:$root#nixosConfigurations" --apply 'builtins.attrNames' | tr -d '[]"' | tr ',' ' '); do
  [[ $host == mitac ]] && continue # alias of chromebook
  printf '%s %s\n' "$host" "$(evalHost "git+file://$root" "$host")"
done
for host in ubuntu raspberrypi; do
  printf '%s %s\n' "$host" "$(evalHost "git+file://$root?dir=servers" "$host")"
done
