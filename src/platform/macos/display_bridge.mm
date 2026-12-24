/**
 * @file src/platform/macos/display_bridge.mm
 * @brief Bounded, same-user Unix socket client for the macOS virtual display bridge.
 */
#include "display_bridge.h"

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#import <AppKit/AppKit.h>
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
      std::mutex lock;
      std::string generation;
      std::string retry_generation;
      std::atomic_uint32_t display {};
      size_t owners {};
      int video_width {}, video_height {};  ///< Negotiated capture size, independent of the HiDPI mode.
    };

    /// @brief Outlive the global RTSP server's shutdown callbacks.
    state_t &state() {
      static auto *s = new state_t;
      return *s;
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

    /// @brief Exchange a single bounded JSON line, returning zero on any failure.
    uint32_t exchange(NSString *op, NSDictionary *fields = nil) {
      @autoreleasepool {
        // Restore waits for up to three WindowServer transitions, each bounded at two seconds.
        const auto budget = [op isEqual:@"prepare"] ? 8000 : ([op isEqual:@"restore"] ? 7500 : 1500);
        const auto until = clock::now() + std::chrono::milliseconds(budget);
        const auto &dir = socket_directory();
        const auto path = dir + "/control.sock";
        sockaddr_un address {};
        if (dir.empty() || path.size() >= sizeof(address.sun_path) || !private_node(dir, S_IFDIR | 0700) || !private_node(path, S_IFSOCK | 0600)) {
          return 0;
        }
        address.sun_family = AF_UNIX;
        address.sun_len = sizeof(address);
        std::memcpy(address.sun_path, path.c_str(), path.size() + 1);

        socket_t sock;
        const int fd = sock.fd;
        const int one = 1;
        if (fd < 0 || fcntl(fd, F_SETFD, FD_CLOEXEC) < 0 || fcntl(fd, F_SETFL, O_NONBLOCK) < 0 || setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one)) < 0) {
          return 0;
        }
        if (connect(fd, reinterpret_cast<const sockaddr *>(&address), sizeof(address)) < 0) {
          if (errno != EINPROGRESS || !ready(fd, POLLOUT, until)) {
            return 0;
          }
          int error {};
          socklen_t length = sizeof(error);
          if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) < 0 || error) {
            return 0;
          }
        }
        uid_t uid;
        gid_t gid;
        if (getpeereid(fd, &uid, &gid) != 0 || uid != geteuid()) {
          return 0;
        }
#if defined(SUNSHINE_MACOS_BRIDGE)
        // Never acquire a screen from a separate bridge left by an older build.
        pid_t peer {};
        socklen_t length = sizeof(peer);
        if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer, &length) != 0 || peer != getpid()) {
          return 0;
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
          return 0;
        }
        std::string line(static_cast<const char *>(json.bytes), json.length);
        line.push_back('\n');
        size_t sent = 0;
        while (sent < line.size() && ready(fd, POLLOUT, until)) {
          auto n = send(fd, line.data() + sent, line.size() - sent, 0);
          if (n > 0) {
            sent += n;
          } else if (n == 0 || (errno != EINTR && errno != EAGAIN)) {
            return 0;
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
            return 0;
          }
          const bool complete = memchr(buf + used, '\n', n) != nullptr;
          used += n;
          if (!complete) {
            continue;
          }
          if (memchr(buf, '\n', used) != buf + used - 1) {
            return 0;
          }
          NSData *data = [NSData dataWithBytes:buf length:used - 1];
          id reply = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
          if (![reply isKindOfClass:NSDictionary.class] || ![reply[@"id"] isEqual:request_id] || reply[@"ok"] != (id) kCFBooleanTrue) {
            return 0;
          }
          auto integer = [](id value) -> uint32_t {
            if (![value isKindOfClass:NSNumber.class] || CFGetTypeID((CFTypeRef) value) != CFNumberGetTypeID() || CFNumberIsFloatType((CFNumberRef) value)) {
              return 0;
            }
            auto u = [value unsignedLongLongValue];
            return u <= UINT32_MAX ? static_cast<uint32_t>(u) : 0;
          };
          if (integer(reply[@"v"]) != 1 || clock::now() >= until) {
            return 0;
          }
          return [op isEqual:@"restore"] ? 1 : integer(reply[@"display"]);
        }
        return 0;
      }
    }

    /// @brief Retain the generation ID until restore has been acknowledged.
    void restore() {
      auto &s = state();
      s.display = 0;
      s.video_width = s.video_height = 0;
      if (exchange(@"restore")) {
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
              if (exchange(@"restore")) {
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

  std::unique_ptr<lease> lease::acquire(int width, int height, int fps, bool hdr, std::string_view client) {
    @autoreleasepool {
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
      const auto display = exchange(@"prepare", @{@"width": @(width),
                                                  @"height": @(height),
                                                  @"fps": @(fps),
                                                  @"hdr": @(static_cast<BOOL>(hdr)),
                                                  @"client": name ?: @""});
      if (!display || (!prepare && display != s.display)) {
        if (prepare) {
          restore();
        }
        return {};
      }
      s.display = display;
      auto claim = std::unique_ptr<lease>(new lease(prepare));
      ++s.owners;
      return claim;
    }
  }

  lease::~lease() {
    auto &s = state();
    std::lock_guard lock(s.lock);
    if (--s.owners == 0) {
      restore();
    }
  }

  bool lease::confirm(int width, int height, int fps, bool hdr) const {
    auto &s = state();
    std::lock_guard lock(s.lock);
    // One NV12 buffer is shared by all encoders. The zero-copy path has no scaler.
    if (hdr || (fps != 60 && fps != 120) || width <= 0 || height <= 0 || (!prepared && (width != s.video_width || height != s.video_height)) || !s.display || exchange(@"confirm", @{@"fps": @(fps)}) != s.display) {
      return false;
    }
    s.video_width = width;
    s.video_height = height;
    return true;
  }

  uint32_t target() {
    return state().display.load();
  }
}  // namespace display_bridge
