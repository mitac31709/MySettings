# Recipient rules for server agenix secrets (`servers/secrets/`).
# Uses the same master public key as the desktop repo (`master-pubkey.txt`;
# private key in Bitwarden item `agenix-master-key` -> `/etc/agenix/master.key`).
let
  raw = if builtins.pathExists ./master-pubkey.txt then builtins.readFile ./master-pubkey.txt else "";
  lines = builtins.filter builtins.isString (builtins.split "\n" raw);
  stripWs =
    s:
    let
      m = builtins.match "^[ \t\r]*(.*[^ \t\r])[ \t\r]*$" s;
    in
    if m == null then "" else builtins.head m;
  masterKeys = builtins.filter (l: l != "" && builtins.substring 0 1 l != "#") (map stripWs lines);
in
{
  "restic-home-password.age".publicKeys = masterKeys;
  "rclone-conf.age".publicKeys = masterKeys;
  "gh-hosts.yml.age".publicKeys = masterKeys;
  "ubuntu-win-credentials.age".publicKeys = masterKeys;
  "ubuntu-zstdvpn-env.age".publicKeys = masterKeys;
}
