#ifndef RUNNER_SHELF_FILE_DROP_H_
#define RUNNER_SHELF_FILE_DROP_H_

#include <windows.h>
#include <ole2.h>
#include <shellapi.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <cmath>
#include <cwctype>
#include <limits>
#include <memory>
#include <string>
#include <vector>

// An OLE file-only drop target for the Flutter view. The Dart shelf publishes
// its physical-pixel bounds; other pages and modal routes disable the target.
class ShelfFileDropHost {
 public:
  ShelfFileDropHost(flutter::BinaryMessenger* messenger, HWND window)
      : window_(window), channel_(messenger, "dev.bandu/shelf-file-drop",
                                 &flutter::StandardMethodCodec::GetInstance()) {
    const HRESULT initialized = ::OleInitialize(nullptr);
    ole_initialized_ = SUCCEEDED(initialized);
    if (ole_initialized_) {
      target_ = new Target(this);
      registration_ = ::RegisterDragDrop(window_, target_);
    } else {
      registration_ = initialized;
    }
    channel_.SetMethodCallHandler([this](const auto& call, auto result) {
      if (call.method_name() != "setTarget") {
        result->NotImplemented();
        return;
      }
      const auto* map = std::get_if<flutter::EncodableMap>(call.arguments());
      const bool requested = map && Boolean(*map, "enabled");
      enabled_ = false;
      if (requested && SUCCEEDED(registration_)) {
        RECT bounds{};
        if (!Coordinate(*map, "left", &bounds.left) ||
            !Coordinate(*map, "top", &bounds.top) ||
            !Coordinate(*map, "right", &bounds.right) ||
            !Coordinate(*map, "bottom", &bounds.bottom) ||
            bounds.right <= bounds.left || bounds.bottom <= bounds.top) {
          SetHover(false);
          result->Error("bounds", "Invalid file drop bounds");
          return;
        }
        bounds_ = bounds;
        enabled_ = true;
      }
      if (!enabled_) SetHover(false);
      result->Success(flutter::EncodableValue(SUCCEEDED(registration_)));
    });
  }

  ~ShelfFileDropHost() {
    enabled_ = false;
    channel_.SetMethodCallHandler(nullptr);
    if (target_) {
      // Break callbacks first. Revoke releases OLE's reference, then release
      // this host's reference; never wait for the target destructor to revoke.
      target_->Detach();
      if (SUCCEEDED(registration_)) ::RevokeDragDrop(window_);
      target_->Release();
    }
    if (ole_initialized_) ::OleUninitialize();
  }

  ShelfFileDropHost(const ShelfFileDropHost&) = delete;
  ShelfFileDropHost& operator=(const ShelfFileDropHost&) = delete;

 private:
  class Target final : public IDropTarget {
   public:
    explicit Target(ShelfFileDropHost* host) : host_(host) {}
    void Detach() { host_ = nullptr; }

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID iid, void** object) override {
      if (!object) return E_POINTER;
      *object = nullptr;
      if (iid != IID_IUnknown && iid != IID_IDropTarget) return E_NOINTERFACE;
      *object = static_cast<IDropTarget*>(this);
      AddRef();
      return S_OK;
    }
    ULONG STDMETHODCALLTYPE AddRef() override {
      return static_cast<ULONG>(::InterlockedIncrement(&references_));
    }
    ULONG STDMETHODCALLTYPE Release() override {
      const LONG count = ::InterlockedDecrement(&references_);
      if (count == 0) delete this;
      return static_cast<ULONG>(count);
    }
    HRESULT STDMETHODCALLTYPE DragEnter(IDataObject* data, DWORD, POINTL point,
                                        DWORD* effect) override {
      FORMATETC format = FileFormat();
      files_ = data && data->QueryGetData(&format) == S_OK;
      return Update(point, effect);
    }
    HRESULT STDMETHODCALLTYPE DragOver(DWORD, POINTL point,
                                       DWORD* effect) override {
      return Update(point, effect);
    }
    HRESULT STDMETHODCALLTYPE DragLeave() override {
      files_ = false;
      if (host_) host_->SetHover(false);
      return S_OK;
    }
    HRESULT STDMETHODCALLTYPE Drop(IDataObject* data, DWORD, POINTL point,
                                   DWORD* effect) override {
      if (!effect) return E_POINTER;
      const bool accepted = host_ && files_ && host_->Contains(point) &&
                            (*effect & DROPEFFECT_COPY) != 0;
      *effect = DROPEFFECT_NONE;
      files_ = false;
      if (host_) host_->SetHover(false);
      if (!accepted || !data) return S_OK;

      FORMATETC format = FileFormat();
      STGMEDIUM medium{};
      if (FAILED(data->GetData(&format, &medium))) return S_OK;
      // Always release even if UTF-8 conversion/allocation throws.
      struct MediumGuard {
        STGMEDIUM* value;
        ~MediumGuard() { ::ReleaseStgMedium(value); }
      } guard{&medium};
      if (medium.tymed != TYMED_HGLOBAL || !medium.hGlobal) return S_OK;
      try {
        const HDROP drop = static_cast<HDROP>(medium.hGlobal);
        const UINT count = ::DragQueryFileW(drop, 0xffffffff, nullptr, 0);
        flutter::EncodableList paths;
        for (UINT i = 0; i < count; ++i) {
          const UINT length = ::DragQueryFileW(drop, i, nullptr, 0);
          if (length == 0 || length > 32767) continue;
          // DragQueryFile's capacity is in WCHARs, not bytes; long Unicode
          // filenames are sized individually, never truncated at MAX_PATH.
          std::vector<wchar_t> path(static_cast<size_t>(length) + 1);
          if (::DragQueryFileW(drop, i, path.data(), length + 1) != length) continue;
          const std::wstring file(path.data(), length);
          const auto dot = file.find_last_of(L'.');
          if (dot == std::wstring::npos) continue;
          std::wstring extension = file.substr(dot);
          for (auto& character : extension) character = static_cast<wchar_t>(std::towlower(character));
          if (extension != L".txt" && extension != L".md" &&
              extension != L".epub" && extension != L".pdf" &&
              extension != L".zip" && extension != L".cbz") continue;
          const int bytes = ::WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS,
              path.data(), static_cast<int>(length), nullptr, 0, nullptr, nullptr);
          if (bytes <= 0) continue;
          std::string utf8(static_cast<size_t>(bytes), '\0');
          if (::WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, path.data(),
              static_cast<int>(length), utf8.data(), bytes, nullptr, nullptr) == 0) continue;
          paths.emplace_back(std::move(utf8));
        }
        if (!paths.empty() && host_) {
          host_->channel_.InvokeMethod("drop",
              std::make_unique<flutter::EncodableValue>(std::move(paths)));
          *effect = DROPEFFECT_COPY;  // Never ask Explorer to move/delete files.
        }
      } catch (...) {
        // No C++ exception may cross the COM boundary.
        *effect = DROPEFFECT_NONE;
      }
      return S_OK;
    }

   private:
    static FORMATETC FileFormat() {
      return FORMATETC{CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
    }
    HRESULT Update(POINTL point, DWORD* effect) {
      if (!effect) return E_POINTER;
      const bool accepted = host_ && files_ && host_->Contains(point) &&
                            (*effect & DROPEFFECT_COPY) != 0;
      *effect = accepted ? DROPEFFECT_COPY : DROPEFFECT_NONE;
      if (host_) host_->SetHover(accepted);
      return S_OK;
    }
    LONG references_ = 1;  // Host owns the initial reference.
    ShelfFileDropHost* host_;
    bool files_ = false;
  };

  static bool Boolean(const flutter::EncodableMap& map, const char* key) {
    const auto found = map.find(flutter::EncodableValue(key));
    if (found == map.end()) return false;
    const auto* value = std::get_if<bool>(&found->second);
    return value && *value;
  }
  static bool Coordinate(const flutter::EncodableMap& map, const char* key,
                         LONG* output) {
    const auto found = map.find(flutter::EncodableValue(key));
    if (found == map.end()) return false;
    const auto* value = std::get_if<double>(&found->second);
    if (!value || !std::isfinite(*value) ||
        *value < std::numeric_limits<LONG>::min() ||
        *value > std::numeric_limits<LONG>::max()) return false;
    *output = static_cast<LONG>(std::lround(*value));
    return true;
  }
  bool Contains(POINTL point) const {
    if (!enabled_ || !::IsWindowVisible(window_)) return false;
    POINT client{point.x, point.y};
    return ::ScreenToClient(window_, &client) && ::PtInRect(&bounds_, client);
  }
  void SetHover(bool hover) noexcept {
    if (hover_ == hover) return;
    hover_ = hover;
    try {
      channel_.InvokeMethod("hover",
          std::make_unique<flutter::EncodableValue>(hover));
    } catch (...) {}
  }

  HWND window_;
  flutter::MethodChannel<flutter::EncodableValue> channel_;
  Target* target_ = nullptr;
  HRESULT registration_ = E_FAIL;
  bool ole_initialized_ = false;
  bool enabled_ = false;
  bool hover_ = false;
  RECT bounds_{};
};

#endif  // RUNNER_SHELF_FILE_DROP_H_
