#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "-v")) {
            puts("Mihomo Meta v1.19.27 linux fixture");
            return 0;
        }
        if (!strcmp(argv[i], "-t")) return 0;
    }
    const char *tail = "/bin/mihomo";
    size_t size = strlen(argv[0]), tail_size = strlen(tail);
    if (getenv("NESTED_FAIL_FLAT_START") && size >= tail_size &&
        !strcmp(argv[0] + size - tail_size, tail)) return 86;
    for (;;) pause();
}
