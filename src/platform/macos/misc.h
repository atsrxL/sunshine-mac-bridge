/**
 * @file src/platform/macos/misc.h
 * @brief Miscellaneous declarations for macOS platform.
 */
#pragma once

// standard includes
#include <string_view>
#include <vector>

// platform includes
#include <CoreGraphics/CoreGraphics.h>
#include <sys/types.h>

namespace platf {
  /**
   * @brief Check whether macOS has granted screen-capture permission.
   *
   * @return True when Sunshine can capture the screen.
   */
  bool is_screen_capture_allowed();

  /**
   * @brief Launch a replacement in its own process group, inheriting only open standard streams.
   *
   * @param child Receives the replacement PID on success.
   * @param executable Path to the new program.
   * @param argv Null-terminated argument vector for the replacement.
   * @return Zero on success or a POSIX error number.
   */
  int spawn_restart(pid_t &child, const char *executable, char *const argv[]);

  /**
   * @brief Decide whether a freshly replaced menu app should exit immediately.
   *
   * @param executable Path to the running executable.
   * @param parent Parent PID of the retiring app.
   * @param terminal Whether the caller has terminal I/O to supervise.
   * @return True if the old app can exit without waiting for the replacement.
   */
  bool detach_menu_restart(std::string_view executable, pid_t parent, bool terminal);
}  // namespace platf

namespace dyn {
  typedef void (*apiproc)();

  /**
   * @brief Load persisted state from its backing store.
   *
   * @param handle Native library or object handle used by the operation.
   * @param funcs Function table populated from the loaded library.
   * @param strict Whether missing functions should be treated as an error.
   * @return 0 when all required symbols are loaded; nonzero when loading fails.
   */
  int load(void *handle, const std::vector<std::tuple<apiproc *, const char *>> &funcs, bool strict = true);
  /**
   * @brief Return the native handle owned by the wrapper.
   *
   * @param libs List of libraries to probe for the requested symbol.
   * @return Native dynamic-library handle, or nullptr when no library can be opened.
   */
  void *handle(const std::vector<const char *> &libs);

}  // namespace dyn
