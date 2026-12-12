// Plays the lab's devices (test machines only). One command a line on stdin,
// one «ok …» or «bad …» a line on stdout. Texts use \r \t \\ \xHH.
//   pos <AIM id> <gap ms> <count> <text>   scans of the HID POS scanner
//   pos5 …                                 the same, of the second HID POS one
//   both <gap ms> <count> <text>           the scanner that sends on two channels
//   keys <2|3> <gap ms> <text>             keys of the scanner / the keyboard
//   com <port> <gap ms> <count> <text>     bytes written to a port
//   pull <kind>                            the device is pulled out
//   comon <port> | comoff <port>          the COM scanner is there / gone
//   close                                 closes FYONA's window
//   hold <port> | drop                     another program takes a port
//   front | away                           FYONA / another program in front
#include <windows.h>
#include <initguid.h>
#include <hidsdi.h>
#include <setupapi.h>

#include <algorithm>
#include <cstdio>
#include <iostream>
#include <map>
#include <mutex>
#include <sstream>
#include <string>
#include <thread>
#include <vector>

static std::map<int, HANDLE> g_devices;
static std::map<std::string, HANDLE> g_ports;
static HANDLE g_held = INVALID_HANDLE_VALUE;
static HWND g_other = nullptr;
static std::mutex g_out, g_open;

static void Say(const std::string& s) {
  std::lock_guard<std::mutex> l(g_out);
  std::cout << s << std::endl;
}

static void Pause(double ms) {
  LARGE_INTEGER f, a, b;
  QueryPerformanceFrequency(&f);
  QueryPerformanceCounter(&a);
  do {
    if (ms > 2) Sleep(1);
    QueryPerformanceCounter(&b);
  } while ((b.QuadPart - a.QuadPart) * 1000.0 / f.QuadPart < ms);
}

// The device's own control collection, by product number.
static HANDLE Device(int kind) {
  std::lock_guard<std::mutex> l(g_open);
  auto it = g_devices.find(kind);
  if (it != g_devices.end()) return it->second;
  GUID guid;
  HidD_GetHidGuid(&guid);
  HDEVINFO set = SetupDiGetClassDevsW(&guid, nullptr, nullptr,
                                      DIGCF_PRESENT | DIGCF_DEVICEINTERFACE);
  SP_DEVICE_INTERFACE_DATA d = {sizeof(d)};
  HANDLE found = INVALID_HANDLE_VALUE;
  for (DWORD i = 0; SetupDiEnumDeviceInterfaces(set, nullptr, &guid, i, &d); i++) {
    BYTE buffer[2048] = {};
    auto* detail = reinterpret_cast<SP_DEVICE_INTERFACE_DETAIL_DATA_W*>(buffer);
    detail->cbSize = sizeof(*detail);
    if (!SetupDiGetDeviceInterfaceDetailW(set, &d, detail, sizeof(buffer), nullptr, nullptr)) continue;
    HANDLE h = CreateFileW(detail->DevicePath, GENERIC_READ | GENERIC_WRITE,
                           FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, OPEN_EXISTING, 0, nullptr);
    if (h == INVALID_HANDLE_VALUE) continue;
    HIDD_ATTRIBUTES a = {sizeof(a)};
    PHIDP_PREPARSED_DATA p = nullptr;
    HIDP_CAPS caps = {};
    if (HidD_GetAttributes(h, &a) && a.VendorID == 0xF1DA && a.ProductID == kind &&
        HidD_GetPreparsedData(h, &p) && HidP_GetCaps(p, &caps) == HIDP_STATUS_SUCCESS &&
        caps.UsagePage == 0xFF00) {
      found = h;
    }
    if (p) HidD_FreePreparsedData(p);
    if (found != INVALID_HANDLE_VALUE) break;
    CloseHandle(h);
  }
  SetupDiDestroyDeviceInfoList(set);
  if (found != INVALID_HANDLE_VALUE) g_devices[kind] = found;
  return found;
}

static bool Report(int kind, const std::vector<BYTE>& report) {
  BYTE b[65] = {9, static_cast<BYTE>(report.size())};
  memcpy(b + 2, report.data(), report.size());
  for (int again = 0; again < 2; again++) {
    HANDLE h = Device(kind);
    if (h == INVALID_HANDLE_VALUE) return false;
    if (HidD_SetFeature(h, b, sizeof(b))) return true;
    std::lock_guard<std::mutex> l(g_open);   // unplugged since: look again
    CloseHandle(h);
    g_devices.erase(kind);
  }
  return false;
}

static std::string Unescape(const std::string& s) {
  std::string out;
  for (size_t i = 0; i < s.size(); i++) {
    if (s[i] != '\\' || i + 1 >= s.size()) { out += s[i]; continue; }
    const char c = s[++i];
    if (c == 'r') out += '\r';
    else if (c == 't') out += '\t';
    else if (c == 'x') { out += static_cast<char>(std::stoi(s.substr(i + 1, 2), nullptr, 16)); i += 2; }
    else out += c;
  }
  return out;
}

static bool Pos(int kind, const std::string& aim, const std::string& text) {
  for (size_t at = 0; at < text.size(); at += 56) {
    const size_t n = (std::min)(text.size() - at, static_cast<size_t>(56));
    std::vector<BYTE> r(62);
    r[0] = 2;
    r[1] = static_cast<BYTE>(n);
    for (size_t i = 0; i < 3 && i < aim.size(); i++) r[2 + i] = aim[i];
    memcpy(&r[5], text.data() + at, n);
    r[61] = at + n < text.size() ? 1 : 0;
    if (!Report(kind, r)) return false;
  }
  return true;
}

// A US keyboard, as scanners type.
static bool Key(char c, BYTE* mod, BYTE* usage) {
  static const std::string plain = "1234567890-=[]\\;'`,./", shifted = "!@#$%^&*()_+{}|:\"~<>?";
  static const BYTE codes[] = {0x1E, 0x1F, 0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x2D,
                               0x2E, 0x2F, 0x30, 0x31, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38};
  *mod = 0;
  size_t at;
  if (c >= 'a' && c <= 'z') *usage = 0x04 + c - 'a';
  else if (c >= 'A' && c <= 'Z') { *usage = 0x04 + c - 'A'; *mod = 2; }
  else if (c == '\r') *usage = 0x28;
  else if (c == '\b') *usage = 0x2A;
  else if (c == '\t') *usage = 0x2B;
  else if (c == ' ') *usage = 0x2C;
  else if (c == 0x1D) { *usage = 0x30; *mod = 1; }   // Ctrl+]
  else if ((at = plain.find(c)) != std::string::npos) *usage = codes[at];
  else if ((at = shifted.find(c)) != std::string::npos) { *usage = codes[at]; *mod = 2; }
  else return false;
  return true;
}

static bool Keys(int kind, double gap, const std::string& text) {
  for (char c : text) {
    BYTE mod, usage;
    if (!Key(c, &mod, &usage)) return false;
    if (!Report(kind, {1, mod, 0, usage, 0, 0, 0, 0, 0})) return false;
    Pause(gap / 2);
    if (!Report(kind, {1, 0, 0, 0, 0, 0, 0, 0, 0})) return false;
    Pause(gap / 2);
  }
  return true;
}

static HANDLE OpenPort(const std::string& name) {
  HANDLE h = CreateFileA(("\\\\.\\" + name).c_str(), GENERIC_READ | GENERIC_WRITE, 0, nullptr,
                         OPEN_EXISTING, 0, nullptr);
  if (h != INVALID_HANDLE_VALUE) {
    COMMTIMEOUTS t = {0, 0, 0, 0, 500};
    SetCommTimeouts(h, &t);
  }
  return h;
}

static bool Com(const std::string& port, const std::string& text) {
  if (!g_ports.count(port)) g_ports[port] = OpenPort(port);
  DWORD n = 0;
  return g_ports[port] != INVALID_HANDLE_VALUE &&
         WriteFile(g_ports[port], text.data(), static_cast<DWORD>(text.size()), &n, nullptr) &&
         n == text.size();
}

static void ToFront(HWND w) {
  // An idle key press lets this program choose the window in front.
  keybd_event(VK_F24, 0, 0, 0);
  keybd_event(VK_F24, 0, KEYEVENTF_KEYUP, 0);
  // Windows 11 asks for the Alt key itself.
  keybd_event(VK_MENU, 0, 0, 0);
  keybd_event(VK_MENU, 0, KEYEVENTF_KEYUP, 0);
  HWND now = GetForegroundWindow();
  DWORD other = now ? GetWindowThreadProcessId(now, nullptr) : 0, me = GetCurrentThreadId();
  if (other && other != me) AttachThreadInput(me, other, TRUE);
  ShowWindow(w, SW_SHOW);
  BringWindowToTop(w);
  SetForegroundWindow(w);
  if (other && other != me) AttachThreadInput(me, other, FALSE);
}

static LRESULT CALLBACK OtherProc(HWND w, UINT m, WPARAM a, LPARAM b) {
  if (m == WM_APP) { ToFront(reinterpret_cast<HWND>(a)); return 0; }
  return DefWindowProcW(w, m, a, b);
}

static void OtherProgram() {
  WNDCLASSW c = {};
  c.lpfnWndProc = OtherProc;
  c.hInstance = GetModuleHandleW(nullptr);
  c.lpszClassName = L"FyonaLabOther";
  RegisterClassW(&c);
  g_other = CreateWindowW(c.lpszClassName, L"Another program", WS_OVERLAPPEDWINDOW, 700, 300, 400,
                          200, nullptr, nullptr, c.hInstance, nullptr);
  MSG m;
  while (GetMessageW(&m, nullptr, 0, 0)) DispatchMessageW(&m);
}

static std::string Do(const std::string& line) {
  std::istringstream in(line);
  std::string cmd, text;
  in >> cmd;
  const auto rest = [&] { std::getline(in, text); if (!text.empty()) text.erase(0, 1); text = Unescape(text); };
  if (cmd == "both") {   // one scanner, each label on its two channels
    double gap; int count;
    in >> gap >> count;
    rest();
    for (int i = 0; i < count; i++) {
      if (!Pos(4, "]E0", text) || !Keys(4, 4, text + "\r")) return "bad both " + std::to_string(GetLastError());
      if (gap > 0) Pause(gap);
    }
    return "ok";
  }
  if (cmd == "pos" || cmd == "pos5" || cmd == "com") {
    std::string who; double gap; int count;
    in >> who >> gap >> count;
    rest();
    for (int i = 0; i < count; i++) {
      if (!(cmd == "com" ? Com(who, text) : Pos(cmd == "pos" ? 1 : 5, who, text))) return "bad " + cmd + " " + std::to_string(GetLastError());
      if (gap > 0) Pause(gap);
    }
    return "ok";
  }
  if (cmd == "pull") {   // out of the socket, without asking anybody
    int kind; in >> kind;
    BYTE b[65] = {9, 0xFF};
    HANDLE h = Device(kind);
    if (h == INVALID_HANDLE_VALUE || !HidD_SetFeature(h, b, sizeof(b))) return "bad pull " + std::to_string(GetLastError());
    std::lock_guard<std::mutex> l(g_open);
    CloseHandle(h);
    g_devices.erase(kind);
    return "ok";
  }
  if (cmd == "comoff") {   // the other end closed: the port goes away
    std::string port; in >> port;
    if (g_ports.count(port)) { CloseHandle(g_ports[port]); g_ports.erase(port); }
    return "ok";
  }
  if (cmd == "comon") {
    std::string port; in >> port;
    if (!g_ports.count(port)) g_ports[port] = OpenPort(port);
    if (g_ports[port] != INVALID_HANDLE_VALUE) return "ok";
    g_ports.erase(port);
    return "bad comon " + std::to_string(GetLastError());
  }
  if (cmd == "close") {
    HWND w = FindWindowW(L"FLUTTER_RUNNER_WIN32_WINDOW", nullptr);
    return w && PostMessageW(w, WM_CLOSE, 0, 0) ? "ok" : "bad close";
  }
  if (cmd == "keys") {
    int kind; double gap;
    in >> kind >> gap;
    rest();
    return Keys(kind, gap, text) ? "ok" : "bad keys " + std::to_string(GetLastError());
  }
  if (cmd == "hold") {
    std::string port; in >> port;
    g_held = OpenPort(port);
    return g_held == INVALID_HANDLE_VALUE ? "bad hold " + std::to_string(GetLastError()) : "ok";
  }
  if (cmd == "drop") { CloseHandle(g_held); g_held = INVALID_HANDLE_VALUE; return "ok"; }
  if (cmd == "front" || cmd == "away") {
    HWND w = cmd == "away" ? g_other : FindWindowW(L"FLUTTER_RUNNER_WIN32_WINDOW", nullptr);
    if (!w) return "bad no window";
    SendMessageW(g_other, WM_APP, reinterpret_cast<WPARAM>(w), 0);
    for (int i = 0; i < 50 && GetForegroundWindow() != w; i++) Sleep(20);
    return GetForegroundWindow() == w ? "ok" : "bad not in front";
  }
  return "bad command";
}

int main() {
  std::thread(OtherProgram).detach();
  while (!g_other) Sleep(10);
  std::string line;
  // «&<id> command» runs beside the others (devices used at the same time).
  while (std::getline(std::cin, line)) {
    while (!line.empty() && (line.back() == '\r' || line.back() == '\n')) line.pop_back();
    const size_t sp = line.find(' ');
    const std::string id = line.substr(0, sp), cmd = line.substr(sp + 1);
    if (id[0] == '&') std::thread([=] { Say(id + " " + Do(cmd)); }).detach();
    else Say(id + " " + Do(cmd));
  }
  return 0;
}
