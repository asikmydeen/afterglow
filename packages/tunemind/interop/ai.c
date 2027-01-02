#define _DARWIN_C_SOURCE
/* Finds bytes, and brings requests to the library with the model of the system, which is written in Swift since Apple
   offers it only there. That library is loaded when it is there and the system can run it; without it all else works. */
#include "saanru_port.h"
#include <dlfcn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int64_t tunemind_find(const char *all, int64_t from, int64_t size, const char *part, int64_t length) {
    if (from < 0 || length <= 0 || from + length > size) return -1;
#ifdef __APPLE__
    const char *hit = memmem(all + from, (size_t)(size - from), part, (size_t)length);
    return hit ? hit - all : -1;
#else
    for (int64_t i = from; i + length <= size; i++) if (!memcmp(all + i, part, (size_t)length)) return i;
    return -1;
#endif
}

typedef void (*answer)(void *with, const char *text);
static int32_t (*ai_state)(void);
static void (*ai_warm)(void);
static void (*ai_ask)(const char *request, const char *genres, void *with, answer to);

/* 0 it can be asked; 1 no library or an older system; 2 this Mac cannot; 3 switched off; 4 still loading. */
int64_t tunemind_ai_open(const char *path) {
    if (!ai_state) {
        void *library = path[0] ? dlopen(path, RTLD_NOW | RTLD_LOCAL) : NULL;
        if (!library) return 1;
        void *ask = dlsym(library, "tunemind_model_ask"), *warm = dlsym(library, "tunemind_model_warm"), *state = dlsym(library, "tunemind_model_state");
        if (!ask || !warm || !state) return 1;
        memcpy(&ai_ask, &ask, sizeof ask);
        memcpy(&ai_warm, &warm, sizeof warm);
        memcpy(&ai_state, &state, sizeof state);
    }
    return ai_state();
}

void tunemind_ai_warm(void) { if (ai_warm) ai_warm(); }

typedef struct { saanru_port *to; int64_t ticket; } waiting;

static void answered(void *with, const char *text) {
    waiting *w = with;
    size_t size = strlen(text) + 24;
    char *line = malloc(size);
    if (line) {
        int n = snprintf(line, size, "%lld\t%s", (long long)w->ticket, text);
        saanru_port_send_text(w->to, line, n);
        free(line);
    }
    saanru_port_drop(w->to);
    free(w);
}

bool tunemind_ai_ask(saanru_port *to, int64_t ticket, const char *request, const char *genres) {
    if (!ai_ask) return false;
    waiting *w = malloc(sizeof *w);
    if (!w) return false;
    w->to = saanru_port_keep(to);
    w->ticket = ticket;
    ai_ask(request, genres, w, answered);
    return true;
}
