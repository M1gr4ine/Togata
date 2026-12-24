// Capture only the newly launched Togata window, including its D3D child.
// DWM provides frame timestamps in system-relative (QPC) 100 ns units.
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#define UNICODE
#define _UNICODE
#include <windows.h>
#include <shellapi.h>
#include <shlobj.h>
#include <d3d11.h>
#include <psapi.h>
#include <wincodec.h>
#include <windows.graphics.capture.interop.h>
#include <windows.graphics.directx.direct3d11.interop.h>
#include <winrt/windows.foundation.h>
#include <winrt/windows.graphics.capture.h>
#include <winrt/windows.graphics.directx.direct3d11.h>
#include <algorithm>
#include <array>
#include <cstdio>
#include <filesystem>
#include <stdexcept>
#include <string>
#include <vector>

using namespace winrt;
using namespace winrt::Windows::Graphics;
using namespace winrt::Windows::Graphics::Capture;
using namespace winrt::Windows::Graphics::DirectX;
namespace fs = std::filesystem;

namespace {
double timestamp() {
  LARGE_INTEGER counter, frequency;
  QueryPerformanceFrequency(&frequency);
  QueryPerformanceCounter(&counter);
  return 1000.0 * counter.QuadPart / frequency.QuadPart;
}

struct Window {
  DWORD pid;
  HWND handle;
  bool owns(HWND candidate) const {
    DWORD owner = 0;
    GetWindowThreadProcessId(candidate, &owner);
    return owner == pid;
  }
  static BOOL CALLBACK visit(HWND candidate, LPARAM parameter) {
    auto target = reinterpret_cast<Window*>(parameter);
    if (!target->owns(candidate) || !IsWindowVisible(candidate)) return TRUE;
    RECT rect;
    GetClientRect(candidate, &rect);
    if (rect.right < 480 || rect.bottom < 260) return TRUE;
    target->handle = candidate;
    return FALSE;
  }
  void post(UINT message, WPARAM parameter, LPARAM data) const {
    if (!owns(handle)) throw std::runtime_error("lost target window");
    auto receiver = FindWindowExW(handle, nullptr, L"FLUTTERVIEW", nullptr);
    if (!receiver) receiver = handle;
    if (!owns(receiver)) throw std::runtime_error("unexpected child window owner");
    check_bool(PostMessage(receiver, message, parameter, data));
  }
};

struct Process {
  PROCESS_INFORMATION info{};
  Window window{};
  double zero = 0, visible = 0;
  DWORD finish() {
    if (!info.hProcess) return 0;
    if (window.handle && window.owns(window.handle)) PostMessage(window.handle, WM_CLOSE, 0, 0);
    if (WaitForSingleObject(info.hProcess, 12000) == WAIT_TIMEOUT) {
      fputs("test process did not close after WM_CLOSE\n", stderr);
      TerminateProcess(info.hProcess, 3);
      WaitForSingleObject(info.hProcess, 2000);
    }
    DWORD code = STILL_ACTIVE;
    GetExitCodeProcess(info.hProcess, &code);
    CloseHandle(info.hProcess);
    info.hProcess = nullptr;
    return code;
  }
  ~Process() { finish(); }
  double cpu() const {
    FILETIME creation,exitTime,kernel,user;
    check_bool(GetProcessTimes(info.hProcess,&creation,&exitTime,&kernel,&user));
    auto ms=[](FILETIME time){ return (static_cast<unsigned long long>(time.dwHighDateTime)<<32 | time.dwLowDateTime)/10000.0; };
    return ms(kernel)+ms(user);
  }

  void launch(const fs::path& directory, const fs::path& profile, const std::wstring& film, bool next) {
    const auto exe = directory / L"Togata.exe";
    if (!directory.is_absolute() || !profile.is_absolute() ||
        !fs::is_regular_file(exe) || !fs::exists(profile / L"library.json"))
      throw std::runtime_error("pass a test installation and an explicitly seeded profile");
    auto cmd = L"\"" + exe.wstring() + L"\" --diagnostics ";
    // 2.0's --background-check renders every shelf synchronously. Use its
    // regular lazy browse path instead. Next uses this switch only for focus.
    if (next) cmd += L"--background-check --offline-covers ";
    cmd += L"--profile \"" + profile.wstring() + L"\"";
    if (film != L"home") {
      if (!fs::is_regular_file(film)) throw std::runtime_error("expected a local video fixture");
      cmd += L" \"" + film + L"\"";
    }
    STARTUPINFO start{sizeof(STARTUPINFO)};
    start.dwFlags = STARTF_USESHOWWINDOW;
    start.wShowWindow = SW_SHOWNOACTIVATE;
    zero = timestamp();
    check_bool(CreateProcess(exe.c_str(), cmd.data(), nullptr, nullptr, false, CREATE_NO_WINDOW,
                             nullptr, directory.c_str(), &start, &info));
    CloseHandle(info.hThread);
    window.pid = info.dwProcessId;
    while (!window.handle) {
      EnumWindows(Window::visit, reinterpret_cast<LPARAM>(&window));
      if (WaitForSingleObject(info.hProcess, 4) == WAIT_OBJECT_0) {
        DWORD code;
        GetExitCodeProcess(info.hProcess, &code);
        fprintf(stderr, "Togata exited before opening: 0x%08lx\n", code);
        throw std::runtime_error("startup failure");
      }
      if (timestamp() - zero > 20000) throw std::runtime_error("no visible application window");
    }
    visible = timestamp() - zero;
    SetWindowPos(window.handle, HWND_BOTTOM, 0,0,0,0, SWP_NOSIZE | SWP_NOMOVE | SWP_NOACTIVATE);
  }
};

void save(const fs::path& path, UINT width, UINT height, BYTE* data) {
  auto factory = create_instance<IWICImagingFactory>(CLSID_WICImagingFactory);
  com_ptr<IWICStream> out;
  check_hresult(factory->CreateStream(out.put()));
  check_hresult(out->InitializeFromFilename(path.c_str(), GENERIC_WRITE));
  com_ptr<IWICBitmapEncoder> encoder;
  check_hresult(factory->CreateEncoder(GUID_ContainerFormatPng, nullptr, encoder.put()));
  check_hresult(encoder->Initialize(out.get(), WICBitmapEncoderNoCache));
  com_ptr<IWICBitmapFrameEncode> image;
  check_hresult(encoder->CreateNewFrame(image.put(), nullptr));
  check_hresult(image->Initialize(nullptr));
  check_hresult(image->SetSize(width, height));
  auto format = GUID_WICPixelFormat32bppBGRA;
  check_hresult(image->SetPixelFormat(&format));
  check_hresult(image->WritePixels(height, width*4, height*width*4, data));
  check_hresult(image->Commit());
  check_hresult(encoder->Commit());
}

struct WindowCapture {
  com_ptr<ID3D11Device> device;
  com_ptr<ID3D11DeviceContext> gpu;
  com_ptr<ID3D11Texture2D> staging;
  Direct3D11::IDirect3DDevice direct{nullptr};
  Direct3D11CaptureFramePool pool{nullptr};
  GraphicsCaptureSession session{nullptr};
  SizeInt32 size{};
  double first = 0, presented = 0, previousFrame = 0, longestGap = 0;
  int width = 0, height = 0, frames = 0;
  std::vector<BYTE> image;
  static constexpr auto format = DirectXPixelFormat::B8G8R8A8UIntNormalized;

  WindowCapture() {
    check_hresult(D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr,
        D3D11_CREATE_DEVICE_BGRA_SUPPORT, nullptr, 0, D3D11_SDK_VERSION, device.put(), nullptr, gpu.put()));
    com_ptr<IInspectable> inspectable;
    check_hresult(CreateDirect3D11DeviceFromDXGIDevice(device.as<IDXGIDevice>().get(), inspectable.put()));
    direct = inspectable.as<Direct3D11::IDirect3DDevice>();
  }
  ~WindowCapture() {
    if (session) session.Close();
    if (pool) pool.Close();
  }
  void start(HWND handle) {
    auto factory = get_activation_factory<GraphicsCaptureItem, IGraphicsCaptureItemInterop>();
    GraphicsCaptureItem item{nullptr};
    check_hresult(factory->CreateForWindow(handle, guid_of<GraphicsCaptureItem>(), put_abi(item)));
    size = item.Size();
    pool = Direct3D11CaptureFramePool::CreateFreeThreaded(direct, format, 2, size);
    session = pool.CreateCaptureSession(item);
    session.IsCursorCaptureEnabled(false);
    session.StartCapture();
  }

  bool read(double zero, bool video, bool interactive) {
    auto frame = pool.TryGetNextFrame();
    if (!frame) return false;
    auto dimensions = frame.ContentSize();
    if (dimensions.Width != size.Width || dimensions.Height != size.Height) {
      frame.Close();
      if (dimensions.Width > 0 && dimensions.Height > 0) {
        size = dimensions;
        staging = nullptr;
        pool.Recreate(direct, format, 2, size);
      }
      return false;
    }
    const double when = frame.SystemRelativeTime().count() / 10000.0 - zero;
    if (presented) {
      // WGC supplies the presentation time. Mapping every 10 MiB frame back
      // to the CPU after detection would compete with the player's GPU.
      longestGap = std::max(longestGap, when - previousFrame);
      previousFrame = when;
      if (!interactive) {
        ++frames;
        frame.Close();
        return true;
      }
    }
    auto access = frame.Surface().as<::Windows::Graphics::DirectX::Direct3D11::IDirect3DDxgiInterfaceAccess>();
    com_ptr<ID3D11Texture2D> texture;
    check_hresult(access->GetInterface(__uuidof(ID3D11Texture2D), texture.put_void()));
    D3D11_TEXTURE2D_DESC desc;
    texture->GetDesc(&desc);
    if (desc.Width != static_cast<UINT>(size.Width) || desc.Height != static_cast<UINT>(size.Height)) {
      frame.Close();
      return false;
    }
    if (!staging) {
      desc.BindFlags = desc.MiscFlags = 0;
      desc.Usage = D3D11_USAGE_STAGING;
      desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
      check_hresult(device->CreateTexture2D(&desc, nullptr, staging.put()));
      width = size.Width;
      height = size.Height;
      image.resize(static_cast<size_t>(width) * height * 4);
    }
    gpu->CopyResource(staging.get(), texture.get());
    D3D11_MAPPED_SUBRESOURCE mapped;
    check_hresult(gpu->Map(staging.get(),0,D3D11_MAP_READ,0,&mapped));
    for (int y=0; y<height; ++y) {
      memcpy(image.data()+static_cast<size_t>(y)*width*4, static_cast<BYTE*>(mapped.pData)+y*mapped.RowPitch, width*4);
    }
    gpu->Unmap(staging.get(),0);
    if (!first) first = when;
    ++frames;
    frame.Close();
    if (presented) return true;
    // The video fixture is testsrc2 with saturated bars. Home requires a
    // painted, textured poster row, not a title bar or a loading label.
    int colour=0, changed=0, sampled=0;
    for (int y=video?height/3:height*73/100; y<(video?height*2/3:height*89/100); y+=5) {
      int previous=-1;
      for (int x=width/8; x<width*7/8; x+=5) {
        auto c=image.data()+(static_cast<size_t>(y)*width+x)*4;
        int hi=std::max({c[0],c[1],c[2]}), lo=std::min({c[0],c[1],c[2]});
        if (hi>120 && hi-lo>70) ++colour;
        if (previous>=0 && std::abs(hi-previous)>8) ++changed;
        previous=hi;
        ++sampled;
      }
    }
    if (sampled && (video ? colour>sampled*.36 : changed>sampled*.095)) presented=previousFrame=when;
    return true;
  }
};

void key(const Window& window, UINT value, bool down=true, bool up=true) {
  const auto scan = MapVirtualKey(value, MAPVK_VK_TO_VSC);
  const auto flags = 1 | (scan<<16) | ((value>=VK_LEFT && value<=VK_DOWN)?1<<24:0);
  if(down)window.post(WM_KEYDOWN, value, flags);
  if(up)window.post(WM_KEYUP, value, flags|0xc0000000);
}

void drop(const Window& window, std::wstring paths) {
  std::replace(paths.begin(),paths.end(),L'|',L'\0');
  paths.append(2,L'\0');
  auto memory=GlobalAlloc(GHND,sizeof(DROPFILES)+paths.size()*sizeof(wchar_t));
  if(!memory)throw std::bad_alloc();
  auto files=static_cast<DROPFILES*>(GlobalLock(memory));
  files->pFiles=sizeof(DROPFILES);
  files->fWide=TRUE;
  memcpy(files+1,paths.data(),paths.size()*sizeof(wchar_t));
  GlobalUnlock(memory);
  window.post(WM_DROPFILES,reinterpret_cast<WPARAM>(memory),0);
}
}

int wmain(int argc, wchar_t** argv) {
  if (argc<5) {
    fputs("WindowCheck <install> <isolated profile> <output dir> home|<video> [wait:400] [key:83] [click:x,y] [shot:name]\n",stderr);
    return 2;
  }
  try {
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    init_apartment();
    const fs::path dir=argv[1], profile=argv[2], output=argv[3];
    const std::wstring source=argv[4];
    const bool video=source!=L"home";
    fs::create_directories(output);
    Process app;
    WindowCapture capture;
    app.launch(dir,profile,source,fs::exists(dir/L"flutter_windows.dll"));
    capture.start(app.window.handle);
    const bool interactive=argc>5;
    // A saved profile can start with a single history item instead of posters.
    // Only scripted interactions can use this weaker ready signal.
    auto ready=[&]{ return capture.presented || (interactive && !video && capture.first); };
    auto pump=[&](int duration,bool untilFrame=false){
      const double end=timestamp()+duration;
      do {
        const bool arrived=capture.read(app.zero,video,interactive);
        if (untilFrame && ready()) break;
        if (!arrived) Sleep(4);
        if (WaitForSingleObject(app.info.hProcess,0)==WAIT_OBJECT_0)
          throw std::runtime_error("app exited during capture");
      } while(timestamp()<end);
    };
    pump(20000,true);
    const auto cpuAtPaint=app.cpu();
    pump(interactive?400:4000);
    for (int i=5;i<argc;++i) {
      std::wstring step=argv[i];
      const auto value=step.substr(step.find(L':')+1);
      if(step.starts_with(L"wait:")) pump(std::stoi(value));
      else if(step.starts_with(L"key:")) key(app.window,std::stoi(value));
      else if(step.starts_with(L"down:")) key(app.window,std::stoi(value),true,false);
      else if(step.starts_with(L"up:")) key(app.window,std::stoi(value),false,true);
      else if(step.starts_with(L"text:")) {
        for(wchar_t ch:value) app.window.post(WM_CHAR,ch,1);
      } else if(step.starts_with(L"drop:")) {
        drop(app.window,value);
      }
      else if(step.starts_with(L"shot:")) {
        if(value.empty() || value.find_first_not_of(L"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz-_0123456789")!=std::wstring::npos)
          throw std::runtime_error("invalid shot name");
        if(capture.image.empty()) throw std::runtime_error("no graphic frame");
        save(output/(value+L".png"),capture.width,capture.height,capture.image.data());
      } else if(step.starts_with(L"click:") || step.starts_with(L"right:") || step.starts_with(L"move:") ||
                step.starts_with(L"start:") || step.starts_with(L"drag:") || step.starts_with(L"end:")) {
        const int x=std::stoi(value), y=std::stoi(value.substr(value.find(L',')+1));
        const int dpi=GetDpiForWindow(app.window.handle);
        const LPARAM loc=MAKELPARAM(MulDiv(x,dpi,96),MulDiv(y,dpi,96));
        if(step.starts_with(L"move:") || step.starts_with(L"drag:")){
          app.window.post(WM_MOUSEMOVE,step.starts_with(L"drag:")?MK_LBUTTON:0,loc);
          continue;
        }
        if(step.starts_with(L"start:")){app.window.post(WM_LBUTTONDOWN,MK_LBUTTON,loc);continue;}
        if(step.starts_with(L"end:")){app.window.post(WM_LBUTTONUP,0,loc);continue;}
        const bool left=step.starts_with(L"click:");
        app.window.post(left?WM_LBUTTONDOWN:WM_RBUTTONDOWN,left?MK_LBUTTON:MK_RBUTTON,loc);
        app.window.post(left?WM_LBUTTONUP:WM_RBUTTONUP,0,loc);
      } else throw std::runtime_error("unknown test step");
    }
    PROCESS_MEMORY_COUNTERS_EX memory{sizeof(memory)};
    check_bool(GetProcessMemoryInfo(app.info.hProcess,reinterpret_cast<PROCESS_MEMORY_COUNTERS*>(&memory),sizeof(memory)));
    const auto cpu=app.cpu(), elapsed=timestamp()-app.zero;
    const auto dpi=GetDpiForWindow(app.window.handle);
    const auto gap=capture.presented?std::max(capture.longestGap,elapsed-capture.previousFrame):0;
    const auto code=app.finish();
    const auto closing=timestamp()-app.zero-elapsed;
    printf("{\"visibleMs\":%.3f,\"capturedMs\":%.3f,\"paintMs\":%.3f,\"elapsedMs\":%.3f,"
      "\"cpuMs\":%.3f,\"cpuAtPaintMs\":%.3f,\"closeMs\":%.3f,\"workingMiB\":%.2f,\"privateMiB\":%.2f,"
      "\"width\":%d,\"height\":%d,\"dpi\":%u,\"frames\":%d,\"maxFrameGapMs\":%.3f}\n",
      app.visible,capture.first,capture.presented,elapsed,cpu,cpuAtPaint,closing,
      memory.WorkingSetSize/1048576.,memory.PrivateUsage/1048576.,capture.width,capture.height,dpi,capture.frames,gap);
    if(code)throw std::runtime_error("app did not shut down successfully");
    return ready()?0:4;
  } catch(const hresult_error& e) {
    fwprintf(stderr,L"Windows API 0x%08x: %ls\n",static_cast<unsigned>(e.code().value),e.message().c_str());
  } catch(const std::exception& e) {
    fprintf(stderr,"%s\n",e.what());
  }
  return 1;
}
