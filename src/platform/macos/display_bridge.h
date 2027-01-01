/**
 * @file src/platform/macos/display_bridge.h
 * @brief Session ownership of the macOS display bridge.
 */
#pragma once

#include <charconv>
#include <chrono>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <string_view>
#include <utility>

#if defined(SUNSHINE_MACOS_BRIDGE)
extern "C" {
  /// @brief Handle a standalone control request, returning -1 to continue host startup.
  /// @return Exit status for a control command, or -1 to run the host.
  int32_t sdb_control();
  /// @brief Start the linked Swift display service and status item on the main thread.
  /// @param web_port Local HTTPS management port.
  /// @param video_ready Nonzero if the initial encoder probe succeeded.
  /// @param takeover Queue RTSP cleanup for the supplied bridge generation.
  /// @return Zero when both service and menu are running.
  int32_t sdb_start(int32_t web_port, int32_t video_ready, void (*takeover)(const char *));
  /// @brief Restore the display before exiting the host process.
  void sdb_stop();
}
#endif

namespace display_bridge {
  /**
   * @brief Validate whole stream FPS before timing calculations. This is independent of the virtual panel.
   * @param fps Integer RTSP maxFPS.
   * @return True for nonzero encoder budgets and frame intervals of at least one millisecond.
   */
  inline bool valid_stream_fps(int fps) {
    return fps >= 2 && fps <= 1000;
  }

  /**
   * @brief Parse a complete RTSP decimal field without accepting prefixes or integer overflow.
   * @param raw RTSP field value.
   * @return Positive integer or zero for invalid input.
   */
  inline int parse_rate(std::string_view raw) {
    if (raw.empty()) {
      return 0;
    }
    int value {};
    const auto end = raw.data() + raw.size();
    const auto result = std::from_chars(raw.data(), end, value);
    return result.ec == std::errc {} && result.ptr == end && value > 0 ? value : 0;
  }

  /**
   * @brief Schedule one encoder independently of the shared ScreenCaptureKit display.
   * @param previous Previous scheduled time, or the epoch for the first frame.
   * @param now Actual time of the frame being submitted.
   * @param interval Requested frame interval including fractional refresh timing.
   * @return Next slot, compensating for minor wakeup jitter without bursting after idle periods.
   */
  inline std::chrono::steady_clock::time_point next_frame_slot(
    std::chrono::steady_clock::time_point previous,
    std::chrono::steady_clock::time_point now,
    std::chrono::nanoseconds interval
  ) {
    return (now < previous || now - previous > interval / 2 ? now : previous) + interval;
  }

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

    const uint64_t resize_token;  ///< Stable first-owner identity, zero for joining clients.
    const bool prepared;  ///< This claim created a new generation and needs an encoder probe.

    /**
     * @brief Admit an encoder only when it can use this generation's shared capture.
     * @param width Negotiated video width in pixels.
     * @param height Negotiated video height in pixels.
     * @param fps Negotiated frames per second.
     * @param hdr Whether the stream requests ten-bit video.
     * @return True if the bridge still owns the display and the selected mode is verified.
     */
    bool confirm(int width, int height, int fps, bool hdr) const;

    /// @brief Prepare a new generation or reserve the one already in use.
    /// @param width Requested display width in pixels.
    /// @param height Requested display height in pixels.
    /// @param fps Client frame rate or millihertz value.
    /// @param hdr Whether HDR was requested.
    /// @param client Verified pairing name used for display overrides.
    /// @param failure Optional bounded diagnostic code for the authenticated launch response.
    /// @return A claim on the display, or null if preparation failed.
    static std::unique_ptr<lease> acquire(int width, int height, int fps, bool hdr, std::string_view client, std::string *failure = nullptr);

  private:
    explicit lease(uint64_t token):
        resize_token(token),
        prepared(token != 0) {}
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

  /// @brief Result of reconciling local bridge state with live macOS display changes.
  enum class sync_status_e {
    invalid,  ///< Display ownership or layout verification failed.
    unchanged,  ///< Display remains valid at the same mode generation.
    reinit,  ///< Display remains valid and moved to a newer verified mode.
  };

  /// @brief Get the exact display ID for probing and capture, or zero when unprepared.
  /// @return The prepared display identifier or zero.
  uint32_t target();

  /**
   * @brief Return the physical receiver approved for this virtual source.
   * @return The mirrored panel ID, or zero for a standalone virtual display.
   */
  uint32_t mirror_sink();

  /// @brief Check a deferred RTSP stop against the exact live bridge generation.
  /// @param generation Generation supplied by the integrated Swift service.
  /// @return Whether this generation still owns the current display.
  bool owns_generation(std::string_view generation);

  /// @brief Dynamically reconfigure the active virtual display when a single client owns the lease.
  /// @param token Resize authority copied from the requesting session.
  /// @param width Requested pixel width.
  /// @param height Requested pixel height.
  /// @return True when the request was verified, including a fixed mode that stays unchanged.
  bool reconfigure(uint64_t token, int width, int height);

  /// @brief Reconcile local bridge state with bridge-initiated or external virtual display mode changes.
  /// @param expected_generation Capture loop's last observed mode generation.
  /// @return Whether the capture loop should reinitialize, continue, or fail closed.
  sync_status_e sync_mode(uint64_t expected_generation);

  /// @brief Wait for any in-flight bridge display reconfiguration to finish.
  void wait_for_reconfigure();

  /// @brief Return the monotonic mode revision for the prepared display.
  /// @return Mode generation counter incremented on each verified prepare or resize.
  uint64_t mode_generation();

  /// @brief Return the CoreGraphics reconfiguration sequence number observed for the active display.
  /// @return Monotonic counter incremented when WindowServer notifies a display change.
  uint64_t cg_reconfig_seq();

  /// @brief Return the active negotiated or dynamically reconfigured video dimensions.
  /// @return Active pixel width and height, or `{0, 0}` when unprepared.
  std::pair<int, int> video_size();

  /// @brief Check resize eligibility without blocking the ENet thread on display IPC.
  /// @param token Immutable claim identity copied before the stream starts.
  /// @return True if the original client remains the only owner.
  bool can_resize(uint64_t token);
}  // namespace display_bridge
