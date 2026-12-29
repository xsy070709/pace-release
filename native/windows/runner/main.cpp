#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>
#include <flutter_windows.h>

#include "flutter_window.h"
#include "utils.h"

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  const auto lock = ::CreateMutexW(nullptr, FALSE, L"Local\\PaceNativeCalendar");
  if (lock && ::GetLastError() == ERROR_ALREADY_EXISTS) {
    HWND current = ::FindWindowW(nullptr, L"\u6b65\u8c03 PACE");
    if (current) {
      ::ShowWindow(current, ::IsIconic(current) ? SW_RESTORE : SW_SHOW);
      ::SetForegroundWindow(current);
    }
    ::CloseHandle(lock);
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

  FlutterWindow window(project);
  RECT work{};
  ::SystemParametersInfoW(SPI_GETWORKAREA, 0, &work, 0);
  const auto monitor = ::MonitorFromPoint({0, 0}, MONITOR_DEFAULTTOPRIMARY);
  const double scale = FlutterDesktopGetDpiForMonitor(monitor) / 96.0;
  const int width = static_cast<int>((work.right - work.left) / scale);
  const int height = static_cast<int>((work.bottom - work.top) / scale);
  const int w = width > 1240 ? 1200 : width - 32;
  const int h = height > 840 ? 800 : height - 32;
  Win32Window::Point origin(static_cast<int>(work.left / scale) + (width - w) / 2,
                            static_cast<int>(work.top / scale) + (height - h) / 2);
  Win32Window::Size size(w, h);
  if (!window.Create(L"\u6b65\u8c03 PACE", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0) > 0) {
    if (window.HandleWidgetMessage(msg)) continue;
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  if (lock) ::CloseHandle(lock);
  return EXIT_SUCCESS;
}
