/**
 * @file src/platform/macos/display_bridge.h
 * @brief Session ownership of the macOS display bridge.
 */
#pragma once

#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <string_view>

#if defined(SUNSHINE_MACOS_BRIDGE)
extern "C" {
  /// @brief Handle a standalone control request, returning -1 to continue host startup.
  int32_t sdb_control();
  /// @brief Start the linked Swift display service and status item on the main thread.
  int32_t sdb_start(int32_t web_port, int32_t video_ready);
  /// @brief Restore the display before exiting the host process.
  void sdb_stop();
}
#endif

namespace display_bridge {
  /// @brief Process WindowServer notifications in trayless macOS builds.
  void run_event_loop(const std::function<bool()> &shutdown);

  /// @brief One pending or streaming client's claim on the current display.
  class lease {
  public:
    lease(const lease &) = delete;
    lease &operator=(const lease &) = delete;
    /// @brief Restore the display when the last claim ends.
    ~lease();

    const bool prepared;  ///< This claim created a new generation and needs an encoder probe.

    /// @brief Confirm this generation and its display before starting workers.
    bool confirm() const;

    /// @brief Prepare a new generation or reserve the one already in use.
    static std::unique_ptr<lease> acquire(int width, int height, int fps, bool hdr, std::string_view client);

  private:
    explicit lease(bool prepared):
        prepared(prepared) {}
  };

  /// @brief Run the upstream capability probe before network listeners start.
  int probe_at_startup(int (*probe)());

  /// @brief True only on the main thread inside the initial capability probe.
  bool startup_probe_active();

  /// @brief Read the process startup opt-in.
  bool enabled();

  /// @brief Serialize HTTP setup, RTSP admission and explicit cancellation in bridge mode.
  std::unique_lock<std::mutex> admission_lock();

  /// @brief Get the exact display ID for probing and capture, or zero when unprepared.
  uint32_t target();
}  // namespace display_bridge
