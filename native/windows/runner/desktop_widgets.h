#ifndef RUNNER_DESKTOP_WIDGETS_H_
#define RUNNER_DESKTOP_WIDGETS_H_

#include <windows.h>

#include <flutter/binary_messenger.h>
#include <memory>

class DesktopWidgets {
 public:
  DesktopWidgets(HWND main, flutter::BinaryMessenger* messenger);
  ~DesktopWidgets();
  bool HasWindows() const;
  bool HandleMessage(MSG& message) const;
  void CloseMain();

 private:
  class State;
  std::unique_ptr<State> state_;
};

#endif  // RUNNER_DESKTOP_WIDGETS_H_
