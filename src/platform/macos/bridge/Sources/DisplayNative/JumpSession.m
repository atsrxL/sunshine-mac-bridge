/**
 * @file src/platform/macos/bridge/Sources/DisplayNative/JumpSession.m
 * @brief Identify the current login's Jump Desktop session without inspecting other applications' arguments.
 */
#import "DisplayNative.h"

#include <libproc.h>
#include <sys/sysctl.h>
#include <unistd.h>

static const char jumpPath[] = "/Applications/Jump Desktop Connect.app/Contents/MacOS/JumpConnect";  ///< Installed Connect binary.

/**
 * @brief Check the process owner, executable path and direct parent.
 * @param pid Candidate Connect process.
 * @return Parent PID, or zero if this is not the current user's Connect.
 */
static pid_t jumpParent(pid_t pid) {
  struct proc_bsdinfo info = {0};
  char path[PROC_PIDPATHINFO_MAXSIZE];
  if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info) || info.pbi_uid != geteuid() || strcmp(info.pbi_comm, "JumpConnect") != 0 || proc_pidpath(pid, path, sizeof(path)) <= 0 || strcmp(path, jumpPath) != 0) {
    return 0;
  }
  return (pid_t) info.pbi_ppid;
}

/**
 * @brief Check the role argument of an already identified Jump process.
 * @param pid PID of a current-user Jump child.
 * @return True for the desktop proxy, excluding the persistent menu and service processes.
 */
static bool desktopProxy(pid_t pid) {
  int query[] = {CTL_KERN, KERN_PROCARGS2, pid};
  char bytes[65536];
  size_t size = sizeof(bytes);
  if (sysctl(query, 3, bytes, &size, NULL, 0) != 0 || size <= sizeof(int)) {
    return false;
  }
  int argc;
  memcpy(&argc, bytes, sizeof(argc));
  if (argc < 2) {
    return false;
  }
  // The kernel places the executable path and NUL padding before argv[0].
  size_t pos = sizeof(argc);
  while (pos < size && bytes[pos]) {
    ++pos;
  }
  const char role[] = "--desktopproxy";
  for (int i = 0; i < argc && pos < size; ++i) {
    while (pos < size && !bytes[pos]) {
      ++pos;
    }
    size_t start = pos;
    while (pos < size && bytes[pos]) {
      ++pos;
    }
    if (i && pos < size && pos - start == sizeof(role) - 1 && !memcmp(bytes + start, role, sizeof(role))) {
      return true;
    }
  }
  return false;
}

pid_t SDBJumpSessionAgent(pid_t *proxies, size_t capacity) {
  pid_t agent = 0;
  size_t count = 0;
  pid_t pids[4096];
  int bytes = proc_listpids(PROC_UID_ONLY, geteuid(), pids, sizeof(pids));
  if (bytes <= 0 || bytes >= (int) sizeof(pids)) {
    return -1;
  }
  for (size_t i = 0; i < (size_t) bytes / sizeof(pid_t); ++i) {
    pid_t parent = jumpParent(pids[i]);
    if (parent > 1 && jumpParent(parent) && desktopProxy(pids[i])) {
      if ((agent && agent != parent) || count >= capacity) {
        return -1;
      }
      agent = parent;
      proxies[count++] = pids[i];
    }
  }
  return agent;
}
