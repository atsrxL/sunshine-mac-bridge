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
  /// @return Exit status for a control command, or -1 to run the host.
  int32_t sdb_control();
  /// @brief Start the linked Swift display service and status item on the main thread.
  /// @param web_port Local HTTPS management port.
  /// @param video_ready Nonzero if the initial encoder probe succeeded.
  /// @return Zero when both service and menu are running.
  int32_t sdb_start(int32_t web_port, int32_t video_ready);
  /// @brief Restore the display before exiting the host process.
  void sdb_stop();
}
#endif

namespace display_bridge {
  /// @brief Process WindowServer notifications in trayless macOS builds.
  /// @param shutdown Return true to finish processing AppKit events.
  void run_event_loop(const std::function<bool()> &shutdown);

  /// @brief One pending or streaming client's claim on the current display.
  class lease {
  public:
    lease(const lease &) = delete;
    lease &operator=(const lease &) = delete;
    /// @brief Restore the display when the last claim ends.
    ~lease();

    const bool prepared;  ///< This claim created a new generation and needs an encoder probe.

    /**
     * @brief Admit an encoder only when it can use this generation's shared capture.
     * @param width Negotiated video width in pixels.
     * @param height Negotiated video height in pixels.
     * @param fps Negotiated frames per second.
     * @param hdr Whether the stream requests ten-bit video.
     * @return True if the bridge still owns the display and the stream matches.
     */
    bool confirm(int width, int height, int fps, bool hdr) const;

    /// @brief Prepare a new generation or reserve the one already in use.
    /// @param width Requested display width in pixels.
    /// @param height Requested display height in pixels.
    /// @param fps Client frame rate or millihertz value.
    /// @param hdr Whether HDR was requested.
    /// @param client Verified pairing name used for display overrides.
    /// @return A claim on the display, or null if preparation failed.
    static std::unique_ptr<lease> acquire(int width, int height, int fps, bool hdr, std::string_view client);

  private:
    explicit lease(bool prepared):
        prepared(prepared) {}
  };

  /// @brief Run the upstream capability probe before network listeners start.
  /// @param probe Upstream capability probe.
  /// @return The probe's status code.
  int probe_at_startup(int (*probe)());

  /// @brief True only on the main thread inside the initial capability probe.
  /// @return Whether this thread is executing the startup probe.
  bool startup_probe_active();

  /// @brief Read the process startup opt-in.
  /// @return Whether the host owns display setup for streaming.
  bool enabled();

  /// @brief Serialize HTTP setup, RTSP admission and explicit cancellation in bridge mode.
  /// @return A held lock in bridge mode, an unlocked guard otherwise.
  std::unique_lock<std::mutex> admission_lock();

  /// @brief Get the exact display ID for probing and capture, or zero when unprepared.
  /// @return The prepared display identifier or zero.
  uint32_t target();
}  // namespace display_bridge
