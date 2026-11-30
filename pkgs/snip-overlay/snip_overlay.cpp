#include "snip_core.hpp"

#include <gtk/gtk.h>
#include <gtk4-layer-shell.h>
#include <sys/file.h>
#include <sys/wait.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <future>
#include <iostream>
#include <map>
#include <memory>
#include <optional>
#include <sstream>
#include <string>
#include <vector>

namespace fs = std::filesystem;
using json = nlohmann::json;

namespace {

struct RGB {
  double r = 0.34;
  double g = 0.83;
  double b = 0.78;
};

struct Theme {
  std::string bg = "#0d1117";
  std::string surface = "#131922";
  std::string surfaceAlt = "#1a2330";
  std::string surfaceHover = "#222e3f";
  std::string border = "#263344";
  std::string borderStrong = "#35475e";
  std::string fg = "#e8eef5";
  std::string fgSecondary = "#a3b1c2";
  std::string fgMuted = "#637286";
  std::string accent = "#56d4c8";
  std::string accentAlt = "#4ea8de";
  std::string accentSoft = "#16333a";
  std::string danger = "#f07178";
  std::string dangerSoft = "#3b1c24";
  int radiusPopup = 12;
  int radiusControl = 8;
};

RGB hexToRGB(const std::string& hexColor) {
  std::string h = hexColor;
  if (!h.empty() && h[0] == '#') h.erase(0, 1);
  if (h.size() != 6) return RGB{};
  try {
    int r = std::stoi(h.substr(0, 2), nullptr, 16);
    int g = std::stoi(h.substr(2, 2), nullptr, 16);
    int b = std::stoi(h.substr(4, 2), nullptr, 16);
    return RGB{r / 255.0, g / 255.0, b / 255.0};
  } catch (...) {
    return RGB{};
  }
}

Theme loadTheme(const std::string& path) {
  Theme t;
  if (path.empty() || !fs::exists(path)) return t;
  try {
    std::ifstream in(path);
    json j = json::parse(in);
    if (!j.is_object()) return t;
    auto str = [&](const char* k, std::string& dst) {
      if (j.contains(k) && j[k].is_string()) dst = j[k].get<std::string>();
    };
    str("bg", t.bg);
    str("surface", t.surface);
    str("surfaceAlt", t.surfaceAlt);
    str("surfaceHover", t.surfaceHover);
    str("border", t.border);
    str("borderStrong", t.borderStrong);
    str("fg", t.fg);
    str("fgSecondary", t.fgSecondary);
    str("fgMuted", t.fgMuted);
    str("accent", t.accent);
    str("accentAlt", t.accentAlt);
    str("accentSoft", t.accentSoft);
    str("danger", t.danger);
    str("dangerSoft", t.dangerSoft);
    if (j.contains("radiusPopup") && j["radiusPopup"].is_number_integer()) {
      t.radiusPopup = j["radiusPopup"].get<int>();
    }
    if (j.contains("radiusControl") && j["radiusControl"].is_number_integer()) {
      t.radiusControl = j["radiusControl"].get<int>();
    }
  } catch (...) {
  }
  return t;
}

std::string buildCSS(const Theme& t) {
  std::ostringstream ss;
  ss << "window.snip-window { background: transparent; }\n"
     << ".snip-toolbar {\n"
     << "  background-color: alpha(" << t.surface << ", 0.94);\n"
     << "  border: 1px solid " << t.borderStrong << ";\n"
     << "  border-radius: " << t.radiusPopup << "px;\n"
     << "  padding: 6px 8px;\n"
     << "  box-shadow: 0 10px 28px rgba(0, 0, 0, 0.50);\n"
     << "}\n"
     << ".snip-toolbar button {\n"
     << "  background: transparent;\n"
     << "  color: " << t.fg << ";\n"
     << "  border: 1px solid transparent;\n"
     << "  border-radius: " << t.radiusControl << "px;\n"
     << "  padding: 6px 11px;\n"
     << "  min-height: 28px;\n"
     << "  font-weight: 600;\n"
     << "  font-size: 13px;\n"
     << "  transition: background-color 120ms ease, border-color 120ms ease, color 120ms ease;\n"
     << "}\n"
     << ".snip-toolbar button:hover {\n"
     << "  background-color: " << t.surfaceHover << ";\n"
     << "  border-color: " << t.borderStrong << ";\n"
     << "}\n"
     << ".snip-toolbar button.active-mode {\n"
     << "  background-color: " << t.accentSoft << ";\n"
     << "  color: " << t.accent << ";\n"
     << "  border-color: " << t.accent << ";\n"
     << "}\n"
     << ".snip-toolbar button.action-quick {\n"
     << "  background-color: " << t.surfaceAlt << ";\n"
     << "  color: " << t.accentAlt << ";\n"
     << "  border-color: " << t.accentAlt << ";\n"
     << "}\n"
     << ".snip-toolbar button.close-btn {\n"
     << "  color: " << t.fgSecondary << ";\n"
     << "  padding: 6px 10px;\n"
     << "}\n"
     << ".snip-toolbar button.close-btn:hover {\n"
     << "  background-color: " << t.dangerSoft << ";\n"
     << "  color: " << t.danger << ";\n"
     << "  border-color: " << t.danger << ";\n"
     << "}\n"
     << ".snip-sep {\n"
     << "  background-color: " << t.border << ";\n"
     << "  min-width: 1px;\n"
     << "  margin: 4px 4px;\n"
     << "}\n"
     << ".snip-hint {\n"
     << "  background-color: alpha(" << t.bg << ", 0.84);\n"
     << "  color: " << t.fgSecondary << ";\n"
     << "  border: 1px solid " << t.border << ";\n"
     << "  border-radius: 999px;\n"
     << "  padding: 5px 14px;\n"
     << "  font-size: 12px;\n"
     << "}\n";
  return ss.str();
}

const char* modeHint(const std::string& mode) {
  if (mode == "region") {
    return "ドラッグで範囲選択  │  1:範囲  2:自由  3:ウィンドウ  4:全画面  E:編集切替  Esc:閉じる";
  }
  if (mode == "freeform") {
    return "ドラッグで自由選択（閉じた範囲を切り抜き）  │  1:範囲  2:自由  3:ウィンドウ  4:全画面  Esc:閉じる";
  }
  if (mode == "window") {
    return "ウィンドウをクリックして撮影  │  1:範囲  2:自由  3:ウィンドウ  4:全画面  Esc:閉じる";
  }
  if (mode == "full") {
    return "クリックまたは Enter で全画面撮影  │  1:範囲  2:自由  3:ウィンドウ  4:全画面  Esc:閉じる";
  }
  return "";
}

std::string runCommandStdout(const std::vector<std::string>& argv, int* exitCode) {
  int pipefd[2];
  if (pipe(pipefd) != 0) {
    if (exitCode) *exitCode = 1;
    return {};
  }
  pid_t pid = fork();
  if (pid < 0) {
    close(pipefd[0]);
    close(pipefd[1]);
    if (exitCode) *exitCode = 1;
    return {};
  }
  if (pid == 0) {
    dup2(pipefd[1], STDOUT_FILENO);
    close(pipefd[0]);
    close(pipefd[1]);
    std::vector<char*> cargs;
    cargs.reserve(argv.size() + 1);
    for (const auto& s : argv) cargs.push_back(const_cast<char*>(s.c_str()));
    cargs.push_back(nullptr);
    execvp(cargs[0], cargs.data());
    _exit(127);
  }
  close(pipefd[1]);
  std::string out;
  char buf[4096];
  ssize_t n;
  while ((n = read(pipefd[0], buf, sizeof(buf))) > 0) {
    out.append(buf, static_cast<size_t>(n));
  }
  close(pipefd[0]);
  int status = 0;
  waitpid(pid, &status, 0);
  if (exitCode) {
    *exitCode = WIFEXITED(status) ? WEXITSTATUS(status) : 1;
  }
  return out;
}

json runHyprctlJson(const std::string& subcmd) {
  int rc = 0;
  std::string out = runCommandStdout({"hyprctl", subcmd, "-j"}, &rc);
  if (rc != 0 || out.empty()) return json::array();
  try {
    json j = json::parse(out);
    return j.is_array() ? j : json::array();
  } catch (...) {
    return json::array();
  }
}

std::map<std::string, cairo_surface_t*> captureMonitors(const std::vector<snip::MonitorInfo>& monitors,
                                                        const fs::path& tmpDir) {
  std::vector<std::future<std::pair<std::string, fs::path>>> futs;
  for (const auto& mon : monitors) {
    futs.push_back(std::async(std::launch::async, [mon, tmpDir]() -> std::pair<std::string, fs::path> {
      fs::path outPath = tmpDir / ("mon-" + mon.name + ".png");
      int rc = 0;
      (void)runCommandStdout({"grim", "-o", mon.name, outPath.string()}, &rc);
      if (rc != 0) {
        throw std::runtime_error("grim failed for monitor " + mon.name);
      }
      return {mon.name, outPath};
    }));
  }
  std::map<std::string, cairo_surface_t*> surfaces;
  for (auto& f : futs) {
    auto [name, pngPath] = f.get();
    surfaces[name] = cairo_image_surface_create_from_png(pngPath.c_str());
  }
  return surfaces;
}

std::string utf8Truncate(const std::string& s, size_t maxChars) {
  size_t chars = 0;
  size_t pos = 0;
  while (pos < s.size()) {
    unsigned char c = static_cast<unsigned char>(s[pos]);
    size_t step = 1;
    if ((c & 0xE0) == 0xC0) step = 2;
    else if ((c & 0xF0) == 0xE0) step = 3;
    else if ((c & 0xF8) == 0xF0) step = 4;
    if (chars + 1 > maxChars) {
      return s.substr(0, pos) + "…";
    }
    pos = std::min(s.size(), pos + step);
    ++chars;
  }
  return s;
}

std::string trimString(const std::string& s) {
  const auto start = s.find_first_not_of(" \t\r\n");
  if (start == std::string::npos) return {};
  const auto end = s.find_last_not_of(" \t\r\n");
  return s.substr(start, end - start + 1);
}

struct SnipApp;

struct MonitorOverlay {
  SnipApp* app = nullptr;
  snip::MonitorInfo monitor;
  cairo_surface_t* surface = nullptr;
  std::vector<snip::WindowRect> windows;
  bool pointerInside = false;

  GtkWidget* window = nullptr;
  GtkWidget* canvas = nullptr;

  bool dragging = false;
  snip::PointF dragStart{0.0, 0.0};
  snip::PointF dragCurrent{0.0, 0.0};
  std::vector<snip::PointF> freeformPoints;
  std::optional<snip::WindowRect> hoveredWindow;

  void resetInteraction();
  void drawFrozenBg(cairo_t* cr, int width, int height);
  void drawBadge(cairo_t* cr, double x, double y, const std::string& text, int maxW, int maxH);
  void onDraw(cairo_t* cr, int width, int height);
  void updateHover(double x, double y);
};

struct SnipApp {
  GtkApplication* gtkApp = nullptr;
  std::string mode = "region";
  std::string action = "edit";
  std::string outputPath;
  Theme theme;
  RGB accentRGB;
  RGB bgRGB;
  RGB fgRGB;

  std::vector<snip::MonitorInfo> monitors;
  std::map<std::string, cairo_surface_t*> surfaces;
  std::map<std::string, std::vector<snip::WindowRect>> windowsByMon;
  std::vector<std::unique_ptr<MonitorOverlay>> overlays;

  std::optional<json> result;
  bool finished = false;

  std::map<std::string, GtkWidget*> modeButtons;
  GtkWidget* actionButton = nullptr;
  GtkWidget* hintLabel = nullptr;
  GtkWidget* toolbarBox = nullptr;
  GtkWidget* hintBox = nullptr;

  void syncUIState() {
    for (auto& [m, btn] : modeButtons) {
      if (m == mode) {
        gtk_widget_add_css_class(btn, "active-mode");
      } else {
        gtk_widget_remove_css_class(btn, "active-mode");
      }
    }
    if (actionButton) {
      if (action == "edit") {
        gtk_button_set_label(GTK_BUTTON(actionButton), "󰏫 編集");
        gtk_widget_set_tooltip_text(actionButton, "撮影後に Satty で編集（クリックまたは E で即コピーへ切替）");
        gtk_widget_remove_css_class(actionButton, "action-quick");
      } else {
        gtk_button_set_label(GTK_BUTTON(actionButton), "󰆏 即コピー");
        gtk_widget_set_tooltip_text(actionButton, "撮影後にクリップボードへ即コピー（クリックまたは E で編集へ切替）");
        gtk_widget_add_css_class(actionButton, "action-quick");
      }
    }
    if (hintLabel) {
      gtk_label_set_text(GTK_LABEL(hintLabel), modeHint(mode));
    }
    const char* cursorName = (mode == "region" || mode == "freeform") ? "crosshair" : "pointer";
    for (auto& ov : overlays) {
      gtk_widget_set_cursor_from_name(ov->canvas, cursorName);
      gtk_widget_queue_draw(ov->canvas);
    }
  }

  void setDraggingUIHidden(bool dragging) {
    if (toolbarBox) {
      gtk_widget_set_opacity(toolbarBox, dragging ? 0.15 : 1.0);
      gtk_widget_set_can_target(toolbarBox, !dragging);
    }
    if (hintBox) {
      gtk_widget_set_visible(hintBox, !dragging);
    }
  }

  void setMode(const std::string& m, bool fromUserTrigger) {
    if (m != "region" && m != "freeform" && m != "window" && m != "full") return;
    mode = m;
    for (auto& ov : overlays) ov->resetInteraction();
    syncUIState();
    if (mode == "full" && fromUserTrigger && overlays.size() == 1) {
      captureFullscreen(overlays[0].get());
    }
  }

  void toggleAction() {
    action = (action == "edit") ? "quick" : "edit";
    syncUIState();
  }

  void closeAll() {
    for (auto& ov : overlays) {
      if (ov->window) gtk_window_close(GTK_WINDOW(ov->window));
    }
    if (gtkApp) g_application_quit(G_APPLICATION(gtkApp));
  }

  void finishWithSurface(cairo_surface_t* surf, const std::string& capMode, bool ownSurf) {
    finished = true;
    fs::path out(outputPath);
    if (out.has_parent_path()) {
      std::error_code ec;
      fs::create_directories(out.parent_path(), ec);
    }
    cairo_surface_write_to_png(surf, outputPath.c_str());
    if (ownSurf) cairo_surface_destroy(surf);
    result = json{
        {"ok", true},
        {"mode", capMode},
        {"action", action},
        {"path", outputPath},
    };
    closeAll();
  }

  void captureRect(MonitorOverlay* ov, double lx, double ly, double lw, double lh) {
    if (finished) return;
    const double allocW = static_cast<double>(gtk_widget_get_width(ov->canvas));
    const double allocH = static_cast<double>(gtk_widget_get_height(ov->canvas));
    const auto pr = snip::logicalRectToPixelRect(
        lx, ly, lw, lh, allocW, allocH,
        cairo_image_surface_get_width(ov->surface),
        cairo_image_surface_get_height(ov->surface));
    cairo_surface_t* out = snip::cropRectSurface(ov->surface, pr.x, pr.y, pr.w, pr.h);
    finishWithSurface(out, mode, true);
  }

  void captureFreeform(MonitorOverlay* ov, const std::vector<snip::PointF>& pts) {
    if (finished) return;
    const double allocW = static_cast<double>(gtk_widget_get_width(ov->canvas));
    const double allocH = static_cast<double>(gtk_widget_get_height(ov->canvas));
    cairo_surface_t* out = snip::cropFreeformSurface(ov->surface, pts, allocW, allocH);
    if (!out) return;
    finishWithSurface(out, "freeform", true);
  }

  void captureFullscreen(MonitorOverlay* ov) {
    if (finished) return;
    finishWithSurface(ov->surface, "full", false);
  }

  void cancel() {
    if (finished) return;
    finished = true;
    result = std::nullopt;
    closeAll();
  }

  gboolean handleKey(guint keyval) {
    switch (keyval) {
      case GDK_KEY_Escape:
        cancel();
        return TRUE;
      case GDK_KEY_1:
      case GDK_KEY_r:
      case GDK_KEY_R:
        setMode("region", true);
        return TRUE;
      case GDK_KEY_2:
      case GDK_KEY_f:
      case GDK_KEY_F:
        setMode("freeform", true);
        return TRUE;
      case GDK_KEY_3:
      case GDK_KEY_w:
      case GDK_KEY_W:
        setMode("window", true);
        return TRUE;
      case GDK_KEY_4:
      case GDK_KEY_s:
      case GDK_KEY_S:
        setMode("full", true);
        return TRUE;
      case GDK_KEY_e:
      case GDK_KEY_E:
        toggleAction();
        return TRUE;
      case GDK_KEY_Return:
      case GDK_KEY_KP_Enter:
        if (mode == "full" && !overlays.empty()) {
          MonitorOverlay* target = overlays[0].get();
          for (auto& ov : overlays) {
            if (ov->pointerInside) {
              target = ov.get();
              break;
            }
          }
          captureFullscreen(target);
          return TRUE;
        }
        return FALSE;
      default:
        return FALSE;
    }
  }
};

void MonitorOverlay::resetInteraction() {
  dragging = false;
  freeformPoints.clear();
  app->setDraggingUIHidden(false);
  gtk_widget_queue_draw(canvas);
}

void MonitorOverlay::updateHover(double x, double y) {
  if (app->mode == "window") {
    auto hit = snip::hitTestWindow(windows, x, y);
    if (hit != hoveredWindow) {
      hoveredWindow = std::move(hit);
      gtk_widget_queue_draw(canvas);
    }
  } else if (app->mode == "full") {
    gtk_widget_queue_draw(canvas);
  }
}

void MonitorOverlay::drawFrozenBg(cairo_t* cr, int width, int height) {
  cairo_save(cr);
  const int imgW = cairo_image_surface_get_width(surface);
  const int imgH = cairo_image_surface_get_height(surface);
  if (imgW > 0 && imgH > 0) {
    cairo_scale(cr, static_cast<double>(width) / imgW, static_cast<double>(height) / imgH);
    cairo_set_source_surface(cr, surface, 0, 0);
    cairo_paint(cr);
  }
  cairo_restore(cr);
}

void MonitorOverlay::drawBadge(cairo_t* cr, double x, double y, const std::string& text, int maxW, int maxH) {
  cairo_save(cr);
  cairo_select_font_face(cr, "sans-serif", CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_BOLD);
  cairo_set_font_size(cr, 12.5);
  cairo_text_extents_t ext{};
  cairo_text_extents(cr, text.c_str(), &ext);

  const double padX = 9.0;
  const double padY = 5.0;
  const double bw = ext.width + padX * 2.0;
  const double bh = ext.height + padY * 2.0;
  const double bx = std::clamp(x, 8.0, std::max(8.0, static_cast<double>(maxW) - bw - 8.0));
  const double by = std::clamp(y, 8.0, std::max(8.0, static_cast<double>(maxH) - bh - 8.0));

  constexpr double r = 6.0;
  constexpr double kPi = 3.14159265358979323846;
  cairo_new_sub_path(cr);
  cairo_arc(cr, bx + bw - r, by + r, r, -kPi / 2.0, 0.0);
  cairo_arc(cr, bx + bw - r, by + bh - r, r, 0.0, kPi / 2.0);
  cairo_arc(cr, bx + r, by + bh - r, r, kPi / 2.0, kPi);
  cairo_arc(cr, bx + r, by + r, r, kPi, 1.5 * kPi);
  cairo_close_path(cr);

  cairo_set_source_rgba(cr, app->bgRGB.r, app->bgRGB.g, app->bgRGB.b, 0.88);
  cairo_fill_preserve(cr);
  cairo_set_source_rgba(cr, app->accentRGB.r, app->accentRGB.g, app->accentRGB.b, 0.85);
  cairo_set_line_width(cr, 1.0);
  cairo_stroke(cr);

  cairo_set_source_rgba(cr, app->fgRGB.r, app->fgRGB.g, app->fgRGB.b, 0.96);
  cairo_move_to(cr, bx + padX - ext.x_bearing, by + padY - ext.y_bearing);
  cairo_show_text(cr, text.c_str());
  cairo_restore(cr);
}

void MonitorOverlay::onDraw(cairo_t* cr, int width, int height) {
  if (width <= 0 || height <= 0) return;

  drawFrozenBg(cr, width, height);

  const double dimAlpha = (app->mode == "full" && pointerInside) ? 0.22 : 0.50;
  cairo_set_source_rgba(cr, app->bgRGB.r, app->bgRGB.g, app->bgRGB.b, dimAlpha);
  cairo_rectangle(cr, 0, 0, width, height);
  cairo_fill(cr);

  const int imgW = cairo_image_surface_get_width(surface);
  const int imgH = cairo_image_surface_get_height(surface);

  if (app->mode == "region" && dragging) {
    const auto rect = snip::normalizeRect(dragStart.x, dragStart.y, dragCurrent.x, dragCurrent.y);
    if (rect.w >= 1.0 && rect.h >= 1.0) {
      cairo_save(cr);
      cairo_rectangle(cr, rect.x, rect.y, rect.w, rect.h);
      cairo_clip(cr);
      drawFrozenBg(cr, width, height);
      cairo_restore(cr);

      cairo_set_source_rgba(cr, app->accentRGB.r, app->accentRGB.g, app->accentRGB.b, 0.95);
      cairo_set_line_width(cr, 2.0);
      cairo_rectangle(cr, rect.x + 0.5, rect.y + 0.5, std::max(1.0, rect.w - 1.0), std::max(1.0, rect.h - 1.0));
      cairo_stroke(cr);

      const double tick = std::min({10.0, rect.w / 3.0, rect.h / 3.0});
      cairo_set_line_width(cr, 3.0);
      struct Corner { double cx, cy, dx, dy; };
      const std::array<Corner, 4> corners = {{
          {rect.x, rect.y, tick, tick},
          {rect.x + rect.w, rect.y, -tick, tick},
          {rect.x, rect.y + rect.h, tick, -tick},
          {rect.x + rect.w, rect.y + rect.h, -tick, -tick},
      }};
      for (const auto& c : corners) {
        cairo_move_to(cr, c.cx, c.cy + c.dy);
        cairo_line_to(cr, c.cx, c.cy);
        cairo_line_to(cr, c.cx + c.dx, c.cy);
        cairo_stroke(cr);
      }

      const auto pr = snip::logicalRectToPixelRect(rect.x, rect.y, rect.w, rect.h, width, height, imgW, imgH);
      const double badgeY = (rect.y >= 38.0) ? (rect.y - 32.0) : (rect.y + 8.0);
      drawBadge(cr, rect.x, badgeY, std::to_string(pr.w) + " × " + std::to_string(pr.h), width, height);
    }
  } else if (app->mode == "freeform" && dragging && freeformPoints.size() >= 2) {
    auto tracePath = [&]() {
      cairo_move_to(cr, freeformPoints[0].x, freeformPoints[0].y);
      for (size_t i = 1; i < freeformPoints.size(); ++i) {
        cairo_line_to(cr, freeformPoints[i].x, freeformPoints[i].y);
      }
      cairo_close_path(cr);
    };
    cairo_save(cr);
    tracePath();
    cairo_clip(cr);
    drawFrozenBg(cr, width, height);
    cairo_restore(cr);

    cairo_save(cr);
    tracePath();
    cairo_set_source_rgba(cr, app->accentRGB.r, app->accentRGB.g, app->accentRGB.b, 0.95);
    cairo_set_line_width(cr, 2.2);
    cairo_stroke(cr);
    cairo_restore(cr);
  } else if (app->mode == "window" && hoveredWindow.has_value()) {
    const auto& w = *hoveredWindow;
    cairo_save(cr);
    cairo_rectangle(cr, w.x, w.y, w.w, w.h);
    cairo_clip(cr);
    drawFrozenBg(cr, width, height);
    cairo_restore(cr);

    cairo_set_source_rgba(cr, app->accentRGB.r, app->accentRGB.g, app->accentRGB.b, 0.95);
    cairo_set_line_width(cr, 2.5);
    cairo_rectangle(cr, w.x + 1.0, w.y + 1.0, std::max(1.0, w.w - 2.0), std::max(1.0, w.h - 2.0));
    cairo_stroke(cr);

    const auto pr = snip::logicalRectToPixelRect(w.x, w.y, w.w, w.h, width, height, imgW, imgH);
    std::string title = trimString(w.title);
    if (title.empty()) title = trimString(w.className);
    if (title.empty()) title = "Window";
    title = utf8Truncate(title, 35);
    const double badgeY = (w.y >= 38.0) ? (w.y - 32.0) : (w.y + 10.0);
    drawBadge(cr, w.x + 8.0, badgeY,
              title + "  (" + std::to_string(pr.w) + " × " + std::to_string(pr.h) + ")",
              width, height);
  } else if (app->mode == "full" && pointerInside) {
    cairo_set_source_rgba(cr, app->accentRGB.r, app->accentRGB.g, app->accentRGB.b, 0.95);
    cairo_set_line_width(cr, 4.0);
    cairo_rectangle(cr, 2.0, 2.0, std::max(1.0, width - 4.0), std::max(1.0, height - 4.0));
    cairo_stroke(cr);
    const std::string label =
        "全画面: " + monitor.name + " (" + std::to_string(imgW) + " × " + std::to_string(imgH) + ")";
    drawBadge(cr, width / 2.0 - 110.0, height - 76.0, label, width, height);
  }
}

void onDrawCb(GtkDrawingArea*, cairo_t* cr, int width, int height, gpointer data) {
  static_cast<MonitorOverlay*>(data)->onDraw(cr, width, height);
}

gboolean onKeyPressedCb(GtkEventControllerKey*, guint keyval, guint, GdkModifierType, gpointer data) {
  return static_cast<MonitorOverlay*>(data)->app->handleKey(keyval);
}

void onMotionEnterCb(GtkEventControllerMotion*, double x, double y, gpointer data) {
  auto* ov = static_cast<MonitorOverlay*>(data);
  ov->pointerInside = true;
  ov->updateHover(x, y);
}

void onMotionCb(GtkEventControllerMotion*, double x, double y, gpointer data) {
  auto* ov = static_cast<MonitorOverlay*>(data);
  ov->pointerInside = true;
  ov->updateHover(x, y);
}

void onMotionLeaveCb(GtkEventControllerMotion*, gpointer data) {
  auto* ov = static_cast<MonitorOverlay*>(data);
  ov->pointerInside = false;
  ov->hoveredWindow = std::nullopt;
  gtk_widget_queue_draw(ov->canvas);
}

void onRightClickCb(GtkGestureClick*, int, double, double, gpointer data) {
  auto* ov = static_cast<MonitorOverlay*>(data);
  if (ov->dragging) {
    ov->resetInteraction();
  } else {
    ov->app->cancel();
  }
}

void onDragBeginCb(GtkGestureDrag*, double startX, double startY, gpointer data) {
  auto* ov = static_cast<MonitorOverlay*>(data);
  const auto& mode = ov->app->mode;
  if (mode == "full") {
    ov->app->captureFullscreen(ov);
    return;
  }
  if (mode == "window") {
    auto hit = snip::hitTestWindow(ov->windows, startX, startY);
    if (hit.has_value()) {
      ov->app->captureRect(ov, hit->x, hit->y, hit->w, hit->h);
    } else {
      ov->app->captureFullscreen(ov);
    }
    return;
  }
  ov->dragging = true;
  ov->dragStart = {startX, startY};
  ov->dragCurrent = {startX, startY};
  ov->freeformPoints = {{startX, startY}};
  ov->app->setDraggingUIHidden(true);
  gtk_widget_queue_draw(ov->canvas);
}

void onDragUpdateCb(GtkGestureDrag*, double offsetX, double offsetY, gpointer data) {
  auto* ov = static_cast<MonitorOverlay*>(data);
  if (!ov->dragging) return;
  const double cx = ov->dragStart.x + offsetX;
  const double cy = ov->dragStart.y + offsetY;
  ov->dragCurrent = {cx, cy};
  if (ov->app->mode == "freeform" && !ov->freeformPoints.empty()) {
    const auto last = ov->freeformPoints.back();
    if (std::hypot(cx - last.x, cy - last.y) >= 3.0) {
      ov->freeformPoints.push_back({cx, cy});
    }
  }
  gtk_widget_queue_draw(ov->canvas);
}

void onDragEndCb(GtkGestureDrag*, double offsetX, double offsetY, gpointer data) {
  auto* ov = static_cast<MonitorOverlay*>(data);
  if (!ov->dragging) return;
  const double cx = ov->dragStart.x + offsetX;
  const double cy = ov->dragStart.y + offsetY;
  ov->dragging = false;
  ov->app->setDraggingUIHidden(false);

  if (ov->app->mode == "region") {
    const auto r = snip::normalizeRect(ov->dragStart.x, ov->dragStart.y, cx, cy);
    if (r.w >= 4.0 && r.h >= 4.0) {
      ov->app->captureRect(ov, r.x, r.y, r.w, r.h);
      return;
    }
  } else if (ov->app->mode == "freeform") {
    ov->freeformPoints.push_back({cx, cy});
    if (ov->freeformPoints.size() >= 3) {
      ov->app->captureFreeform(ov, ov->freeformPoints);
      return;
    }
  }
  ov->freeformPoints.clear();
  gtk_widget_queue_draw(ov->canvas);
}

struct ModeBtnCtx {
  SnipApp* app;
  const char* mode;
};

void onModeClickedCb(GtkButton*, gpointer data) {
  auto* ctx = static_cast<ModeBtnCtx*>(data);
  ctx->app->setMode(ctx->mode, true);
}

void onActionClickedCb(GtkButton*, gpointer data) {
  static_cast<SnipApp*>(data)->toggleAction();
}

void onCloseClickedCb(GtkButton*, gpointer data) {
  static_cast<SnipApp*>(data)->cancel();
}

GtkWidget* buildToolbar(SnipApp* app) {
  GtkWidget* box = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 4);
  gtk_widget_add_css_class(box, "snip-toolbar");
  gtk_widget_set_halign(box, GTK_ALIGN_CENTER);
  gtk_widget_set_valign(box, GTK_ALIGN_START);
  gtk_widget_set_margin_top(box, 18);

  struct ModeDef {
    const char* key;
    const char* label;
    const char* tip;
  };
  static const ModeDef kModes[] = {
      {"region", "󰆞 範囲", "四角形モード (1 / R)"},
      {"freeform", "󰙴 自由", "フリーフォームモード (2 / F)"},
      {"window", "󰖯 ウィンドウ", "ウィンドウモード (3 / W)"},
      {"full", "󰊓 全画面", "全画面モード (4 / S)"},
  };
  for (const auto& def : kModes) {
    GtkWidget* btn = gtk_button_new_with_label(def.label);
    gtk_widget_set_tooltip_text(btn, def.tip);
    gtk_widget_set_focusable(btn, FALSE);
    auto* ctx = new ModeBtnCtx{app, def.key};
    g_signal_connect_data(btn, "clicked", G_CALLBACK(onModeClickedCb), ctx,
                          [](gpointer p, GClosure*) { delete static_cast<ModeBtnCtx*>(p); },
                          static_cast<GConnectFlags>(0));
    gtk_box_append(GTK_BOX(box), btn);
    app->modeButtons[def.key] = btn;
  }

  GtkWidget* sep1 = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
  gtk_widget_add_css_class(sep1, "snip-sep");
  gtk_box_append(GTK_BOX(box), sep1);

  GtkWidget* actionBtn = gtk_button_new_with_label("󰏫 編集");
  gtk_widget_set_focusable(actionBtn, FALSE);
  g_signal_connect(actionBtn, "clicked", G_CALLBACK(onActionClickedCb), app);
  gtk_box_append(GTK_BOX(box), actionBtn);
  app->actionButton = actionBtn;

  GtkWidget* sep2 = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
  gtk_widget_add_css_class(sep2, "snip-sep");
  gtk_box_append(GTK_BOX(box), sep2);

  GtkWidget* closeBtn = gtk_button_new_with_label("✕");
  gtk_widget_add_css_class(closeBtn, "close-btn");
  gtk_widget_set_tooltip_text(closeBtn, "キャンセル (Esc)");
  gtk_widget_set_focusable(closeBtn, FALSE);
  g_signal_connect(closeBtn, "clicked", G_CALLBACK(onCloseClickedCb), app);
  gtk_box_append(GTK_BOX(box), closeBtn);

  return box;
}

GtkWidget* buildHint(SnipApp* app) {
  GtkWidget* box = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
  gtk_widget_set_halign(box, GTK_ALIGN_CENTER);
  gtk_widget_set_valign(box, GTK_ALIGN_END);
  gtk_widget_set_margin_bottom(box, 22);
  gtk_widget_set_can_target(box, FALSE);

  GtkWidget* lbl = gtk_label_new("");
  gtk_widget_add_css_class(lbl, "snip-hint");
  gtk_box_append(GTK_BOX(box), lbl);
  app->hintLabel = lbl;
  return box;
}

void onActivateCb(GtkApplication* gtkApp, gpointer data) {
  auto* app = static_cast<SnipApp*>(data);
  GdkDisplay* display = gdk_display_get_default();
  if (!display) {
    g_application_quit(G_APPLICATION(gtkApp));
    return;
  }

  GtkCssProvider* provider = gtk_css_provider_new();
  const std::string css = buildCSS(app->theme);
  gtk_css_provider_load_from_string(provider, css.c_str());
  gtk_style_context_add_provider_for_display(
      display, GTK_STYLE_PROVIDER(provider), GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
  g_object_unref(provider);

  std::map<std::string, GdkMonitor*> gdkMonitors;
  GListModel* monList = gdk_display_get_monitors(display);
  const guint nMons = g_list_model_get_n_items(monList);
  for (guint i = 0; i < nMons; ++i) {
    auto* gm = static_cast<GdkMonitor*>(g_list_model_get_item(monList, i));
    if (gm) {
      const char* conn = gdk_monitor_get_connector(gm);
      if (conn && *conn) gdkMonitors[conn] = gm;
      g_object_unref(gm);
    }
  }

  std::string focusedName = app->monitors.front().name;
  for (const auto& m : app->monitors) {
    if (m.focused) {
      focusedName = m.name;
      break;
    }
  }

  for (const auto& mon : app->monitors) {
    auto it = app->surfaces.find(mon.name);
    if (it == app->surfaces.end() || !it->second) continue;

    const bool isPrimary = (mon.name == focusedName);
    auto ov = std::make_unique<MonitorOverlay>();
    ov->app = app;
    ov->monitor = mon;
    ov->surface = it->second;
    ov->windows = app->windowsByMon[mon.name];
    ov->pointerInside = isPrimary;

    GtkWidget* win = gtk_application_window_new(gtkApp);
    ov->window = win;
    gtk_widget_add_css_class(win, "snip-window");
    gtk_window_set_decorated(GTK_WINDOW(win), FALSE);

    gtk_layer_init_for_window(GTK_WINDOW(win));
    gtk_layer_set_layer(GTK_WINDOW(win), GTK_LAYER_SHELL_LAYER_OVERLAY);
    gtk_layer_set_namespace(GTK_WINDOW(win), "snip-overlay");
    gtk_layer_set_exclusive_zone(GTK_WINDOW(win), -1);
    gtk_layer_set_anchor(GTK_WINDOW(win), GTK_LAYER_SHELL_EDGE_TOP, TRUE);
    gtk_layer_set_anchor(GTK_WINDOW(win), GTK_LAYER_SHELL_EDGE_BOTTOM, TRUE);
    gtk_layer_set_anchor(GTK_WINDOW(win), GTK_LAYER_SHELL_EDGE_LEFT, TRUE);
    gtk_layer_set_anchor(GTK_WINDOW(win), GTK_LAYER_SHELL_EDGE_RIGHT, TRUE);
    if (auto gmIt = gdkMonitors.find(mon.name); gmIt != gdkMonitors.end()) {
      gtk_layer_set_monitor(GTK_WINDOW(win), gmIt->second);
    }
    gtk_layer_set_keyboard_mode(
        GTK_WINDOW(win),
        isPrimary ? GTK_LAYER_SHELL_KEYBOARD_MODE_EXCLUSIVE
                  : GTK_LAYER_SHELL_KEYBOARD_MODE_ON_DEMAND);

    GtkWidget* overlay = gtk_overlay_new();
    GtkWidget* canvas = gtk_drawing_area_new();
    ov->canvas = canvas;
    gtk_widget_set_hexpand(canvas, TRUE);
    gtk_widget_set_vexpand(canvas, TRUE);
    gtk_drawing_area_set_draw_func(GTK_DRAWING_AREA(canvas), onDrawCb, ov.get(), nullptr);
    gtk_overlay_set_child(GTK_OVERLAY(overlay), canvas);

    if (isPrimary) {
      GtkWidget* toolbar = buildToolbar(app);
      gtk_overlay_add_overlay(GTK_OVERLAY(overlay), toolbar);
      app->toolbarBox = toolbar;

      GtkWidget* hintBox = buildHint(app);
      gtk_overlay_add_overlay(GTK_OVERLAY(overlay), hintBox);
      app->hintBox = hintBox;
    }

    gtk_window_set_child(GTK_WINDOW(win), overlay);

    GtkEventController* keyCtrl = gtk_event_controller_key_new();
    g_signal_connect(keyCtrl, "key-pressed", G_CALLBACK(onKeyPressedCb), ov.get());
    gtk_widget_add_controller(win, keyCtrl);

    GtkEventController* motion = gtk_event_controller_motion_new();
    g_signal_connect(motion, "enter", G_CALLBACK(onMotionEnterCb), ov.get());
    g_signal_connect(motion, "motion", G_CALLBACK(onMotionCb), ov.get());
    g_signal_connect(motion, "leave", G_CALLBACK(onMotionLeaveCb), ov.get());
    gtk_widget_add_controller(canvas, motion);

    GtkGesture* drag = gtk_gesture_drag_new();
    gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(drag), GDK_BUTTON_PRIMARY);
    g_signal_connect(drag, "drag-begin", G_CALLBACK(onDragBeginCb), ov.get());
    g_signal_connect(drag, "drag-update", G_CALLBACK(onDragUpdateCb), ov.get());
    g_signal_connect(drag, "drag-end", G_CALLBACK(onDragEndCb), ov.get());
    gtk_widget_add_controller(canvas, GTK_EVENT_CONTROLLER(drag));

    GtkGesture* rclick = gtk_gesture_click_new();
    gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(rclick), GDK_BUTTON_SECONDARY);
    g_signal_connect(rclick, "pressed", G_CALLBACK(onRightClickCb), ov.get());
    gtk_widget_add_controller(canvas, GTK_EVENT_CONTROLLER(rclick));

    gtk_window_present(GTK_WINDOW(win));
    app->overlays.push_back(std::move(ov));
  }

  app->syncUIState();
}

}  // namespace

int main(int argc, char** argv) {
  std::string mode = "region";
  std::string action = "edit";
  std::string outputPath;
  std::string themeJson;

  for (int i = 1; i < argc; ++i) {
    std::string a = argv[i];
    if (a == "--mode" && i + 1 < argc) {
      mode = argv[++i];
    } else if (a == "--output" && i + 1 < argc) {
      outputPath = argv[++i];
    } else if (a == "--edit") {
      action = "edit";
    } else if (a == "--quick") {
      action = "quick";
    } else if (a == "--theme-json" && i + 1 < argc) {
      themeJson = argv[++i];
    } else if (a == "-h" || a == "--help") {
      std::cout << "Usage: snip-overlay --output PATH [--mode region|freeform|window|full] [--edit|--quick] [--theme-json PATH]\n";
      return 0;
    } else {
      std::cerr << "snip-overlay: unknown argument: " << a << "\n";
      return 2;
    }
  }
  if (outputPath.empty() ||
      (mode != "region" && mode != "freeform" && mode != "window" && mode != "full")) {
    std::cerr << "snip-overlay: --output is required and --mode must be region|freeform|window|full\n";
    return 2;
  }

  const char* runtimeDir = std::getenv("XDG_RUNTIME_DIR");
  fs::path lockPath = fs::path((runtimeDir && *runtimeDir) ? runtimeDir : "/tmp") / "snip-overlay.lock";
  int lockFd = open(lockPath.c_str(), O_WRONLY | O_CREAT, 0644);
  if (lockFd < 0) return 1;
  if (flock(lockFd, LOCK_EX | LOCK_NB) != 0) {
    close(lockFd);
    return 1;
  }

  int rc = 1;
  fs::path tmpDir;
  std::map<std::string, cairo_surface_t*> surfaces;
  try {
    auto monitors = snip::parseMonitors(runHyprctlJson("monitors"));
    if (monitors.empty()) {
      std::cerr << "snip-overlay: no active Hyprland monitors found\n";
      rc = 2;
    } else {
      auto clientsRaw = runHyprctlJson("clients");
      std::map<std::string, std::vector<snip::WindowRect>> windowsByMon;
      for (const auto& m : monitors) {
        windowsByMon[m.name] = snip::windowsForMonitor(clientsRaw, m);
      }
      Theme theme = loadTheme(themeJson);

      std::string tmpl = (fs::temp_directory_path() / "snip-overlay-XXXXXX").string();
      std::vector<char> tmplBuf(tmpl.begin(), tmpl.end());
      tmplBuf.push_back('\0');
      char* created = mkdtemp(tmplBuf.data());
      if (!created) throw std::runtime_error("mkdtemp failed");
      tmpDir = created;

      surfaces = captureMonitors(monitors, tmpDir);

      SnipApp app;
      app.mode = mode;
      app.action = action;
      app.outputPath = outputPath;
      app.theme = theme;
      app.accentRGB = hexToRGB(theme.accent);
      app.bgRGB = hexToRGB(theme.bg);
      app.fgRGB = hexToRGB(theme.fg);
      app.monitors = std::move(monitors);
      app.surfaces = surfaces;
      app.windowsByMon = std::move(windowsByMon);

      app.gtkApp = gtk_application_new("dev.mitac.snip-overlay", G_APPLICATION_NON_UNIQUE);
      g_signal_connect(app.gtkApp, "activate", G_CALLBACK(onActivateCb), &app);
      g_application_run(G_APPLICATION(app.gtkApp), 0, nullptr);
      g_object_unref(app.gtkApp);

      if (app.result.has_value()) {
        std::cout << app.result->dump() << "\n";
        rc = 0;
      } else {
        rc = 1;
      }
    }
  } catch (const std::exception& exc) {
    std::cerr << "snip-overlay: " << exc.what() << "\n";
    rc = 1;
  }

  for (auto& [_, surf] : surfaces) {
    if (surf) cairo_surface_destroy(surf);
  }
  if (!tmpDir.empty()) {
    std::error_code ec;
    fs::remove_all(tmpDir, ec);
  }
  flock(lockFd, LOCK_UN);
  close(lockFd);
  return rc;
}
