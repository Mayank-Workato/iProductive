// pc-python: starts one PersonalCoach Python app from inside the bundle.
//   Contents/MacOS/pc-python <app> [args...]
// runs
//   Contents/Resources/python/bin/python3 -I -B Contents/Resources/app/run.py <app> [args...]
// -I ignores PYTHON* variables and the user's site-packages; -B never writes .pyc files into
// the signed bundle (they are compiled at build time).
#include <limits.h>
#include <mach-o/dyld.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
    char exe[PATH_MAX], real[PATH_MAX];
    uint32_t size = sizeof exe;
    if (_NSGetExecutablePath(exe, &size) != 0 || !realpath(exe, real)) {
        fprintf(stderr, "pc-python: cannot find own path\n");
        return 111;
    }
    char *slash = strrchr(real, '/');
    if (!slash) return 111;
    *slash = '\0';  // real is now .../Contents/MacOS

    char py[PATH_MAX], run[PATH_MAX];
    snprintf(py, sizeof py, "%s/../Resources/python/bin/python3", real);
    snprintf(run, sizeof run, "%s/../Resources/app/run.py", real);

    char **args = calloc((size_t)argc + 4, sizeof(char *));
    if (!args) return 111;
    int n = 0;
    args[n++] = py;
    args[n++] = "-I";
    args[n++] = "-B";
    args[n++] = run;
    for (int i = 1; i < argc; i++) args[n++] = argv[i];
    args[n] = NULL;
    execv(py, args);
    perror("pc-python: exec");
    return 111;
}
