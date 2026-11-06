#ifndef RUNNER_WINDOW_FRAME_GEOMETRY_H_
#define RUNNER_WINDOW_FRAME_GEOMETRY_H_

#include <windows.h>

// Pure geometry: screen coordinates can be negative on secondary monitors.
// Keep this independent of HWNDs so boundary cases can be tested without UI.
inline LRESULT FrameResizeHit(const RECT& bounds, const POINT& point,
                              int border_x, int border_y, bool maximized) {
  if (point.x < bounds.left || point.x >= bounds.right ||
      point.y < bounds.top || point.y >= bounds.bottom) return HTNOWHERE;
  if (maximized) return HTCLIENT;
  const bool left = point.x < bounds.left + border_x;
  const bool right = point.x >= bounds.right - border_x;
  const bool top = point.y < bounds.top + border_y;
  const bool bottom = point.y >= bounds.bottom - border_y;
  if (top) return left ? HTTOPLEFT : right ? HTTOPRIGHT : HTTOP;
  if (bottom) return left ? HTBOTTOMLEFT : right ? HTBOTTOMRIGHT : HTBOTTOM;
  return left ? HTLEFT : right ? HTRIGHT : HTCLIENT;
}

inline void SetFrameMaximizedBounds(MINMAXINFO& limits, const RECT& monitor,
                                   const RECT& work) {
  limits.ptMaxPosition.x = work.left - monitor.left;
  limits.ptMaxPosition.y = work.top - monitor.top;
  limits.ptMaxSize.x = work.right - work.left;
  limits.ptMaxSize.y = work.bottom - work.top;
}

#endif  // RUNNER_WINDOW_FRAME_GEOMETRY_H_
