#include "Terminal.h"
#include "vterm_internal.h"
#include <stdlib.h>
#include <string.h>

static VTermColor rgb(uint32_t n) {
    VTermColor color;
    vterm_color_rgb(&color, n >> 16, n >> 8, n);
    return color;
}

uint32_t terminalRGB(Terminal *t, VTermColor color) {
    if (VTERM_COLOR_IS_DEFAULT_FG(&color)) return t->foreground;
    if (VTERM_COLOR_IS_DEFAULT_BG(&color)) return t->background;
    if (VTERM_COLOR_IS_INDEXED(&color))
        vterm_state_convert_color_to_rgb(t->state, &color);
    return color.rgb.red << 16 | color.rgb.green << 8 | color.rgb.blue;
}

static int property(VTermProp prop, VTermValue *value, void *ctx) {
    Terminal *t = ctx;
    switch (prop) {
        case VTERM_PROP_ALTSCREEN: t->alternate = value->boolean; t->offset = 0; break;
        case VTERM_PROP_CURSORVISIBLE: t->cursorVisible = value->boolean; break;
        case VTERM_PROP_CURSORSHAPE: t->cursorShape = value->number; break;
        case VTERM_PROP_MOUSE: t->mouse = value->number; break;
        default: break;
    }
    return 1;
}

static int push(int cols, const void *cells, size_t size, bool reverse, void *ctx) {
    Terminal *t = ctx;
    Line *line = &t->lines[t->head];
    if (!t->limit) { t->scrolled++; return 1; }
    if (line->cols != cols) {
        void *p = realloc(line->cells, size);
        if (!p) return 0;
        line->cells = p;
        line->cols = cols;
    }
    line->reverse = reverse;
    memcpy(line->cells, cells, size);
    t->head = (t->head + 1) % t->limit;
    t->scrolled++;
    if (t->history < t->limit) t->history++;
    if (t->offset && t->offset < t->history) t->offset++;
    return 1;
}

static VTermScreenCell blank(Terminal *t) {
    return (VTermScreenCell){.width=1, .fg=rgb(t->foreground), .bg=rgb(t->background)};
}

static int pop(int cols, VTermScreenCell *cells, void *ctx) {
    Terminal *t = ctx;
    if (!t->history) return 0;
    t->history--;
    if (t->offset) t->offset--;
    t->head = (t->head + t->limit - 1) % t->limit;
    Line line = t->lines[t->head];
    int n = line.cols < cols ? line.cols : cols;
    for (int i=0; i<n; i++) vterm_history_cell(line.cells,i,n,line.reverse,&cells[i]);
    for (int i = n; i < cols; i++) cells[i] = blank(t);
    return 1;
}

static int clearHistory(void *ctx) {
    Terminal *t = ctx;
    for (int i = 0; i < HistoryLimit; i++) {
        free(t->lines[i].cells);
        t->lines[i] = (Line){0};
    }
    t->offset = t->head = t->history = 0;
    return 1;
}

static int ringBell(void *ctx) {
    ((Terminal *)ctx)->bell = true;
    return 1;
}

void terminalClear(Terminal *t) {
    clearHistory(t);
}

// Answer foreground, background and cursor probes without a CLI timeout.
static int queryColor(int command, VTermStringFragment s, void *ctx) {
    Terminal *t = ctx;
    if (command < 10 || command > 12) return 0;
    if (s.initial) t->query = 0;
    if (s.len) t->query = !t->query && s.len==1 && s.str[0]=='?' ? 1 : -1;
    if (s.final && t->query==1) {
        unsigned c = command==10 ? t->foreground : command==11 ? t->background : t->cursor;
        vterm_push_output_sprintf_str(t->vt,C1_OSC,true,"%d;rgb:%04x/%04x/%04x",
            command,(c>>16)*257,((c>>8)&255)*257,(c&255)*257);
    }
    return 1;
}

void terminalInit(Terminal *t, int rows, int cols) {
    static const VTermScreenCallbacks callbacks = {
        .settermprop=property, .bell=ringBell, .sb_pushrow=push, .sb_popline=pop, .sb_clear=clearHistory
    };
    static const unsigned palette[] = {
        0x232936, 0xFF7988, 0x72DCB0, 0xF7CD7F, 0x83AFFF, 0xCA9CFF, 0x60D8E9, 0xCDD6E4,
        0x818DA3, 0xFFA0A9, 0x98ECC3, 0xFFDF99, 0xA2C7FF, 0xDBBCFF, 0x95F5FF, 0xF6F9FF
    };
    *t = (Terminal){.rows=rows, .cols=cols, .cursorVisible=true, .limit=HistoryLimit, .background=Background, .foreground=Foreground};
    t->vt = vterm_new(rows, cols);
    vterm_set_utf8(t->vt, 1);
    t->state = vterm_obtain_state(t->vt);
    VTermColor fg = rgb(Foreground), bg = rgb(Background);
    vterm_state_set_default_colors(t->state, &fg, &bg);
    for (int i=0; i<16; i++) {
        VTermColor color = rgb(palette[i]);
        vterm_state_set_palette_color(t->state, i, &color);
    }
    t->screen = vterm_obtain_screen(t->vt);
    vterm_screen_enable_reflow(t->screen, true);
    vterm_screen_enable_altscreen(t->screen, 1);
    vterm_screen_set_callbacks(t->screen, &callbacks, t);
    static const VTermStateFallbacks fallback = {.osc=queryColor};
    vterm_screen_set_unrecognised_fallbacks(t->screen,&fallback,t);
    vterm_screen_set_damage_merge(t->screen, VTERM_DAMAGE_SCREEN);
    vterm_screen_reset(t->screen, 1);
}

void terminalFree(Terminal *t) {
    clearHistory(t);
    vterm_free(t->vt);
}

void terminalResize(Terminal *t, int rows, int cols) {
    t->rows = rows;
    t->cols = cols;
    vterm_set_size(t->vt, rows, cols);
}

void terminalFeed(Terminal *t, const char *data, size_t length) {
    vterm_input_write(t->vt, data, length);
    vterm_screen_flush_damage(t->screen);
}

VTermScreenCell terminalCell(Terminal *t, int row, int col) {
    if (row < 0 && row >= -t->history) {
        Line line = t->lines[(t->head + row + t->limit) % t->limit];
        if (col >= 0 && col < line.cols) {
            VTermScreenCell cell = {0};
            vterm_history_cell(line.cells,col,line.cols,line.reverse,&cell);
            return cell;
        }
    } else if (row >= 0) {
        VTermScreenCell cell = {0};
        if (vterm_screen_get_cell(t->screen, (VTermPos){row,col}, &cell)) return cell;
    }
    return blank(t);
}
