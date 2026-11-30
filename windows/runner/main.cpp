#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <flutter_windows.h>
#include <windows.h>

#include <algorithm>

#include "flutter_window.h"
#include "utils.h"

namespace {

// ClixSell: the window title (also what the taskbar shows).
constexpr const wchar_t kWindowTitle[] = L"ClixSell POS";

// ClixSell: one POS window per Windows user session. A second click on the icon brings the open window
// to the front instead of starting a second copy (two copies of the same cashier would share one cart).
constexpr const wchar_t kSingleInstanceMutex[] = L"Local\\ClixSellPOS.SingleInstance";

// Preferred first size in logical pixels; reduced to fit small screens, never below the minimum.
constexpr int kPreferredWidth = 1366;
constexpr int kPreferredHeight = 800;

bool ActivateRunningInstance() {
  HWND existing = ::FindWindow(L"FLUTTER_RUNNER_WIN32_WINDOW", kWindowTitle);
  if (existing == nullptr) {
    return false;
  }
  if (::IsIconic(existing)) {
    ::ShowWindow(existing, SW_RESTORE);
  }
  ::SetForegroundWindow(existing);
  return true;
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  HANDLE single_instance = ::CreateMutex(nullptr, TRUE, kSingleInstanceMutex);
  if (single_instance != nullptr && ::GetLastError() == ERROR_ALREADY_EXISTS) {
    ActivateRunningInstance();
    ::CloseHandle(single_instance);
    return EXIT_SUCCESS;
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  // Centre the window on the primary monitor's work area (logical pixels: Create() scales them by DPI).
  RECT work_area{0, 0, 1920, 1040};
  ::SystemParametersInfo(SPI_GETWORKAREA, 0, &work_area, 0);
  HMONITOR primary = ::MonitorFromPoint(POINT{0, 0}, MONITOR_DEFAULTTOPRIMARY);
  const double scale = FlutterDesktopGetDpiForMonitor(primary) / 96.0;
  const int work_width = static_cast<int>((work_area.right - work_area.left) / scale);
  const int work_height = static_cast<int>((work_area.bottom - work_area.top) / scale);
  const int width = std::max(Win32Window::kMinimumWidth, std::min(kPreferredWidth, work_width));
  const int height = std::max(Win32Window::kMinimumHeight, std::min(kPreferredHeight, work_height));
  const int left = static_cast<int>(work_area.left / scale) + std::max(0, (work_width - width) / 2);
  const int top = static_cast<int>(work_area.top / scale) + std::max(0, (work_height - height) / 2);

  FlutterWindow window(project);
  Win32Window::Point origin(left, top);
  Win32Window::Size size(width, height);
  if (!window.Create(kWindowTitle, origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  if (single_instance != nullptr) {
    ::ReleaseMutex(single_instance);
    ::CloseHandle(single_instance);
  }
  return EXIT_SUCCESS;
}
