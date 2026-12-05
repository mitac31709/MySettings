# Unified visual design system for the Wayland desktop ("Nocturne Slate").
# Shared across Hyprland, Niri, Hyprlock, Hyprpaper, Rofi, Ghostty, Satty,
# and Fcitx5 (Meltype).
let
  palette = {
    # Surfaces
    bg = "#0d1117";
    bgHex = "0d1117";

    surface = "#131922";
    surfaceRgb = "19, 25, 34";
    surfaceHex = "131922";

    surfaceAlt = "#1a2330";
    surfaceHover = "#222e3f";

    # Borders
    border = "#263344";
    borderHex = "263344";
    borderStrong = "#35475e";

    # Typography
    fg = "#e8eef5";
    fgHex = "e8eef5";

    fgSecondary = "#a3b1c2";
    fgSecondaryHex = "a3b1c2";

    fgMuted = "#637286";
    fgMutedHex = "637286";

    # Accents (Glacial Teal -> Arctic Sky gradient)
    accent = "#56d4c8";
    accentHex = "56d4c8";

    accentAlt = "#4ea8de";
    accentAltHex = "4ea8de";

    accentSoft = "#16333a";
    accentSoftHex = "16333a";

    # Semantic status colors
    success = "#6ee7b7";
    warning = "#f2b866";
    warningHex = "f2b866";
    danger = "#f07178";
    dangerHex = "f07178";
    dangerSoft = "#3b1c24";
  };

  font = {
    mono = "JetBrainsMono Nerd Font";
  };

  radius = {
    window = 10;
    bar = 10;
    popup = 12;
    control = 8;
    pill = 7;
  };

  # Procedural 1280x720 minimal slate-aurora wallpaper (C++20 + zlib,
  # deterministic, smooth atmospheric glow + subtle ordered dither to avoid banding).
  mkWallpaper =
    pkgs:
    pkgs.runCommandCC "nocturne-slate-wallpaper.png"
      {
        buildInputs = [ pkgs.zlib ];
      }
      ''
        cat >gen.cpp <<'CPP'
        #include <zlib.h>
        #include <array>
        #include <cmath>
        #include <cstdint>
        #include <cstdio>
        #include <fstream>
        #include <string_view>
        #include <vector>

        namespace {

        void pushBE32(std::vector<uint8_t>& out, uint32_t v) {
          out.push_back(static_cast<uint8_t>((v >> 24) & 0xFF));
          out.push_back(static_cast<uint8_t>((v >> 16) & 0xFF));
          out.push_back(static_cast<uint8_t>((v >> 8) & 0xFF));
          out.push_back(static_cast<uint8_t>(v & 0xFF));
        }

        void appendChunk(std::vector<uint8_t>& png,
                         std::string_view tag,
                         const uint8_t* data,
                         size_t len) {
          pushBE32(png, static_cast<uint32_t>(len));
          png.insert(png.end(), tag.begin(), tag.end());
          if (len > 0) png.insert(png.end(), data, data + len);
          uLong crc = crc32(0L, Z_NULL, 0);
          crc = crc32(crc, reinterpret_cast<const Bytef*>(tag.data()),
                      static_cast<uInt>(tag.size()));
          if (len > 0) {
            crc = crc32(crc, reinterpret_cast<const Bytef*>(data),
                        static_cast<uInt>(len));
          }
          pushBE32(png, static_cast<uint32_t>(crc));
        }

        uint8_t clampByte(double v) {
          if (v < 0.0) return 0;
          if (v > 255.0) return 255;
          return static_cast<uint8_t>(static_cast<int>(v));
        }

        }  // namespace

        int main(int argc, char** argv) {
          if (argc != 2) return 2;

          constexpr int W = 1280;
          constexpr int H = 720;
          constexpr int bayer4[4][4] = {
              {0, 8, 2, 10},
              {12, 4, 14, 6},
              {3, 11, 1, 9},
              {15, 7, 13, 5},
          };

          double bayer[4][4];
          for (int r = 0; r < 4; ++r)
            for (int c = 0; c < 4; ++c) bayer[r][c] = (bayer4[r][c] / 16.0) - 0.5;

          std::vector<double> xs(W), dx1Sq(W), dx2Sq(W), dx3Sq(W), ribbonY(W), ribbon2Y(W);
          for (int x = 0; x < W; ++x) {
            const double nx = static_cast<double>(x) / (W - 1);
            xs[x] = nx;
            dx1Sq[x] = (nx - 0.18) * (nx - 0.18) * 1.15;
            dx2Sq[x] = (nx - 0.84) * (nx - 0.84) * 1.05;
            dx3Sq[x] = (nx - 0.52) * (nx - 0.52) * 0.70;
            ribbonY[x] = 0.56 + 0.08 * std::sin(nx * 3.8 + 0.6) - 0.05 * nx;
            ribbon2Y[x] = 0.49 + 0.06 * std::sin(nx * 3.2 - 0.8) + 0.04 * nx;
          }

          constexpr double baseR = 11.0, baseG = 15.0, baseB = 22.0;
          std::vector<uint8_t> raw(static_cast<size_t>(H) * (1 + W * 3));

          size_t idx = 0;
          for (int y = 0; y < H; ++y) {
            const double ny = static_cast<double>(y) / (H - 1);
            const double dy1 = (ny - 0.80) * (ny - 0.80) * 1.85;
            const double dy2 = (ny - 0.16) * (ny - 0.16) * 1.65;
            const double dy3 = (ny - 0.52) * (ny - 0.52) * 2.20;
            const double* brow = bayer[y & 3];

            const double vr = baseR + 3.0 * ny;
            const double vg = baseG + 5.0 * ny;
            const double vb = baseB + 8.0 * ny;

            raw[idx++] = 0;  // PNG filter type: None
            for (int x = 0; x < W; ++x) {
              const double g1 = std::exp(-(dx1Sq[x] + dy1) * 4.2);
              const double g2 = std::exp(-(dx2Sq[x] + dy2) * 3.6);
              const double g3 = std::exp(-(dx3Sq[x] + dy3) * 3.2);

              const double dr1 = ny - ribbonY[x];
              const double b1 = std::exp(-(dr1 * dr1) * 420.0) *
                                (0.35 + 0.65 * (1.0 - std::abs(xs[x] - 0.48)));
              const double dr2 = ny - ribbon2Y[x];
              const double b2 = std::exp(-(dr2 * dr2) * 260.0) * (0.25 + 0.75 * xs[x]);

              const double d = brow[x & 3] * 1.2;

              const double r = vr + g1 * 18.0 + g2 * 16.0 + g3 * 10.0 + b1 * 24.0 + b2 * 14.0 + d;
              const double g = vg + g1 * 64.0 + g2 * 44.0 + g3 * 28.0 + b1 * 62.0 + b2 * 40.0 + d;
              const double b = vb + g1 * 68.0 + g2 * 76.0 + g3 * 44.0 + b1 * 66.0 + b2 * 64.0 + d;

              raw[idx++] = clampByte(r);
              raw[idx++] = clampByte(g);
              raw[idx++] = clampByte(b);
            }
          }

          uLongf compLen = compressBound(static_cast<uLong>(raw.size()));
          std::vector<uint8_t> idat(compLen);
          if (compress2(idat.data(), &compLen, raw.data(), static_cast<uLong>(raw.size()), 6) != Z_OK) {
            return 1;
          }
          idat.resize(compLen);

          std::vector<uint8_t> ihdr;
          pushBE32(ihdr, W);
          pushBE32(ihdr, H);
          ihdr.push_back(8);  // bit depth
          ihdr.push_back(2);  // color type: RGB
          ihdr.push_back(0);
          ihdr.push_back(0);
          ihdr.push_back(0);

          std::vector<uint8_t> png = {0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'};
          appendChunk(png, "IHDR", ihdr.data(), ihdr.size());
          appendChunk(png, "IDAT", idat.data(), idat.size());
          appendChunk(png, "IEND", nullptr, 0);

          std::ofstream out(argv[1], std::ios::binary);
          out.write(reinterpret_cast<const char*>(png.data()),
                    static_cast<std::streamsize>(png.size()));
          return out.good() ? 0 : 1;
        }
        CPP
        "$CXX" -O2 -std=c++20 -Wall -Wextra gen.cpp -lz -o gen
        ./gen "$out"
      '';

  # Package an unpacked XCursor / Hyprcursor theme folder under modules/home/core/cursors/<name>/.
  # Copies with writable permissions and synthesizes index.theme if absent.
  mkLocalCursor =
    pkgs: name:
    pkgs.runCommand "cursor-theme-${name}" { } ''
      mkdir -p "$out/share/icons/${name}"
      cp -a --no-preserve=mode "${../modules/home/core/cursors}/${name}/." "$out/share/icons/${name}/"
      if [ ! -f "$out/share/icons/${name}/index.theme" ]; then
        printf '[Icon Theme]\nName=%s\nComment=Local cursor theme\n' "${name}" \
          > "$out/share/icons/${name}/index.theme"
      fi
    '';

  # Active mouse cursor theme shared across Hyprland, GTK, X11/XWayland,
  # Hyprcursor, and the greetd greeter. See modules/home/core/cursors/README.md to switch to a custom
  # local or externally packaged cursor theme.
  # package = null: local-only theme managed outside the repo under
  # ~/.local/share/icons/<name> (e.g. packs that forbid redistribution).
  # The greeter falls back to Adwaita (it cannot read the user's home).
  # HutaoPointer: 胡桃ちゃんぽいんた 2023リメイク (Windows .cur/.ani → win2xcur).
  # Hyprland 0.57+ uses hyprcursor; a plain XCursor theme falls back to the
  # built-in pointer, so the local theme also carries `hyprcursors/` + `manifest.hl`.
  cursor = {
    name = "HutaoPointer";
    size = 32;
    package = null;
    # Set true when the theme provides `hyprcursors/` + `manifest.hl`.
    hyprcursor = true;
  };
in
{
  inherit
    palette
    font
    radius
    mkWallpaper
    mkLocalCursor
    cursor
    ;
}
