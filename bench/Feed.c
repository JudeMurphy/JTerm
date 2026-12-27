#include "Terminal.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/resource.h>
#include <time.h>
#ifdef WITH_BLOOD
#include "v.h"
#endif

static uint64_t stamps[3];
void vt49_mark(uint64_t i) {
    assert(i < 3);
    stamps[i] = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

int main(int argc, char **argv) {
    assert(argc == 4);
    const size_t chunk = strtoul(argv[2], NULL, 10);
    assert(chunk && chunk <= 65536);
    const size_t size = 3495254;
    unsigned char *data = malloc(size);
    FILE *f = fopen(argv[1], "rb");
    assert(data && f);
    size_t len = fread(data, 1, size, f);
    assert(len && feof(f));
    fclose(f);
    for (size_t i = len; i < size; ++i) data[i] = data[i % len];
    const int mode = atoi(argv[3]);
    const size_t cap = 3 + 5000 * 80 * 6;
    uint64_t *cells = mode ? calloc(cap, sizeof *cells) : NULL;
    assert(!mode || cells);
    size_t history;
#ifdef WITH_BLOOD
    if (mode == 2) {
        history = vt49_run(data, size, chunk, 1, cells, cap);
        assert(!blood_last_trap_code());
    } else
#endif
    {
        Terminal t;
        terminalInit(&t, 24, 80);
        vt49_mark(0);
        for (size_t i = 0; i < size; i += chunk)
            terminalFeed(&t, (char *)data+i, size-i < chunk ? size-i : chunk);
        vt49_mark(1);
        terminalResize(&t, 30, 60);
        vt49_mark(2);
        history = t.history;
        if (cells) {
            VTermPos p;
            vterm_state_get_cursorpos(t.state, &p);
            cells[0] = history;
            cells[1] = p.row;
            cells[2] = p.col;
            size_t i = 3;
            for (int y = -t.history; y < t.rows; ++y)
                for (int x = 0; x < t.cols; ++x) {
                    VTermScreenCell c = terminalCell(&t, y, x);
                    cells[i++] = c.chars[0] == UINT32_MAX ? 0 : c.chars[0];
                    cells[i++] = c.chars[0] == UINT32_MAX ? 2 : c.width == 2;
                    cells[i++] = VTERM_COLOR_IS_INDEXED(&c.fg) && !VTERM_COLOR_IS_DEFAULT_FG(&c.fg) ? (1<<24)+c.fg.indexed.idx : 0;
                    cells[i++] = VTERM_COLOR_IS_INDEXED(&c.bg) && !VTERM_COLOR_IS_DEFAULT_BG(&c.bg) ? (1<<24)+c.bg.indexed.idx : 0;
                    cells[i++] = c.attrs.bold;
                    cells[i++] = c.chars[1];
                }
        }
        terminalFree(&t);
    }
    assert(history <= 4970);
    struct rusage r;
    getrusage(RUSAGE_SELF, &r);
    printf("%.2f %.3f %.2f\n", size*1000.0/(stamps[1]-stamps[0]),
           (stamps[2]-stamps[1])/1e6, r.ru_maxrss/1048576.0);
    if (cells) fwrite(cells, sizeof *cells, 3+(history+30)*60*6, stdout);
    free(cells);
    free(data);
}
