/**
 * @file tests/unit/platform/macos/test_menu_restart.mm
 * @brief Verify process ownership across macOS menu bar restarts.
 */

#ifdef __APPLE__
  #include "../../../tests_common.h"
  #include "src/platform/macos/misc.h"

  #include <cerrno>
  #include <fcntl.h>
  #include <sys/wait.h>
  #include <unistd.h>

namespace {
  constexpr auto menu_path = "/Applications/Sunshine.app/Contents/MacOS/Sunshine";  ///< Installed menu app.

  /**
   * @brief Only the launchd-owned app may retire while its replacement is running.
   */
  TEST(MenuRestartTest, OnlyDetachIndependentMenuApp) {
    EXPECT_TRUE(platf::detach_menu_restart(menu_path, 1, false));
    EXPECT_FALSE(platf::detach_menu_restart(menu_path, getpid(), false));
    EXPECT_FALSE(platf::detach_menu_restart(menu_path, 1, true));
    EXPECT_FALSE(platf::detach_menu_restart("/usr/local/bin/sunshine", 1, false));
  }

  /**
   * @brief Leave nonstandard descriptors intact in the parent and out of the new process.
   */
  TEST(MenuRestartTest, SpawnIsolatesProcessGroupAndDescriptors) {
    const int extra = fcntl(STDOUT_FILENO, F_DUPFD, 150);
    ASSERT_GE(extra, 150);
    char path[] = "/bin/sh";
    char option[] = "-c";
    char command[] = R"(test -e /dev/fd/1 && test ! -e "/dev/fd/$1" && sleep 0.1)";
    auto descriptor = std::to_string(extra);
    char *args[] = {path, option, command, path, descriptor.data(), nullptr};
    pid_t child;
    const int error = platf::spawn_restart(child, path, args);
    EXPECT_GE(fcntl(extra, F_GETFD), 0);
    close(extra);
    ASSERT_EQ(error, 0);
    EXPECT_EQ(getpgid(child), child);
    int status = 0;
    ASSERT_EQ(waitpid(child, &status, 0), child);
    EXPECT_TRUE(WIFEXITED(status) && WEXITSTATUS(status) == 0);
  }

  /**
   * @brief A missing executable must report failure before the supervisor waits.
   */
  TEST(MenuRestartTest, MissingProgram) {
    char path[] = "/dev/null/missing-sunshine";
    char *args[] = {path, nullptr};
    pid_t child;
    EXPECT_EQ(platf::spawn_restart(child, path, args), ENOTDIR);
  }
}  // namespace
#endif
