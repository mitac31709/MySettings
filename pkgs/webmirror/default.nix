# WebMirror: Linux/NixOS port of the Windows GALLERIA_MITAC static mirror server
# (C:\Users\Mitac\.webmirror\server.py) and HTTrack batch tools
# (D:\Web\_tools\{fetch-new.ps1, make-index.ps1, merge-cache.py}).
{
  lib,
  stdenvNoCC,
  makeWrapper,
  python3,
  httrack,
  procps,
}:

stdenvNoCC.mkDerivation {
  pname = "webmirror";
  version = "1.0.0";

  src = ./.;
  dontBuild = true;

  nativeBuildInputs = [ makeWrapper ];

  doCheck = true;
  checkPhase = ''
    runHook preCheck
    ${python3}/bin/python3 -m unittest discover -s "$src" -p 'test_*.py' -v
    runHook postCheck
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p "$out/lib/webmirror" "$out/bin"
    install -m 0644 server.py merge_cache.py make_index.py fetch_new.py "$out/lib/webmirror/"

    makeWrapper ${python3}/bin/python3 "$out/bin/webmirror-server" \
      --add-flags "-u $out/lib/webmirror/server.py" \
      --prefix PATH : "${lib.makeBinPath [ procps ]}"

    makeWrapper ${python3}/bin/python3 "$out/bin/webmirror-fetch" \
      --add-flags "$out/lib/webmirror/fetch_new.py" \
      --prefix PATH : "${lib.makeBinPath [ httrack ]}"

    makeWrapper ${python3}/bin/python3 "$out/bin/webmirror-make-index" \
      --add-flags "$out/lib/webmirror/make_index.py"

    makeWrapper ${python3}/bin/python3 "$out/bin/webmirror-merge-cache" \
      --add-flags "$out/lib/webmirror/merge_cache.py"
    runHook postInstall
  '';

  meta = {
    description = "Read-only Basic-Auth static web mirror server and HTTrack batch tools";
    license = lib.licenses.mit;
    mainProgram = "webmirror-server";
    platforms = lib.platforms.linux;
  };
}
