#include "snip_core.hpp"

#include <cassert>
#include <cmath>
#include <iostream>

using json = nlohmann::json;

static void testParseMonitorsAndLogicalSize() {
  json raw = json::array({
      {{"name", "eDP-1"}, {"x", 0}, {"y", 0}, {"width", 1920}, {"height", 1080},
       {"scale", 1.25}, {"transform", 0}, {"focused", true}, {"activeWorkspace", {{"id", 2}}}},
      {{"name", "HDMI-A-1"}, {"x", 1536}, {"y", 0}, {"width", 1920}, {"height", 1080},
       {"scale", 1.0}, {"transform", 1}, {"focused", false}, {"activeWorkspace", {{"id", 5}}}},
      {{"name", "DP-2"}, {"disabled", true}, {"width", 1920}, {"height", 1080}, {"scale", 1.0}},
  });
  auto mons = snip::parseMonitors(raw);
  assert(mons.size() == 2);
  auto [w0, h0] = mons[0].logicalSize();
  auto [w1, h1] = mons[1].logicalSize();
  assert(std::abs(w0 - 1536.0) < 1e-6 && std::abs(h0 - 864.0) < 1e-6);
  assert(std::abs(w1 - 1080.0) < 1e-6 && std::abs(h1 - 1920.0) < 1e-6);
}

static void testWindowsForMonitorZOrderAndHitTest() {
  snip::MonitorInfo mon;
  mon.name = "eDP-1";
  mon.x = 100;
  mon.y = 0;
  mon.width = 1000;
  mon.height = 800;
  mon.scale = 1.0;
  mon.transform = 0;
  mon.focused = true;
  mon.activeWorkspaceId = 1;

  json clients = json::array({
      {{"address", "0x1"}, {"title", "Tiled"}, {"class", "term"}, {"mapped", true}, {"hidden", false},
       {"workspace", {{"id", 1}}}, {"at", {100, 0}}, {"size", {1000, 800}}, {"floating", false}, {"focusHistoryID", 0}},
      {{"address", "0x2"}, {"title", "FloatingBack"}, {"class", "dialog"}, {"mapped", true}, {"hidden", false},
       {"workspace", {{"id", 1}}}, {"at", {200, 100}}, {"size", {300, 200}}, {"floating", true}, {"focusHistoryID", 2}},
      {{"address", "0x3"}, {"title", "FloatingFront"}, {"class", "popup"}, {"mapped", true}, {"hidden", false},
       {"workspace", {{"id", 1}}}, {"at", {250, 150}}, {"size", {200, 100}}, {"floating", true}, {"focusHistoryID", 1}},
      {{"address", "0x4"}, {"title", "OtherWS"}, {"class", "other"}, {"mapped", true}, {"hidden", false},
       {"workspace", {{"id", 2}}}, {"at", {100, 0}}, {"size", {500, 500}}, {"floating", false}, {"focusHistoryID", 0}},
  });

  auto wins = snip::windowsForMonitor(clients, mon);
  assert(wins.size() == 3);
  assert(wins[0].address == "0x3");
  assert(wins[1].address == "0x2");
  assert(wins[2].address == "0x1");

  auto h1 = snip::hitTestWindow(wins, 200.0, 200.0);
  assert(h1.has_value() && h1->address == "0x3");
  auto h2 = snip::hitTestWindow(wins, 120.0, 120.0);
  assert(h2.has_value() && h2->address == "0x2");
  auto h3 = snip::hitTestWindow(wins, 50.0, 50.0);
  assert(h3.has_value() && h3->address == "0x1");
}

static void testLogicalToPixelAndCropRect() {
  auto r = snip::normalizeRect(80.0, 60.0, 20.0, 10.0);
  assert(r.x == 20.0 && r.y == 10.0 && r.w == 60.0 && r.h == 50.0);

  auto pr = snip::logicalRectToPixelRect(20.0, 10.0, 60.0, 50.0, 100.0, 100.0, 200, 200);
  assert(pr.x == 40 && pr.y == 20 && pr.w == 120 && pr.h == 100);

  cairo_surface_t* src = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, 200, 200);
  cairo_t* cr = cairo_create(src);
  cairo_set_source_rgba(cr, 0.2, 0.4, 0.8, 1.0);
  cairo_paint(cr);
  cairo_destroy(cr);

  cairo_surface_t* cropped = snip::cropRectSurface(src, pr.x, pr.y, pr.w, pr.h);
  assert(cairo_image_surface_get_width(cropped) == 120);
  assert(cairo_image_surface_get_height(cropped) == 100);
  cairo_surface_destroy(cropped);
  cairo_surface_destroy(src);
}

static void testCropFreeformTransparency() {
  cairo_surface_t* src = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, 100, 100);
  cairo_t* cr = cairo_create(src);
  cairo_set_source_rgba(cr, 1.0, 0.0, 0.0, 1.0);
  cairo_paint(cr);
  cairo_destroy(cr);

  cairo_surface_t* out = snip::cropFreeformSurface(
      src, {{10.0, 10.0}, {90.0, 10.0}, {90.0, 90.0}}, 100.0, 100.0);
  assert(out != nullptr);
  assert(cairo_image_surface_get_width(out) == 80);
  assert(cairo_image_surface_get_height(out) == 80);

  cairo_surface_flush(out);
  const unsigned char* data = cairo_image_surface_get_data(out);
  const int stride = cairo_image_surface_get_stride(out);
  assert(data[77 * stride + 2 * 4 + 3] == 0);
  assert(data[10 * stride + 70 * 4 + 3] == 255);

  cairo_surface_destroy(out);
  cairo_surface_destroy(src);
}

int main() {
  testParseMonitorsAndLogicalSize();
  testWindowsForMonitorZOrderAndHitTest();
  testLogicalToPixelAndCropRect();
  testCropFreeformTransparency();
  std::cout << "snip_core C++ tests OK\n";
  return 0;
}
