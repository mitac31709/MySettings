# Declarative defaults/overrides for Cursor IDE writable JSON files.
# Keeps ~/.config/Cursor/User/settings.json and ~/.cursor/argv.json writable so
# in-app Settings changes work without EROFS, while reproducing declared keys.
{
  lib,
  pkgs,
  ...
}:

let
  cursorSettings = {
    "window.autoDetectColorScheme" = false;
    "cursor.composer.usageSummaryDisplay" = "always";
    "cursor.composer.queueManualSendBehavior2" = "steer";
    "cursor.composer.shouldChimeAfterChatFinishes" = true;
    "remote.SSH.remotePlatform" = {
      "172.18.43.172" = "linux";
    };
    "[typst]" = {
      "editor.wordWrap" = "on";
      "editor.formatOnSave" = true;
      "editor.defaultFormatter" = "myriad-dreamin.tinymist";
    };
    "tinymist.exportPdf" = "onSave";
    "tinymist.formatterMode" = "typstyle";
    "tinymist.systemFonts" = true;
  };

  cursorArgv = {
    "password-store" = "basic";
  };

  syncScript = pkgs.writeShellApplication {
    name = "cursor-sync-declared-config";
    runtimeInputs = [ pkgs.jsonc-merge ];
    text = ''
      settings_file="''${XDG_CONFIG_HOME:-$HOME/.config}/Cursor/User/settings.json"
      argv_file="$HOME/.cursor/argv.json"
      exec jsonc-merge \
        "$settings_file" '${builtins.toJSON cursorSettings}' \
        "$argv_file" '${builtins.toJSON cursorArgv}'
    '';
  };
in
{
  home.activation.syncCursorConfig = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    ${syncScript}/bin/cursor-sync-declared-config || true
  '';
}
