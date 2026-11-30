# Unified Rofi password and confirmation prompts (Askpass, Pinentry, Polkit) in Go.
{
  lib,
  buildGoModule,
  makeWrapper,
  rofi,
  pinentry-curses,
  systemd,
  coreutils,
}:

buildGoModule {
  pname = "rofi-prompt";
  version = "0.2.0";

  src = ./.;
  vendorHash = null;

  nativeBuildInputs = [ makeWrapper ];

  postInstall = ''
    mkdir -p "$out/libexec" "$out/share/rofi-prompt"
    mv "$out/bin/rofi-prompt" "$out/libexec/rofi-prompt"
    install -Dm644 password.rasi "$out/share/rofi-prompt/password.rasi"

    for mode in askpass pinentry polkit; do
      makeWrapper "$out/libexec/rofi-prompt" "$out/bin/rofi-$mode" \
        --set ROFI_PROMPT_MODE "$mode" \
        --set ROFI_PROMPT_THEME "$out/share/rofi-prompt/password.rasi" \
        --set ROFI_BIN "${lib.getExe rofi}" \
        --set PINENTRY_CURSES_BIN "${lib.getExe pinentry-curses}" \
        --prefix PATH : "${
          lib.makeBinPath [
            rofi
            pinentry-curses
            systemd
            coreutils
          ]
        }"
    done
  '';

  meta = {
    description = "Unified Rofi prompt for SSH/sudo askpass, Assuan pinentry, and cmd-polkit";
    platforms = lib.platforms.linux;
    mainProgram = "rofi-pinentry";
  };
}
