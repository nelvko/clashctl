#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

int main(int argc, char **argv) {
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "-v")) {
            puts("Mihomo Meta v1.19.27 linux fixture");
            return 0;
        }
        if (!strcmp(argv[i], "-t")) return 0;
    }
    char *marker;
    struct stat info;
    if (argc < 1 || asprintf(&marker, "%s.fail-start", argv[0]) < 0) return 1;
    int fail_start = stat(marker, &info) == 0;
    free(marker);
    if (fail_start) return 86;
    for (;;) pause();
}
