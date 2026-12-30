// Test-only native QA recipient. No output, external state or network.
// Return success only for the synthetic account using the private stdin
// contract. Neither argument nor environment strings are ever read.
#include <fcntl.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

int main(int argc, char **argv, char **env) {
    (void)argv;
    char cwd[8], input[4097];
    struct stat in, out, err, sink;
    if (argc != 1 || env[0] || !getcwd(cwd, sizeof cwd) || strcmp(cwd, "/")) return 1;
    if (fstat(0, &in) || !S_ISFIFO(in.st_mode) || fstat(1, &out) || fstat(2, &err)
        || stat("/dev/null", &sink) || out.st_rdev != sink.st_rdev || err.st_rdev != sink.st_rdev) return 1;
    for (int fd = 3; fd < 64; ++fd) if (fcntl(fd, F_GETFD) != -1) return 1;
    size_t n = 0;
    while (n < sizeof input) {
        ssize_t count = read(0, input + n, sizeof input - n);
        if (count < 0) return 1;
        if (!count) break;
        n += (size_t)count;
    }
    if (n != 32 && n != 4096) return 1;
    for (size_t i = 0; i < n; ++i) if (input[i] != 'Q') return 1;
    // Keep only successful runs observable briefly for UI fixture checks.
    sleep(2);
    return 0;
}
