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

static int saveLine(Terminal *t, int cols, const void *cells, size_t size, bool reverse, bool encoded) {
    Line *line = &t->lines[t->head];
    if (!t->limit) { t->scrolled++; return 1; }
    if (line->capacity < size) {
        void *p = realloc(line->cells, size);
        if (!p) return 0;
        line->cells = p;
        line->capacity = size;
    }
    if (t->decoded == line) t->decoded = NULL;
    line->cols = cols;
    line->encoded = encoded ? size : 0;
    line->reverse = reverse;
    memcpy(line->cells, cells, size);
    t->head = (t->head + 1) % t->limit;
    t->scrolled++;
    if (t->history < t->limit) t->history++;
    if (t->offset && t->offset < t->history) t->offset++;
    return 1;
}

static int push(int cols, const void *cells, size_t size, bool reverse, void *ctx) {
    return saveLine(ctx, cols, cells, size, reverse, false);
}

// Replay only self-contained text and SGR rows, isolated from the live PTY and its callbacks.
static const void *historyRow(Terminal *t, Line *line) {
    if (!line->encoded) return line->cells;
    if (t->decoded != line) {
        if (!t->decoder || t->decoder->cols != line->cols) {
            if (t->decoder) vterm_free(t->decoder);
            t->decoder = vterm_new(1,line->cols);
            vterm_set_utf8(t->decoder,1);
            vterm_state_set_default_colors(vterm_obtain_state(t->decoder),
                &t->state->default_fg,&t->state->default_bg);
            vterm_screen_reset(vterm_obtain_screen(t->decoder),1);
        } else {
            // Each encoded row restores the default pen. Only the previous cells remain.
            vterm_input_write(t->decoder,"\r\033[2K",5);
        }
        vterm_input_write(t->decoder,line->cells,line->encoded);
        t->decoded = line;
    }
    return vterm_screen_row(t->decoder->screen,0);
}

Line *terminalHistoryLine(Terminal *t, int row) {
    if (row >= 0 || row < -t->history) return NULL;
    return &t->lines[(t->head + row + t->limit) % t->limit];
}

const void *terminalRow(Terminal *t, int row, int *cols) {
    *cols = t->cols;
    if (row >= 0) return vterm_screen_row(t->screen,row);
    Line *line = terminalHistoryLine(t,row);
    if (!line) return NULL;
    *cols = line->cols;
    return historyRow(t,line);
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
    Line *line = &t->lines[t->head];
    int n = line->cols < cols ? line->cols : cols;
    const void *row = historyRow(t,line);
    for (int i=0; i<n; i++) vterm_history_cell(row,i,n,line->reverse,&cells[i]);
    for (int i = n; i < cols; i++) cells[i] = blank(t);
    return 1;
}

static int clearHistory(void *ctx) {
    Terminal *t = ctx;
    if (t->decoder) vterm_free(t->decoder);
    t->decoder = NULL;
    t->decoded = NULL;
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

#ifndef M4TERM_REFERENCE
// The byte bound is conservative: a valid printable UTF-8 scalar never takes
// more columns than bytes. A styled line must explicitly restore the pen.
static size_t simpleLine(const char *data, size_t length, size_t cols) {
    const unsigned char *p = (const unsigned char *)data;
    size_t end = length < cols+1 ? length : cols+1;
    size_t i = 0;
    bool styled = false, text = false;
    while (i < end) {
        if ((unsigned)(p[i]-32) < 95) {
            text = true;
            i += ascii_run(data+i,end-i);
        }
        if (i+1 >= end) break;
        unsigned c = p[i++];
        if (c == '\r') return (text || i==1) && !styled && p[i]=='\n' ? i+1 : 0;
        if (c == 27 && p[i]=='[') {
            size_t start = ++i;
            int digits = 0;
            while (i < end && i-start < 32 && p[i]!='m') {
                if (p[i] == ';') digits = 0;
                else if (p[i] < '0' || p[i] > '9' || ++digits > 3) return 0;
                i++;
            }
            if (i >= end || p[i]!='m') return 0;
            styled = i != start && !(i == start+1 && p[start]=='0');
            i++;
            continue;
        }
        if (c < 0xc2 || c > 0xf4) return 0;
        int extra = c < 0xe0 ? 1 : c < 0xf0 ? 2 : 3;
        if (i+extra > end || (c==0xc2 && p[i]<0xa0) ||
            (c==0xe0 && p[i]<0xa0) || (c==0xed && p[i]>0x9f) ||
            (c==0xf0 && p[i]<0x90) || (c==0xf4 && p[i]>0x8f)) return 0;
        uint32_t cp = c & (0x3f >> extra);
        while (extra--) {
            if ((p[i] & 0xc0) != 0x80) return 0;
            cp = (cp<<6) | (p[i++] & 0x3f);
        }
        if (!text && vterm_unicode_is_combining(cp)) return 0;
        text = true;
    }
    return 0;
}

// At the bottom of a normal screen, the last rows-1 CRLF lines replace
// everything visible. Parse those normally to push the old screen in order,
// then append the intervening rows to history without expanding every cell.
static size_t scrollBatch(Terminal *t, const char *data, size_t length) {
    VTermState *s = t->state;
    if (t->rows < 2 || t->rows > 512 || t->cols > 65535 || t->alternate ||
        s->pos.row != t->rows-1 || s->pos.col || s->at_phantom ||
        s->lineinfo[s->pos.row].doublewidth || s->lineinfo[s->pos.row].doubleheight ||
        s->scrollregion_top || SCROLLREGION_BOTTOM(s) != t->rows ||
        s->mode.leftrightmargin || s->mode.insert || s->mode.screen ||
        s->protected_cell || s->gsingle_set || !t->vt->mode.utf8 ||
        t->vt->parser.state != NORMAL || t->vt->parser.in_esc ||
        !vterm_utf8_ready(&s->encoding[s->gl_set]) || !vterm_utf8_ready(&s->encoding_utf8))
        return 0;
    struct VTermPen initial = {.fg=s->default_fg, .bg=s->default_bg};
    if (memcmp(&s->pen,&initial,sizeof initial)) return 0;

    size_t offsets[1025];
    offsets[0] = 0;
    int count = 0, lastText = 0;
    while (count < 1024) {
        size_t at = offsets[count];
        size_t n = simpleLine(data+at,length-at,t->cols);
        if (!n) break;
        offsets[++count] = at+n;
        if (n > 2) lastText = count;
    }
    // Keep a printable glyph in the parsed tail for subsequent REP commands.
    if (lastText && count-lastText >= t->rows-1) count = lastText;
    if (!count) return 0;
    if (count <= t->rows) return vterm_input_write(t->vt,data,offsets[count]);
    // Process the first row too: the cursor may have returned over existing text.
    vterm_input_write(t->vt,data,offsets[1]);
    int tail = count - (t->rows-1);
    vterm_input_write(t->vt,data+offsets[tail],offsets[count]-offsets[tail]);
    for (int i=1; i<tail; i++) {
        // Keep CR for empty rows since zero length denotes expanded cells.
        size_t bytes = offsets[i+1]-offsets[i]-2;
        saveLine(t,t->cols,data+offsets[i],bytes ? bytes : 1,false,true);
    }
    return offsets[count];
}
#endif

void terminalFeed(Terminal *t, const char *data, size_t length) {
#ifndef M4TERM_REFERENCE
    while (length >= 2048) {
        size_t n = scrollBatch(t,data,length);
        if (!n) {
            // Resume batching after a prompt, partial row or complex control line.
            const char *lf = memchr(data,'\n',length);
            if (!lf || t->alternate) break;
            n = lf-data+1;
            vterm_input_write(t->vt,data,n);
        }
        data += n;
        length -= n;
    }
#endif
    vterm_input_write(t->vt, data, length);
    vterm_screen_flush_damage(t->screen);
}

VTermScreenCell terminalCell(Terminal *t, int row, int col) {
    Line *line = terminalHistoryLine(t,row);
    if (line) {
        if (col >= 0 && col < line->cols) {
            VTermScreenCell cell = {0};
            vterm_history_cell(historyRow(t,line),col,line->cols,line->reverse,&cell);
            return cell;
        }
    } else if (row >= 0) {
        VTermScreenCell cell = {0};
        if (vterm_screen_get_cell(t->screen, (VTermPos){row,col}, &cell)) return cell;
    }
    return blank(t);
}
