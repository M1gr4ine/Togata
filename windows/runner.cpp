#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#define UNICODE
#define _UNICODE
#include <winsock2.h>
#include <windows.h>
#include <ws2tcpip.h>
#include <iphlpapi.h>
#include <windowsx.h>
#include <shellapi.h>
#include <shobjidl.h>
#include <wrl/client.h>
#include <commctrl.h>
#include <commdlg.h>
#include <dwmapi.h>
#include <wincrypt.h>
#include <flutter_windows.h>
#include <algorithm>
#include <mutex>
#include <memory>
#include <string>
#include <vector>
#include <utility>

namespace {
HWND window, view, surface;
FlutterDesktopViewControllerRef controller;
using Listener = void (*)(int, const wchar_t*);
std::mutex listenerMutex;
Listener listener = nullptr;
bool fullscreen = false;
bool background = false;
WINDOWPLACEMENT placement{sizeof(WINDOWPLACEMENT)};
bool compactWindow = false;
bool restorePlacementFromTray = false;
WINDOWPLACEMENT beforeCompact{sizeof(WINDOWPLACEMENT)};
constexpr DWORD frameStyle = WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN;
constexpr UINT command = WM_APP + 1;
constexpr UINT layout = WM_APP + 2;
constexpr UINT networkChanged = WM_APP + 3;
constexpr UINT trayMessage = WM_APP + 4;
constexpr UINT activateWindow = WM_APP + 5;
constexpr wchar_t windowClass[] = L"TogataNext";
std::wstring profileProperty;
UINT taskbarCreated;
NOTIFYICONDATA trayIcon{sizeof(NOTIFYICONDATA)};
bool inTray = false;
HANDLE interfaceChanges = nullptr, routeChanges = nullptr;

void CALLBACK interfaceChanged(PVOID context, PMIB_IPINTERFACE_ROW, MIB_NOTIFICATION_TYPE) {
  PostMessage(static_cast<HWND>(context), networkChanged, 0, 0);
}

void CALLBACK routeChanged(PVOID context, PMIB_IPFORWARD_ROW2, MIB_NOTIFICATION_TYPE) {
  PostMessage(static_cast<HWND>(context), networkChanged, 0, 0);
}

void startNetworkMonitor(HWND target) {
  // Both callbacks only enqueue a window message. They never call Dart or UI.
  NotifyIpInterfaceChange(AF_UNSPEC, interfaceChanged, target, FALSE, &interfaceChanges);
  NotifyRouteChange2(AF_UNSPEC, routeChanged, target, FALSE, &routeChanges);
}

void stopNetworkMonitor() {
  // Cancel outside callbacks and without listenerMutex. Windows waits for
  // in-flight callbacks, which only post to the still-live window.
  if (auto old = std::exchange(interfaceChanges, nullptr)) CancelMibChangeNotify2(old);
  if (auto old = std::exchange(routeChanges, nullptr)) CancelMibChangeNotify2(old);
}
struct Cutout { int left, top, right, bottom, diameter; };
struct Bounds {
  int left, top, width, height, clipTop, clipBottom, clipRight;
  std::vector<Cutout> covers;
};

std::string utf8(const wchar_t* value) {
  int n = WideCharToMultiByte(CP_UTF8, 0, value, -1, nullptr, 0, nullptr, nullptr);
  std::string result(n, '\0');
  WideCharToMultiByte(CP_UTF8, 0, value, -1, result.data(), n, nullptr, nullptr);
  result.resize(n - 1);
  return result;
}

bool notify(int event, const wchar_t* text = nullptr) {
  // NativeCallable.listener only posts to Dart. Unsubscribe must wait for
  // that post to finish before Dart can safely dispose the callback.
  std::lock_guard guard(listenerMutex);
  if (!listener) return false;
  wchar_t* payload = nullptr;
  if (text) {
    auto bytes = (wcslen(text) + 1) * sizeof(wchar_t);
    payload = static_cast<wchar_t*>(CoTaskMemAlloc(bytes));
    if (!payload) return false;
    memcpy(payload, text, bytes);
  }
  listener(event, payload);
  return true;
}

bool addTrayIcon() {
  if (!taskbarCreated || !trayIcon.hIcon || !Shell_NotifyIcon(NIM_ADD, &trayIcon)) return false;
  if (Shell_NotifyIcon(NIM_SETVERSION, &trayIcon)) return true;
  Shell_NotifyIcon(NIM_DELETE, &trayIcon);
  return false;
}

void removeTrayIcon() {
  if (std::exchange(inTray, false)) Shell_NotifyIcon(NIM_DELETE, &trayIcon);
}

void restoreWindow(HWND hwnd) {
  if (background) return;
  if (std::exchange(restorePlacementFromTray, false)) SetWindowPlacement(hwnd, &beforeCompact);
  else ShowWindow(hwnd, IsIconic(hwnd) ? SW_RESTORE : SW_SHOW);
  removeTrayIcon();
  const HWND popup = GetLastActivePopup(hwnd);
  SetForegroundWindow(IsWindowVisible(popup) ? popup : hwnd);
}

// Use the identity of the existing lock file, so a junction, different
// casing or a relative userdata.path still identifies the same owner.
std::wstring profileKey(const wchar_t* directory) {
  const auto path = std::wstring(directory) + L"\\library.lock";
  HANDLE file = CreateFileW(path.c_str(), 0, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                            nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file == INVALID_HANDLE_VALUE) return {};
  BY_HANDLE_FILE_INFORMATION info{};
  const BOOL ok = GetFileInformationByHandle(file, &info);
  CloseHandle(file);
  if (!ok || !(info.nFileIndexHigh || info.nFileIndexLow)) return {};
  wchar_t key[64];
  swprintf_s(key, L"Togata.Profile.%08lx.%08lx%08lx", info.dwVolumeSerialNumber,
             info.nFileIndexHigh, info.nFileIndexLow);
  return key;
}

void trayMenu(HWND hwnd) {
  enum { open = 1, quit };
  auto menu = CreatePopupMenu();
  if (!menu) return;
  AppendMenu(menu, MF_STRING, open, L"打开 Togata");
  AppendMenu(menu, MF_STRING, quit, L"退出 Togata");
  SetMenuDefaultItem(menu, open, FALSE);
  POINT point{};
  NOTIFYICONIDENTIFIER icon{sizeof(NOTIFYICONIDENTIFIER)};
  icon.hWnd = hwnd;
  icon.uID = trayIcon.uID;
  RECT bounds;
  if (SUCCEEDED(Shell_NotifyIconGetRect(&icon, &bounds))) point = {bounds.left, bounds.top};
  else GetCursorPos(&point);
  SetForegroundWindow(hwnd);
  const auto selected = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON,
                                      point.x, point.y, 0, hwnd, nullptr);
  // The menu owner must receive a message after the popup closes.
  PostMessage(hwnd, WM_NULL, 0, 0);
  DestroyMenu(menu);
  if (selected == open) restoreWindow(hwnd);
  else if (selected == quit) notify(16);
  else if (inTray) Shell_NotifyIcon(NIM_SETFOCUS, &trayIcon);
}

void toggleFullscreen() {
  if (fullscreen) {
    fullscreen = false;
    SetWindowLongPtr(window, GWL_STYLE, frameStyle | WS_VISIBLE);
    SetWindowPlacement(window, &placement);
    SetWindowPos(window, nullptr, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_FRAMECHANGED);
  } else {
    GetWindowPlacement(window, &placement);
    MONITORINFO info{sizeof(MONITORINFO)};
    GetMonitorInfo(MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST), &info);
    auto& screen = info.rcMonitor;
    fullscreen = true;
    SetWindowLongPtr(window, GWL_STYLE, WS_POPUP | WS_VISIBLE | WS_CLIPCHILDREN);
    SetWindowPos(window, HWND_TOP, screen.left, screen.top,
                 screen.right - screen.left, screen.bottom - screen.top, SWP_FRAMECHANGED);
  }
  notify(fullscreen ? 4 : 5);
}

void enterCompactWindow(HWND hwnd) {
  if (compactWindow) {
    notify(19);
    return;
  }
  MONITORINFO monitor{sizeof(MONITORINFO)};
  if (fullscreen || inTray || background || IsIconic(hwnd) ||
      !GetMonitorInfo(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST), &monitor) ||
      !GetWindowPlacement(hwnd, &beforeCompact)) {
    notify(20);
    return;
  }
  const int dpi = GetDpiForWindow(hwnd);
  const int margin = MulDiv(24, dpi, 96);
  const int width = MulDiv(480, dpi, 96);
  const int height = MulDiv(270, dpi, 96);
  const auto& area = monitor.rcWork;

  compactWindow = true;
  if (IsZoomed(hwnd)) ShowWindow(hwnd, SW_RESTORE);
  SetWindowLongPtr(hwnd, GWL_STYLE, GetWindowLongPtr(hwnd, GWL_STYLE) & ~WS_MAXIMIZEBOX);
  SetWindowPos(hwnd, HWND_TOPMOST, area.right - width - margin, area.bottom - height - margin,
               width, height, SWP_NOACTIVATE | SWP_FRAMECHANGED);
  notify(19);
}

void leaveCompactWindow(HWND hwnd) {
  if (std::exchange(compactWindow, false)) {
    SetWindowLongPtr(hwnd, GWL_STYLE, GetWindowLongPtr(hwnd, GWL_STYLE) | WS_MAXIMIZEBOX);
    SetWindowPos(hwnd, HWND_NOTOPMOST, 0, 0, 0, 0,
                 SWP_NOACTIVATE | SWP_FRAMECHANGED | SWP_NOMOVE | SWP_NOSIZE);
    if (inTray) restorePlacementFromTray = true;
    else SetWindowPlacement(hwnd, &beforeCompact);
  }
  notify(20);
}

void browse(int operation) {
  const bool subtitle = operation == 7;
  const bool library = operation == 10;
  std::vector<wchar_t> paths(library ? 1024 * 1024 : 32768);
  OPENFILENAME dlg{sizeof(OPENFILENAME)};
  dlg.hwndOwner = window;
  dlg.lpstrFile = paths.data();
  dlg.nMaxFile = static_cast<DWORD>(paths.size());
  dlg.lpstrTitle = library ? L"添加到片库" : subtitle ? L"打开字幕" : L"打开影片";
  dlg.lpstrFilter = subtitle
      ? L"字幕文件\0*.srt;*.ass;*.ssa;*.vtt\0\0"
      : library ? L"电影文件\0*.mp4;*.m4v;*.mkv;*.mov;*.webm;*.avi;*.flv;*.ts;*.m2ts;*.wmv;*.mpg;*.mpeg;*.ogv;*.av1;*.vob\0\0"
      : L"视频、片单或种子\0*.mp4;*.m4v;*.mkv;*.mov;*.webm;*.avi;*.flv;*.ts;*.m2ts;*.wmv;*.mpg;*.mpeg;*.ogv;*.av1;*.vob;*.m3u;*.m3u8;*.json;*.txt;*.torrent\0所有文件\0*.*\0\0";
  dlg.Flags = OFN_EXPLORER | OFN_NOCHANGEDIR | OFN_FILEMUSTEXIST | OFN_PATHMUSTEXIST;
  if (library) dlg.Flags |= OFN_ALLOWMULTISELECT;
  if (!GetOpenFileName(&dlg)) {
    if (CommDlgExtendedError()) notify(11);
    return;
  }
  const auto first = paths.data();
  auto name = first + wcslen(first) + 1;
  if (!library || !*name) {
    notify(library ? 10 : 1, first);
    return;
  }
  std::wstring folder(first), list;
  if (folder.back() != L'\\') folder += L'\\';
  while (*name) {
    if (!list.empty()) list += L'\n';
    list += folder;
    list += name;
    name += wcslen(name) + 1;
  }
  notify(10, list.c_str());
}

void browseFolder() {
  Microsoft::WRL::ComPtr<IFileOpenDialog> dialog;
  FILEOPENDIALOGOPTIONS options;
  if (FAILED(CoCreateInstance(__uuidof(FileOpenDialog), nullptr, CLSCTX_INPROC_SERVER,
                              IID_PPV_ARGS(dialog.GetAddressOf()))) ||
      FAILED(dialog->GetOptions(&options)) ||
      FAILED(dialog->SetOptions(options | FOS_PICKFOLDERS | FOS_FORCEFILESYSTEM | FOS_NOCHANGEDIR)) ||
      FAILED(dialog->SetTitle(L"选择下载文件夹"))) {
    notify(15);
    return;
  }
  const HRESULT result = dialog->Show(window);
  if (result == HRESULT_FROM_WIN32(ERROR_CANCELLED)) {
    notify(14);
    return;
  }
  Microsoft::WRL::ComPtr<IShellItem> item;
  PWSTR path = nullptr;
  if (FAILED(result) || FAILED(dialog->GetResult(item.GetAddressOf())) ||
      FAILED(item->GetDisplayName(SIGDN_FILESYSPATH, &path))) {
    notify(15);
    return;
  }
  if (!notify(14, path)) notify(15);
  CoTaskMemFree(path);
}

void handleDrop(HDROP input) {
  const auto count = DragQueryFile(input, 0xFFFFFFFF, nullptr, 0);
  std::wstring list;
  for (UINT i = 0; i < count && i < 2000; ++i) {
    wchar_t path[32768];
    if (!DragQueryFile(input, i, path, ARRAYSIZE(path))) continue;
    if (!list.empty()) list += L'\n';
    list += path;
  }
  DragFinish(input);
  if (!list.empty()) notify(count == 1 ? 1 : 10, list.c_str());
}

int edge(HWND hwnd, LPARAM point) {
  if (fullscreen || IsZoomed(window)) return HTCLIENT;
  RECT rc;
  GetWindowRect(hwnd, &rc);
  const auto x = GET_X_LPARAM(point), y = GET_Y_LPARAM(point);
  const auto border = MulDiv(6, GetDpiForWindow(hwnd), 96);
  const bool top = y < rc.top + border, bottom = y >= rc.bottom - border;
  if (x < rc.left + border) return top ? HTTOPLEFT : bottom ? HTBOTTOMLEFT : HTLEFT;
  if (x >= rc.right - border) return top ? HTTOPRIGHT : bottom ? HTBOTTOMRIGHT : HTRIGHT;
  return top ? HTTOP : bottom ? HTBOTTOM : HTCLIENT;
}

LRESULT CALLBACK viewProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp, UINT_PTR, DWORD_PTR) {
  if (msg == WM_DROPFILES) {
    handleDrop(reinterpret_cast<HDROP>(wp));
    return 0;
  }
  if (msg == WM_NCHITTEST && edge(window, lp) != HTCLIENT) return HTTRANSPARENT;
  return DefSubclassProc(hwnd, msg, wp, lp);
}

void arrange(const Bounds& bounds) {
  if (bounds.width < 1 || bounds.height < 1) {
    ShowWindow(surface, SW_HIDE);
    return;
  }
  // Native D3D presents directly in this child. Occluding it with chrome
  // changes only the region, never the video's aspect ratio or zoom.
  auto region = CreateRectRgn(0, bounds.clipTop,
      std::max(0, bounds.width - bounds.clipRight),
      std::max(0, bounds.height - bounds.clipBottom));
  for (const auto& box : bounds.covers) {
    auto hole = box.diameter > 0
        ? CreateRoundRectRgn(box.left, box.top, box.right + 1, box.bottom + 1, box.diameter, box.diameter)
        : CreateRectRgn(box.left, box.top, box.right, box.bottom);
    if (hole) {
      CombineRgn(region, region, hole, RGN_DIFF);
      DeleteObject(hole);
    }
  }
  if (!SetWindowRgn(surface, region, TRUE)) DeleteObject(region);
  SetWindowPos(surface, HWND_TOP, bounds.left, bounds.top, bounds.width, bounds.height,
               SWP_NOACTIVATE | SWP_SHOWWINDOW);
}

LRESULT CALLBACK proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
  if (inTray && msg == taskbarCreated) {
    // Explorer recreates its icons. A primary-display DPI change can also send this message.
    Shell_NotifyIcon(NIM_DELETE, &trayIcon);
    if (!addTrayIcon()) {
      restoreWindow(hwnd);
      notify(21);
    }
    return 0;
  }
  switch (msg) {
    case WM_NCCALCSIZE:
      if (wp && !fullscreen && IsZoomed(hwnd)) {
        MONITORINFO info{sizeof(MONITORINFO)};
        GetMonitorInfo(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST), &info);
        reinterpret_cast<NCCALCSIZE_PARAMS*>(lp)->rgrc[0] = info.rcWork;
      }
      return 0;
    case WM_NCHITTEST: return edge(hwnd, lp);
    case WM_GETMINMAXINFO: {
      auto& minSize = reinterpret_cast<MINMAXINFO*>(lp)->ptMinTrackSize;
      const int dpi = GetDpiForWindow(hwnd);
      minSize = {MulDiv(compactWindow ? 320 : 800, dpi, 96),
                 MulDiv(compactWindow ? 180 : 530, dpi, 96)};
      return 0;
    }
    case WM_SYSCOMMAND:
      if (compactWindow && (wp & 0xFFF0) == SC_MAXIMIZE) return 0;
      break;
    case WM_MOUSEACTIVATE:
      if (background) return MA_NOACTIVATE;
      break;
    case WM_DPICHANGED: {
      const auto r = reinterpret_cast<RECT*>(lp);
      SetWindowPos(hwnd, nullptr, r->left, r->top, r->right-r->left, r->bottom-r->top,
                   SWP_NOACTIVATE | SWP_NOZORDER);
      return 0;
    }
    case WM_SIZE:
      if (view && wp != SIZE_MINIMIZED) {
        MoveWindow(view, 0, 0, LOWORD(lp), HIWORD(lp), TRUE);
        notify(IsZoomed(hwnd) ? 6 : 7);
      }
      break;
    case WM_SETFOCUS:
      if (view && !background) SetFocus(view);
      break;
    case WM_DROPFILES:
      handleDrop(reinterpret_cast<HDROP>(wp));
      return 0;
    case WM_ERASEBKGND: return 1;
    case WM_CLOSE:
      if (!notify(background ? 16 : 2)) PostQuitMessage(0);
      else if (inTray || IsIconic(hwnd)) restoreWindow(hwnd);
      return 0;
    case WM_DESTROY:
      if (!profileProperty.empty()) RemovePropW(hwnd, profileProperty.c_str());
      removeTrayIcon();
      stopNetworkMonitor();
      PostQuitMessage(0);
      return 0;
    case networkChanged:
      notify(13);
      return 0;
    case activateWindow:
      // A cold start stays hidden until Flutter has rendered its first frame.
      if (inTray || IsWindowVisible(hwnd)) restoreWindow(hwnd);
      return 0;
    case trayMessage:
      if (inTray) {
        switch (LOWORD(lp)) {
          case WM_LBUTTONUP: case NIN_SELECT: case NIN_KEYSELECT: restoreWindow(hwnd); break;
          case WM_CONTEXTMENU: trayMenu(hwnd); break;
        }
      }
      return 0;
    case layout: {
      std::unique_ptr<Bounds> bounds(reinterpret_cast<Bounds*>(lp));
      arrange(*bounds);
      return 0;
    }
    case command:
      switch (wp) {
        case 1: ShowWindow(hwnd, SW_MINIMIZE); break;
        case 2:
          if (compactWindow) break;
          if (fullscreen) toggleFullscreen();
          else ShowWindow(hwnd, IsZoomed(hwnd) ? SW_RESTORE : SW_MAXIMIZE);
          break;
        case 3: PostQuitMessage(0); break;
        case 4:
          if (!compactWindow) toggleFullscreen();
          break;
        case 5:
          if (!fullscreen) {
            ReleaseCapture();
            SendMessage(hwnd, WM_SYSCOMMAND, SC_MOVE | HTCAPTION, 0);
          }
          break;
        case 6: case 7: case 10: browse(static_cast<int>(wp)); break;
        case 8: case 9:
          SetThreadExecutionState(ES_CONTINUOUS | (wp == 8 ? ES_DISPLAY_REQUIRED : 0));
          break;
        case 11: browseFolder(); break;
        case 12:
          if (!inTray) {
            if (background || !addTrayIcon()) {
              notify(17);
              break;
            }
            inTray = true;
            ShowWindow(hwnd, SW_HIDE);
          }
          notify(18);
          break;
        case 13:
          if (inTray) restoreWindow(hwnd);
          break;
        case 14: enterCompactWindow(hwnd); break;
        case 15: leaveCompactWindow(hwnd); break;
      }
      return 0;
  }
  LRESULT result;
  if (controller && FlutterDesktopViewControllerHandleTopLevelWindowProc(
      controller, hwnd, msg, wp, lp, &result)) return result;
  return DefWindowProc(hwnd, msg, wp, lp);
}
}  // namespace

#define API extern "C" __declspec(dllexport)
API void setProfileWindow(const wchar_t* directory) {
  if (background) return;
  if (!profileProperty.empty()) RemovePropW(window, profileProperty.c_str());
  profileProperty = directory ? profileKey(directory) : std::wstring{};
  if (!profileProperty.empty()) SetPropW(window, profileProperty.c_str(), window);
}

API int activateProfileWindow(const wchar_t* directory) {
  const auto key = profileKey(directory);
  if (key.empty()) return 0;
  HWND target = nullptr;
  while ((target = FindWindowExW(nullptr, target, windowClass, nullptr)) != nullptr) {
    if (GetPropW(target, key.c_str()) != target) continue;
    DWORD pid = 0;
    if (!GetWindowThreadProcessId(target, &pid) || pid == GetCurrentProcessId()) continue;
    AllowSetForegroundWindow(pid);
    if (PostMessageW(target, activateWindow, 0, 0)) return 1;
  }
  return 0;
}

API void listenWindow(Listener callback) {
  std::lock_guard guard(listenerMutex);
  listener = callback;
}
API intptr_t videoWindow() { return reinterpret_cast<intptr_t>(surface); }
API int monitorFrame(RECT* pixels) {
  MONITORINFO info{sizeof(MONITORINFO)};
  if (!GetMonitorInfo(MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST), &info)) return 0;
  *pixels = info.rcMonitor;
  return OffsetRect(pixels, -info.rcWork.left, -info.rcWork.top);
}
API void windowCommand(int op) { PostMessage(window, command, op, 0); }
API int openWebsite(const wchar_t* url) {
  return reinterpret_cast<INT_PTR>(ShellExecute(window, L"open", url, nullptr, nullptr, SW_SHOWNORMAL)) > 32;
}
API void videoBounds(int x, int y, int width, int height, int top, int bottom, int right,
                     const int* boxes, int count) {
  auto args = new Bounds{x,y,width,height,top,bottom,right,{}};
  // The Dart arena is gone before the window thread processes the message.
  for (int i = 0; i < count; ++i, boxes += 5)
    args->covers.push_back({boxes[0], boxes[1], boxes[2], boxes[3], boxes[4]});
  if (!PostMessage(window, layout, 0, reinterpret_cast<LPARAM>(args))) delete args;
}
API int cacheBudget() {
  MEMORYSTATUSEX info{sizeof(MEMORYSTATUSEX)};
  GlobalMemoryStatusEx(&info);
  return std::clamp(static_cast<int>(info.ullTotalPhys / (1024ull * 1024 * 24 * 64)) * 64, 256, 1024);
}
API int protectSettings(int decrypt, BYTE* data, DWORD length, BYTE** output) {
  DATA_BLOB source{length, data}, dest{};
  BOOL ok = decrypt
      ? CryptUnprotectData(&source, nullptr, nullptr, nullptr, nullptr, CRYPTPROTECT_UI_FORBIDDEN, &dest)
      : CryptProtectData(&source, nullptr, nullptr, nullptr, nullptr, CRYPTPROTECT_UI_FORBIDDEN, &dest);
  if (!ok) return -static_cast<int>(GetLastError());
  *output = static_cast<BYTE*>(CoTaskMemAlloc(dest.cbData));
  if (*output) memcpy(*output, dest.pbData, dest.cbData);
  SecureZeroMemory(dest.pbData,dest.cbData);
  LocalFree(dest.pbData);
  return *output ? static_cast<int>(dest.cbData) : -ERROR_NOT_ENOUGH_MEMORY;
}

int APIENTRY wWinMain(HINSTANCE instance, HINSTANCE, wchar_t*, int) {
  SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
  int argc = 0;
  auto argv = CommandLineToArgvW(GetCommandLine(), &argc);
  // A desktop shortcut with an absolute --profile needs no second engine.
  if (argc == 3 && wcscmp(argv[1], L"--profile") == 0) {
    const auto path = argv[2];
    const bool absolute = wcsncmp(path, L"\\\\", 2) == 0 ||
        (iswalpha(path[0]) && path[1] == L':' && (path[2] == L'\\' || path[2] == L'/'));
    if (absolute && activateProfileWindow(path)) {
      LocalFree(argv);
      return 0;
    }
  }
  CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
  std::vector<std::string> args;
  for (int i = 1; i < argc; ++i) {
    args.push_back(utf8(argv[i]));
    if (args.back() == "--background-check") background = true;
  }
  LocalFree(argv);
  std::vector<const char*> entries;
  for (auto& arg : args) entries.push_back(arg.c_str());

  WNDCLASS wc{};
  wc.hInstance = instance;
  wc.hCursor = LoadCursor(nullptr, IDC_ARROW);
  wc.hIcon = LoadIcon(instance, MAKEINTRESOURCE(101));
  wc.hbrBackground = static_cast<HBRUSH>(GetStockObject(BLACK_BRUSH));
  wc.lpfnWndProc = proc;
  wc.lpszClassName = windowClass;
  if (!RegisterClass(&wc)) return 1;
  POINT cursor{};
  GetCursorPos(&cursor);
  const auto display = MonitorFromPoint(cursor, MONITOR_DEFAULTTOPRIMARY);
  MONITORINFO monitor{sizeof(MONITORINFO)};
  if (!GetMonitorInfo(display, &monitor)) return 2;
  const auto& area = monitor.rcWork;
  const int dpi = FlutterDesktopGetDpiForMonitor(display);
  const int width = std::clamp<int>(area.right - area.left - MulDiv(70, dpi, 96),
                                    MulDiv(800, dpi, 96), MulDiv(1320, dpi, 96));
  const int height = std::clamp<int>(area.bottom - area.top - MulDiv(52, dpi, 96),
                                     MulDiv(530, dpi, 96), MulDiv(850, dpi, 96));
  window = CreateWindowEx(background ? WS_EX_NOACTIVATE : 0, wc.lpszClassName,
      L"Togata · 电影刊物", frameStyle,
      (area.left + area.right - width) / 2, (area.top + area.bottom - height) / 2,
      width, height, nullptr, nullptr, instance, nullptr);
  if (!window) return 2;
  taskbarCreated = RegisterWindowMessage(L"TaskbarCreated");
  trayIcon.hWnd = window;
  trayIcon.uID = 1;
  trayIcon.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP | NIF_SHOWTIP;
  trayIcon.uCallbackMessage = trayMessage;
  trayIcon.hIcon = wc.hIcon;
  trayIcon.uVersion = NOTIFYICON_VERSION_4;
  wcscpy_s(trayIcon.szTip, L"Togata");
  MARGINS shadow{1,1,1,1};
  DwmExtendFrameIntoClientArea(window, &shadow);
  DragAcceptFiles(window, TRUE);

  FlutterDesktopEngineProperties properties{};
  properties.assets_path = L"data\\flutter_assets";
  properties.icu_data_path = L"data\\icudtl.dat";
  properties.aot_library_path = L"data\\app.so";
  properties.dart_entrypoint_argc = static_cast<int>(entries.size());
  properties.dart_entrypoint_argv = entries.data();
  properties.ui_thread_policy = RunOnSeparateThread;
  auto engine = FlutterDesktopEngineCreate(&properties);
  if (!engine) return 3;
  controller = FlutterDesktopViewControllerCreate(width, height, engine);
  if (!controller) return 4;
  view = FlutterDesktopViewGetHWND(FlutterDesktopViewControllerGetView(controller));
  SetParent(view, window);
  SetWindowSubclass(view, viewProc, 1, 0);
  DragAcceptFiles(view, TRUE);
  MoveWindow(view, 0, 0, width, height, TRUE);
  // Flutter initializes its view on the primary display. Reparenting at the
  // same pixel size need not send the resize that publishes the new scale.
  if (GetDpiForWindow(window) != GetDpiForSystem()) {
    SendMessage(view, WM_DPICHANGED_BEFOREPARENT, 0, 0);
    SendMessage(view, WM_SIZE, SIZE_RESTORED, MAKELPARAM(width, height));
  }
  surface = CreateWindowEx(WS_EX_NOPARENTNOTIFY, L"STATIC", nullptr,
      WS_CHILD | WS_DISABLED | WS_CLIPCHILDREN | SS_BLACKRECT,
      0, 0, width, height, view, nullptr, instance, nullptr);
  if (!surface) return 5;
  startNetworkMonitor(window);
  FlutterDesktopEngineSetNextFrameCallback(engine, [](void*) {
    if (background) {
      SetWindowPos(window, HWND_BOTTOM, 0, 0, 0, 0,
                   SWP_NOACTIVATE | SWP_NOMOVE | SWP_NOSIZE | SWP_SHOWWINDOW);
    } else {
      ShowWindow(window, SW_SHOWNORMAL);
      SetFocus(view);
    }
  }, nullptr);
  FlutterDesktopViewControllerForceRedraw(controller);
  MSG message;
  while (GetMessage(&message, nullptr, 0, 0) > 0) {
    TranslateMessage(&message);
    DispatchMessage(&message);
  }
  stopNetworkMonitor();
  listenWindow(nullptr);
  // Flutter's Windows view destroys its accessibility bridge before its
  // window binding. Close the HWND while the view and bridge are still alive
  // so a synchronous accessibility query during window destruction cannot
  // re-enter an already-destroyed bridge.
  if (view && DestroyWindow(view)) {
    view = nullptr;
    surface = nullptr;
  }
  auto oldController = std::exchange(controller, nullptr);
  FlutterDesktopViewControllerDestroy(oldController);
  DestroyWindow(window);
  CoUninitialize();
  return static_cast<int>(message.wParam);
}
