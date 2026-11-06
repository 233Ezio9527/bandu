#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <memory>
#include <cstdint>
#include <optional>
#include <string>
#include <vector>

#include "win32_window.h"

class ShelfFileDropHost;

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
  std::unique_ptr<ShelfFileDropHost> shelf_file_drop_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> secure_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> perf_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> appearance_channel_;
  HRESULT ApplyWindowTransparency(bool enabled);
  bool transparency_enabled_ = false;
  HRESULT SetCustomFrameEnabled(bool enabled);
  void ApplyFrameDecoration(bool custom);
  LRESULT ResizeHitTest(LPARAM screen_position);
  flutter::EncodableMap WindowState();
  void NotifyWindowState();
  static LRESULT CALLBACK FrameViewSubclass(HWND window, UINT message,
      WPARAM wparam, LPARAM lparam, UINT_PTR subclass_id, DWORD_PTR reference);
  bool custom_frame_enabled_ = false;
  HWND frame_view_ = nullptr;
  struct PerformanceInput {
    int64_t sequence = 0;
    int64_t qpc = 0;
    int64_t utc_micros = 0;
    UINT message = 0;
    WPARAM key = 0;
  };
  static thread_local FlutterWindow* perf_instance_;
  static LRESULT CALLBACK PerformanceInputHook(int code, WPARAM wparam,
                                              LPARAM lparam);
  void RecordPerformanceInput(const MSG& message);
  static void CALLBACK PerformanceForegroundEvent(HWINEVENTHOOK hook, DWORD event,
      HWND window, LONG object, LONG child, DWORD thread, DWORD event_time);
  void RecordCadenceState(const char* cause, DWORD event_time = 0);
  void PushCadenceEvent(flutter::EncodableMap event);
  void ArmPerformanceFrame();
  void CompletePerformanceFrame();
  bool first_frame_shown_ = false;
  bool perf_enabled_ = false;
  bool perf_passive_ = false;
  HWINEVENTHOOK perf_foreground_hook_ = nullptr;
  std::vector<flutter::EncodableValue> perf_cadence_events_;
  int64_t perf_cadence_sequence_ = 0, perf_cadence_dropped_ = 0;
  bool perf_active_ = false;
  bool perf_frame_armed_ = false;
  bool perf_foreground_at_arm_ = false;
  bool perf_foreground_at_request_ = false;
  HHOOK perf_input_hook_ = nullptr;
  int64_t perf_token_ = 0;
  int64_t perf_arm_qpc_ = 0;
  int64_t perf_request_qpc_ = 0;
  int64_t perf_evidence_utc_micros_ = 0;
  int64_t perf_raster_fence_frame_ = -1;
  int64_t perf_raster_fence_arrival_utc_micros_ = 0;
  UINT perf_expected_message_ = 0;
  WPARAM perf_expected_key_ = 0;
  std::string perf_label_;
  PerformanceInput perf_input_, perf_sample_input_;
  std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> perf_arm_result_;
  std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> perf_wait_result_;
  std::optional<flutter::EncodableMap> perf_completed_;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
