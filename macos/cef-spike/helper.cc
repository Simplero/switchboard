// Switchboard Helper: CEF's GPU, renderer, plugin, utility and alerts processes run this.
#include <mach/mach.h>

#include "include/cef_app.h"
#include "include/wrapper/cef_library_loader.h"

int main(int argc, char* argv[]) {
  // A child inherits its parent's Mach exception ports. Switchboard's crash reporter (breakpad in
  // libghostty) holds them, so a crash in a renderer went to it as if Switchboard had crashed, and
  // it ended Switchboard (exit 1). The helpers report their crashes to macOS instead.
  task_set_exception_ports(mach_task_self(), EXC_MASK_ALL, MACH_PORT_NULL, EXCEPTION_DEFAULT, THREAD_STATE_NONE);

  CefScopedLibraryLoader library_loader;
  if (!library_loader.LoadInHelper()) return 1;
  CefMainArgs main_args(argc, argv);
  return CefExecuteProcess(main_args, nullptr, nullptr);
}
