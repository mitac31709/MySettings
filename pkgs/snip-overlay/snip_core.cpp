#include "snip_core.hpp"

#include <algorithm>
#include <cmath>
#include <limits>

namespace snip {

std::pair<double, double> MonitorInfo::logicalSize() const {
  const double s = (scale > 0.0) ? scale : 1.0;
  if (transform % 2 == 1) {
    return {static_cast<double>(height) / s, static_cast<double>(width) / s};
  }
  return {static_cast<double>(width) / s, static_cast<double>(height) / s};
}

std::vector<MonitorInfo> parseMonitors(const nlohmann::json& raw) {
  std::vector<MonitorInfo> monitors;
  if (!raw.is_array()) return monitors;

  for (const auto& item : raw) {
    if (!item.is_object()) continue;
    if (item.value("disabled", false)) continue;

    MonitorInfo m;
    m.name = item.value("name", std::string{});
    m.x = item.value("x", 0);
    m.y = item.value("y", 0);
    m.width = item.value("width", 0);
    m.height = item.value("height", 0);
    m.scale = item.value("scale", 1.0);
    if (m.scale <= 0.0) m.scale = 1.0;
    m.transform = item.value("transform", 0);
    m.focused = item.value("focused", false);
    if (item.contains("activeWorkspace") && item["activeWorkspace"].is_object()) {
      m.activeWorkspaceId = item["activeWorkspace"].value("id", -1);
    }
    monitors.push_back(std::move(m));
  }
  return monitors;
}

std::vector<WindowRect> windowsForMonitor(const nlohmann::json& clientsRaw, const MonitorInfo& mon) {
  std::vector<WindowRect> result;
  if (!clientsRaw.is_array()) return result;

  const auto [monLW, monLH] = mon.logicalSize();

  for (const auto& c : clientsRaw) {
    if (!c.is_object()) continue;
    if (!c.value("mapped", false) || c.value("hidden", false)) continue;

    int wsId = -999999;
    if (c.contains("workspace") && c["workspace"].is_object()) {
      wsId = c["workspace"].value("id", -999999);
    }
    const bool pinned = c.value("pinned", false);
    if (!pinned && wsId != mon.activeWorkspaceId) continue;

    if (!c.contains("at") || !c["at"].is_array() || c["at"].size() < 2) continue;
    if (!c.contains("size") || !c["size"].is_array() || c["size"].size() < 2) continue;

    const double lx1 = c["at"][0].get<double>() - static_cast<double>(mon.x);
    const double ly1 = c["at"][1].get<double>() - static_cast<double>(mon.y);
    const double lx2 = lx1 + c["size"][0].get<double>();
    const double ly2 = ly1 + c["size"][1].get<double>();

    const double cx1 = std::clamp(lx1, 0.0, monLW);
    const double cy1 = std::clamp(ly1, 0.0, monLH);
    const double cx2 = std::clamp(lx2, 0.0, monLW);
    const double cy2 = std::clamp(ly2, 0.0, monLH);
    const double cw = cx2 - cx1;
    const double ch = cy2 - cy1;
    if (cw < 2.0 || ch < 2.0) continue;

    WindowRect r;
    r.address = c.value("address", std::string{});
    r.title = c.value("title", std::string{});
    r.className = c.value("class", std::string{});
    r.x = cx1;
    r.y = cy1;
    r.w = cw;
    r.h = ch;
    r.floating = c.value("floating", false);
    r.focusHistoryId = c.value("focusHistoryID", 999999);
    result.push_back(std::move(r));
  }

  std::stable_sort(result.begin(), result.end(), [](const WindowRect& a, const WindowRect& b) {
    const int af = a.floating ? 0 : 1;
    const int bf = b.floating ? 0 : 1;
    if (af != bf) return af < bf;
    return a.focusHistoryId < b.focusHistoryId;
  });
  return result;
}

std::optional<WindowRect> hitTestWindow(const std::vector<WindowRect>& windows, double x, double y) {
  for (const auto& win : windows) {
    if (win.x <= x && x <= (win.x + win.w) && win.y <= y && y <= (win.y + win.h)) {
      return win;
    }
  }
  return std::nullopt;
}

RectF normalizeRect(double x1, double y1, double x2, double y2) {
  return RectF{
      .x = std::min(x1, x2),
      .y = std::min(y1, y2),
      .w = std::abs(x2 - x1),
      .h = std::abs(y2 - y1),
  };
}

PixelRect logicalRectToPixelRect(double lx, double ly, double lw, double lh,
                                 double allocW, double allocH, int imgW, int imgH) {
  if (allocW <= 0.0 || allocH <= 0.0 || imgW <= 0 || imgH <= 0) {
    return PixelRect{0, 0, std::max(1, imgW), std::max(1, imgH)};
  }
  const double sx = static_cast<double>(imgW) / allocW;
  const double sy = static_cast<double>(imgH) / allocH;

  const int px1 = std::clamp(static_cast<int>(std::floor(lx * sx)), 0, imgW - 1);
  const int py1 = std::clamp(static_cast<int>(std::floor(ly * sy)), 0, imgH - 1);
  const int px2 = std::clamp(static_cast<int>(std::ceil((lx + lw) * sx)), px1 + 1, imgW);
  const int py2 = std::clamp(static_cast<int>(std::ceil((ly + lh) * sy)), py1 + 1, imgH);
  return PixelRect{px1, py1, px2 - px1, py2 - py1};
}

cairo_surface_t* cropRectSurface(cairo_surface_t* src, int px, int py, int pw, int ph) {
  cairo_surface_t* out = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, std::max(1, pw), std::max(1, ph));
  cairo_t* cr = cairo_create(out);
  cairo_set_operator(cr, CAIRO_OPERATOR_SOURCE);
  cairo_set_source_surface(cr, src, -px, -py);
  cairo_paint(cr);
  cairo_destroy(cr);
  return out;
}

cairo_surface_t* cropFreeformSurface(cairo_surface_t* src, const std::vector<PointF>& points,
                                     double allocW, double allocH) {
  if (points.size() < 3 || allocW <= 0.0 || allocH <= 0.0) return nullptr;

  const int imgW = cairo_image_surface_get_width(src);
  const int imgH = cairo_image_surface_get_height(src);
  if (imgW <= 0 || imgH <= 0) return nullptr;

  const double sx = static_cast<double>(imgW) / allocW;
  const double sy = static_cast<double>(imgH) / allocH;

  std::vector<PointF> pxPts;
  pxPts.reserve(points.size());
  double minXF = std::numeric_limits<double>::max();
  double minYF = std::numeric_limits<double>::max();
  double maxXF = std::numeric_limits<double>::lowest();
  double maxYF = std::numeric_limits<double>::lowest();

  for (const auto& pt : points) {
    const double px = std::clamp(pt.x * sx, 0.0, static_cast<double>(imgW));
    const double py = std::clamp(pt.y * sy, 0.0, static_cast<double>(imgH));
    pxPts.push_back({px, py});
    minXF = std::min(minXF, px);
    minYF = std::min(minYF, py);
    maxXF = std::max(maxXF, px);
    maxYF = std::max(maxYF, py);
  }

  const int minX = std::max(0, static_cast<int>(std::floor(minXF)));
  const int minY = std::max(0, static_cast<int>(std::floor(minYF)));
  const int maxX = std::min(imgW, static_cast<int>(std::ceil(maxXF)));
  const int maxY = std::min(imgH, static_cast<int>(std::ceil(maxYF)));
  const int bw = maxX - minX;
  const int bh = maxY - minY;
  if (bw < 2 || bh < 2) return nullptr;

  cairo_surface_t* out = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, bw, bh);
  cairo_t* cr = cairo_create(out);
  cairo_set_antialias(cr, CAIRO_ANTIALIAS_BEST);

  cairo_move_to(cr, pxPts[0].x - minX, pxPts[0].y - minY);
  for (size_t i = 1; i < pxPts.size(); ++i) {
    cairo_line_to(cr, pxPts[i].x - minX, pxPts[i].y - minY);
  }
  cairo_close_path(cr);
  cairo_clip(cr);

  cairo_set_source_surface(cr, src, -minX, -minY);
  cairo_paint(cr);
  cairo_destroy(cr);
  return out;
}

}  // namespace snip
