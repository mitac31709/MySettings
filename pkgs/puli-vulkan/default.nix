{
  lib,
  stdenv,
  glslang,
  python3,
  vulkan-headers,
  vulkan-loader,
}:

let
  pyEnv = python3.withPackages (ps: [
    ps.numpy
    ps.tokenizers
    ps.jinja2
  ]);
in
stdenv.mkDerivation {
  pname = "puli-vulkan";
  version = "0.1.0";
  src = ./.;

  nativeBuildInputs = [
    glslang
    pyEnv
  ];

  buildInputs = [
    vulkan-headers
    vulkan-loader
  ];

  buildPhase = ''
    runHook preBuild
    mkdir -p build/shaders
    for s in rot512 tern_mv quant_mv; do
      glslangValidator -V --target-env vulkan1.2 "shaders/$s.comp" -o "build/shaders/$s.spv"
    done
    $CXX -O3 -std=c++17 -fPIC -shared -pthread pulivk.cpp -o build/libpulivk.so \
      -I${vulkan-headers}/include -L${vulkan-loader}/lib -lvulkan \
      -Wl,-rpath,${vulkan-loader}/lib
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p "$out/lib/puli-vulkan/shaders" "$out/bin"
    cp build/libpulivk.so "$out/lib/puli-vulkan/libpulivk.so"
    cp build/shaders/*.spv "$out/lib/puli-vulkan/shaders/"
    install -Dm755 puli_local.py "$out/lib/puli-vulkan/puli_local.py"
    install -Dm644 test_puli_vulkan.py "$out/lib/puli-vulkan/test_puli_vulkan.py"

    cat > "$out/bin/puli-local" <<EOF
    #!${pyEnv}/bin/python3
    import os, runpy
    os.environ.setdefault("PULI_VK_LIB", "$out/lib/puli-vulkan/libpulivk.so")
    os.environ.setdefault("PULI_VK_SPV_DIR", "$out/lib/puli-vulkan/shaders")
    runpy.run_path("$out/lib/puli-vulkan/puli_local.py", run_name="__main__")
    EOF
    chmod +x "$out/bin/puli-local"
    runHook postInstall
  '';

  meta = {
    description = "Local Intel iGPU / Vulkan Compute runner for Loyal Puli 1.5 30B";
    platforms = lib.platforms.linux;
    mainProgram = "puli-local";
  };
}
