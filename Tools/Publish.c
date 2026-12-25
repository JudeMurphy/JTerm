#include <errno.h>
#include <stdio.h>

int main(int argc, char **argv) {
    if (argc != 3) return 2;
    if (rename(argv[1], argv[2]) == 0) return 0;

    // Swap an existing bundle atomically. The staging cleanup removes the old copy.
    if ((errno == ENOTEMPTY || errno == EEXIST) &&
        renamex_np(argv[1], argv[2], RENAME_SWAP) == 0) return 0;
    perror(argv[2]);
    return 1;
}
