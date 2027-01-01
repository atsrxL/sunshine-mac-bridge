/**
 * @file src/platform/macos/display_bridge.mm
 * @brief Bounded, same-user Unix socket client for the macOS virtual display bridge.
 */
#include "display_bridge.h"

#include <algorithm>
#import <AppKit/AppKit.h>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#define GL_SILENCE_DEPRECATION
#include <poll.h>
#include <pwd.h>
#include <string>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <thread>
#include <unistd.h>
#include <vector>

namespace display_bridge {
  namespace {
    thread_local bool startup_probe {};  ///< Scoped to the pre-listener capability probe.

    using clock = std::chrono::steady_clock;

    /// @brief Shared ownership state, including an unacknowledged restore.
    struct state_t {
      std::mutex lock;  ///< Serializes lease ownership, IPC, and mode updates.
      std::string generation;  ///< Active bridge session token.
      std::string retry_generation;  ///< Pending restore retry token when bridge restore was unacknowledged.
      std::atomic_uint32_t display {};  ///< Prepared CoreGraphics display identifier.
      std::atomic_uint32_t mirror_sink {};  ///< Physical mirror receiver approved by the bridge.
      std::atomic_uint64_t mode_gen {};  ///< Monotonic host-side display mode generation.
      std::atomic_uint64_t cg_seq {};  ///< CoreGraphics display reconfiguration sequence counter.
      uint64_t bridge_gen {};  ///< Last mode generation reported by the Swift bridge service.
      uint64_t next_token {};  ///< Monotonic claim identity independent of mode changes.
      uint64_t primary_token {};  ///< Original claimant, cleared when that client leaves.
      std::atomic_uint64_t resize_token {};  ///< Published only while the primary is alone.
      size_t owners {};  ///< Active local lease count.
      int video_width {}, video_height {};  ///< Negotiated or reconfigured capture size.
      bool awaiting_announce_size {};  ///< The first client omitted its HTTP mode and will supply dimensions over RTSP.
      int display_width {}, display_height {};  ///< Verified virtual display pixel size from bridge replies.
    };

    /// @brief Parsed fields from one bounded JSON IPC reply.
    struct exchange_reply_t {
      std::string error;  ///< Validated bridge error identifier, never arbitrary exception text.
      bool ok {};  ///< True when the bridge accepted and verified the request.
      uint32_t display {};  ///< Verified CoreGraphics display identifier, or 1 on restore.
      uint32_t mirror_sink {};  ///< Verified physical receiver, or zero for an independent output.
      int width {};  ///< Verified virtual display width in pixels when provided.
      int height {};  ///< Verified virtual display height in pixels when provided.
      int fps {};  ///< Verified virtual display refresh rate in Hz when provided.
      bool hi_dpi {};  ///< Whether 2x HiDPI scaling is active when provided.
      uint64_t generation {};  ///< Bridge mode generation counter when provided.
    };

    /// @brief Outlive the global RTSP server's shutdown callbacks.
    state_t &state() {
      static auto *s = new state_t;
      return *s;
    }

    /// @brief Revalidate the whole topology on receiver, source and third-party display changes.
    void on_cg_display_reconfigured(CGDirectDisplayID, CGDisplayChangeSummaryFlags flags, void *) {
      if (flags & kCGDisplayBeginConfigurationFlag) {
        return;
      }
      constexpr CGDisplayChangeSummaryFlags relevant =
        kCGDisplayMovedFlag |
        kCGDisplaySetModeFlag |
        kCGDisplayAddFlag |
        kCGDisplayRemoveFlag |
        kCGDisplayEnabledFlag |
        kCGDisplayDisabledFlag |
        kCGDisplayMirrorFlag |
        kCGDisplayUnMirrorFlag |
        kCGDisplayDesktopShapeChangedFlag;
      if (!(flags & relevant)) {
        return;
      }
      auto &s = state();
      const auto current = s.display.load(std::memory_order_acquire);
      if (current != 0) {
        s.cg_seq.fetch_add(1, std::memory_order_acq_rel);
      }
    }

    /// @brief Register the CoreGraphics reconfiguration callback once per process.
    void ensure_cg_callback_registered() {
      static std::once_flag once;
      std::call_once(once, [] {
        CGDisplayRegisterReconfigurationCallback(on_cg_display_reconfigured, nullptr);
      });
    }

    /// @brief Check type, exact permissions and owner without following symlinks.
    bool private_node(const std::string &path, mode_t mode) {
      struct stat st {};
      return lstat(path.c_str(), &st) == 0 && st.st_uid == geteuid() && st.st_mode == mode;
    }

    /// @brief Wait for an I/O opportunity within the original deadline.
    bool ready(int fd, short events, clock::time_point until) {
      pollfd p {fd, events, 0};
      while (clock::now() < until) {
        const auto ms = std::chrono::ceil<std::chrono::milliseconds>(until - clock::now()).count();
        const auto rc = poll(&p, 1, static_cast<int>(std::max<int64_t>(0, ms)));
        if (rc >= 0) {
          return rc > 0 && (p.revents & events) && clock::now() < until;
        }
        if (errno != EINTR) {
          break;
        }
      }
      return false;
    }

    /// @brief Close the socket on every exit, including protocol rejection.
    struct socket_t {
      int fd = socket(AF_UNIX, SOCK_STREAM, 0);

      ~socket_t() {
        if (fd >= 0) {
          close(fd);
        }
      }
    };

    /// @brief Resolve the socket directory from the account database, independently of HOME.
    const std::string &socket_directory() {
      static const auto *directory = new std::string([]() -> std::string {
        std::vector<char> buffer(4096);
        passwd entry {};
        passwd *result = nullptr;
        for (;;) {
          const int err = getpwuid_r(geteuid(), &entry, buffer.data(), buffer.size(), &result);
          if (err != ERANGE) {
            return !err && result && entry.pw_dir && *entry.pw_dir ?
                     std::string(entry.pw_dir) + "/.sunshine-display-bridge" :
                     std::string {};
          }
          if (buffer.size() >= 1024 * 1024) {
            return {};
          }
          buffer.resize(2 * buffer.size());
        }
      }());
      return *directory;
    }

    /// @brief Exchange a single bounded JSON line, returning an empty failure reply on any error.
    exchange_reply_t exchange(NSString *op, NSDictionary *fields = nil) {
      @autoreleasepool {
        // A sync can queue behind a complete mirror detach, resize and reattach.
        // Restore waits for up to three WindowServer transitions, each bounded at two seconds.
        const auto budget = [op isEqual:@"prepare"]     ? 11500 :
                            [op isEqual:@"restore"]     ? 7500 :
                            [op isEqual:@"reconfigure"] ? 5500 :
                            [op isEqual:@"sync"]        ? 5500 :
                                                          1500;
        const auto until = clock::now() + std::chrono::milliseconds(budget);
        const auto &dir = socket_directory();
        const auto path = dir + "/control.sock";
        sockaddr_un address {};
        if (dir.empty() || path.size() >= sizeof(address.sun_path) || !private_node(dir, S_IFDIR | 0700) || !private_node(path, S_IFSOCK | 0600)) {
          return {};
        }
        address.sun_family = AF_UNIX;
        address.sun_len = sizeof(address);
        std::memcpy(address.sun_path, path.c_str(), path.size() + 1);

        socket_t sock;
        const int fd = sock.fd;
        const int one = 1;
        if (fd < 0 || fcntl(fd, F_SETFD, FD_CLOEXEC) < 0 || fcntl(fd, F_SETFL, O_NONBLOCK) < 0 || setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one)) < 0) {
          return {};
        }
        if (connect(fd, reinterpret_cast<const sockaddr *>(&address), sizeof(address)) < 0) {
          if (errno != EINPROGRESS || !ready(fd, POLLOUT, until)) {
            return {};
          }
          int error {};
          socklen_t length = sizeof(error);
          if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) < 0 || error) {
            return {};
          }
        }
        uid_t uid;
        gid_t gid;
        if (getpeereid(fd, &uid, &gid) != 0 || uid != geteuid()) {
          return {};
        }
#if defined(SUNSHINE_MACOS_BRIDGE)
        // Never acquire a screen from a separate bridge left by an older build.
        pid_t peer {};
        socklen_t length = sizeof(peer);
        if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer, &length) != 0 || peer != getpid()) {
          return {};
        }
#endif

        NSString *request_id = NSUUID.UUID.UUIDString;
        NSMutableDictionary *request = [@{@"v": @1,
                                          @"id": request_id,
                                          @"op": op,
                                          @"session": [NSString stringWithUTF8String:state().generation.c_str()]} mutableCopy];
        if (fields) {
          [request addEntriesFromDictionary:fields];
        }
        NSData *json = [NSJSONSerialization dataWithJSONObject:request options:0 error:nil];
        [request release];
        if (!json || json.length >= 4096) {
          return {};
        }
        std::string line(static_cast<const char *>(json.bytes), json.length);
        line.push_back('\n');
        size_t sent = 0;
        while (sent < line.size() && ready(fd, POLLOUT, until)) {
          auto n = send(fd, line.data() + sent, line.size() - sent, 0);
          if (n > 0) {
            sent += n;
          } else if (n == 0 || (errno != EINTR && errno != EAGAIN)) {
            return {};
          }
        }
        char buf[4096];
        size_t used = 0;
        while (sent == line.size() && used < sizeof(buf) && ready(fd, POLLIN, until)) {
          const auto n = recv(fd, buf + used, sizeof(buf) - used, 0);
          if (n < 0 && (errno == EINTR || errno == EAGAIN)) {
            continue;
          }
          if (n <= 0) {
            return {};
          }
          const bool complete = memchr(buf + used, '\n', n) != nullptr;
          used += n;
          if (!complete) {
            continue;
          }
          if (memchr(buf, '\n', used) != buf + used - 1) {
            return {};
          }
          NSData *data = [NSData dataWithBytes:buf length:used - 1];
          id reply = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
          if (![reply isKindOfClass:NSDictionary.class] || ![reply[@"id"] isEqual:request_id]) {
            return {};
          }
          auto integer_u64 = [](id value, uint64_t &out) -> bool {
            if (![value isKindOfClass:NSNumber.class] || CFGetTypeID((CFTypeRef) value) != CFNumberGetTypeID() || CFNumberIsFloatType((CFNumberRef) value)) {
              return false;
            }
            if ([value longLongValue] < 0) {
              return false;
            }
            out = [value unsignedLongLongValue];
            return true;
          };
          auto integer_u32 = [&integer_u64](id value) -> uint32_t {
            uint64_t u {};
            return integer_u64(value, u) && u <= UINT32_MAX ? static_cast<uint32_t>(u) : 0;
          };
          if (integer_u32(reply[@"v"]) != 1 || clock::now() >= until) {
            return {};
          }
          exchange_reply_t parsed {};
          if (reply[@"ok"] != (id) kCFBooleanTrue) {
            NSString *reason = reply[@"error"];
            if (reply[@"ok"] == (id) kCFBooleanFalse && [reason isKindOfClass:NSString.class] && reason.length <= 256) {
              NSString *code = [reason componentsSeparatedByString:@":"].firstObject;
              if (code.length && code.length <= 64 && [code rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz_0123456789"].invertedSet].location == NSNotFound) {
                parsed.error = code.UTF8String;
              }
            }
            return parsed;
          }
          parsed.ok = true;
          if ([op isEqual:@"restore"]) {
            parsed.display = 1;
            return parsed;
          }
          parsed.display = integer_u32(reply[@"display"]);
          if (!parsed.display) {
            return {};
          }
          if (reply[@"mirrorSink"]) {
            parsed.mirror_sink = integer_u32(reply[@"mirrorSink"]);
            if (!parsed.mirror_sink || parsed.mirror_sink == parsed.display) {
              return {};
            }
          }
          const auto width = integer_u32(reply[@"width"]);
          const auto height = integer_u32(reply[@"height"]);
          const auto fps = integer_u32(reply[@"fps"]);
          if (width <= static_cast<uint32_t>(INT_MAX)) {
            parsed.width = static_cast<int>(width);
          }
          if (height <= static_cast<uint32_t>(INT_MAX)) {
            parsed.height = static_cast<int>(height);
          }
          if (fps <= static_cast<uint32_t>(INT_MAX)) {
            parsed.fps = static_cast<int>(fps);
          }
          parsed.hi_dpi = reply[@"hiDPI"] == (id) kCFBooleanTrue;
          if (reply[@"generation"]) {
            uint64_t gen {};
            if (!integer_u64(reply[@"generation"], gen)) {
              return {};
            }
            parsed.generation = gen;
          }
          return parsed;
        }
        return {};
      }
    }

    /// @brief Retain the generation ID until restore has been acknowledged.
    void restore() {
      auto &s = state();
      s.display.store(0, std::memory_order_release);
      s.mirror_sink.store(0, std::memory_order_release);
      s.video_width = s.video_height = 0;
      s.display_width = s.display_height = 0;
      s.bridge_gen = 0;
      if (exchange(@"restore").ok) {
        s.generation.clear();
      } else if (s.retry_generation != s.generation) {
        NSLog(@"Sunshine display bridge restore unacknowledged");
        s.retry_generation = s.generation;
        try {
          std::thread([generation = s.generation] {
            auto &pending = state();
            for (int delay = 1;; delay = std::min(30, 2 * delay)) {
              std::this_thread::sleep_for(std::chrono::seconds(delay));
              std::lock_guard lock(pending.lock);
              if (pending.owners || pending.generation != generation) {
                return;
              }
              if (exchange(@"restore").ok) {
                pending.generation.clear();
                pending.retry_generation.clear();
                return;
              }
            }
          }).detach();
        } catch (const std::system_error &) {
          s.retry_generation.clear();  // The next acquire also retries before preparing.
          NSLog(@"Sunshine display bridge restore retry could not start");
        }
      }
    }
  }  // namespace

  int probe_at_startup(int (*probe)()) {
    if (enabled()) {
      socket_directory();  // Resolve once, outside the IPC deadline.
    }

    struct reset_t {
      ~reset_t() {
        startup_probe = false;
      }
    } reset;

    startup_probe = true;
    return probe();
  }

  bool startup_probe_active() {
    return startup_probe;
  }

  void run_event_loop(const std::function<bool()> &shutdown) {
    @autoreleasepool {
      // Without a main run loop a hot-plugged ID can be online while
      // CGDisplayCopyDisplayMode still returns null in this process.
      if (shutdown()) {
        return;
      }
      [NSApplication sharedApplication];
#if !defined(SUNSHINE_MACOS_BRIDGE)
      [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
#endif
      NSTimer *timer = [NSTimer timerWithTimeInterval:0.25
                                              repeats:YES
                                                block:^(NSTimer *) {
                                                  if (shutdown()) {
                                                    [NSApp stop:nil];
                                                    [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                                                                        location:NSZeroPoint
                                                                                   modifierFlags:0
                                                                                       timestamp:0
                                                                                    windowNumber:0
                                                                                         context:nil
                                                                                         subtype:0
                                                                                           data1:0
                                                                                           data2:0]
                                                             atStart:YES];
                                                  }
                                                }];
      [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
      [NSApp run];
      [timer invalidate];
    }
  }

  bool enabled() {
    static const bool on = [] {
      const char *value = std::getenv("SUNSHINE_DISPLAY_BRIDGE");
#if defined(SUNSHINE_MACOS_BRIDGE)
      // Only an explicit opt-out may fall back to ordinary physical capture.
      return !value || std::strcmp(value, "0") != 0;
#else
      return value && std::strcmp(value, "1") == 0;
#endif
    }();
    return on;
  }

  std::unique_lock<std::mutex> admission_lock() {
    static auto *mutex = new std::mutex;
    std::unique_lock lock(*mutex, std::defer_lock);
    if (enabled()) {
      lock.lock();
    }
    return lock;
  }

  std::unique_ptr<lease> lease::acquire(int width, int height, int fps, bool hdr, std::string_view client, std::string *failure) {
    @autoreleasepool {
      if (failure) {
        failure->clear();
      }
      ensure_cg_callback_registered();
      auto &s = state();
      std::lock_guard lock(s.lock);
      if (!(width == 0 && height == 0 && fps == 0) && (width <= 0 || height <= 0 || fps <= 0)) {
        return {};
      }
      const bool prepare = s.owners == 0;
      if (prepare) {
        if (!s.generation.empty()) {
          restore();
          if (!s.generation.empty()) {
            if (failure) {
              *failure = "restore_pending";
            }
            return {};
          }
        }
        s.generation = NSUUID.UUID.UUIDString.UTF8String;
      }
      NSString *name = nil;
      if (!client.empty() && client.size() <= 128) {
        name = [[[NSString alloc] initWithBytes:client.data() length:client.size() encoding:NSUTF8StringEncoding] autorelease];
        if (name && [name rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) {
          name = nil;
        }
      }
      const auto reply = exchange(@"prepare", @{@"width": @(width),
                                                @"height": @(height),
                                                @"fps": @(fps),
                                                @"hdr": @(static_cast<BOOL>(hdr)),
                                                @"client": name ?: @"",
                                                @"rememberMode": @(static_cast<BOOL>(client.empty() || name != nil))});
      const auto display = reply.ok ? reply.display : 0;
      if (!display || (!prepare && display != s.display.load(std::memory_order_acquire))) {
        if (failure) {
          *failure = reply.error;
        }
        if (prepare) {
          restore();
        }
        return {};
      }
      s.mirror_sink.store(reply.mirror_sink, std::memory_order_release);
      s.display.store(display, std::memory_order_release);
      if (prepare) {
        s.bridge_gen = reply.generation;
        if (reply.width > 0 && reply.height > 0) {
          s.display_width = reply.width;
          s.display_height = reply.height;
        }
        s.mode_gen.fetch_add(1, std::memory_order_acq_rel);
        s.awaiting_announce_size = width == 0 && height == 0;
        s.primary_token = ++s.next_token;
      }
      auto claim = std::unique_ptr<lease>(new lease(prepare ? s.primary_token : 0));
      ++s.owners;
      s.resize_token.store(prepare ? s.primary_token : 0, std::memory_order_release);
      return claim;
    }
  }

  lease::~lease() {
    auto &s = state();
    std::lock_guard lock(s.lock);
    if (prepared) {
      s.primary_token = 0;
    }
    --s.owners;
    s.resize_token.store(s.owners == 1 ? s.primary_token : 0, std::memory_order_release);
    if (s.owners == 0) {
      restore();
    }
  }

  bool lease::confirm(int width, int height, int fps, bool hdr) const {
    auto &s = state();
    std::unique_lock lock(s.lock);
    // One NV12 buffer is shared by all encoders. The zero-copy path has no scaler.
    const auto current_display = s.display.load(std::memory_order_acquire);
    if (hdr || !valid_stream_fps(fps) || width <= 0 || height <= 0 || (!prepared && (width != s.video_width || height != s.video_height)) || !current_display) {
      return false;
    }
    const auto reply = exchange(@"confirm", @{@"fps": @(fps)});
    if (!reply.ok || reply.display != current_display) {
      return false;
    }
    if (reply.generation > 0 && reply.generation != s.bridge_gen) {
      // A join must not consume a mode change that the capture thread has yet to see.
      return false;
    }
    // An explicitly fixed display mode may differ from the client's original ANNOUNCE.
    // Feed the same verified pixels to ScreenCaptureKit, the encoder and input.
    s.video_width = s.display_width > 0 ? s.display_width : width;
    s.video_height = s.display_height > 0 ? s.display_height : height;
    if (prepared && s.awaiting_announce_size) {
      // Older clients can omit HTTP mode. Apply ANNOUNCE through the same
      // verified policy as a live request before any capture worker starts.
      s.awaiting_announce_size = false;
      lock.unlock();
      return reconfigure(resize_token, width, height);
    }
    return true;
  }

  uint32_t target() {
    return state().display.load(std::memory_order_acquire);
  }

  uint32_t mirror_sink() {
    return state().mirror_sink.load(std::memory_order_acquire);
  }

  bool owns_generation(std::string_view generation) {
    auto &s = state();
    std::lock_guard lock(s.lock);
    return s.owners && !generation.empty() && s.generation == generation;
  }

  bool reconfigure(uint64_t token, int width, int height) {
    @autoreleasepool {
      if (width <= 0 || height <= 0) {
        return false;
      }
      auto &s = state();
      std::lock_guard lock(s.lock);
      const auto current_display = s.display.load(std::memory_order_acquire);
      if (!can_resize(token) || s.generation.empty() || !current_display) {
        return false;
      }
      // Forward even same-size requests so switching back to follow mode
      // uses the latest client dimensions while a fixed size is active.
      const auto reply = exchange(@"reconfigure", @{@"width": @(width),
                                                    @"height": @(height)});
      if (!reply.ok || !reply.display) {
        return false;
      }
      if (reply.generation > 0 && reply.generation == s.bridge_gen && reply.display == current_display && reply.width == s.video_width && reply.height == s.video_height && reply.mirror_sink == s.mirror_sink.load(std::memory_order_acquire)) {
        return true;
      }
      s.mirror_sink.store(reply.mirror_sink, std::memory_order_release);
      s.display.store(reply.display, std::memory_order_release);
      s.video_width = reply.width > 0 ? reply.width : width;
      s.video_height = reply.height > 0 ? reply.height : height;
      s.display_width = s.video_width;
      s.display_height = s.video_height;
      if (reply.generation > 0) {
        s.bridge_gen = reply.generation;
      }
      s.mode_gen.fetch_add(1, std::memory_order_acq_rel);
      return true;
    }
  }

  sync_status_e sync_mode(uint64_t expected_generation) {
    @autoreleasepool {
      auto &s = state();
      std::lock_guard lock(s.lock);
      const auto current_display = s.display.load(std::memory_order_acquire);
      if (!s.owners || s.generation.empty() || !current_display) {
        return sync_status_e::invalid;
      }
      if (s.mode_gen.load(std::memory_order_acquire) != expected_generation) {
        return sync_status_e::reinit;
      }
      const auto reply = exchange(@"sync");
      if (!reply.ok || !reply.display) {
        return sync_status_e::invalid;
      }
      const bool display_changed = reply.display != current_display;
      const bool bridge_gen_changed = reply.generation > 0 && reply.generation != s.bridge_gen;
      const bool size_changed_without_gen =
        reply.generation == 0 && reply.width > 0 && reply.height > 0 &&
        (reply.width != s.video_width || reply.height != s.video_height);
      if (display_changed || bridge_gen_changed || size_changed_without_gen) {
        s.mirror_sink.store(reply.mirror_sink, std::memory_order_release);
        s.display.store(reply.display, std::memory_order_release);
        if (reply.generation > 0) {
          s.bridge_gen = reply.generation;
        }
        if (reply.width > 0 && reply.height > 0) {
          s.video_width = reply.width;
          s.video_height = reply.height;
          s.display_width = reply.width;
          s.display_height = reply.height;
        }
        s.mode_gen.fetch_add(1, std::memory_order_acq_rel);
        return sync_status_e::reinit;
      }
      return sync_status_e::unchanged;
    }
  }

  void wait_for_reconfigure() {
    auto &s = state();
    std::lock_guard lock(s.lock);
  }

  uint64_t mode_generation() {
    return state().mode_gen.load(std::memory_order_acquire);
  }

  uint64_t cg_reconfig_seq() {
    return state().cg_seq.load(std::memory_order_acquire);
  }

  std::pair<int, int> video_size() {
    auto &s = state();
    std::lock_guard lock(s.lock);
    return {s.video_width, s.video_height};
  }

  bool can_resize(uint64_t token) {
    return token != 0 && state().resize_token.load(std::memory_order_acquire) == token;
  }
}  // namespace display_bridge
