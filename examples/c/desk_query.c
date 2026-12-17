/* Embed the AETHER Moonwake runtime from C: print platform capabilities, then run desk commands against the live desktop
 * map. Needs no API key and makes no model requests (desk commands are resolved locally).
 *
 *   cc desk_query.c -o desk_query $(pkg-config --cflags --libs moonwake)
 *   ./desk_query                                  # capabilities + compact desktop map
 *   ./desk_query 'target galculator' 'find button 7' 'act press button 7'
 *
 * Every argument is one desk command, executed in order (try 'help'). */
#include <moonwake.h>

#include <stdio.h>
#include <string.h>

static int run_desk(odr_runtime *rt, const char *cmd) {
    static char out[64 * 1024];
    size_t n = odr_desk_exec(rt, cmd, strlen(cmd), 1 /* refresh accessibility first */, out, sizeof out);
    printf("$ desk %s\n%.*s\n", cmd, (int)n, out);
    /* Actions answer "Done." only when the effect was verified; "Unverified: ..." and "Not executed ..." are failures. */
    return (strncmp(cmd, "act ", 4) == 0 && (n < 5 || strncmp(out, "Done.", 5) != 0)) ? 1 : 0;
}

int main(int argc, char **argv) {
    if (odr_abi_version_get() != ODR_ABI_VERSION) {
        fprintf(stderr, "libmoonwake ABI %u does not match header ABI %u\n", odr_abi_version_get(), ODR_ABI_VERSION);
        return 3;
    }

    char caps[1024];
    size_t n = odr_capabilities_json(caps, sizeof caps);
    printf("capabilities: %.*s\n", (int)n, caps);

    odr_options opts;
    memset(&opts, 0, sizeof opts);
    opts.struct_size = sizeof opts;
    opts.confirm_mode = ODR_CONFIRM_DENY; /* consequential steps are refused instead of prompting */

    odr_runtime *rt = NULL;
    int32_t st = odr_create(&opts, &rt);
    if (st != 0 || rt == NULL) {
        fprintf(stderr, "odr_create failed (%d)\n", st);
        return 3;
    }

    int failures = 0;
    if (argc < 2) {
        failures += run_desk(rt, "map");
    } else {
        for (int i = 1; i < argc; i++) failures += run_desk(rt, argv[i]);
    }

    odr_destroy(rt);
    return failures ? 1 : 0;
}
