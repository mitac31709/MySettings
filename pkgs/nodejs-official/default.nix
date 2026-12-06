{
  lib,
  stdenv,
  fetchurl,
  autoPatchelfHook,
}:

# Upstream nodejs.org binary (not nixpkgs source-built Node).
# DeepSeek Harness needs this: node-addon-require-builtin only matches
# official Node 22 layouts; nixpkgs Node and Node 24 fail with Unsupported/no-getter.
stdenv.mkDerivation (finalAttrs: {
  pname = "nodejs-official";
  version = "22.19.0";

  src = fetchurl {
    url = "https://nodejs.org/dist/v${finalAttrs.version}/node-v${finalAttrs.version}-linux-x64.tar.xz";
    hash = "sha256-wGSa8Y5qJPb+VTWj6Gs0HdSajnERfItovelz74NPFvI=";
  };

  nativeBuildInputs = [ autoPatchelfHook ];
  buildInputs = [ stdenv.cc.cc ];

  installPhase = ''
    runHook preInstall
    mkdir -p $out
    cp -a . $out/
    runHook postInstall
  '';

  meta = {
    description = "Official Node.js 22 binary distribution from nodejs.org for DeepSeek Harness";
    homepage = "https://nodejs.org/";
    license = lib.licenses.mit;
    platforms = [ "x86_64-linux" ];
    mainProgram = "node";
    sourceProvenance = with lib.sourceTypes; [ binaryNativeCode ];
  };
})
