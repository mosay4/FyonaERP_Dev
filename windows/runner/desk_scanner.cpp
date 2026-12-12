#include <windows.h>

#include <initguid.h>
// clang-format off
#include <devpkey.h>
#include <ntddser.h>
#include <setupapi.h>
#include <cfgmgr32.h>
#include <combaseapi.h>
#include <hidsdi.h>
// clang-format on

#include <winrt/Windows.Devices.Enumeration.h>
#include <winrt/Windows.Devices.PointOfService.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Storage.Streams.h>

#include "desk_scanner.h"

#include <flutter/standard_method_codec.h>

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <functional>
#include <map>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

using flutter::EncodableList;
using flutter::EncodableMap;
using flutter::EncodableValue;

namespace {

// Milliseconds since 1970, the clock Dart uses too.
int64_t NowMs() {
  return std::chrono::duration_cast<std::chrono::milliseconds>(
             std::chrono::system_clock::now().time_since_epoch())
      .count();
}

constexpr UINT kPosMessage = WM_APP + 0x51;

std::string Utf8(const std::wstring& s) {
  if (s.empty()) return {};
  const int n = ::WideCharToMultiByte(CP_UTF8, 0, s.data(),
                                      static_cast<int>(s.size()), nullptr, 0,
                                      nullptr, nullptr);
  std::string out(n, '\0');
  ::WideCharToMultiByte(CP_UTF8, 0, s.data(), static_cast<int>(s.size()),
                        out.data(), n, nullptr, nullptr);
  return out;
}

// ────────────────────── the physical device behind a channel ──────────────────────

// One scanner can appear in Windows as several devices (a keyboard, a COM
// port, a HID POS scanner). Windows gives all of them one «container»: the
// thing on the desk. Where there is none (drivers without it), the device
// they all hang from is taken. Empty when not known.
std::string PhysicalDevice(DEVINST node) {
  DEVPROPTYPE type = 0;
  GUID container = {};
  ULONG size = sizeof(container);
  // All of the computer's own parts share this one: it names no scanner.
  static constexpr GUID kComputer = {
      0x00000000, 0x0000, 0x0000, {0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF}};
  if (::CM_Get_DevNode_PropertyW(node, &DEVPKEY_Device_ContainerId, &type,
                                 reinterpret_cast<BYTE*>(&container), &size,
                                 0) == CR_SUCCESS &&
      type == DEVPROP_TYPE_GUID && container != GUID{} &&
      container != kComputer) {
    wchar_t text[40] = {};
    ::StringFromGUID2(container, text, 40);
    return Utf8(text);
  }
  for (int up = 0; up < 8; up++) {
    wchar_t id[MAX_DEVICE_ID_LEN + 1] = {};
    if (::CM_Get_Device_IDW(node, id, MAX_DEVICE_ID_LEN, 0) != CR_SUCCESS) break;
    const std::wstring name = id;
    // A collection of a HID device, or one function of a USB device.
    if (name.rfind(L"HID\\", 0) != 0 &&
        name.find(L"&MI_") == std::wstring::npos) {
      return Utf8(name);
    }
    DEVINST parent = 0;
    if (::CM_Get_Parent(&parent, node, 0) != CR_SUCCESS) break;
    node = parent;
  }
  return {};
}

// The same, from the path a device is opened by.
std::string PhysicalDeviceOf(const std::wstring& path) {
  DEVPROPTYPE type = 0;
  wchar_t id[MAX_DEVICE_ID_LEN + 1] = {};
  ULONG size = sizeof(id) - sizeof(wchar_t);
  DEVINST node = 0;
  if (::CM_Get_Device_Interface_PropertyW(
          path.c_str(), &DEVPKEY_Device_InstanceId, &type,
          reinterpret_cast<BYTE*>(id), &size, 0) != CR_SUCCESS ||
      ::CM_Locate_DevNodeW(&node, id, CM_LOCATE_DEVNODE_NORMAL) != CR_SUCCESS) {
    return {};
  }
  return PhysicalDevice(node);
}

// ───────────────────────── keyboards (Raw Input) ─────────────────────────

std::wstring RawDeviceName(HANDLE device) {
  UINT n = 0;
  ::GetRawInputDeviceInfoW(device, RIDI_DEVICENAME, nullptr, &n);
  if (n == 0) return {};
  std::wstring name(n, L'\0');
  const UINT got =
      ::GetRawInputDeviceInfoW(device, RIDI_DEVICENAME, name.data(), &n);
  if (got == static_cast<UINT>(-1)) return {};
  while (!name.empty() && name.back() == L'\0') name.pop_back();
  return name;
}

// The product string the device itself reports («Barcode Scanner»…). Opened
// with no access rights: the system keeps keyboards for itself, and asking a
// name does not need more.
std::wstring HidProduct(const std::wstring& path) {
  HANDLE h = ::CreateFileW(path.c_str(), 0, FILE_SHARE_READ | FILE_SHARE_WRITE,
                           nullptr, OPEN_EXISTING, 0, nullptr);
  if (h == INVALID_HANDLE_VALUE) return {};
  wchar_t product[127] = {};
  wchar_t maker[127] = {};
  std::wstring out;
  if (::HidD_GetManufacturerString(h, maker, sizeof(maker) - 2)) out = maker;
  if (::HidD_GetProductString(h, product, sizeof(product) - 2)) {
    out += L" ";
    out += product;
  }
  ::CloseHandle(h);
  return out;
}

EncodableList Keyboards() {
  EncodableList out;
  UINT count = 0;
  ::GetRawInputDeviceList(nullptr, &count, sizeof(RAWINPUTDEVICELIST));
  std::vector<RAWINPUTDEVICELIST> list(count);
  const UINT got = count == 0 ? 0
                              : ::GetRawInputDeviceList(
                                    list.data(), &count,
                                    sizeof(RAWINPUTDEVICELIST));
  if (got == static_cast<UINT>(-1)) return out;
  for (UINT i = 0; i < got; i++) {
    if (list[i].dwType != RIM_TYPEKEYBOARD) continue;
    const std::wstring name = RawDeviceName(list[i].hDevice);
    out.push_back(EncodableValue(EncodableMap{
        {EncodableValue("id"),
         EncodableValue(static_cast<int64_t>(
             reinterpret_cast<intptr_t>(list[i].hDevice)))},
        {EncodableValue("path"), EncodableValue(Utf8(name))},
        {EncodableValue("product"), EncodableValue(Utf8(HidProduct(name)))},
        {EncodableValue("physical"), EncodableValue(PhysicalDeviceOf(name))},
    }));
  }
  return out;
}

// ───────────────────────────── COM ports ─────────────────────────────

std::wstring RegistryProperty(HDEVINFO set, SP_DEVINFO_DATA* info, DWORD prop) {
  BYTE buffer[2048] = {};
  DWORD type = 0;
  if (!::SetupDiGetDeviceRegistryPropertyW(set, info, prop, &type, buffer,
                                           sizeof(buffer) - 4, nullptr)) {
    return {};
  }
  if (type == REG_MULTI_SZ) {
    std::wstring out;
    for (const wchar_t* p = reinterpret_cast<wchar_t*>(buffer); *p != 0;
         p += ::wcslen(p) + 1) {
      if (!out.empty()) out += L"|";
      out += p;
    }
    return out;
  }
  return type == REG_SZ ? std::wstring(reinterpret_cast<wchar_t*>(buffer))
                        : std::wstring();
}

EncodableList ComPorts() {
  EncodableList out;
  HDEVINFO set = ::SetupDiGetClassDevsW(
      &GUID_DEVINTERFACE_COMPORT, nullptr, nullptr,
      DIGCF_PRESENT | DIGCF_DEVICEINTERFACE);
  if (set == INVALID_HANDLE_VALUE) return out;
  SP_DEVINFO_DATA info = {};
  info.cbSize = sizeof(info);
  for (DWORD i = 0; ::SetupDiEnumDeviceInfo(set, i, &info); i++) {
    HKEY key = ::SetupDiOpenDevRegKey(set, &info, DICS_FLAG_GLOBAL, 0, DIREG_DEV,
                                      KEY_READ);
    if (key == INVALID_HANDLE_VALUE) continue;
    wchar_t port[64] = {};
    DWORD size = sizeof(port) - 2;
    const LSTATUS read = ::RegQueryValueExW(
        key, L"PortName", nullptr, nullptr, reinterpret_cast<BYTE*>(port), &size);
    ::RegCloseKey(key);
    if (read != ERROR_SUCCESS || port[0] == 0) continue;

    wchar_t instance[512] = {};
    ::SetupDiGetDeviceInstanceIdW(set, &info, instance, 511, nullptr);
    // What the USB device calls itself, whatever driver serves it.
    wchar_t reported[256] = {};
    DEVPROPTYPE type = 0;
    ::SetupDiGetDevicePropertyW(set, &info, &DEVPKEY_Device_BusReportedDeviceDesc,
                                &type, reinterpret_cast<BYTE*>(reported),
                                sizeof(reported) - 2, nullptr, 0);
    const auto text = [&](DWORD prop) {
      return EncodableValue(Utf8(RegistryProperty(set, &info, prop)));
    };
    out.push_back(EncodableValue(EncodableMap{
        {EncodableValue("port"), EncodableValue(Utf8(port))},
        {EncodableValue("instance"), EncodableValue(Utf8(instance))},
        {EncodableValue("reported"), EncodableValue(Utf8(reported))},
        {EncodableValue("friendly"), text(SPDRP_FRIENDLYNAME)},
        {EncodableValue("maker"), text(SPDRP_MFG)},
        {EncodableValue("hardware"), text(SPDRP_HARDWAREID)},
        {EncodableValue("class"), text(SPDRP_CLASS)},
        {EncodableValue("physical"),
         EncodableValue(PhysicalDevice(info.DevInst))},
    }));
  }
  ::SetupDiDestroyDeviceInfoList(set);
  return out;
}

struct PosEvent {
  bool scan = false;
  std::string device;
  std::string physical;
  std::string name;
  std::string state;
  std::string symbology;
  std::vector<uint8_t> data;
  int64_t at = 0;
};

}  // namespace

// ─────────────────────── HID POS (PointOfService) ───────────────────────

namespace pos = winrt::Windows::Devices::PointOfService;
namespace devices = winrt::Windows::Devices::Enumeration;
namespace streams = winrt::Windows::Storage::Streams;

// Every call to the scanners runs on one worker thread, so a slow or absent
// device never holds the window.
class PosScanners {
 public:
  explicit PosScanners(HWND window) : window_(window) {
    worker_ = std::thread([this] { Run(); });
    Post([this] { Watch(); });
  }

  // Gives every scanner back. False when Windows does not answer in time: the
  // caller then leaves this object alone, so closing FYONA never hangs on a
  // scanner.
  bool Finish() {
    Post([this] {
      try {
        if (watcher_) watcher_.Stop();
      } catch (...) {
      }
      watcher_ = nullptr;
      for (auto& item : scanners_) Release(item.second);
      scanners_.clear();
    });
    {
      std::lock_guard<std::mutex> lock(mutex_);
      stop_ = true;
    }
    wake_.notify_all();
    std::unique_lock<std::mutex> lock(mutex_);
    if (!wake_.wait_for(lock, std::chrono::seconds(2),
                        [this] { return finished_; })) {
      worker_.detach();
      return false;
    }
    lock.unlock();
    worker_.join();
    return true;
  }

  // FYONA came to the front / another program did.
  void SetActive(bool active) {
    Post([this, active] {
      if (active_ == active) return;
      active_ = active;
      for (auto& item : scanners_) {
        if (active) {
          Claim(item.first, item.second);
        } else {
          Release(item.second);
        }
      }
    });
  }

 private:
  struct Scanner {
    std::string name;
    std::string physical;
    pos::BarcodeScanner device{nullptr};
    pos::ClaimedBarcodeScanner claimed{nullptr};
    winrt::event_token data{};
    winrt::event_token wanted{};
  };

  void Post(std::function<void()> task) {
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (stop_) return;
      tasks_.push_back(std::move(task));
    }
    wake_.notify_all();
  }

  void Run() {
    winrt::init_apartment(winrt::apartment_type::multi_threaded);
    while (true) {
      std::function<void()> task;
      {
        std::unique_lock<std::mutex> lock(mutex_);
        wake_.wait(lock, [this] { return stop_ || !tasks_.empty(); });
        if (tasks_.empty()) break;
        task = std::move(tasks_.front());
        tasks_.pop_front();
      }
      try {
        task();
      } catch (winrt::hresult_error const& e) {
        Report("", "", "error " + winrt::to_string(e.message()));
      } catch (...) {
      }
    }
    winrt::uninit_apartment();
    {
      std::lock_guard<std::mutex> lock(mutex_);
      finished_ = true;
    }
    wake_.notify_all();
  }

  void Watch() {
    const auto selector = pos::BarcodeScanner::GetDeviceSelector(
        pos::PosConnectionTypes::Local | pos::PosConnectionTypes::Bluetooth);
    watcher_ = devices::DeviceInformation::CreateWatcher(selector);
    watcher_.Added([this](auto&&, devices::DeviceInformation const& info) {
      const std::wstring id{info.Id()};
      const std::string name = winrt::to_string(info.Name());
      Post([this, id, name] { Add(id, name); });
    });
    watcher_.Removed(
        [this](auto&&, devices::DeviceInformationUpdate const& info) {
          const std::wstring id{info.Id()};
          Post([this, id] { Remove(id); });
        });
    watcher_.Updated([](auto&&, auto&&) {});
    watcher_.EnumerationCompleted(
        [this](auto&&, auto&&) { Report("", "", "ready"); });
    watcher_.Start();
  }

  void Add(const std::wstring& id, const std::string& name) {
    if (scanners_.count(id) != 0) return;
    Scanner s;
    s.name = name;
    s.physical = PhysicalDeviceOf(id);
    s.device = pos::BarcodeScanner::FromIdAsync(id).get();
    if (!s.device) return;
    // Windows lists web cameras as software barcode scanners too: the
    // computer edition never turns a camera on.
    try {
      if (!s.device.VideoDeviceId().empty()) return;
    } catch (...) {
    }
    auto& kept = scanners_[id] = s;
    Report(winrt::to_string(id), name, "found");
    if (active_) Claim(id, kept);
  }

  void Remove(const std::wstring& id) {
    const auto it = scanners_.find(id);
    if (it == scanners_.end()) return;
    Release(it->second);
    const std::string name = it->second.name;
    scanners_.erase(it);
    Report(winrt::to_string(id), name, "gone");
  }

  void Claim(const std::wstring& id, Scanner& s) {
    if (s.claimed) return;
    const std::string key = winrt::to_string(id);
    pos::ClaimedBarcodeScanner claimed{nullptr};
    try {
      claimed = s.device.ClaimScannerAsync().get();
    } catch (winrt::hresult_error const& e) {
      Report(key, s.name, "busy " + winrt::to_string(e.message()));
      return;
    }
    if (!claimed) {
      Report(key, s.name, "busy");
      return;
    }
    s.claimed = claimed;
    claimed.IsDisabledOnDataReceived(false);
    claimed.IsDecodeDataEnabled(true);
    s.data = claimed.DataReceived(
        [this, key, physical = s.physical](
            auto&&, pos::BarcodeScannerDataReceivedEventArgs const& e) {
          Received(key, physical, e.Report());
        });
    // Another program asks for the scanner: only kept while FYONA is the
    // program in front.
    s.wanted = claimed.ReleaseDeviceRequested(
        [this](auto&&, pos::ClaimedBarcodeScanner const& asked) {
          if (active_) asked.RetainDevice();
        });
    claimed.EnableAsync().get();
    Report(key, s.name, "listening");
  }

  void Release(Scanner& s) {
    if (!s.claimed) return;
    try {
      s.claimed.DataReceived(s.data);
      s.claimed.ReleaseDeviceRequested(s.wanted);
      s.claimed.Close();
    } catch (...) {
    }
    s.claimed = nullptr;
  }

  static std::vector<uint8_t> Bytes(streams::IBuffer const& buffer) {
    if (!buffer || buffer.Length() == 0) return {};
    std::vector<uint8_t> out(buffer.Length());
    streams::DataReader::FromBuffer(buffer).ReadBytes(out);
    return out;
  }

  void Received(const std::string& key, const std::string& physical,
                pos::BarcodeScannerReport const& report) {
    auto event = std::make_unique<PosEvent>();
    event->scan = true;
    event->at = NowMs();
    event->device = key;
    event->physical = physical;
    try {
      // The decoded label; the raw data when the driver has no decoder for
      // the symbology. Separators (GS) are kept as they are.
      event->data = Bytes(report.ScanDataLabel());
      if (event->data.empty()) event->data = Bytes(report.ScanData());
      event->symbology =
          winrt::to_string(pos::BarcodeSymbologies::GetName(report.ScanDataType()));
    } catch (...) {
    }
    if (!event->data.empty()) Deliver(std::move(event));
  }

  void Report(std::string device, std::string name, std::string state) {
    auto event = std::make_unique<PosEvent>();
    event->device = std::move(device);
    event->name = std::move(name);
    event->state = std::move(state);
    Deliver(std::move(event));
  }

  // To the window's thread, in order.
  void Deliver(std::unique_ptr<PosEvent> event) {
    if (::PostMessageW(window_, kPosMessage, 0,
                       reinterpret_cast<LPARAM>(event.get()))) {
      event.release();
    }
  }

  HWND window_;
  std::thread worker_;
  std::mutex mutex_;
  std::condition_variable wake_;
  std::deque<std::function<void()>> tasks_;
  bool stop_ = false;
  bool finished_ = false;
  std::atomic<bool> active_ = false;
  devices::DeviceWatcher watcher_{nullptr};
  std::map<std::wstring, Scanner> scanners_;
};

// ───────────────────────────── the channel ─────────────────────────────

DeskScanner::DeskScanner(flutter::BinaryMessenger* messenger, HWND window)
    : window_(window) {
  channel_ = std::make_unique<flutter::MethodChannel<EncodableValue>>(
      messenger, "fyona/desk_scanner",
      &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<EncodableValue>> result) {
        if (call.method_name() == "start") {
          Start();
          result->Success(EncodableValue(::GetForegroundWindow() == window_));
        } else if (call.method_name() == "keyboards") {
          result->Success(EncodableValue(Keyboards()));
        } else if (call.method_name() == "comPorts") {
          result->Success(EncodableValue(ComPorts()));
        } else {
          result->NotImplemented();
        }
      });
}

DeskScanner::~DeskScanner() {
  if (started_) {
    RAWINPUTDEVICE keyboard = {0x01, 0x06, RIDEV_REMOVE, nullptr};
    ::RegisterRawInputDevices(&keyboard, 1, sizeof(keyboard));
  }
  if (pos_ && !pos_->Finish()) pos_.release();
  pos_ = nullptr;
  MSG msg;
  while (::PeekMessageW(&msg, window_, kPosMessage, kPosMessage, PM_REMOVE)) {
    delete reinterpret_cast<PosEvent*>(msg.lParam);
  }
}

void DeskScanner::Start() {
  if (started_) return;
  started_ = true;
  RAWINPUTDEVICE keyboard = {0x01, 0x06, RIDEV_DEVNOTIFY, window_};
  ::RegisterRawInputDevices(&keyboard, 1, sizeof(keyboard));
  pos_ = std::make_unique<PosScanners>(window_);
  pos_->SetActive(::GetForegroundWindow() == window_);
}

void DeskScanner::Send(const std::string& method, EncodableMap args) {
  channel_->InvokeMethod(
      method, std::make_unique<EncodableValue>(EncodableValue(std::move(args))));
}

void DeskScanner::OnRawInput(HRAWINPUT input) {
  RAWINPUT raw = {};
  UINT size = sizeof(raw);
  if (::GetRawInputData(input, RID_INPUT, &raw, &size,
                        sizeof(RAWINPUTHEADER)) == static_cast<UINT>(-1)) {
    return;
  }
  if (raw.header.dwType != RIM_TYPEKEYBOARD) return;
  const RAWKEYBOARD& key = raw.data.keyboard;
  if ((key.Flags & RI_KEY_BREAK) != 0 || key.MakeCode == 0) return;
  Send("key", EncodableMap{
                  {EncodableValue("id"),
                   EncodableValue(static_cast<int64_t>(
                       reinterpret_cast<intptr_t>(raw.header.hDevice)))},
                  {EncodableValue("code"),
                   EncodableValue(static_cast<int32_t>(key.MakeCode))},
                  {EncodableValue("ext"),
                   EncodableValue((key.Flags & RI_KEY_E0) != 0)},
                  // When Windows got the key, not when the app had time for it.
                  {EncodableValue("at"),
                   EncodableValue(NowMs() -
                                  static_cast<int64_t>(
                                      ::GetTickCount() -
                                      static_cast<DWORD>(::GetMessageTime())))},
              });
}

void DeskScanner::OnMessage(UINT message, WPARAM wparam, LPARAM lparam) {
  if (message == kPosMessage) {
    std::unique_ptr<PosEvent> event(reinterpret_cast<PosEvent*>(lparam));
    if (!event) return;
    if (event->scan) {
      Send("pos",
           EncodableMap{
               {EncodableValue("device"), EncodableValue(event->device)},
               {EncodableValue("physical"), EncodableValue(event->physical)},
               {EncodableValue("symbology"), EncodableValue(event->symbology)},
               {EncodableValue("data"), EncodableValue(event->data)},
               {EncodableValue("at"), EncodableValue(event->at)},
           });
    } else {
      Send("posState",
           EncodableMap{
               {EncodableValue("device"), EncodableValue(event->device)},
               {EncodableValue("name"), EncodableValue(event->name)},
               {EncodableValue("state"), EncodableValue(event->state)},
           });
    }
    return;
  }
  if (!started_) return;
  switch (message) {
    case WM_INPUT:
      OnRawInput(reinterpret_cast<HRAWINPUT>(lparam));
      break;
    case WM_INPUT_DEVICE_CHANGE:
    case WM_DEVICECHANGE:
      // Something was plugged in or out.
      Send("devices", EncodableMap{});
      break;
    case WM_ACTIVATEAPP: {
      const bool active = wparam != FALSE;
      pos_->SetActive(active);
      Send("active", EncodableMap{
                         {EncodableValue("active"), EncodableValue(active)}});
      break;
    }
  }
}
