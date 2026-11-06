#ifndef BANDU_SECURE_CHANNEL_H_
#define BANDU_SECURE_CHANNEL_H_
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <windows.h>
#include <wincrypt.h>
#include <dpapi.h>
#include <string>

inline void RegisterSecureChannel(flutter::MethodChannel<flutter::EncodableValue>& channel) {
  channel.SetMethodCallHandler([](const auto& call, auto result) {
    const auto* input = std::get_if<std::string>(call.arguments());
    if (!input || input->size() > 32768) {
      result->Error("secure", "Invalid input"); return;
    }
    std::string raw;
    const bool encrypt = call.method_name() == "encrypt";
    if (!encrypt && call.method_name() != "decrypt") {
      result->NotImplemented(); return;
    }
    if (encrypt) raw = *input;
    else {
      if (input->rfind("win1:", 0) != 0 || (input->size() - 5) % 2 != 0) {
        result->Error("secure", "Invalid ciphertext"); return;
      }
      auto digit = [](char c) -> int {
        if (c >= '0' && c <= '9') return c - '0';
        if (c >= 'a' && c <= 'f') return c - 'a' + 10;
        return -1;
      };
      for (size_t i = 5; i < input->size(); i += 2) {
        int a = digit((*input)[i]), b = digit((*input)[i + 1]);
        if (a < 0 || b < 0) { result->Error("secure", "Invalid ciphertext"); return; }
        raw.push_back(static_cast<char>(a * 16 + b));
      }
    }
    DATA_BLOB source{static_cast<DWORD>(raw.size()),
      reinterpret_cast<BYTE*>(raw.data())}, output{};
    BOOL ok = encrypt
      ? CryptProtectData(&source, L"Bandu API key", nullptr, nullptr, nullptr,
          CRYPTPROTECT_UI_FORBIDDEN, &output)
      : CryptUnprotectData(&source, nullptr, nullptr, nullptr, nullptr,
          CRYPTPROTECT_UI_FORBIDDEN, &output);
    SecureZeroMemory(raw.data(), raw.size());
    if (!ok) { result->Error("secure", "System encryption failed"); return; }
    std::string value;
    if (encrypt) {
      constexpr char hex[] = "0123456789abcdef";
      value = "win1:";
      for (DWORD i = 0; i < output.cbData; ++i) {
        value.push_back(hex[output.pbData[i] >> 4]);
        value.push_back(hex[output.pbData[i] & 15]);
      }
    } else value.assign(reinterpret_cast<char*>(output.pbData), output.cbData);
    SecureZeroMemory(output.pbData, output.cbData);
    LocalFree(output.pbData);
    result->Success(flutter::EncodableValue(value));
    SecureZeroMemory(value.data(), value.size());
  });
}
#endif
