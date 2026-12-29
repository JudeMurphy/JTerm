#include "Terminal.h"
#include "vterm_internal.h"
#include <stdlib.h>
#include <string.h>

static VTermColor rgb(uint32_t n) {
    VTermColor color;
    vterm_color_rgb(&color, n >> 16, n >> 8, n);
    return color;
}

// Keep the default foreground and background checks inside the grid loop.
__attribute__((always_inline)) uint32_t terminalRGB(Terminal *t, VTermColor color) {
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

// Adjacent viewports revisit most rows. Bound the cache and leave wider
// windows on the same single-row decoder.
enum { ScrollSlots = 64, ScrollCols = 128 };
struct ScrollRow {
    Line *source;
    VTermScreenCell cells[ScrollCols];
};

enum RowFormat { RawCells, EncodedText, PackedCells, WidePackedCells, WrappedText };
enum { CellBytes = (VTERM_MAX_CHARS_PER_CELL+1)*sizeof(uint32_t) + 2*sizeof(VTermColor) };

static int saveLine(Terminal *t, int cols, const void *cells, size_t size, bool reverse, enum RowFormat format) {
    if (!t->limit) { t->scrolled++; return 1; }
    if (!t->lines) {
        t->lines = calloc(HistoryLimit, sizeof(Line));
        if (!t->lines) return 0;
    }
    Line *line = &t->lines[t->head];
    if (line->capacity < size) {
        // Full-width text alternates with single-pen packed rows in the ring.
        size_t capacity = size;
        if (format == WrappedText && cols <= 512) capacity += CellBytes;
        void *p = realloc(line->cells, capacity);
        if (!p) return 0;
        line->cells = p;
        line->capacity = capacity;
    }
    if (t->decoded == line) t->decoded = NULL;
    if (t->scrollRows) t->scrollRows[t->head % ScrollSlots].source = NULL;
    line->textCols = 0;
    line->missedSearch = 0;
    line->cols = cols;
    line->encoded = (format == EncodedText || format == WrappedText) ? size : 0;
    line->packed = format == PackedCells;
    line->widePacked = format == WidePackedCells;
    line->reverse = reverse;
    memcpy(line->cells, cells, size);
    t->historyRevision++;
    t->head = (t->head + 1) % t->limit;
    t->scrolled++;
    if (t->history < t->limit) t->history++;
    if (t->offset && t->offset < t->history) t->offset++;
    return 1;
}

// Only compact the current libvterm layout. A different stride or a hidden
// glyph falls back to the untouched row. The tail includes every pen byte.
static size_t packRow(const unsigned char *cells, int cols, unsigned char *out, size_t capacity, size_t width) {
    size_t used = cols * width;
    // Keep the template fixed for each run, including its unused character slots.
    for (uint32_t i=0; i<cols; ) {
        const unsigned char *start = cells + i*CellBytes;
        if (used+CellBytes > capacity || (const void *)vterm_row_chars(cells,i) != start) return 0;
        const unsigned char *cell = start;
        do {
            uint32_t chars[2];
            memcpy(chars,cell,sizeof chars);
            if (width == 1 && (chars[0]>=128 || (chars[0] && chars[1]))) return 0;
            memcpy(out+i*width,cell,width);
            i++;
            cell += CellBytes;
        } while (i<cols && !memcmp(start+sizeof i,cell+sizeof i,CellBytes-sizeof i));
        memcpy(out+used,&i,sizeof i);
        memcpy(out+used+sizeof i,start+sizeof i,CellBytes-sizeof i);
        used += CellBytes;
    }
    return used;
}

static bool reserveRow(Terminal *t, size_t size) {
    if (t->unpackedSize >= size) return true;
    void *p = realloc(t->unpacked,size);
    if (!p) return false;
    t->unpacked = p;
    t->unpackedSize = size;
    return true;
}

static int pushPacked(int cols, const void *cells, size_t size, bool reverse, void *ctx) {
    Terminal *t = ctx;
    if (cols < 3 || cols > 512 || size <= (size_t)cols || size >= cols*CellBytes || (size-cols)%CellBytes) return 0;
    if (t->limit && !reserveRow(t,cols*CellBytes)) return 0;
    return saveLine(t,cols,cells,size,reverse,PackedCells);
}

static int push(int cols, const void *cells, size_t size, bool reverse, void *ctx) {
    Terminal *t = ctx;
    unsigned char packed[1024];
    if (t->limit && cols>0 && cols<=512 && size==cols*CellBytes) {
        size_t n = packRow(cells,cols,packed,sizeof packed,1);
        enum RowFormat format = PackedCells;
        // Preserve the whole first code point, including wide-cell markers.
        if (!n && cols <= 240) {
            n = packRow(cells,cols,packed,sizeof packed,sizeof(uint32_t));
            format = WidePackedCells;
        }
        if (n && n<size && reserveRow(t,size)) return saveLine(t,cols,packed,n,reverse,format);
    }
    return saveLine(t,cols,cells,size,reverse,RawCells);
}

static void unpackRow(const unsigned char *bytes, int cols, unsigned char *cell, size_t width) {
    const unsigned char *run = bytes+cols*width;
    uint32_t i = 0, end;
    while (i<cols) {
        memcpy(&end,run,sizeof end);
        for (; i<end; i++) {
            uint32_t ch = 0;
            memcpy(&ch,bytes+i*width,width);
            memcpy(cell,run,CellBytes);
            memcpy(cell,&ch,sizeof ch);
            cell += CellBytes;
        }
        run += CellBytes;
    }
}

// Replay only self-contained text and SGR rows, isolated from the live PTY and its callbacks.
static const void *historyRow(Terminal *t, Line *line) {
    if (line->packed || line->widePacked) {
        if (t->decoded != line) {
            unpackRow(line->cells,line->cols,t->unpacked,line->widePacked ? sizeof(uint32_t) : 1);
            t->decoded = line;
        }
        return t->unpacked;
    }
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
    int index = t->head + row;
    return &t->lines[index < 0 ? index+t->limit : index];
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
    t->historyRevision++;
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
    free(t->scrollRows);
    t->scrollRows = NULL;
    free(t->unpacked);
    t->unpacked = NULL;
    t->unpackedSize = 0;
    if (t->lines) {
        for (int i = 0; i < HistoryLimit; i++) {
            free(t->lines[i].cells);
            free(t->lines[i].text);
        }
        free(t->lines);
        t->lines = NULL;
    }
    t->historyRevision++;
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

void terminalReset(Terminal *t) {
    t->screenRevision++;
    vterm_screen_reset(t->screen, 1);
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
        .settermprop=property, .bell=ringBell, .sb_pushrow=push, .sb_pushpacked=pushPacked, .sb_popline=pop, .sb_clear=clearHistory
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
    terminalReset(t);
}

void terminalFree(Terminal *t) {
    clearHistory(t);
    vterm_free(t->vt);
}

void terminalResize(Terminal *t, int rows, int cols) {
    t->historyRevision++;
    t->rows = rows;
    t->cols = cols;
    vterm_set_size(t->vt, rows, cols);
}

#ifndef M4TERM_REFERENCE
extern size_t scan_rows(const char *, size_t, size_t, size_t, size_t (*)[1025]);

// The last rows-1 CRLF lines replace the scrolling region. Only a
// full-screen scroll needs the intervening rows in history.
static size_t scrollBatch(Terminal *t, const char *data, size_t length, bool *wasted) {
    VTermState *s = t->state;
    int bottom = SCROLLREGION_BOTTOM(s);
    int rows = bottom - s->scrollregion_top;
    if (rows < 2 || rows > 512 || t->cols > 65535 || t->alternate ||
        s->pos.row != bottom-1 ||
        s->lineinfo[s->pos.row].doublewidth || s->lineinfo[s->pos.row].doubleheight ||
        (!s->scrollregion_top && bottom != t->rows) ||
        s->mode.leftrightmargin || s->mode.insert || s->mode.screen ||
        s->protected_cell || s->gsingle_set || !t->vt->mode.utf8 ||
        t->vt->parser.state != NORMAL || t->vt->parser.in_esc ||
        !vterm_utf8_ready(&s->encoding[s->gl_set]) || !vterm_utf8_ready(&s->encoding_utf8))
        return 0;
    struct VTermPen initial = {.fg=s->default_fg, .bg=s->default_bg};
    if (memcmp(&s->pen,&initial,sizeof initial)) return 0;

    // A printable run that fills the screen can skip complete wrapped
    // rows. Finish the current row and let libvterm scroll it out before
    // appending the skipped history, keeping the final screen and REP state.
    size_t width = t->cols;
    if (width && (unsigned)s->pos.col < width && s->mode.autowrap && !s->scrollregion_top &&
        length >= width*(rows+2) && ascii_run(data,length) == length) {
        size_t first = s->at_phantom ? 0 : width-s->pos.col;
        // A partial final row also scrolls once. Replay exactly rows wraps.
        size_t skipped = ((length-first-1)/width-(rows-1))*width;
        if (first) vterm_input_write(t->vt,data,first);
        vterm_input_write(t->vt,data+first+skipped,length-first-skipped);
        for (size_t i=first; i<first+skipped; i+=width)
            saveLine(t,t->cols,data+i,width,false,WrappedText);
        return length;
    }
    if (s->pos.col || s->at_phantom) return 0;
    size_t offsets[1025];
    int count = (int)scan_rows(data,length,t->cols,rows,&offsets);
    *wasted = count <= rows;
    if (!count) return 0;
    if (count <= rows) return vterm_input_write(t->vt,data,offsets[count]);
    // Process the first row too: the cursor may have returned over existing text.
    vterm_input_write(t->vt,data,offsets[1]);
    int tail = count - (rows-1);
    vterm_input_write(t->vt,data+offsets[tail],offsets[count]-offsets[tail]);
    if (s->scrollregion_top) return offsets[count];
    for (int i=1; i<tail; i++) {
        // Keep CR for empty rows since zero length denotes expanded cells.
        size_t bytes = offsets[i+1]-offsets[i]-2;
        saveLine(t,t->cols,data+offsets[i],bytes ? bytes : 1,false,EncodedText);
    }
    return offsets[count];
}
#endif

enum { MissLimit = 64 };

void terminalFeed(Terminal *t, const char *data, size_t length) {
    // Even an in-place edit, wrap change or alternate-screen switch invalidates a snapshot.
    t->screenRevision++;
#ifndef M4TERM_REFERENCE
    while (length >= 2048) {
        bool wasted = false;
        size_t n = scrollBatch(t,data,length,&wasted);
        if (!n) {
            // Resume batching after a prompt, partial row or complex control line.
            const char *lf = memchr(data,'\n',length);
            if (!lf || t->alternate) break;
            n = lf-data+1;
            vterm_input_write(t->vt,data,n);
        }
        data += n;
        length -= n;
        // After many scans in a row that skipped nothing, leave a growing distance
        // before the next one. Text with long styled lines never gains from them.
        t->misses = wasted ? t->misses+(t->misses < MissLimit+6) : 0;
        size_t pause = t->misses > MissLimit ? (size_t)256 << (t->misses-MissLimit) : 0;
        if (pause && pause < length) {
            const char *lf = memchr(data+pause,'\n',length-pause);
            if (!lf) break;
            n = lf-data+1;
            vterm_input_write(t->vt,data,n);
            data += n;
            length -= n;
        }
    }
#endif
    vterm_input_write(t->vt, data, length);
    vterm_screen_flush_damage(t->screen);
}

static const VTermScreenCell *scrollCell(Terminal *t, Line *line, int col) {
    if (line->cols>ScrollCols || (!line->packed && !line->encoded)) return NULL;
    if (!t->scrollRows && !col) t->scrollRows = calloc(ScrollSlots,sizeof(struct ScrollRow));
    if (!t->scrollRows) return NULL;
    struct ScrollRow *slot = &t->scrollRows[(line-t->lines) % ScrollSlots];
    if (slot->source != line) {
        // The renderer visits column zero first. A single random lookup need not fill the cache.
        if (col) return NULL;
        const void *row = historyRow(t,line);
        for (int i=0; i<line->cols; i++)
            vterm_history_cell(row,i,line->cols,line->reverse,&slot->cells[i]);
        slot->source = line;
    }
    return &slot->cells[col];
}

// Keep the live row lookup inside the renderer's cell loop.
__attribute__((always_inline)) VTermScreenCell terminalCell(Terminal *t, int row, int col) {
    Line *line = terminalHistoryLine(t,row);
    if (line) {
        if (col >= 0 && col < line->cols) {
            const VTermScreenCell *cached = scrollCell(t,line,col);
            if (cached) return *cached;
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
