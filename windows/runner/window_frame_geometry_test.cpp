#include "window_frame_geometry.h"

#include <cassert>
#include <iostream>

int main() {
  // No HWNDs, message pumps or desktop interaction: pure geometry only.
  const RECT bounds{-1920, -300, -640, 420};
  assert(FrameResizeHit(bounds, {-1919, -299}, 8, 8, false) == HTTOPLEFT);
  assert(FrameResizeHit(bounds, {-641, -299}, 8, 8, false) == HTTOPRIGHT);
  assert(FrameResizeHit(bounds, {-1919, 419}, 8, 8, false) == HTBOTTOMLEFT);
  assert(FrameResizeHit(bounds, {-641, 419}, 8, 8, false) == HTBOTTOMRIGHT);
  assert(FrameResizeHit(bounds, {-1500, -299}, 8, 8, false) == HTTOP);
  assert(FrameResizeHit(bounds, {-1500, 419}, 8, 8, false) == HTBOTTOM);
  assert(FrameResizeHit(bounds, {-1919, 0}, 8, 8, false) == HTLEFT);
  assert(FrameResizeHit(bounds, {-641, 0}, 8, 8, false) == HTRIGHT);
  assert(FrameResizeHit(bounds, {-1912, -292}, 8, 8, false) == HTCLIENT);
  assert(FrameResizeHit(bounds, {-1921, 0}, 8, 8, false) == HTNOWHERE);
  assert(FrameResizeHit(bounds, {-640, 0}, 8, 8, false) == HTNOWHERE);
  assert(FrameResizeHit(bounds, {-1919, -299}, 8, 8, true) == HTCLIENT);
  // 150% DPI with independently calculated vertical/horizontal borders.
  assert(FrameResizeHit(bounds, {-1910, -291}, 12, 10, false) == HTTOPLEFT);
  assert(FrameResizeHit(bounds, {-1908, -290}, 12, 10, false) == HTCLIENT);

  MINMAXINFO limits{};
  const RECT left_monitor{-1920, 0, 0, 1080};
  const RECT left_taskbar{-1880, 0, 0, 1080};
  SetFrameMaximizedBounds(limits, left_monitor, left_taskbar);
  assert(limits.ptMaxPosition.x == 40 && limits.ptMaxPosition.y == 0);
  assert(limits.ptMaxSize.x == 1880 && limits.ptMaxSize.y == 1080);
  const RECT upper_monitor{0, -1440, 2560, 0};
  const RECT top_taskbar{0, -1400, 2560, 0};
  SetFrameMaximizedBounds(limits, upper_monitor, top_taskbar);
  assert(limits.ptMaxPosition.x == 0 && limits.ptMaxPosition.y == 40);
  assert(limits.ptMaxSize.x == 2560 && limits.ptMaxSize.y == 1400);
  const RECT primary{0, 0, 1920, 1080};
  const RECT bottom_taskbar{0, 0, 1920, 1040};
  SetFrameMaximizedBounds(limits, primary, bottom_taskbar);
  assert(limits.ptMaxPosition.x == 0 && limits.ptMaxPosition.y == 0);
  assert(limits.ptMaxSize.x == 1920 && limits.ptMaxSize.y == 1040);
  std::cout << "window frame geometry: 20 assertions passed\n";
  return 0;
}
