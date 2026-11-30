#pragma once

#include <cairo.h>
#include <nlohmann/json.hpp>

#include <optional>
#include <string>
#include <utility>
#include <vector>

namespace snip {

struct MonitorInfo {
  std::string name;
  int x = 0;
  int y = 0;
  int width = 0;
  int height = 0;
  double scale = 1.0;
  int transform = 0;
  bool focused = false;
  int activeWorkspaceId = -1;

  std::pair<double, double> logicalSize() const;
};

struct WindowRect {
  std::string address;
  std::string title;
  std::string className;
  double x = 0.0;
  double y = 0.0;
  double w = 0.0;
  double h = 0.0;
  bool floating = false;
  int focusHistoryId = 999999;

  bool operator==(const WindowRect& other) const = default;
};

struct RectF {
  double x = 0.0;
  double y = 0.0;
  double w = 0.0;
  double h = 0.0;
};

struct PixelRect {
  int x = 0;
  int y = 0;
  int w = 1;
  int h = 1;
};

struct PointF {
  double x = 0.0;
  double y = 0.0;
};

std::vector<MonitorInfo> parseMonitors(const nlohmann::json& raw);
std::vector<WindowRect> windowsForMonitor(const nlohmann::json& clientsRaw, const MonitorInfo& mon);
std::optional<WindowRect> hitTestWindow(const std::vector<WindowRect>& windows, double x, double y);
RectF normalizeRect(double x1, double y1, double x2, double y2);
PixelRect logicalRectToPixelRect(double lx, double ly, double lw, double lh,
                                 double allocW, double allocH, int imgW, int imgH);
cairo_surface_t* cropRectSurface(cairo_surface_t* src, int px, int py, int pw, int ph);
cairo_surface_t* cropFreeformSurface(cairo_surface_t* src, const std::vector<PointF>& points,
                                     double allocW, double allocH);

}  // namespace snip
