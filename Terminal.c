#include "Terminal.h"
#include "vterm_internal.h"
#include <stddef.h>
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

enum RowFormat { RawCells, EncodedText, PackedCells, HalfPackedCells, WidePackedCells };
enum { PenBytes = sizeof(uint32_t) + 2*sizeof(VTermColor),
       CellBytes = VTERM_MAX_CHARS_PER_CELL*sizeof(uint32_t) + PenBytes };

// Append small records in scroll order. A retired page can serve the next
// rows without copying any live history when line lengths change.
struct RowPage {
    unsigned used, live;
    unsigned char bytes[4096 - 2*sizeof(unsigned)];
};

// Only expanded cells require word alignment. Encoded rows within a batch
// may start on any byte, including after a resize pops the last row.
static unsigned alignedEnd(unsigned end) {
    return (end+3) & ~3u;
}

static void releaseLine(Terminal *t, Line *line, bool pop) {
    if (!line->pageOffset) {
        free(line->cells);
        return;
    }
    struct RowPage *page = (void *)((unsigned char *)line->cells - line->pageOffset);
    if (pop) {
        t->page = page;
        page->used = alignedEnd(line->pageOffset);
    }
    if (!--page->live) {
        if (t->page == page) t->page = NULL;
        if (t->spare) free(page);
        else t->spare = page;
    }
}

static struct RowPage *appendPage(Terminal *t, size_t size) {
    if (size > 512) return NULL;
#ifdef M4TERM_TEST
    if (t->failHistoryPages) return NULL;
#endif
    struct RowPage *page = t->page;
    if (!page || page->used + size > sizeof *page) {
        page = t->spare ? t->spare : malloc(sizeof *page);
        if (!page) return NULL;
        t->spare = NULL;
        t->page = page;
        page->used = offsetof(struct RowPage,bytes);
        page->live = 0;
    }
    return page;
}

static void usePage(Terminal *t, Line *line, struct RowPage *page, unsigned at, unsigned size) {
    if (line->cells) releaseLine(t,line,false);
    line->pageOffset = at;
    line->cells = (unsigned char *)page + at;
    line->capacity = size;
}

static bool reserveLine(Terminal *t, Line *line, size_t size) {
    struct RowPage *page = appendPage(t,size);
    if (!page) {
        if (!line->pageOffset && size <= line->capacity) return true;
        void *p = realloc(line->pageOffset ? NULL : line->cells,size);
        if (!p) return false;
        if (line->pageOffset) releaseLine(t,line,false);
        line->cells = p;
        line->capacity = size > UINT32_MAX ? UINT32_MAX : size;
        line->pageOffset = 0;
        return true;
    }
    page->live++;
    usePage(t,line,page,page->used,size);
    page->used = alignedEnd(page->used + size);
    return true;
}

static bool ensureHistory(Terminal *t) {
    if (!t->lines) t->lines = calloc(HistoryLimit, sizeof(Line));
    return t->lines != NULL;
}

static inline int commitLine(Terminal *t, int head, Line *line, int cols) {
    if (t->decoded == line) t->decoded = NULL;
    if (t->scrollRows) t->scrollRows[head % ScrollSlots].source = NULL;
    line->textCols = 0;
    line->missedSearch = 0;
    line->cols = cols;
    return head+1 == t->limit ? 0 : head+1;
}

// A whole page can advance the viewport at once, even across multiple ring wraps.
static inline void advanceHistory(Terminal *t, int head, int rows) {
    t->head = head;
    t->historyRevision += rows;
    t->scrolled += rows;
    t->history += rows;
    if (t->history > t->limit) t->history = t->limit;
    if (t->offset && t->offset < t->history) {
        t->offset += rows;
        if (t->offset > t->history) t->offset = t->history;
    }
}

struct Batch {
    const char *data;
    const size_t *offsets;
    size_t count;
    unsigned long long after; // Follows the row that scrolls out with this number.
};

static void saveBatch(Terminal *t, const char *data, size_t count, const size_t *offsets);

static void releaseBatch(Terminal *t) {
    const struct Batch *batch = t->batch;
    t->batch = NULL;
    saveBatch(t,batch->data,batch->count,batch->offsets);
}

static int saveLine(Terminal *t, int cols, const void *cells, size_t size, bool reverse, enum RowFormat format, int used) {
    if (t->batch && t->scrolled >= t->batch->after) releaseBatch(t);
    if (!t->limit) { t->scrolled++; return 1; }
    if (!ensureHistory(t)) return 0;
    Line *line = &t->lines[t->head];
    if (!reserveLine(t,line,size)) return 0;
    line->encoded = format == EncodedText ? size : 0;
    line->packed = format == PackedCells;
    line->packedCols = used;
    line->uniform = line->packed && size == used + PenBytes;
    line->widePacked = format == WidePackedCells ? 4 : format == HalfPackedCells ? 2 : 0;
    line->reverse = reverse;
    vterm_copy_bytes(line->cells, cells, size);
    advanceHistory(t,commitLine(t,t->head,line,cols),1);
    return 1;
}

// Set by scan_rows in the start of a row that continues the one before, which has no CRLF.
#define Wrapped ((size_t)1 << (8*sizeof(size_t)-1))

static inline size_t rowStart(const size_t *offsets, size_t row) {
    return offsets[row] & ~Wrapped;
}

// Strip CRLF but retain the CR of an empty row. Zero denotes expanded cells.
static inline size_t encodedBytes(const size_t *offsets, size_t row) {
    size_t span = rowStart(offsets,row+1)-rowStart(offsets,row);
    return offsets[row+1] & Wrapped ? span : span == 2 ? 1 : span-2;
}

// The scanner already found every boundary. Copy a contiguous group once.
static void saveBatch(Terminal *t, const char *data, size_t count, const size_t *offsets) {
    if (!t->limit) { t->scrolled += count; return; }
    if (!ensureHistory(t)) return;
    size_t width = t->cols;
    for (size_t i=0; i<count; ) {
        size_t start = offsets ? rowStart(offsets,i) : i*width;
        size_t span = offsets ? rowStart(offsets,i+1)-start : width;
        struct RowPage *page = appendPage(t,span);
        if (!page) {
            saveLine(t,t->cols,data+start,offsets ? encodedBytes(offsets,i) : span,false,EncodedText,0);
            i++;
            continue;
        }
        size_t end = i+1;
        size_t room = sizeof *page - page->used;
        if (offsets) {
            while (end<count && rowStart(offsets,end+1)-start<=room) end++;
            span = rowStart(offsets,end)-start;
        } else {
            end = count-i > room/width ? i+room/width : count;
            span = (end-i)*width;
        }
        unsigned base = page->used;
        // Claim the whole group before replacing any rows from the same page.
        page->live += end-i;
        page->used = alignedEnd(base+span);
        memcpy((unsigned char *)page+base,data+start,span);
        int head = t->head;
        for (size_t j=i; j<end; j++) {
            Line *line = &t->lines[head];
            size_t at = base + (offsets ? rowStart(offsets,j)-start : (j-i)*width);
            size_t bytes = offsets ? encodedBytes(offsets,j) : width;
            usePage(t,line,page,at,bytes);
            line->encoded = line->capacity;
            line->reverse = line->packed = line->widePacked = line->uniform = false;
            line->packedCols = 0;
            head = commitLine(t,head,line,t->cols);
        }
        advanceHistory(t,head,end-i);
        i = end;
    }
}

// Only compact the current libvterm layout. A different stride or a hidden
// glyph falls back to the untouched row. The tail includes every pen byte.
static size_t packRow(const unsigned char *cells, int cols, int blank, unsigned char *out, size_t capacity, size_t width) {
    // The decoder already fills the blank suffix from the last template.
    size_t used = blank * width;
    // Keep the template fixed for each run, including its unused character slots.
    for (uint32_t i=0; i<cols; ) {
        const unsigned char *start = cells + i*CellBytes;
        if (used+CellBytes > capacity || (const void *)vterm_row_chars(cells,i) != start) return 0;
        const unsigned char *cell = start;
        do {
            uint32_t chars[2];
            memcpy(chars,cell,sizeof chars);
            if (width == 1 && (chars[0]>=128 || (chars[0] && chars[1]))) return 0;
            if (i < blank) memcpy(out+i*width,cell,width);
            i++;
            cell += CellBytes;
        } while ((int)i<blank && !memcmp(start+sizeof i,cell+sizeof i,CellBytes-sizeof i));
        // Every cell from here on is empty and has one pen.
        if ((int)i>=blank && i<cols && (start>=cells+blank*CellBytes ||
            !memcmp(start+sizeof i,cell+sizeof i,CellBytes-sizeof i))) {
            i = cols;
        }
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

static int pushPacked(int cols, int used, const void *cells, size_t size, bool reverse, void *ctx) {
    Terminal *t = ctx;
    if (cols < 3 || cols > 512 || (unsigned)used > cols || size <= (size_t)used || size >= cols*CellBytes ||
        (size-used != PenBytes && (size-used)%CellBytes)) return 0;
    if (t->limit && !reserveRow(t,cols*CellBytes)) return 0;
    return saveLine(t,cols,cells,size,reverse,PackedCells,used);
}

// Two bytes hold most characters. Then 0xffff stands for the second half of a wide one.
static int pushWide(int cols, int used, const uint32_t *text, const void *runs, size_t size, bool reverse, void *ctx) {
    Terminal *t = ctx;
    uint32_t row[512+(64+2)*CellBytes/sizeof(uint32_t)];
    if (cols < 3 || cols > 512 || (unsigned)used > cols || !size || size%CellBytes || used*sizeof *text+size > sizeof row) return 0;
    if (t->limit && !reserveRow(t,cols*CellBytes)) return 0;
    uint32_t all = 0;
    for (int i=0; i<used; i++) all |= text[i]+1;
    bool half = !(all>>16);
    size_t bytes = used*(half ? 2 : 4);
    if (half) for (int i=0; i<used; i++) ((uint16_t *)row)[i] = text[i];
    else memcpy(row,text,bytes);
    memcpy((unsigned char *)row+bytes,runs,size);
    return saveLine(t,cols,row,bytes+size,reverse,half ? HalfPackedCells : WidePackedCells,used);
}

static int push(int cols, const void *cells, size_t size, bool reverse, void *ctx) {
    Terminal *t = ctx;
    unsigned char packed[1024];
    if (t->limit && cols>0 && cols<=512 && size==cols*CellBytes) {
        int blank = cols == t->cols ? vterm_screen_saved_blank_start(t->screen,cells) : cols;
        size_t n = packRow(cells,cols,blank,packed,sizeof packed,1);
        enum RowFormat format = PackedCells;
        // Preserve the whole first code point, including wide-cell markers.
        if (!n && blank <= 240) {
            n = packRow(cells,cols,blank,packed,sizeof packed,sizeof(uint32_t));
            format = WidePackedCells;
        }
        if (n && n<size && reserveRow(t,size)) return saveLine(t,cols,packed,n,reverse,format,blank);
    }
    return saveLine(t,cols,cells,size,reverse,RawCells,0);
}

static void unpackRow(const Line *line, unsigned char *cell) {
    const unsigned char *bytes = line->cells;
    size_t width = line->widePacked ? line->widePacked : 1;
    int cols = line->cols, used = line->packedCols;
    const unsigned char *run = bytes+used*width;
    unsigned char one[CellBytes];
    if (line->uniform) {
        memset(one,0,CellBytes);
        memcpy(one,&cols,sizeof cols);
        memcpy(one+CellBytes-PenBytes,run,PenBytes);
        run = one;
    }
    uint32_t i = 0, end;
    while (i<cols) {
        memcpy(&end,run,sizeof end);
        for (; i<end; i++) {
            uint32_t ch = 0;
            uint16_t half;
            // Copies of a fixed size need no call for each cell.
            if (i>=used) ;
            else if (width==1) ch = bytes[i];
            else if (width==4) memcpy(&ch,bytes+i*4,4);
            else {
                memcpy(&half,bytes+i*2,2);
                ch = half==0xffff ? UINT32_MAX : half;
            }
            memcpy(cell,run,CellBytes);
            memcpy(cell,&ch,sizeof ch);
            cell += CellBytes;
        }
        run += CellBytes;
    }
}

// Replay only self-contained text and SGR rows, isolated from the live PTY and its callbacks.
static VTermScreen *decodeHistory(Terminal *t, Line *line) {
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
    return t->decoder->screen;
}

static const void *historyRow(Terminal *t, Line *line) {
    if (line->packed || line->widePacked) {
        if (t->decoded != line) {
            unpackRow(line,t->unpacked);
            t->decoded = line;
        }
        return t->unpacked;
    }
    if (!line->encoded) return line->cells;
    if (t->decoded != line) decodeHistory(t,line);
    return vterm_screen_row(t->decoder->screen,0);
}

Line *terminalHistoryLine(Terminal *t, int row) {
    if (row >= 0 || row < -t->history) return NULL;
    int index = t->head + row;
    return &t->lines[index < 0 ? index+t->limit : index];
}

const unsigned char *terminalAsciiRow(Terminal *t, int row, int *used, VTermScreenCell *style) {
    if (row >= 0) return vterm_screen_ascii_row(t->screen,row,used,style);
    Line *line = terminalHistoryLine(t,row);
    if (!line || line->cols != t->cols) return NULL;
    if (line->uniform) {
        *used = line->packedCols;
        vterm_history_pen((const unsigned char *)line->cells+*used,line->reverse,style);
    } else if (line->encoded && line->encoded <= t->cols) {
        // encodedBytes keeps one CR for an otherwise empty row.
        *used = line->encoded == 1 && *(const char *)line->cells == '\r' ? 0 : line->encoded;
        if (*used && ascii_run(line->cells,*used) != *used) return NULL;
        *style = (VTermScreenCell){.width=1, .fg=t->state->default_fg, .bg=t->state->default_bg};
    } else return NULL;
    return line->cells;
}

const unsigned char *terminalTextRuns(Terminal *t, int row, VTermTextRuns *runs) {
    if (row >= 0) return vterm_screen_text_runs(t->screen,row,runs);
    Line *line = terminalHistoryLine(t,row);
    if (!line || line->cols != t->cols) return NULL;
    if (line->encoded) {
        // Skip replaying cached rows that previously needed the scalar path.
        if (t->scrollRows && t->scrollRows[(line-t->lines) % ScrollSlots].source == line) return NULL;
        return vterm_screen_text_runs(decodeHistory(t,line),0,runs);
    }
    if ((!line->packed && !line->widePacked) || line->uniform) return NULL;
    // Packed history includes a final template reaching the end of the row.
    int bytes = line->widePacked ? line->widePacked : 1;
    size_t size = line->packedCols * bytes;
    *runs = (VTermTextRuns){ .saved=(const unsigned char *)line->cells+size,
        .count=(line->capacity-size)/CellBytes, .used=line->packedCols,
        .bytes=bytes, .reverse=line->reverse };
    return line->cells;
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
    releaseLine(t,line,true);
    line->cells = NULL;
    line->capacity = line->pageOffset = 0;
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
            releaseLine(t,&t->lines[i],false);
            free(t->lines[i].text);
        }
        free(t->spare);
        t->page = t->spare = NULL;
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
        .settermprop=property, .bell=ringBell, .sb_pushrow=push, .sb_pushpacked_prefix=pushPacked, .sb_pushwide=pushWide, .sb_popline=pop, .sb_clear=clearHistory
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
extern size_t scan_rows(const char *, size_t, size_t, size_t, bool, size_t (*)[1025]);

// The last rows-1 rows replace the scrolling region. Only a
// full-screen scroll needs the intervening rows in history.
// Keep the 1025 offsets and their stack probe off the short-write path.
static __attribute__((noinline)) size_t scrollBatch(Terminal *t, const char *data, size_t length, bool *wasted) {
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
        saveBatch(t,data+first,skipped/width,NULL);
        return length;
    }
    if (s->pos.col || s->at_phantom) return 0;
    size_t offsets[1025];
    int count = (int)scan_rows(data,length,t->cols,rows,s->mode.autowrap,&offsets);
    *wasted = true;
    if (!count) return 0;
    // Process the first line too: the cursor may have returned over existing text.
    int first = 1, tail = count - (rows-1);
    while (offsets[first] & Wrapped) first++;
    while (tail > first && (offsets[tail] & Wrapped)) tail--;
    size_t end = rowStart(offsets,count);
    *wasted = tail <= first;
    if (*wasted) return vterm_input_write(t->vt,data,end);
    vterm_input_write(t->vt,data,rowStart(offsets,first));
    // The rows between leave right after the ones that are on the screen now.
    struct Batch batch = {data,offsets+first,tail-first,t->scrolled+rows-1};
    if (!s->scrollregion_top) t->batch = &batch;
    vterm_input_write(t->vt,data+rowStart(offsets,tail),end-rowStart(offsets,tail));
    if (t->batch) releaseBatch(t);
    return end;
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
            // A fallback row with combining marks is already expanded after column zero.
            const void *rowCells = line->widePacked && t->decoded == line ? t->unpacked : historyRow(t,line);
            vterm_history_cell(rowCells,col,line->cols,line->reverse,&cell);
            return cell;
        }
    } else if (row >= 0) {
        VTermScreenCell cell = {0};
        if (vterm_screen_get_cell(t->screen, (VTermPos){row,col}, &cell)) return cell;
    }
    return blank(t);
}
