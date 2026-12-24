#include "hold.h"
#include "probe.h"

#include <stdio.h>
#include <string.h>

static void usage(void) {
    fprintf(stderr, "usage: anemokey [--json]\n");
    fprintf(stderr, "       sudo anemokey [--rpm <rpm>] [--gpu-watts <watts>]\n");
}

int main(int argc, char **argv) {
    if (argc == 1) {
        return anemokey_probe();
    }
    if (argc == 2 && (strcmp(argv[1], "-h") == 0 || strcmp(argv[1], "--help") == 0)) {
        usage();
        return 0;
    }
    if (argc == 2 && strcmp(argv[1], "--json") == 0) {
        return anemokey_probe_json();
    }

    const char *rpm_text = NULL;
    const char *gpu_text = NULL;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--rpm") == 0 && i + 1 < argc) {
            rpm_text = argv[++i];
        } else if (strcmp(argv[i], "--gpu-watts") == 0 && i + 1 < argc) {
            gpu_text = argv[++i];
        } else {
            usage();
            return 1;
        }
    }
    if (rpm_text != NULL || gpu_text != NULL) {
        return anemokey_hold(rpm_text, gpu_text);
    }
    usage();
    return 1;
}
