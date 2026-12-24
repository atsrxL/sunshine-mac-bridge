/**
 * @file src/platform/macos/bridge/Sources/DisplayNative/Socket.m
 * @brief Bounded local control channel with UID and PID checks.
 */
#import "DisplayNative.h"
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/stat.h>
#include <poll.h>
#include <errno.h>
#include <unistd.h>
#include <fcntl.h>
#include <time.h>

static int64_t millis(void) {
  return clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1000000;
}

static bool ready(int fd, short event, int64_t deadline) {
  while (true) {
    int64_t left = deadline - millis();
    if (left <= 0) {
      return false;
    }
    struct pollfd p = {fd, event, 0};
    int n = poll(&p, 1, (int) left);
    if (n < 0 && errno == EINTR) {
      continue;
    }
    return n == 1 && (p.revents & event);
  }
}

static int endpoint(const char *path, bool server) {
  struct sockaddr_un addr = {0};
  addr.sun_family = AF_UNIX;
  if (strlcpy(addr.sun_path, path, sizeof(addr.sun_path)) >= sizeof(addr.sun_path)) {
    return -1;
  }
  addr.sun_len = (uint8_t) SUN_LEN(&addr);
  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) {
    return -1;
  }
  if (fcntl(fd, F_SETFD, FD_CLOEXEC) != 0) {
    goto fail;
  }
  if (server) {
    // Caller holds the exclusive directory lock.
    struct stat st;
    if (lstat(path, &st) == 0 && (!S_ISSOCK(st.st_mode) || st.st_uid != geteuid() || unlink(path))) {
      goto fail;
    }
    if (bind(fd, (struct sockaddr *) &addr, addr.sun_len) != 0 || chmod(path, 0600) != 0 || listen(fd, 8) != 0) {
      goto fail;
    }
  } else {
    if (fcntl(fd, F_SETFL, O_NONBLOCK) != 0) {
      goto fail;
    }
    if (connect(fd, (struct sockaddr *) &addr, addr.sun_len) < 0 && (errno != EINPROGRESS || !ready(fd, POLLOUT, millis() + 500))) {
      goto fail;
    }
    if (SDBPeer(fd) < 1) {
      goto fail;
    }
  }
  return fd;
fail:
  close(fd);
  return -1;
}

int SDBListen(const char *path) {
  return endpoint(path, true);
}

int SDBConnect(const char *path) {
  return endpoint(path, false);
}

pid_t SDBPeer(int fd) {
  uid_t uid;
  gid_t gid;
  pid_t pid = -1;
  socklen_t len = sizeof(pid);
  int one = 1;
  if (getpeereid(fd, &uid, &gid) || uid != geteuid() || getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &len) || setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one)) || fcntl(fd, F_SETFD, FD_CLOEXEC) || fcntl(fd, F_SETFL, O_NONBLOCK)) {
    return -1;
  }
  return pid;
}

ssize_t SDBReadLine(int fd, void *bytes, size_t limit, int timeoutMS) {
  int64_t end = millis() + timeoutMS;
  size_t pos = 0;
  while (pos < limit && ready(fd, POLLIN, end)) {
    char *p = (char *) bytes + pos;
    ssize_t n = recv(fd, p, limit - pos, 0);
    if (n < 0 && (errno == EAGAIN || errno == EINTR)) {
      continue;
    }
    if (n <= 0) {
      return -1;
    }
    pos += n;
    char *lf = memchr(p, '\n', n);
    if (lf) {
      return lf == p + n - 1 ? (ssize_t) pos - 1 : -1;
    }
  }
  return -1;
}

bool SDBWrite(int fd, const void *bytes, size_t count, int timeoutMS) {
  int64_t end = millis() + timeoutMS;
  while (count && ready(fd, POLLOUT, end)) {
    ssize_t n = send(fd, bytes, count, 0);
    if (n < 0 && (errno == EAGAIN || errno == EINTR)) {
      continue;
    }
    if (n <= 0) {
      return false;
    }
    bytes = (const char *) bytes + n;
    count -= n;
  }
  return !count;
}
