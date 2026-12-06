# DeepSeek Harness (dsh / dsh-tui) wrappers pinned to official Node.js 22.19.0.
#
# @deepseek-ai/dsh relies on node-addon-require-builtin, which fails with
# Unsupported/no-getter on nixpkgs Node and Node 24. Placing these wrappers at
# the front of home.sessionPath keeps dsh / dsh-tui / dst working even after
# `npm install -g` recreates symlinks in ~/.local/share/npm-global/bin.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  dshHome = "${config.xdg.dataHome}/dsh";
  npmGlobalDir = "${config.xdg.dataHome}/npm-global";
  npmRcPath = "${config.xdg.configHome}/npm/npmrc";
  dshNode = pkgs.nodejs-official;

  mkEntryWrapper = name: moduleSubpath: installPkg: ''
    cat > "$out/bin/${name}" <<EOF
    #!${pkgs.bash}/bin/bash
    set -euo pipefail
    self_dir="\$(cd -- "\$(dirname -- "\$(readlink -f -- "\$0")")" && pwd -P)"
    export DSH_HOME="\''${DSH_HOME:-${dshHome}}"
    export NPM_CONFIG_USERCONFIG="\''${NPM_CONFIG_USERCONFIG:-${npmRcPath}}"
    export PATH="\$self_dir:${dshNode}/bin:${pkgs.pnpm}/bin:${npmGlobalDir}/bin:\$PATH"
    entry="${npmGlobalDir}/lib/node_modules/${moduleSubpath}"
    if [ ! -r "\$entry" ]; then
      printf '%s: not installed at %s\n' '${name}' "\$entry" >&2
      printf 'Install with: npm i -g %s\n' '${installPkg}' >&2
      exit 1
    fi
    exec "${dshNode}/bin/node" "\$entry" "\$@"
    EOF
    chmod 0755 "$out/bin/${name}"
  '';

  dshWrappers =
    pkgs.runCommandLocal "dsh-wrappers"
      {
        nativeBuildInputs = [ pkgs.shellcheck ];
      }
      ''
        mkdir -p "$out/bin"
        ${mkEntryWrapper "dsh" "@deepseek-ai/dsh/lib/bin.js" "@deepseek-ai/dsh"}
        ${mkEntryWrapper "dsh-tui" "@deepseek-harness-tui/dsh-tui/bin/dsh-tui.js"
          "@deepseek-harness-tui/dsh-tui"
        }
        ln -s dsh-tui "$out/bin/dst"

        cat > "$out/bin/dsh-ja-patch" <<EOF
        #!${pkgs.bash}/bin/bash
        set -euo pipefail
        export DSH_HOME="\''${DSH_HOME:-${dshHome}}"
        export PATH="${dshNode}/bin:${pkgs.pnpm}/bin:${npmGlobalDir}/bin:\$PATH"
        patcher="\$DSH_HOME/localizations/dsh-tui-ja/install.sh"
        if [ ! -x "\$patcher" ]; then
          printf 'dsh-ja-patch: not found or not executable: %s\n' "\$patcher" >&2
          exit 1
        fi
        exec "\$patcher" "\$@"
        EOF
        chmod 0755 "$out/bin/dsh-ja-patch"

        shellcheck "$out/bin/dsh" "$out/bin/dsh-tui" "$out/bin/dsh-ja-patch"
      '';
in
{
  home.packages = [
    dshWrappers
  ];

  # Prepend before npm-global/bin so `npm i -g` cannot shadow the Node 22 wrappers.
  home.sessionPath = lib.mkBefore [
    "${dshWrappers}/bin"
  ];
}
