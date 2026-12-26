// gpu_launcher — stands in for a Chromium GPU-hosting helper (e.g. "Google Chrome
// Helper (Aperitif)", "Brave Browser Helper (GPU)").
//
// Sets DYLD_INSERT_LIBRARIES to the shim that sits next to this executable,
// then execv()s the original helper ("<name>.real") with the same argv. execv
// keeps the PID, so Chrome's mach rendezvous with the child is unaffected.
// If anything is missing, it execs the original helper untouched.

#include <libgen.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define SHIM_NAME "liblegacymetalshim.dylib"
#define REAL_SUFFIX ".real"

int main(int argc, char *argv[]) {
  (void)argc;
  char self[PATH_MAX], resolved[PATH_MAX];
  uint32_t size = sizeof(self);
  if (_NSGetExecutablePath(self, &size) != 0 || !realpath(self, resolved)) return 127;

  char real[PATH_MAX];
  if (snprintf(real, sizeof real, "%s%s", resolved, REAL_SUFFIX) >= (int)sizeof real) return 127;

  char dir[PATH_MAX];
  strlcpy(dir, resolved, sizeof dir);
  char shim[PATH_MAX];
  if (snprintf(shim, sizeof shim, "%s/%s", dirname(dir), SHIM_NAME) < (int)sizeof shim &&
      access(shim, R_OK) == 0) {
    setenv("DYLD_INSERT_LIBRARIES", shim, 1);
  }

  execv(real, argv);
  perror("legacy-metal gpu_launcher: execv");
  return 127;
}
