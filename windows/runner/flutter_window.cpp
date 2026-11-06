#include "flutter_window.h"

#include <optional>
#include <algorithm>
#include <dwmapi.h>
#include <commctrl.h>
#include <windowsx.h>

#include "flutter/generated_plugin_registrant.h"
#include "secure_channel.h"
#include "shelf_file_drop.h"
#include "window_frame_geometry.h"

namespace {
constexpr UINT kPerformanceArmMessage = WM_APP + 0x120;
constexpr UINT_PTR kPerformanceForegroundTimer = 0x424750;
constexpr UINT_PTR kPerformanceCadenceTimer = 0x424751;
constexpr UINT_PTR kFrameViewSubclass = 0x424752;
// Windows 11's optional border color attribute. Windows 10 rejects it and
// relies on WM_NCCALCSIZE/WM_NCPAINT instead.
constexpr DWORD kDwmBorderColor = 34;
constexpr COLORREF kDwmColorNone = 0xfffffffe;
constexpr COLORREF kDwmColorDefault = 0xffffffff;

UINT FrameDpi(HWND window) {
  const UINT dpi = ::GetDpiForWindow(window);
  return dpi == 0 ? 96 : dpi;
}
int64_t PerformanceCounter() {
  LARGE_INTEGER value;
  ::QueryPerformanceCounter(&value);
  return value.QuadPart;
}
int64_t PerformanceFrequency() {
  LARGE_INTEGER value;
  ::QueryPerformanceFrequency(&value);
  return value.QuadPart;
}
int64_t FileTimeMicros(const FILETIME& value) {
  ULARGE_INTEGER ticks;
  ticks.LowPart = value.dwLowDateTime;
  ticks.HighPart = value.dwHighDateTime;
  return static_cast<int64_t>(ticks.QuadPart / 10) - 11644473600000000LL;
}
int64_t UtcMicros() {
  FILETIME value;
  ::GetSystemTimePreciseAsFileTime(&value);
  return FileTimeMicros(value);
}
bool ForegroundWindow(HWND window) {
  const HWND foreground = ::GetForegroundWindow();
  return foreground == window || ::IsChild(window, foreground);
}
int64_t PerformanceInteger(const flutter::EncodableMap& map, const char* name) {
  const auto found = map.find(flutter::EncodableValue(name));
  if (found == map.end()) return -1;
  if (const auto* value = std::get_if<int64_t>(&found->second)) return *value;
  if (const auto* value = std::get_if<int32_t>(&found->second)) return *value;
  return -1;
}
}  // namespace

thread_local FlutterWindow* FlutterWindow::perf_instance_ = nullptr;

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  secure_channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
    flutter_controller_->engine()->messenger(), "dev.bandu/secure",
    &flutter::StandardMethodCodec::GetInstance());
  RegisterSecureChannel(*secure_channel_);
  SetChildContent(flutter_controller_->view()->GetNativeWindow());
  appearance_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "dev.bandu/window-appearance",
          &flutter::StandardMethodCodec::GetInstance());
  appearance_channel_->SetMethodCallHandler([this](const auto& call, auto result) {
    using flutter::EncodableValue;
    const auto& method = call.method_name();
    if (method == "getWindowState") {
      result->Success(EncodableValue(WindowState()));
      return;
    }
    if (method == "setTransparencyEnabled" || method == "setCustomFrameEnabled") {
      const auto* enabled = call.arguments()
          ? std::get_if<bool>(call.arguments()) : nullptr;
      if (!enabled) {
        result->Error("invalid-argument", "Expected a window setting boolean");
        return;
      }
      const HRESULT status = method == "setTransparencyEnabled"
          ? ApplyWindowTransparency(*enabled) : SetCustomFrameEnabled(*enabled);
      if (FAILED(status)) {
        result->Error("window-appearance-unavailable",
                      "Windows could not update the window appearance",
                      EncodableValue(static_cast<int64_t>(status)));
        return;
      }
      if (method == "setTransparencyEnabled") transparency_enabled_ = *enabled;
      flutter_controller_->ForceRedraw();
      result->Success(EncodableValue(true));
      return;
    }
    const HWND window = GetHandle();
    if (!window) {
      result->Error("window-closed", "The window is no longer available");
      return;
    }
    if (method == "startDragging") {
      if (!custom_frame_enabled_) {
        result->Error("custom-frame-disabled", "The native frame handles dragging");
        return;
      }
      POINT cursor{};
      if (!::GetCursorPos(&cursor)) {
        result->Error("cursor-unavailable", "Cannot locate the pointer");
        return;
      }
      ::ReleaseCapture();
      // Reply before entering the OS move loop. Keeping WS_CAPTION and
      // WS_THICKFRAME preserves snap and dragging a maximized window to restore.
      result->Success(EncodableValue(true));
      ::PostMessageW(window, WM_NCLBUTTONDOWN, HTCAPTION,
                     MAKELPARAM(cursor.x, cursor.y));
      return;
    }
    if (method == "minimize" || method == "toggleMaximize" || method == "close") {
      const WPARAM command = method == "minimize" ? SC_MINIMIZE
          : method == "close" ? SC_CLOSE
          : ::IsZoomed(window) ? SC_RESTORE : SC_MAXIMIZE;
      result->Success(EncodableValue(true));
      // In particular, close must not destroy this channel before its reply.
      ::PostMessageW(window, WM_SYSCOMMAND, command, 0);
      return;
    }
    result->NotImplemented();
  });
  shelf_file_drop_ = std::make_unique<ShelfFileDropHost>(
      flutter_controller_->engine()->messenger(),
      flutter_controller_->view()->GetNativeWindow());
  perf_channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      flutter_controller_->engine()->messenger(), "dev.bandu/ordinary-performance",
      &flutter::StandardMethodCodec::GetInstance());
  perf_channel_->SetMethodCallHandler([this](const auto& call, auto result) {
    using flutter::EncodableMap;
    using flutter::EncodableValue;
    const auto& arguments = project_.dart_entrypoint_arguments();
    const bool requested = std::any_of(arguments.begin(), arguments.end(),
        [](const std::string& value) { return value.rfind("--ordinary-perf-root=", 0) == 0; });
    if (!requested) { result->Error("disabled", "Ordinary measurement opt-in is absent"); return; }
    if (call.method_name() == "enable") {
      if (!perf_enabled_) {
        const auto* options = std::get_if<EncodableMap>(call.arguments());
        if (options) {
          const auto option = options->find(EncodableValue("passive"));
          if (option != options->end()) {
            const auto* passive = std::get_if<bool>(&option->second);
            perf_passive_ = passive && *passive;
          }
        }
        perf_instance_ = this;
        perf_input_hook_ = ::SetWindowsHookExW(WH_GETMESSAGE, PerformanceInputHook,
                                             nullptr, ::GetCurrentThreadId());
        if (!perf_input_hook_) {
          perf_instance_ = nullptr;
          result->Error("input_observer", "Cannot observe this platform thread"); return;
        }
        perf_enabled_ = true;
        if (perf_passive_) {
          perf_foreground_hook_ = ::SetWinEventHook(EVENT_SYSTEM_FOREGROUND,
              EVENT_SYSTEM_FOREGROUND, nullptr, PerformanceForegroundEvent,
              0, 0, WINEVENT_OUTOFCONTEXT);
          ::SetTimer(GetHandle(), kPerformanceCadenceTimer, 20, nullptr);
          RecordCadenceState("enabled");
        }
      }
      FILETIME created{}, exited{}, kernel{}, user{};
      const bool created_known = ::GetProcessTimes(::GetCurrentProcess(), &created,
                                                  &exited, &kernel, &user);
      result->Success(EncodableValue(EncodableMap{
          {EncodableValue("qpcFrequency"), EncodableValue(PerformanceFrequency())},
          {EncodableValue("qpc"), EncodableValue(PerformanceCounter())},
          {EncodableValue("utcMicros"), EncodableValue(UtcMicros())},
          {EncodableValue("processCreationUtcMicros"), EncodableValue(created_known ? FileTimeMicros(created) : int64_t(0))},
          {EncodableValue("pid"), EncodableValue(static_cast<int64_t>(::GetCurrentProcessId()))},
          {EncodableValue("foregroundEventHookKnown"), EncodableValue(perf_foreground_hook_ != nullptr)},
          {EncodableValue("passiveNoExtraFrameRequests"), EncodableValue(perf_passive_)},
      }));
      return;
    }
    if (!perf_enabled_) { result->Error("disabled", "Enable this observer first"); return; }
    if (call.method_name() == "drain-cadence") {
      if (!perf_passive_) { result->Error("mode", "Passive cadence mode required"); return; }
      RecordCadenceState("drain");
      flutter::EncodableList events;
      events.swap(perf_cadence_events_);
      result->Success(EncodableValue(EncodableMap{
          {EncodableValue("events"), EncodableValue(std::move(events))},
          {EncodableValue("droppedNativeEvents"), EncodableValue(perf_cadence_dropped_)},
          {EncodableValue("foregroundEventHookKnown"), EncodableValue(perf_foreground_hook_ != nullptr)},
          {EncodableValue("qpcFrequency"), EncodableValue(PerformanceFrequency())},
      }));
      return;
    }
    if (call.method_name() == "arm") {
      if (perf_passive_) { result->Error("mode", "Passive mode never arms extra frames"); return; }
      const auto* map = std::get_if<EncodableMap>(call.arguments());
      if (!map) { result->Error("input", "Expected a measurement label"); return; }
      const auto found = map->find(EncodableValue("label"));
      const auto* label = found == map->end() ? nullptr : std::get_if<std::string>(&found->second);
      if (!label || label->empty() || label->size() > 64 || perf_active_ || perf_completed_) {
        result->Error("busy", "Invalid label or an unconsumed measurement"); return;
      }
      const int64_t evidence_utc = PerformanceInteger(*map, "evidenceUtcMicros");
      const int64_t expected_message = PerformanceInteger(*map, "expectedInputMessage");
      const int64_t expected_key = PerformanceInteger(*map, "expectedVirtualKey");
      const int64_t raster_fence_frame = PerformanceInteger(*map, "rasterFenceFrameNumber");
      const int64_t raster_fence_arrival = PerformanceInteger(*map, "rasterFenceArrivalUtcMicros");
      if (evidence_utc <= 0 || (expected_message != 0 && expected_message != WM_KEYDOWN &&
          expected_message != WM_LBUTTONDOWN) || expected_key < 0 || expected_key > 255 ||
          raster_fence_frame < 0 || raster_fence_arrival < evidence_utc) {
        result->Error("evidence", "A bounded UI action and completed target raster fence are required"); return;
      }
      perf_label_ = *label;
      perf_evidence_utc_micros_ = evidence_utc;
      perf_expected_message_ = static_cast<UINT>(expected_message);
      perf_expected_key_ = static_cast<WPARAM>(expected_key);
      perf_raster_fence_frame_ = raster_fence_frame;
      perf_raster_fence_arrival_utc_micros_ = raster_fence_arrival;
      perf_active_ = true;
      ++perf_token_;
      perf_sample_input_ = perf_input_;
      perf_request_qpc_ = PerformanceCounter();
      perf_foreground_at_request_ = ForegroundWindow(GetHandle());
      perf_arm_result_ = std::move(result);
      if (first_frame_shown_) ::PostMessageW(GetHandle(), kPerformanceArmMessage, 0, 0);
      return;
    }
    if (call.method_name() == "wait") {
      const auto* token = std::get_if<int64_t>(call.arguments());
      const auto* small_token = std::get_if<int32_t>(call.arguments());
      const int64_t expected = token ? *token : small_token ? *small_token : -1;
      if (expected != perf_token_ || perf_wait_result_ || (!perf_active_ && !perf_completed_)) {
        result->Error("token", "Unknown or already consumed measurement"); return;
      }
      if (perf_completed_) {
        result->Success(EncodableValue(*perf_completed_));
        perf_completed_.reset();
      } else {
        perf_wait_result_ = std::move(result);
      }
      return;
    }
    result->NotImplemented();
  });

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
    first_frame_shown_ = true;
    // The SDK clears its one-shot callback after this lambda returns. Never
    // replace that slot from inside this initial Show callback.
    if (perf_active_) ::PostMessageW(GetHandle(), kPerformanceArmMessage, 0, 0);
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  // Revoke the OLE target while its view and messenger still exist.
  shelf_file_drop_.reset();
  if (frame_view_) {
    ::RemoveWindowSubclass(frame_view_, FrameViewSubclass, kFrameViewSubclass);
    frame_view_ = nullptr;
  }
  custom_frame_enabled_ = false;
  appearance_channel_.reset();
  transparency_enabled_ = false;
  ::KillTimer(GetHandle(), kPerformanceForegroundTimer);
  ::KillTimer(GetHandle(), kPerformanceCadenceTimer);
  if (perf_foreground_hook_) ::UnhookWinEvent(perf_foreground_hook_);
  perf_foreground_hook_ = nullptr;
  if (perf_input_hook_) ::UnhookWindowsHookEx(perf_input_hook_);
  perf_input_hook_ = nullptr;
  if (perf_instance_ == this) perf_instance_ = nullptr;
  if (perf_arm_result_) perf_arm_result_->Error("closed", "Window closed before frame arm");
  if (perf_wait_result_) perf_wait_result_->Error("closed", "Window closed before DWM completion");
  perf_arm_result_.reset();
  perf_wait_result_.reset();
  perf_channel_.reset();
  secure_channel_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

HRESULT FlutterWindow::ApplyWindowTransparency(bool enabled) {
  if (!GetHandle()) return E_HANDLE;
  BOOL composition = FALSE;
  const HRESULT composition_status = ::DwmIsCompositionEnabled(&composition);
  if (FAILED(composition_status)) return composition_status;
  if (!composition) return enabled ? E_FAIL : S_OK;

  // DWM consumes the Flutter surface's per-pixel alpha. Never use layered
  // window alpha here: that would also fade text, covers and all controls.
  // An empty blur region keeps the desktop sharp while enabling alpha
  // composition. This applies only to the top-level HWND; Flutter's child
  // view continues to receive normal input and the system frame is retained.
  // https://learn.microsoft.com/windows/win32/api/dwmapi/nf-dwmapi-dwmenableblurbehindwindow
  DWM_BLURBEHIND blur{};
  blur.dwFlags = DWM_BB_ENABLE;
  blur.fEnable = enabled ? TRUE : FALSE;
  HRGN region = nullptr;
  if (enabled) {
    region = ::CreateRectRgn(0, 0, -1, -1);
    if (!region) return E_OUTOFMEMORY;
    blur.dwFlags |= DWM_BB_BLURREGION;
    blur.hRgnBlur = region;
  }
  const HRESULT status = ::DwmEnableBlurBehindWindow(GetHandle(), &blur);
  // DWM copies the region during the call; ownership remains with this host.
  if (region) ::DeleteObject(region);
  return status;
}

void FlutterWindow::ApplyFrameDecoration(bool custom) {
  // Keep DWM rendering available for per-pixel alpha. DWMNCRP_DISABLED would
  // also disable the blur-behind composition used by transparent backgrounds.
  // WM_NCCALCSIZE removes the actual non-client area in custom-frame mode.
  const DWMNCRENDERINGPOLICY policy = custom
      ? DWMNCRP_ENABLED : DWMNCRP_USEWINDOWSTYLE;
  ::DwmSetWindowAttribute(GetHandle(), DWMWA_NCRENDERING_POLICY,
                          &policy, sizeof(policy));
  const COLORREF border = custom ? kDwmColorNone : kDwmColorDefault;
  ::DwmSetWindowAttribute(GetHandle(), kDwmBorderColor, &border, sizeof(border));
}

HRESULT FlutterWindow::SetCustomFrameEnabled(bool enabled) {
  if (!GetHandle() || !flutter_controller_) return E_HANDLE;
  if (custom_frame_enabled_ == enabled) return S_OK;
  const HWND child = flutter_controller_->view()->GetNativeWindow();
  if (enabled) {
    // The Flutter view occupies the entire client area. Its border must pass
    // hit testing back to this parent; otherwise only the child sees resizing.
    if (!::SetWindowSubclass(child, FrameViewSubclass, kFrameViewSubclass,
                              reinterpret_cast<DWORD_PTR>(this))) return E_FAIL;
    frame_view_ = child;
  }
  custom_frame_enabled_ = enabled;
  ApplyFrameDecoration(enabled);
  if (!::SetWindowPos(GetHandle(), nullptr, 0, 0, 0, 0,
                      SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER |
                      SWP_NOACTIVATE | SWP_FRAMECHANGED)) {
    custom_frame_enabled_ = !enabled;
    ApplyFrameDecoration(!enabled);
    if (enabled) {
      ::RemoveWindowSubclass(child, FrameViewSubclass, kFrameViewSubclass);
      frame_view_ = nullptr;
    }
    return E_FAIL;
  }
  if (!enabled && frame_view_) {
    ::RemoveWindowSubclass(frame_view_, FrameViewSubclass, kFrameViewSubclass);
    frame_view_ = nullptr;
  }
  // Changing the non-client policy can reset DWM attributes. Reapply the
  // selected per-pixel composition without setting a global window alpha.
  if (transparency_enabled_) ApplyWindowTransparency(true);
  NotifyWindowState();
  return S_OK;
}

LRESULT FlutterWindow::ResizeHitTest(LPARAM screen_position) {
  RECT bounds{};
  if (!::GetWindowRect(GetHandle(), &bounds)) return HTCLIENT;
  const UINT dpi = FrameDpi(GetHandle());
  const int padding = ::GetSystemMetricsForDpi(SM_CXPADDEDBORDER, dpi);
  const int border_x = std::max(1,
      ::GetSystemMetricsForDpi(SM_CXSIZEFRAME, dpi) + padding);
  const int border_y = std::max(1,
      ::GetSystemMetricsForDpi(SM_CYSIZEFRAME, dpi) + padding);
  const POINT point{GET_X_LPARAM(screen_position), GET_Y_LPARAM(screen_position)};
  return FrameResizeHit(bounds, point, border_x, border_y,
                         ::IsZoomed(GetHandle()) != FALSE);
}

LRESULT CALLBACK FlutterWindow::FrameViewSubclass(HWND window, UINT message,
    WPARAM wparam, LPARAM lparam, UINT_PTR subclass_id, DWORD_PTR reference) {
  auto* host = reinterpret_cast<FlutterWindow*>(reference);
  if (message == WM_NCDESTROY) {
    ::RemoveWindowSubclass(window, FrameViewSubclass, subclass_id);
    if (host->frame_view_ == window) host->frame_view_ = nullptr;
  } else if (host->custom_frame_enabled_ && message == WM_NCHITTEST) {
    const LRESULT hit = host->ResizeHitTest(lparam);
    if (hit != HTCLIENT && hit != HTNOWHERE) {
      // HTTRANSPARENT only continues hit testing through windows on this
      // thread. The parent handles these edges; desktop input stays blocked.
      return HTTRANSPARENT;
    }
  }
  return ::DefSubclassProc(window, message, wparam, lparam);
}

flutter::EncodableMap FlutterWindow::WindowState() {
  using flutter::EncodableValue;
  return {
      {EncodableValue("customFrame"), EncodableValue(custom_frame_enabled_)},
      {EncodableValue("maximized"),
       EncodableValue(GetHandle() && ::IsZoomed(GetHandle()) != FALSE)},
  };
}

void FlutterWindow::NotifyWindowState() {
  if (!appearance_channel_) return;
  appearance_channel_->InvokeMethod("windowStateChanged",
      std::make_unique<flutter::EncodableValue>(WindowState()));
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (custom_frame_enabled_) {
    switch (message) {
      case WM_NCCALCSIZE:
        // Preserve the proposed full window rectangle as the client area.
        // WS_CAPTION/WS_THICKFRAME remain for OS move/resize/snap commands.
        return 0;
      case WM_NCHITTEST:
        return ResizeHitTest(lparam);
      case WM_NCPAINT:
        return 0;
      case WM_NCACTIVATE:
        // -1 suppresses native caption repaint while retaining activation.
        return ::DefWindowProcW(hwnd, message, wparam, -1);
      case WM_GETMINMAXINFO: {
        const HMONITOR monitor = ::MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
        MONITORINFO info{};
        info.cbSize = sizeof(info);
        if (::GetMonitorInfoW(monitor, &info)) {
          auto* limits = reinterpret_cast<MINMAXINFO*>(lparam);
          SetFrameMaximizedBounds(*limits, info.rcMonitor, info.rcWork);
          // Keep the title controls usable even at the minimum window size.
          const UINT dpi = FrameDpi(hwnd);
          limits->ptMinTrackSize.x = std::min(limits->ptMaxSize.x,
              static_cast<LONG>(::MulDiv(280, static_cast<int>(dpi), 96)));
          limits->ptMinTrackSize.y = std::min(limits->ptMaxSize.y,
              static_cast<LONG>(::MulDiv(180, static_cast<int>(dpi), 96)));
        }
        return 0;
      }
      case WM_SIZE:
        NotifyWindowState();
        break;
      case WM_DWMCOMPOSITIONCHANGED:
      case WM_DWMCOLORIZATIONCOLORCHANGED:
        ApplyFrameDecoration(true);
        break;
    }
  }
  if (transparency_enabled_ &&
      (message == WM_DWMCOMPOSITIONCHANGED ||
       message == WM_DWMCOLORIZATIONCOLORCHANGED)) {
    ApplyWindowTransparency(true);
    if (flutter_controller_) flutter_controller_->ForceRedraw();
    // Continue normal processing so the system caption still follows its
    // light/dark theme and plugins can observe composition changes.
  }
  if (perf_passive_ && message == WM_TIMER && wparam == kPerformanceCadenceTimer) {
    RecordCadenceState("periodic20ms");
    return 0; // State sampling only: no redraw, frame or input requested.
  }
  if (perf_passive_ && (message == WM_ACTIVATE || message == WM_ACTIVATEAPP ||
      message == WM_SIZE || message == WM_SHOWWINDOW || message == WM_WINDOWPOSCHANGED)) {
    RecordCadenceState("window-message");
  }
  if (message == kPerformanceArmMessage ||
      (message == WM_TIMER && wparam == kPerformanceForegroundTimer)) {
    ArmPerformanceFrame();
    return 0;
  }
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}

LRESULT CALLBACK FlutterWindow::PerformanceInputHook(int code, WPARAM wparam,
                                                    LPARAM lparam) {
  if (code == HC_ACTION && wparam == PM_REMOVE && perf_instance_) {
    perf_instance_->RecordPerformanceInput(*reinterpret_cast<const MSG*>(lparam));
  }
  return ::CallNextHookEx(nullptr, code, wparam, lparam);
}

void FlutterWindow::RecordPerformanceInput(const MSG& message) {
  if (!perf_enabled_ || (message.hwnd != GetHandle() &&
      !::IsChild(GetHandle(), message.hwnd))) return;
  const bool page_key = message.message == WM_KEYDOWN &&
      (message.wParam == VK_NEXT || message.wParam == VK_PRIOR ||
       message.wParam == VK_LEFT || message.wParam == VK_RIGHT ||
       message.wParam == VK_HOME || message.wParam == VK_END);
  if (perf_passive_ && (page_key || message.message == WM_KEYUP ||
      message.message == WM_LBUTTONDOWN || message.message == WM_LBUTTONUP ||
      message.message == WM_MOUSEMOVE || message.message == WM_MOUSEWHEEL ||
      message.message == WM_MOUSEHWHEEL)) {
    using flutter::EncodableValue;
    PushCadenceEvent({
        {EncodableValue("kind"), EncodableValue("input")},
        {EncodableValue("message"), EncodableValue(static_cast<int64_t>(message.message))},
        {EncodableValue("wparam"), EncodableValue(static_cast<int64_t>(message.wParam))},
        {EncodableValue("lparam"), EncodableValue(static_cast<int64_t>(message.lParam))},
        {EncodableValue("messageTimeMs"), EncodableValue(static_cast<int64_t>(message.time))},
        {EncodableValue("foreground"), EncodableValue(ForegroundWindow(GetHandle()))},
    });
  }
  if (message.message != WM_LBUTTONDOWN && !page_key) return;
  ++perf_input_.sequence;
  perf_input_.qpc = PerformanceCounter();
  perf_input_.utc_micros = UtcMicros();
  perf_input_.message = message.message;
  perf_input_.key = page_key ? message.wParam : 0;
}

void CALLBACK FlutterWindow::PerformanceForegroundEvent(HWINEVENTHOOK, DWORD,
    HWND, LONG, LONG, DWORD, DWORD event_time) {
  if (perf_instance_ && perf_instance_->perf_passive_) {
    perf_instance_->RecordCadenceState("foreground-event", event_time);
  }
}

void FlutterWindow::PushCadenceEvent(flutter::EncodableMap event) {
  using flutter::EncodableValue;
  event[EncodableValue("sequence")] = EncodableValue(++perf_cadence_sequence_);
  event[EncodableValue("qpc")] = EncodableValue(PerformanceCounter());
  event[EncodableValue("utcMicros")] = EncodableValue(UtcMicros());
  if (perf_cadence_events_.size() >= 4096) { ++perf_cadence_dropped_; return; }
  perf_cadence_events_.push_back(EncodableValue(std::move(event)));
}

void FlutterWindow::RecordCadenceState(const char* cause, DWORD event_time) {
  if (!perf_passive_) return;
  using flutter::EncodableValue;
  DWORD cloaked = 0;
  const HRESULT cloak_status = ::DwmGetWindowAttribute(GetHandle(), DWMWA_CLOAKED,
      &cloaked, sizeof(cloaked));
  PushCadenceEvent({
      {EncodableValue("kind"), EncodableValue("state")},
      {EncodableValue("cause"), EncodableValue(cause)},
      {EncodableValue("eventTimeMs"), EncodableValue(static_cast<int64_t>(event_time))},
      {EncodableValue("callbackTickMs"), EncodableValue(static_cast<int64_t>(::GetTickCount()))},
      {EncodableValue("foreground"), EncodableValue(ForegroundWindow(GetHandle()))},
      {EncodableValue("visibleNotMinimized"), EncodableValue(::IsWindowVisible(GetHandle()) && !::IsIconic(GetHandle()))},
      {EncodableValue("onScreen"), EncodableValue(::MonitorFromWindow(GetHandle(), MONITOR_DEFAULTTONULL) != nullptr)},
      {EncodableValue("cloakedKnown"), EncodableValue(SUCCEEDED(cloak_status))},
      {EncodableValue("cloaked"), EncodableValue(static_cast<int64_t>(cloaked))},
      {EncodableValue("hwnd"), EncodableValue(static_cast<int64_t>(reinterpret_cast<intptr_t>(GetHandle())))},
  });
}

void FlutterWindow::ArmPerformanceFrame() {
  if (!perf_active_ || perf_frame_armed_ || !first_frame_shown_ || !flutter_controller_) return;
  // Do not raise or activate the window. Real Computer Use activation/input
  // remains external; any foreground wait is included in this upper bound.
  if (!ForegroundWindow(GetHandle()) || !::IsWindowVisible(GetHandle()) || ::IsIconic(GetHandle())) {
    ::SetTimer(GetHandle(), kPerformanceForegroundTimer, 20, nullptr);
    return;
  }
  ::KillTimer(GetHandle(), kPerformanceForegroundTimer);
  perf_frame_armed_ = true;
  perf_arm_qpc_ = PerformanceCounter();
  perf_foreground_at_arm_ = ForegroundWindow(GetHandle());
  flutter_controller_->engine()->SetNextFrameCallback([this]() { CompletePerformanceFrame(); });
  perf_arm_result_->Success(flutter::EncodableValue(perf_token_));
  perf_arm_result_.reset();
}

void FlutterWindow::CompletePerformanceFrame() {
  using flutter::EncodableMap;
  using flutter::EncodableValue;
  const int64_t frame_qpc = PerformanceCounter();
  BOOL composition = FALSE;
  const HRESULT composition_status = ::DwmIsCompositionEnabled(&composition);
  // MS documents completion of queued changes from this application, not the
  // entire desktop session and not a physical monitor's photon response.
  const HRESULT flush_status = ::DwmFlush();
  DWORD cloaked = 0;
  const HRESULT cloak_status = ::DwmGetWindowAttribute(GetHandle(), DWMWA_CLOAKED,
                                                       &cloaked, sizeof(cloaked));
  RECT rect{};
  const bool rect_known = ::GetWindowRect(GetHandle(), &rect);
  const bool visible = ::IsWindowVisible(GetHandle()) && !::IsIconic(GetHandle());
  const bool foreground = ForegroundWindow(GetHandle());
  const bool on_screen = ::MonitorFromWindow(GetHandle(), MONITOR_DEFAULTTONULL) != nullptr;
  const int64_t completed_qpc = PerformanceCounter();
  const bool stale_input = perf_sample_input_.sequence > 0 &&
      perf_sample_input_.utc_micros > perf_evidence_utc_micros_;
  const bool superseded = perf_input_.sequence != perf_sample_input_.sequence;
  const bool input_matches = perf_expected_message_ == 0 ||
      (perf_sample_input_.message == perf_expected_message_ &&
       (perf_expected_key_ == 0 || perf_sample_input_.key == perf_expected_key_));
  const bool eligible_reader_input = perf_expected_message_ != 0 &&
      perf_sample_input_.sequence > 0 && !stale_input && !superseded && input_matches;
  perf_completed_ = EncodableMap{
      {EncodableValue("token"), EncodableValue(perf_token_)},
      {EncodableValue("label"), EncodableValue(perf_label_)},
      {EncodableValue("inputSequence"), EncodableValue(perf_sample_input_.sequence)},
      {EncodableValue("inputQpc"), EncodableValue(perf_sample_input_.qpc)},
      {EncodableValue("inputUtcMicros"), EncodableValue(perf_sample_input_.utc_micros)},
      {EncodableValue("inputMessage"), EncodableValue(static_cast<int64_t>(perf_sample_input_.message))},
      {EncodableValue("inputVirtualKey"), EncodableValue(static_cast<int64_t>(perf_sample_input_.key))},
      {EncodableValue("evidenceUtcMicros"), EncodableValue(perf_evidence_utc_micros_)},
      {EncodableValue("expectedInputMessage"), EncodableValue(static_cast<int64_t>(perf_expected_message_))},
      {EncodableValue("expectedVirtualKey"), EncodableValue(static_cast<int64_t>(perf_expected_key_))},
      {EncodableValue("rasterFenceFrameNumber"), EncodableValue(perf_raster_fence_frame_)},
      {EncodableValue("rasterFenceArrivalUtcMicros"), EncodableValue(perf_raster_fence_arrival_utc_micros_)},
      {EncodableValue("staleInputAtArm"), EncodableValue(stale_input)},
      {EncodableValue("supersededAfterArm"), EncodableValue(superseded)},
      {EncodableValue("inputMatchesExpectedAction"), EncodableValue(input_matches)},
      {EncodableValue("inputEligibleForReaderLatency"), EncodableValue(eligible_reader_input)},
      {EncodableValue("armQpc"), EncodableValue(perf_arm_qpc_)},
      {EncodableValue("armRequestedQpc"), EncodableValue(perf_request_qpc_)},
      {EncodableValue("nextFrameQpc"), EncodableValue(frame_qpc)},
      {EncodableValue("completedQpc"), EncodableValue(completed_qpc)},
      {EncodableValue("completedUtcMicros"), EncodableValue(UtcMicros())},
      {EncodableValue("qpcFrequency"), EncodableValue(PerformanceFrequency())},
      {EncodableValue("dwmFlushHresult"), EncodableValue(static_cast<int64_t>(flush_status))},
      {EncodableValue("compositionEnabled"), EncodableValue(SUCCEEDED(composition_status) && composition)},
      {EncodableValue("foregroundAtArm"), EncodableValue(perf_foreground_at_arm_)},
      {EncodableValue("foregroundAtRequest"), EncodableValue(perf_foreground_at_request_)},
      {EncodableValue("foregroundAtCompletion"), EncodableValue(foreground)},
      {EncodableValue("visibleNotMinimized"), EncodableValue(visible)},
      {EncodableValue("onScreen"), EncodableValue(on_screen)},
      {EncodableValue("cloakedKnown"), EncodableValue(SUCCEEDED(cloak_status))},
      {EncodableValue("cloaked"), EncodableValue(static_cast<int64_t>(cloaked))},
      {EncodableValue("windowRectKnown"), EncodableValue(rect_known)},
      {EncodableValue("windowRect"), EncodableValue(flutter::EncodableList{
        EncodableValue(static_cast<int64_t>(rect.left)), EncodableValue(static_cast<int64_t>(rect.top)),
        EncodableValue(static_cast<int64_t>(rect.right)), EncodableValue(static_cast<int64_t>(rect.bottom))})},
      {EncodableValue("extraRegularVsyncFrameRequested"), EncodableValue(true)},
      {EncodableValue("endpoint"), EncodableValue("After exact target frame raster report, next Flutter frame then DwmFlush queued-application-surface completion; upper bound includes timing-report delay, not photons")},
  };
  perf_active_ = false;
  perf_frame_armed_ = false;
  if (perf_wait_result_) {
    perf_wait_result_->Success(EncodableValue(*perf_completed_));
    perf_wait_result_.reset();
    perf_completed_.reset();
  }
}
