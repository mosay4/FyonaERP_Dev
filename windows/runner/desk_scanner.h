#ifndef RUNNER_DESK_SCANNER_H_
#define RUNNER_DESK_SCANNER_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>

#include <memory>

class PosScanners;

// Barcode scanners on the computer edition (owner 11-12). The Windows side
// only says WHICH device sent WHAT; every decision is made (and tested) in
// Dart — lib/core/desktop/desk_*.dart.
//
// * HID POS scanners: Windows.Devices.PointOfService, the system's own API
//   for them. Claimed only while FYONA is the app in front, so another POS
//   program gets its scanner back the moment the user switches to it.
// * Keyboard-type scanners: Raw Input names the device behind each key.
//   Registered WITHOUT RIDEV_INPUTSINK: nothing typed in another program is
//   ever seen here.
// * COM ports: SetupAPI says what each port is before anything opens it.
class DeskScanner {
 public:
  DeskScanner(flutter::BinaryMessenger* messenger, HWND window);
  ~DeskScanner();

  // Looks at a top-level window message; never consumes it.
  void OnMessage(UINT message, WPARAM wparam, LPARAM lparam);

 private:
  void Start();
  void OnRawInput(HRAWINPUT input);
  void Send(const std::string& method, flutter::EncodableMap args);

  HWND window_;
  bool started_ = false;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  std::unique_ptr<PosScanners> pos_;
};

#endif  // RUNNER_DESK_SCANNER_H_
