#include "util_env.h"

 #include <array>
#include <filesystem>
#include <unistd.h>
#include <limits.h>
#ifdef SKYRIM_IOS
#include <mach-o/dyld.h>
#include <pthread.h>
#include <vector>
#endif

namespace dxvk::env {

  std::string getExePath() {
#ifdef SKYRIM_IOS
    uint32_t size = PATH_MAX;
    std::vector<char> path(size);
    if (_NSGetExecutablePath(path.data(), &size) != 0) {
      path.resize(size);
      if (_NSGetExecutablePath(path.data(), &size) != 0)
        return {};
    }
    return std::string(path.data());
#else
    std::array<char, PATH_MAX> exePath = {};

    size_t count = readlink("/proc/self/exe", exePath.data(), exePath.size());

    return std::string(exePath.begin(), exePath.begin() + count);
#endif
  }
  
  
  void setThreadName(const std::string& name) {
#ifdef SKYRIM_IOS
    pthread_setname_np(name.substr(0, 63).c_str());
#endif
  }


  bool createDirectory(const std::string& path) {
    return std::filesystem::create_directories(path);
  }

}
