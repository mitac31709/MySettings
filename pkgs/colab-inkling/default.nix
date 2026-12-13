{
  lib,
  python3,
  stdenvNoCC,
}:

stdenvNoCC.mkDerivation {
  pname = "colab-inkling";
  version = "1.0.0";
  src = ./.;

  nativeBuildInputs = [ python3 ];

  doCheck = true;
  checkPhase = ''
    runHook preCheck
    python3 -m unittest discover -s . -p 'test_*.py' -v
    runHook postCheck
  '';

  installPhase = ''
    runHook preInstall
    install -Dm755 colab_inkling.py "$out/bin/colab-inkling"
    patchShebangs "$out/bin/colab-inkling"
    runHook postInstall
  '';

  meta = {
    description = "On-demand Google Colab Inkling 2 Mini OpenAI-compatible proxy and CLI";
    platforms = lib.platforms.unix;
    mainProgram = "colab-inkling";
  };
}
