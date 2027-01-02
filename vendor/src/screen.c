#include "vterm_internal.h"

#include <stdatomic.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>

#include "rect.h"
#include "utf8.h"

#define UNICODE_SPACE 0x20
#define UNICODE_LINEFEED 0x0a

#undef DEBUG_REFLOW

/* State of the pen at some moment in time, also used in a cell */
typedef struct
{
  /* After the bitfield */
  VTermColor   fg, bg;

  unsigned int bold      : 1;
  unsigned int underline : 2;
  unsigned int italic    : 1;
  unsigned int blink     : 1;
  unsigned int reverse   : 1;
  unsigned int conceal   : 1;
  unsigned int strike    : 1;
  unsigned int font      : 4; /* 0 to 9 */
  unsigned int small     : 1;
  unsigned int baseline  : 2;

  /* Extra state storage that isn't strictly pen-related */
  unsigned int protected_cell : 1;
  unsigned int dwl            : 1; /* on a DECDWL or DECDHL line */
  unsigned int dhl            : 2; /* on a DECDHL line (1=top 2=bottom) */
} ScreenPen;

/* Internal representation of a screen cell */
typedef struct
{
  uint32_t chars[VTERM_MAX_CHARS_PER_CELL];
  ScreenPen pen;
} ScreenCell;

enum { SavedPens = 64 };

typedef struct {
  ScreenPen blank, ink;
  int used;
  bool valid, clean_suffix;
  unsigned char plain; // Bytes for each character of a compact row: one, or four beyond ASCII
  unsigned char runs;
  uint64_t stamp;
} RowTail;

struct VTermScreen
{
  // Physical row index follows order[] through full-width scrolls.
  // When valid, cells from used onward are blank with this pen.
  // shortcut: rows beyond 128 use full erase. Expand only for measured tall-screen workloads.
  RowTail tail[VTERM_TRACKED_ROWS];
  VTerm *vt;
  VTermState *state;

  const VTermScreenCallbacks *callbacks;
  void *cbdata;

  VTermDamageSize damage_merge;
  /* start_row == -1 => no damage */
  VTermRect damaged;
  VTermRect pending_scrollrect;
  int pending_scroll_downward, pending_scroll_rightward;

  int rows;
  int cols;

  unsigned int global_reverse : 1;
  unsigned int reflow : 1;

  /* Primary and Altscreen. buffers[1] is lazily allocated as needed */
  ScreenCell *buffers[2];

  /* buffer will == buffers[0] or buffers[1], depending on altscreen */
  ScreenCell *buffer;
  /* Which row of the buffer holds each screen row, and as much room to rotate them.
   * A scroll over the full width moves these numbers instead of the cells. */
  int *orders[2];
  int *order;

  /* buffer for a single screen row used in scrollback storage callbacks */
  VTermScreenCell *sb_buffer;

  ScreenPen pen;
};

static void touch_row(VTermScreen *s, int row, int end)
{
  int i = s->order[row];
  if(i < VTERM_TRACKED_ROWS) {
    s->tail[i].stamp = 0;
    if(end > s->tail[i].used)
      s->tail[i].used = end;
  }
}

static inline void clearcell(const VTermScreen *screen, ScreenCell *cell)
{
  cell->chars[0] = 0;
  cell->pen = screen->pen;
}

// The finished pen runs of a plain row follow room for all of its characters.
static inline size_t runs_at(const VTermScreen *screen, const RowTail *tail)
{
  return (size_t)screen->cols * tail->plain;
}

// Store a prefix of characters and finished pen runs in the row itself until cells are needed.
// Expand backwards so no cell destroys a byte we have yet to read.
static __attribute__((noinline)) void expand_row(VTermScreen *screen, int index)
{
  RowTail *tail = &screen->tail[index];
  ScreenCell *cells = screen->buffer + screen->cols * index;
  const unsigned char *text = (const unsigned char *)cells;
  ScreenCell previous[SavedPens];
  if(tail->runs)
    memcpy(previous, text + runs_at(screen, tail), tail->runs * sizeof *previous);
  if(!tail->clean_suffix)
    for(int i = screen->cols-1; i >= tail->used; i--)
      cells[i] = (ScreenCell){ .pen = tail->blank };
  int end = tail->used;
  ScreenPen pen = tail->ink;
  for(int n = tail->runs; n >= 0; n--) {
    int start = n ? previous[n-1].chars[0] : 0;
    for(int i = end-1; i >= start; i--)
      cells[i] = (ScreenCell){ .chars = { tail->plain == 1 ? text[i] : ((const uint32_t *)text)[i] }, .pen = pen };
    if(n) pen = previous[n-1].pen;
    end = start;
  }
  tail->runs = 0;
  tail->plain = 0;
}

static void clear_tails(VTermScreen *screen)
{
  for(int i = 0; i < VTERM_TRACKED_ROWS; i++)
    if(screen->tail[i].plain)
      expand_row(screen, i);
  memset(screen->tail, 0, sizeof screen->tail);
}

static inline ScreenCell *getcell(const VTermScreen *screen, int row, int col)
{
  if(row < 0 || row >= screen->rows)
    return NULL;
  if(col < 0 || col >= screen->cols)
    return NULL;
  int index = screen->order[row];
  if(index < VTERM_TRACKED_ROWS && screen->tail[index].plain)
    expand_row((VTermScreen *)screen, index);
  return screen->buffer + screen->cols * index + col;
}

static int *new_order(VTermScreen *screen, int rows)
{
  int *order = vterm_allocator_malloc(screen->vt, sizeof(int) * 2 * rows);
  for(int row = 0; row < rows; row++)
    order[row] = row;
  return order;
}

static ScreenCell *alloc_buffer(VTermScreen *screen, int rows, int cols)
{
  ScreenCell *new_buffer = vterm_allocator_malloc(screen->vt, sizeof(ScreenCell) * rows * cols);

  for(int row = 0; row < rows; row++) {
    for(int col = 0; col < cols; col++) {
      clearcell(screen, &new_buffer[row * cols + col]);
    }
  }

  return new_buffer;
}

static void merge_damage(VTermScreen *screen, VTermRect rect)
{
  VTermRect emit;

  switch(screen->damage_merge) {
  case VTERM_DAMAGE_CELL:
    /* Always emit damage event */
    emit = rect;
    break;

  case VTERM_DAMAGE_ROW:
    /* Emit damage longer than one row. Try to merge with existing damage in
     * the same row */
    if(rect.end_row > rect.start_row + 1) {
      // Bigger than 1 line - flush existing, emit this
      vterm_screen_flush_damage(screen);
      emit = rect;
    }
    else if(screen->damaged.start_row == -1) {
      // None stored yet
      screen->damaged = rect;
      return;
    }
    else if(rect.start_row == screen->damaged.start_row) {
      // Merge with the stored line
      if(screen->damaged.start_col > rect.start_col)
        screen->damaged.start_col = rect.start_col;
      if(screen->damaged.end_col < rect.end_col)
        screen->damaged.end_col = rect.end_col;
      return;
    }
    else {
      // Emit the currently stored line, store a new one
      emit = screen->damaged;
      screen->damaged = rect;
    }
    break;

  case VTERM_DAMAGE_SCREEN:
  case VTERM_DAMAGE_SCROLL:
    /* Never emit damage event */
    if(screen->damaged.start_row == -1)
      screen->damaged = rect;
    else {
      rect_expand(&screen->damaged, &rect);
    }
    return;

  default:
    DEBUG_LOG("TODO: Maybe merge damage for level %d\n", screen->damage_merge);
    return;
  }

  if(screen->callbacks && screen->callbacks->damage)
    (*screen->callbacks->damage)(emit, screen->cbdata);
}

static inline __attribute__((always_inline)) void damagerect(VTermScreen *screen, VTermRect rect)
{
  if(screen->callbacks && screen->callbacks->damage)
    merge_damage(screen, rect);
}

static void damagescreen(VTermScreen *screen)
{
  VTermRect rect = {
    .start_row = 0,
    .end_row   = screen->rows,
    .start_col = 0,
    .end_col   = screen->cols,
  };

  damagerect(screen, rect);
}

static int putglyph(VTermGlyphInfo *info, VTermPos pos, void *user)
{
  VTermScreen *screen = user;
  ScreenCell *cell = getcell(screen, pos.row, pos.col);

  if(!cell)
    return 0;

  int i;
  for(i = 0; i < VTERM_MAX_CHARS_PER_CELL && info->chars[i]; i++) {
    cell->chars[i] = info->chars[i];
    cell->pen = screen->pen;
  }
  if(i < VTERM_MAX_CHARS_PER_CELL)
    cell->chars[i] = 0;

  VTermRect rect = {
    .start_row = pos.row,
    .end_row   = pos.row+1,
    .start_col = pos.col,
    .end_col   = pos.col+info->width,
  };

  touch_row(screen, pos.row, pos.col + (info->width > 0 ? info->width : 1));
  cell->pen.protected_cell = info->protected_cell;
  cell->pen.dwl            = info->dwl;
  cell->pen.dhl            = info->dhl;

  // The second half of a wide character has the same pen.
  for(int col = 1; col < info->width && pos.col + col < screen->cols; col++) {
    ScreenCell *half = getcell(screen, pos.row, pos.col + col);
    half->chars[0] = (uint32_t)-1;
    half->pen = cell->pen;
  }

  damagerect(screen, rect);

  return 1;
}

// ANSI 30–37 and 40–47 have bright variants 60 higher. Only a foreground
// change can replace the intermediate brightening of SGR 1.
__attribute__((always_inline)) bool vterm_screen_color(VTermState *state, int code, bool bold)
{
  VTermScreen *screen = state->vt->screen;
  bool bright = code >= 90;
  if(bright) code -= 60;
  bool bg = code >= 40;
  unsigned index = code - (bg ? 40 : 30);
  if(index > 7 || (bold && bg)) return false;
  if(bold) screen->pen.bold = state->pen.bold = 1;
  if(bright || (!bg && state->pen.bold && state->bold_is_highbright)) index += 8;
  VTermColor *color = bg ? &state->pen.bg : &state->pen.fg;
  vterm_color_indexed(color, index);
  if(bg) screen->pen.bg = *color;
  else screen->pen.fg = *color;
  return true;
}

// What the twelve attribute callbacks of a reset do, at once.
int vterm_screen_resetpen(VTermState *state)
{
  VTermScreen *screen = state->vt->screen;
  if(!screen || state->cbdata != screen)
    return 0;
  state->pen = (struct VTermPen){ .fg = state->default_fg, .bg = state->default_bg };
  screen->pen = (ScreenPen){ .fg = state->default_fg, .bg = state->default_bg };
  return 1;
}

// Keep the finished pen run that ends at used. Fails when the row has no room left.
static inline __attribute__((always_inline)) bool save_run(const VTermScreen *screen, RowTail *tail, unsigned char *text)
{
  // Reserve the last two templates for the active pen and erased suffix.
  size_t at = runs_at(screen, tail) + tail->runs*sizeof(ScreenCell);
  if(tail->runs >= SavedPens || at + 3*sizeof(ScreenCell) > screen->cols*sizeof(ScreenCell))
    return false;
  ScreenCell run = { .chars = { tail->used }, .pen = tail->ink };
  memcpy(text + at, &run, sizeof run);
  tail->runs++;
  tail->clean_suffix = false;
  return true;
}

// A tab or cursor move leaves blank cells before the next text. Zero bytes keep them compact.
static __attribute__((noinline)) bool fill_gap(const VTermScreen *screen, RowTail *tail, unsigned char *text, int col)
{
  if(!tail->valid || (!tail->plain && tail->used))
    return false;
  if(tail->used && memcmp(&tail->ink, &tail->blank, sizeof tail->ink) && !save_run(screen, tail, text))
    return false;
  if(!tail->plain) tail->clean_suffix = tail->plain = 1;
  tail->ink = tail->blank;
  memset(text + tail->used*tail->plain, 0, (col - tail->used)*tail->plain);
  tail->used = col;
  return true;
}

// Whether text with this pen can go into the plain row at col. Finishes the last run for it.
static inline __attribute__((always_inline)) bool join_row(const VTermScreen *screen, RowTail *tail, unsigned char *text, int col, const ScreenPen *pen)
{
  if((col > tail->used && !fill_gap(screen, tail, text, col)) || !tail->plain || (tail->runs && col != tail->used))
    return false;
  return !memcmp(&tail->ink, pen, sizeof *pen) || (col == tail->used && save_run(screen, tail, text));
}

// Give each character of a plain row four bytes, so that it can hold any single one.
static bool widen_row(const VTermScreen *screen, RowTail *tail, unsigned char *text)
{
  size_t at = screen->cols * sizeof(uint32_t), runs = tail->runs * sizeof(ScreenCell);
  if(at + runs + 2*sizeof(ScreenCell) > screen->cols*sizeof(ScreenCell))
    return false;
  memmove(text + at, text + screen->cols, runs);
  for(int i = tail->used; i--; )
    ((uint32_t *)text)[i] = text[i];
  tail->plain = 4;
  return true;
}

// A single pen and damage rectangle for a run on one normal-width row.
int vterm_put_ascii(VTermState *state, const char *bytes, size_t len)
{
  VTermScreen *screen = state->vt->screen;
  VTermPos p = state->pos;
  if(!screen || state->cbdata != screen || (unsigned)p.row >= (unsigned)screen->rows ||
     (unsigned)p.col >= (unsigned)screen->cols || state->lineinfo[p.row].doublewidth ||
     state->lineinfo[p.row].doubleheight)
    return 0;
  size_t room = screen->cols - p.col;
  size_t span = len < room ? len : room;
  int n = 1; // on_text already checked the first byte
  if(span >= 8) {
    // Check a short style run before calling the full scanner. Both Mac
    // targets are little-endian. Carries and borrows only propagate
    // beyond an already invalid byte.
    uint64_t word;
    memcpy(&word, bytes, sizeof word);
    const uint64_t ones = UINT64_C(0x0101010101010101);
    uint64_t stop = (word | (word - 32*ones) | (word + ones)) & (128*ones);
    n = stop ? __builtin_ctzll(stop) / 8 : 8 + ascii_run(bytes+8, span-8);
  }
  else
    while(n < span && (unsigned char)(bytes[n]-' ') < 95) n++;
  if(!n || (n < len && (bytes[n] & 0x80))) return 0;
  ScreenPen pen = screen->pen;
  pen.protected_cell = state->protected_cell;
  pen.dwl = pen.dhl = 0;
  int index = screen->order[p.row];
  if(!pen.conceal && index < VTERM_TRACKED_ROWS && screen->cols >= 3 && screen->cols <= 512) {
    RowTail *tail = &screen->tail[index];
    unsigned char *text = (unsigned char *)(screen->buffer + screen->cols * index);
    bool compact = n == screen->cols || (tail->valid && !p.col && n >= tail->used);
    if(compact) {
      // Newly packed text only overwrites cells inside its own prefix.
      if(!tail->plain) tail->clean_suffix = true;
      tail->plain = 1;
      tail->runs = 0;
    }
    else
      compact = join_row(screen, tail, text, p.col, &pen);
    if(compact) {
      if(tail->plain == 1)
        vterm_copy_bytes(text + p.col, bytes, n);
      else
        for(int i = 0; i < n; i++) ((uint32_t *)text)[p.col + i] = (unsigned char)bytes[i];
      tail->ink = pen;
      tail->valid = true;
      if(tail->used < p.col+n || n == screen->cols) tail->used = p.col+n;
      tail->stamp = 0;
      damagerect(screen, (VTermRect){p.row, p.row+1, p.col, p.col+n});
      return n;
    }
  }
  ScreenCell *cell = getcell(screen, p.row, p.col);
  for(int i = 0; i < n; i++) {
    cell[i].chars[0] = bytes[i];
    cell[i].chars[1] = 0;
    cell[i].pen = pen;
  }
  touch_row(screen, p.row, p.col+n);
  damagerect(screen, (VTermRect){p.row, p.row+1, p.col, p.col+n});
  return n;
}

// Below U+0483 only U+0300–036F combine. The caller already removed controls.
static inline int narrow(uint32_t c)
{
  return c < 0x300 || c - 0x370 < 0x483 - 0x370;
}

// Writes characters of one or two columns up to the end of the row and moves the
// cursor. Returns how many. Wraps, clusters and zero width stay with the caller.
int vterm_put_run(VTermState *state, const uint32_t *points, int count)
{
  VTermScreen *screen = state->vt->screen;
  VTermPos p = state->pos;
  if(!screen || state->cbdata != screen || state->at_phantom || state->mode.insert ||
     state->lineinfo[p.row].doublewidth || state->lineinfo[p.row].doubleheight)
    return 0;
  #define COLUMNS(c) ((c) < 0x483 ? narrow(c) : vterm_unicode_columns(c))
  int n = 0, col = p.col, last = col, width = COLUMNS(points[0]);
  if(!width || col + width > screen->cols || (count > 1 && !COLUMNS(points[1])))
    return 0;
  ScreenPen pen = screen->pen;
  pen.protected_cell = state->protected_cell;
  pen.dwl = pen.dhl = 0;
  int index = screen->order[p.row];
  RowTail *tail = index < VTERM_TRACKED_ROWS ? &screen->tail[index] : NULL;
  uint32_t *text = (uint32_t *)(screen->buffer + screen->cols * index);
  bool compact = tail && (tail->plain || !tail->used) && !pen.conceal && screen->cols >= 3 && screen->cols <= 512;
  if(compact) {
    if(tail->valid && !tail->used && !col) {
      if(!tail->plain) tail->clean_suffix = true;
      tail->plain = 4;
      tail->runs = 0;
    }
    else
      compact = join_row(screen, tail, (unsigned char *)text, col, &pen) &&
                (tail->plain == 4 || widen_row(screen, tail, (unsigned char *)text));
  }
  ScreenCell *cells = compact ? NULL : getcell(screen, p.row, 0);
  while(col + width <= screen->cols) {
    // The fifth character must not combine with the fourth.
    if(compact && width == 1 && count - n > 4 && screen->cols - col >= 4 &&
       (narrow(points[n+1]) & narrow(points[n+2]) & narrow(points[n+3]) & narrow(points[n+4]))) {
      memcpy(text + col, points + n, 4*sizeof(uint32_t));
      col += 4;
      last = col - 1;
      n += 4;
      continue;
    }
    int next = n + 1 < count ? COLUMNS(points[n+1]) : -1;
    if(!next)
      break;
    if(compact) {
      text[col] = points[n++];
      if(width == 2)
        text[col+1] = (uint32_t)-1;
    }
    else {
      ScreenCell *cell = cells + col;
      cell->chars[0] = points[n++];
      cell->chars[1] = 0;
      cell->pen = pen;
      if(width == 2) {
        cell[1].chars[0] = (uint32_t)-1;
        cell[1].pen = pen;
      }
    }
    last = col;
    col += width;
    if(next < 0)
      break;
    width = next;
  }
  #undef COLUMNS
  if(compact)
    tail->ink = pen;
  touch_row(screen, p.row, col);
  damagerect(screen, (VTermRect){p.row, p.row+1, p.col, col});
  if(n == count) {
    state->combine_chars[0] = points[n-1];
    state->combine_chars[1] = 0;
    state->combine_width = col - last;
    state->combine_pos = (VTermPos){p.row, last};
  }
  // As for single characters, the cursor stays on the one that fills the row.
  if(col < screen->cols)
    state->pos.col = col;
  else {
    state->pos.col = last;
    if(state->mode.autowrap)
      state->at_phantom = 1;
  }
  return n;
}

static void sb_pushline_from_row(VTermScreen *screen, int row)
{
  int index = screen->order[row];
  if(index < VTERM_TRACKED_ROWS && screen->tail[index].plain == 4) {
    RowTail *tail = &screen->tail[index];
    if(screen->callbacks->sb_pushwide) {
      uint32_t *text = (uint32_t *)(screen->buffer + screen->cols * index);
      ScreenCell *runs = (ScreenCell *)(text + screen->cols);
      int count = tail->runs;
      tail->clean_suffix = false;
      bool full = tail->used == screen->cols;
      if(tail->used && !full && memcmp(&tail->ink, &tail->blank, sizeof tail->ink))
        runs[count++] = (ScreenCell){ .chars = { tail->used }, .pen = tail->ink };
      runs[count++] = (ScreenCell){ .chars = { screen->cols }, .pen = full ? tail->ink : tail->blank };
      if(screen->callbacks->sb_pushwide(screen->cols, tail->used, text, runs, count*sizeof *runs, screen->global_reverse, screen->cbdata))
        return;
    }
  }
  else if(index < VTERM_TRACKED_ROWS && screen->tail[index].plain &&
     (screen->callbacks->sb_pushpacked_prefix || screen->callbacks->sb_pushpacked)) {
    RowTail *tail = &screen->tail[index];
    int cols = screen->cols;
    unsigned char *text = (unsigned char *)(screen->buffer + cols * index);
    tail->clean_suffix = false;
    // Place just the text before the saved runs at cols. This row is about
    // to leave the screen, but a declined callback still needs its original.
    int used = screen->callbacks->sb_pushpacked_prefix ? tail->used : cols;
    unsigned char *start = text;
    if(tail->runs && used < cols) {
      text += cols - used;
      if(cols - used >= used) vterm_copy_bytes(text, start, used);
      else memmove(text, start, used);
    }
    else if(used > tail->used) memset(text + tail->used, 0, used - tail->used);
    size_t size = used + tail->runs*sizeof(ScreenCell);
    ScreenCell run = { .chars = { cols }, .pen = tail->used ? tail->ink : tail->blank };
    if(tail->used && tail->used < cols && memcmp(&tail->ink, &tail->blank, sizeof tail->ink)) {
      run.chars[0] = tail->used;
      memcpy(text + size, &run, sizeof run);
      size += sizeof run;
      run = (ScreenCell){ .chars = { cols }, .pen = tail->blank };
    }
    if(size == used && screen->callbacks->sb_pushpacked_prefix) {
      memcpy(text + size, &run.pen, sizeof run.pen);
      size += sizeof run.pen;
    }
    else {
      memcpy(text + size, &run, sizeof run);
      size += sizeof run;
    }
    if(screen->callbacks->sb_pushpacked_prefix) {
      if(screen->callbacks->sb_pushpacked_prefix(cols, used, text, size, screen->global_reverse, screen->cbdata))
        return;
      if(text != start && cols - used < used) memmove(start, text, used);
    }
    else if(screen->callbacks->sb_pushpacked(cols, text, size, screen->global_reverse, screen->cbdata))
      return;
  }
  if(screen->callbacks->sb_pushrow) {
    screen->callbacks->sb_pushrow(screen->cols, getcell(screen,row,0),
        sizeof(ScreenCell)*screen->cols, screen->global_reverse, screen->cbdata);
    return;
  }
  VTermPos pos = { .row = row };
  for(pos.col = 0; pos.col < screen->cols; pos.col++)
    vterm_screen_get_cell(screen, pos, screen->sb_buffer + pos.col);

  (screen->callbacks->sb_pushline)(screen->cols, screen->sb_buffer, screen->cbdata);
}

static void push_top(VTermScreen *screen, int rows)
{
  if(screen->callbacks && (screen->callbacks->sb_pushline || screen->callbacks->sb_pushrow) &&
     screen->buffer == screen->buffers[BUFIDX_PRIMARY])
    for(int row = 0; row < rows; row++)
      sb_pushline_from_row(screen, row);
}

// Full-screen line feeds advance a window into the existing double-length
// order array. Restore the base before using the spare half or changing buffers.
static void rewind_order(VTermScreen *screen)
{
  int *base = screen->orders[screen->buffer == screen->buffers[BUFIDX_ALTSCREEN]];
  if(screen->order != base) {
    memmove(base, screen->order, screen->rows * sizeof(int));
    screen->order = base;
  }
}

static int moverect_internal(VTermRect dest, VTermRect src, void *user)
{
  VTermScreen *screen = user;

  if(!dest.start_row && !dest.start_col && dest.end_col == screen->cols)
    push_top(screen, src.start_row);

#ifndef M4TERM_REFERENCE
  // The caller erases the rows that come in, so their old cells do not matter.
  if(!dest.start_col && !src.start_col && dest.end_col == screen->cols) {
    int top = dest.start_row < src.start_row ? dest.start_row : src.start_row;
    int end = dest.end_row > src.end_row ? dest.end_row : src.end_row;
    rewind_order(screen);
    int *order = screen->order, *spare = order + screen->rows;
    memcpy(spare, order + top, (end - top) * sizeof(int));
    memcpy(order + dest.start_row, spare + (src.start_row - top), (src.end_row - src.start_row) * sizeof(int));
    if(src.start_row > dest.start_row)
      memcpy(order + dest.end_row, spare, (end - dest.end_row) * sizeof(int));
    else
      memcpy(order + top, spare + (src.end_row - top), (dest.start_row - top) * sizeof(int));
    return 1;
  }
#endif
  clear_tails(screen);
  int cols = src.end_col - src.start_col;
  int downward = src.start_row - dest.start_row;

  int init_row, test_row, inc_row;
  if(downward < 0) {
    init_row = dest.end_row - 1;
    test_row = dest.start_row - 1;
    inc_row  = -1;
  }
  else {
    init_row = dest.start_row;
    test_row = dest.end_row;
    inc_row  = +1;
  }

  for(int row = init_row; row != test_row; row += inc_row)
    memmove(getcell(screen, row, dest.start_col),
            getcell(screen, row + downward, src.start_col),
            cols * sizeof(ScreenCell));

  return 1;
}

static int moverect_user(VTermRect dest, VTermRect src, void *user)
{
  VTermScreen *screen = user;

  if(screen->callbacks && screen->callbacks->moverect) {
    if(screen->damage_merge != VTERM_DAMAGE_SCROLL)
      // Avoid an infinite loop
      vterm_screen_flush_damage(screen);

    if((*screen->callbacks->moverect)(dest, src, screen->cbdata))
      return 1;
  }

  damagerect(screen, dest);

  return 1;
}

static int erase_internal(VTermRect rect, int selective, void *user)
{
  VTermScreen *screen = user;

  for(int row = rect.start_row; row < screen->state->rows && row < rect.end_row; row++) {
    if(row < 0 || row >= screen->rows) continue;
    const VTermLineInfo *info = vterm_state_get_lineinfo(screen->state, row);
    int end = rect.end_col < screen->cols ? rect.end_col : screen->cols;
    if(rect.start_col < 0 || rect.start_col >= end) continue;
    ScreenPen blank = {
      .fg = screen->pen.fg, .bg = screen->pen.bg,
      .dwl = info->doublewidth, .dhl = info->doubleheight,
    };
    int index = screen->order[row];
    if(index < VTERM_TRACKED_ROWS && screen->tail[index].plain && !selective && end == screen->cols) {
      RowTail *tail = &screen->tail[index];
      if(!rect.start_col) tail->runs = 0, tail->plain = 1;
      if((!tail->runs || rect.start_col >= tail->used) &&
         (rect.start_col <= tail->used || !memcmp(&tail->blank, &blank, sizeof blank))) {
        tail->clean_suffix = false;
        if(tail->used > rect.start_col) tail->used = rect.start_col;
        tail->blank = blank;
        tail->stamp = 0;
        continue;
      }
    }
    ScreenCell *cell = getcell(screen,row,rect.start_col);
    if(index < VTERM_TRACKED_ROWS) {
      RowTail *tail = &screen->tail[index];
      tail->stamp = 0;
      if(selective || end != screen->cols) {
        tail->valid = 0;
      } else {
        if(tail->valid && !memcmp(&tail->blank, &blank, sizeof blank)) {
          if (end > tail->used) end = tail->used;
        }
        tail->valid = 1;
        tail->blank = blank;
        tail->used = rect.start_col;
      }
    }
    for(int col = rect.start_col; col < end; col++, cell++) {

      if(selective && cell->pen.protected_cell)
        continue;

      cell->chars[0] = 0;
      cell->pen = blank;
    }
  }

  return 1;
}

static int erase_user(VTermRect rect, int selective, void *user)
{
  VTermScreen *screen = user;

  damagerect(screen, rect);

  return 1;
}

static int erase(VTermRect rect, int selective, void *user)
{
  erase_internal(rect, selective, user);
  return erase_user(rect, 0, user);
}

static void scroll_internal(VTermScreen *screen, VTermRect rect, int downward, int rightward)
{
#ifndef M4TERM_REFERENCE
  // Most line feeds move a full-width region up one row and clear its last line.
  int top = rect.start_row, last = rect.end_row - 1;
  if(downward == 1 && !rightward && !rect.start_col && rect.end_col == screen->cols && top < last) {
    if(!top) push_top(screen, 1);
    int *order = screen->order;
    int index = order[top];
    if(!top && rect.end_row == screen->rows) {
      screen->order++;
      screen->order[last] = index;
      int *base = screen->orders[screen->buffer == screen->buffers[BUFIDX_ALTSCREEN]];
      if(screen->order == base + screen->rows) rewind_order(screen);
    }
    else {
      memmove(order + top, order + top + 1, (last - top) * sizeof(int));
      order[last] = index;
    }
    if(index < VTERM_TRACKED_ROWS && screen->tail[index].plain) {
      RowTail *row = &screen->tail[index];
      row->runs = row->used = row->stamp = 0;
      row->clean_suffix = false;
      row->plain = 1;
      row->blank = (ScreenPen){ .fg = screen->pen.fg, .bg = screen->pen.bg };
    }
    else
      erase_internal((VTermRect){last,rect.end_row,0,screen->cols}, 0, screen);
    return;
  }
#endif
  vterm_scroll_rect(rect, downward, rightward, moverect_internal, erase_internal, screen);
}

static int scrollrect(VTermRect rect, int downward, int rightward, void *user)
{
  VTermScreen *screen = user;

  if(screen->damage_merge != VTERM_DAMAGE_SCROLL) {
    scroll_internal(screen, rect, downward, rightward);
    vterm_screen_flush_damage(screen);

    if(screen->callbacks && (screen->callbacks->moverect || screen->callbacks->damage))
      vterm_scroll_rect(rect, downward, rightward,
          moverect_user, erase_user, screen);

    return 1;
  }

  if(screen->damaged.start_row != -1 &&
     !rect_intersects(&rect, &screen->damaged)) {
    vterm_screen_flush_damage(screen);
  }

  if(screen->pending_scrollrect.start_row == -1) {
    screen->pending_scrollrect = rect;
    screen->pending_scroll_downward  = downward;
    screen->pending_scroll_rightward = rightward;
  }
  else if(rect_equal(&screen->pending_scrollrect, &rect) &&
     ((screen->pending_scroll_downward  == 0 && downward  == 0) ||
      (screen->pending_scroll_rightward == 0 && rightward == 0))) {
    screen->pending_scroll_downward  += downward;
    screen->pending_scroll_rightward += rightward;
  }
  else {
    vterm_screen_flush_damage(screen);

    screen->pending_scrollrect = rect;
    screen->pending_scroll_downward  = downward;
    screen->pending_scroll_rightward = rightward;
  }

  scroll_internal(screen, rect, downward, rightward);

  if(screen->damaged.start_row == -1)
    return 1;

  if(rect_contains(&rect, &screen->damaged)) {
    /* Scroll region entirely contains the damage; just move it */
    vterm_rect_move(&screen->damaged, -downward, -rightward);
    rect_clip(&screen->damaged, &rect);
  }
  /* There are a number of possible cases here, but lets restrict this to only
   * the common case where we might actually gain some performance by
   * optimising it. Namely, a vertical scroll that neatly cuts the damage
   * region in half.
   */
  else if(rect.start_col <= screen->damaged.start_col &&
          rect.end_col   >= screen->damaged.end_col &&
          rightward == 0) {
    if(screen->damaged.start_row >= rect.start_row &&
       screen->damaged.start_row  < rect.end_row) {
      screen->damaged.start_row -= downward;
      if(screen->damaged.start_row < rect.start_row)
        screen->damaged.start_row = rect.start_row;
      if(screen->damaged.start_row > rect.end_row)
        screen->damaged.start_row = rect.end_row;
    }
    if(screen->damaged.end_row >= rect.start_row &&
       screen->damaged.end_row  < rect.end_row) {
      screen->damaged.end_row -= downward;
      if(screen->damaged.end_row < rect.start_row)
        screen->damaged.end_row = rect.start_row;
      if(screen->damaged.end_row > rect.end_row)
        screen->damaged.end_row = rect.end_row;
    }
  }
  else {
    DEBUG_LOG("TODO: Just flush and redo damaged=" STRFrect " rect=" STRFrect "\n",
        ARGSrect(screen->damaged), ARGSrect(rect));
  }

  return 1;
}

static int movecursor(VTermPos pos, VTermPos oldpos, int visible, void *user)
{
  VTermScreen *screen = user;

  if(screen->callbacks && screen->callbacks->movecursor)
    return (*screen->callbacks->movecursor)(pos, oldpos, visible, screen->cbdata);

  return 0;
}

static int setpenattr(VTermAttr attr, VTermValue *val, void *user)
{
  VTermScreen *screen = user;

  switch(attr) {
  case VTERM_ATTR_BOLD:
    screen->pen.bold = val->boolean;
    return 1;
  case VTERM_ATTR_UNDERLINE:
    screen->pen.underline = val->number;
    return 1;
  case VTERM_ATTR_ITALIC:
    screen->pen.italic = val->boolean;
    return 1;
  case VTERM_ATTR_BLINK:
    screen->pen.blink = val->boolean;
    return 1;
  case VTERM_ATTR_REVERSE:
    screen->pen.reverse = val->boolean;
    return 1;
  case VTERM_ATTR_CONCEAL:
    screen->pen.conceal = val->boolean;
    return 1;
  case VTERM_ATTR_STRIKE:
    screen->pen.strike = val->boolean;
    return 1;
  case VTERM_ATTR_FONT:
    screen->pen.font = val->number;
    return 1;
  case VTERM_ATTR_FOREGROUND:
    screen->pen.fg = val->color;
    return 1;
  case VTERM_ATTR_BACKGROUND:
    screen->pen.bg = val->color;
    return 1;
  case VTERM_ATTR_SMALL:
    screen->pen.small = val->boolean;
    return 1;
  case VTERM_ATTR_BASELINE:
    screen->pen.baseline = val->number;
    return 1;

  case VTERM_N_ATTRS:
    return 0;
  }

  return 0;
}

static int settermprop(VTermProp prop, VTermValue *val, void *user)
{
  VTermScreen *screen = user;

  switch(prop) {
  case VTERM_PROP_ALTSCREEN:
    if(val->boolean && !screen->buffers[BUFIDX_ALTSCREEN])
      return 0;

    clear_tails(screen);
    rewind_order(screen);
    screen->buffer = val->boolean ? screen->buffers[BUFIDX_ALTSCREEN] : screen->buffers[BUFIDX_PRIMARY];
    screen->order = screen->orders[val->boolean ? BUFIDX_ALTSCREEN : BUFIDX_PRIMARY];
    /* only send a damage event on disable; because during enable there's an
     * erase that sends a damage anyway
     */
    if(!val->boolean)
      damagescreen(screen);
    break;
  case VTERM_PROP_REVERSE:
    vterm_screen_invalidate_colors(screen);
    screen->global_reverse = val->boolean;
    damagescreen(screen);
    break;
  default:
    ; /* ignore */
  }

  if(screen->callbacks && screen->callbacks->settermprop)
    return (*screen->callbacks->settermprop)(prop, val, screen->cbdata);

  return 1;
}

static int bell(void *user)
{
  VTermScreen *screen = user;

  if(screen->callbacks && screen->callbacks->bell)
    return (*screen->callbacks->bell)(screen->cbdata);

  return 0;
}

/* How many cells are non-blank
 * Returns the position of the first blank cell in the trailing blank end */
static int line_popcount(ScreenCell *buffer, int row, int rows, int cols)
{
  int col = cols - 1;
  while(col >= 0 && buffer[row * cols + col].chars[0] == 0)
    col--;
  return col + 1;
}

#define REFLOW (screen->reflow && bufidx == BUFIDX_PRIMARY)

static void resize_buffer(VTermScreen *screen, int bufidx, int new_rows, int new_cols, bool active, VTermStateFields *statefields)
{
  int old_rows = screen->rows;
  int old_cols = screen->cols;

  ScreenCell *old_buffer = screen->buffers[bufidx];
  VTermLineInfo *old_lineinfo = statefields->lineinfos[bufidx];

  ScreenCell *new_buffer = vterm_allocator_malloc(screen->vt, sizeof(ScreenCell) * new_rows * new_cols);
  VTermLineInfo *new_lineinfo = vterm_allocator_malloc(screen->vt, sizeof(new_lineinfo[0]) * new_rows);

  int old_row = old_rows - 1;
  int new_row = new_rows - 1;

  VTermPos old_cursor = statefields->pos;
  VTermPos new_cursor = { -1, -1 };

#ifdef DEBUG_REFLOW
  fprintf(stderr, "Resizing from %dx%d to %dx%d; cursor was at (%d,%d)\n",
      old_cols, old_rows, new_cols, new_rows, old_cursor.col, old_cursor.row);
#endif

  /* Keep track of the final row that is knonw to be blank, so we know what
   * spare space we have for scrolling into
   */
  int final_blank_row = new_rows;

  while(old_row >= 0) {
    int old_row_end = old_row;
    /* TODO: Stop if dwl or dhl */
    while(REFLOW && old_lineinfo && old_row > 0 && old_lineinfo[old_row].continuation)
      old_row--;
    int old_row_start = old_row;

    int width = 0;
    for(int row = old_row_start; row <= old_row_end; row++) {
      if(REFLOW && row < (old_rows - 1) && old_lineinfo[row + 1].continuation)
        width += old_cols;
      else
        width += line_popcount(old_buffer, row, old_rows, old_cols);
    }

    if(final_blank_row == (new_row + 1) && width == 0)
      final_blank_row = new_row;

    int new_height = REFLOW
      ? width ? (width + new_cols - 1) / new_cols : 1
      : 1;

    int new_row_end = new_row;
    int new_row_start = new_row - new_height + 1;

    old_row = old_row_start;
    int old_col = 0;

    int spare_rows = new_rows - final_blank_row;

    if(new_row_start < 0 && /* we'd fall off the top */
        spare_rows >= 0 && /* we actually have spare rows */
        (!active || new_cursor.row == -1 || (new_cursor.row - new_row_start) < new_rows))
    {
      /* Attempt to scroll content down into the blank rows at the bottom to
       * make it fit
       */
      int downwards = -new_row_start;
      if(downwards > spare_rows)
        downwards = spare_rows;
      int rowcount = new_rows - downwards;

#ifdef DEBUG_REFLOW
      fprintf(stderr, "  scroll %d rows +%d downwards\n", rowcount, downwards);
#endif

      memmove(&new_buffer[downwards * new_cols], &new_buffer[0],   rowcount * new_cols * sizeof(ScreenCell));
      memmove(&new_lineinfo[downwards],          &new_lineinfo[0], rowcount            * sizeof(new_lineinfo[0]));

      new_row += downwards;
      new_row_start += downwards;
      new_row_end += downwards;

      if(new_cursor.row >= 0)
        new_cursor.row += downwards;

      final_blank_row += downwards;
    }

#ifdef DEBUG_REFLOW
    fprintf(stderr, "  rows [%d..%d] <- [%d..%d] width=%d\n",
        new_row_start, new_row_end, old_row_start, old_row_end, width);
#endif

    if(new_row_start < 0) {
      // Keep the tail of a wrapped line that no longer fits on screen.
      if(!REFLOW || new_row_end < 0) {
        old_row = old_row_end;
        break;
      }
      int skip = -new_row_start * new_cols;
      old_row_start += skip / old_cols;
      old_col = skip % old_cols;
      width -= skip;
      new_row_start = 0;
      if(old_cursor.row == old_row_start && old_cursor.col < old_col)
        new_cursor = (VTermPos){0,0};
    }

    for(new_row = new_row_start, old_row = old_row_start; new_row <= new_row_end; new_row++) {
      int count = width >= new_cols ? new_cols : width;
      width -= count;

      int new_col = 0;

      while(count) {
        /* TODO: This could surely be done a lot faster by memcpy()'ing the entire range */
        new_buffer[new_row * new_cols + new_col] = old_buffer[old_row * old_cols + old_col];

        if(old_cursor.row == old_row && old_cursor.col == old_col)
          new_cursor.row = new_row, new_cursor.col = new_col;

        old_col++;
        if(old_col == old_cols) {
          old_row++;

          if(!REFLOW) {
            new_col++;
            break;
          }
          old_col = 0;
        }

        new_col++;
        count--;
      }

      if(old_cursor.row == old_row && old_cursor.col >= old_col) {
        new_cursor.row = new_row, new_cursor.col = (old_cursor.col - old_col + new_col);
        if(new_cursor.col >= new_cols)
          new_cursor.col = new_cols-1;
      }

      while(new_col < new_cols) {
        clearcell(screen, &new_buffer[new_row * new_cols + new_col]);
        new_col++;
      }

      new_lineinfo[new_row].continuation = (new_row > new_row_start);
    }

    old_row = old_row_start - 1;
    new_row = new_row_start - 1;
  }

  if(old_cursor.row <= old_row) {
    /* cursor would have moved entirely off the top of the screen; lets just
     * bring it within range */
    new_cursor.row = 0, new_cursor.col = old_cursor.col;
    if(new_cursor.col >= new_cols)
      new_cursor.col = new_cols-1;
  }

  if(active && (new_cursor.row < 0 || new_cursor.col < 0))
    new_cursor = (VTermPos){0,0};

  if(old_row >= 0 && bufidx == BUFIDX_PRIMARY) {
    /* Push spare lines to scrollback buffer */
    if(screen->callbacks && (screen->callbacks->sb_pushline || screen->callbacks->sb_pushrow))
      for(int row = 0; row <= old_row; row++)
        sb_pushline_from_row(screen, row);
    if(active)
      statefields->pos.row -= (old_row + 1);
  }
  if(new_row >= 0 && bufidx == BUFIDX_PRIMARY &&
      screen->callbacks && screen->callbacks->sb_popline) {
    /* Try to backfill rows by popping scrollback buffer */
    while(new_row >= 0) {
      if(!(screen->callbacks->sb_popline(old_cols, screen->sb_buffer, screen->cbdata)))
        break;

      VTermPos pos = { .row = new_row };
      for(pos.col = 0; pos.col < old_cols && pos.col < new_cols; pos.col += screen->sb_buffer[pos.col].width) {
        VTermScreenCell *src = &screen->sb_buffer[pos.col];
        ScreenCell *dst = &new_buffer[pos.row * new_cols + pos.col];

        for(int i = 0; i < VTERM_MAX_CHARS_PER_CELL; i++) {
          dst->chars[i] = src->chars[i];
          if(!src->chars[i])
            break;
        }

        dst->pen.bold      = src->attrs.bold;
        dst->pen.underline = src->attrs.underline;
        dst->pen.italic    = src->attrs.italic;
        dst->pen.blink     = src->attrs.blink;
        dst->pen.reverse   = src->attrs.reverse ^ screen->global_reverse;
        dst->pen.conceal   = src->attrs.conceal;
        dst->pen.strike    = src->attrs.strike;
        dst->pen.font      = src->attrs.font;
        dst->pen.small     = src->attrs.small;
        dst->pen.baseline  = src->attrs.baseline;

        dst->pen.fg = src->fg;
        dst->pen.bg = src->bg;

        if(src->width == 2 && pos.col < (new_cols-1))
          (dst + 1)->chars[0] = (uint32_t) -1;
      }
      for( ; pos.col < new_cols; pos.col++)
        clearcell(screen, &new_buffer[pos.row * new_cols + pos.col]);
      new_row--;

      if(active)
        statefields->pos.row++;
    }
  }
  if(new_row >= 0) {
    /* Scroll new rows back up to the top and fill in blanks at the bottom */
    int moverows = new_rows - new_row - 1;
    memmove(&new_buffer[0], &new_buffer[(new_row + 1) * new_cols], moverows * new_cols * sizeof(ScreenCell));
    memmove(&new_lineinfo[0], &new_lineinfo[new_row + 1], moverows * sizeof(new_lineinfo[0]));

    new_cursor.row -= (new_row + 1);

    for(new_row = moverows; new_row < new_rows; new_row++) {
      for(int col = 0; col < new_cols; col++)
        clearcell(screen, &new_buffer[new_row * new_cols + col]);
      new_lineinfo[new_row] = (VTermLineInfo){ 0 };
    }
  }

  vterm_allocator_free(screen->vt, old_buffer);
  screen->buffers[bufidx] = new_buffer;

  vterm_allocator_free(screen->vt, old_lineinfo);
  statefields->lineinfos[bufidx] = new_lineinfo;

  if(active)
    statefields->pos = new_cursor;

  return;
}

static int resize(int new_rows, int new_cols, VTermStateFields *fields, void *user)
{
  VTermScreen *screen = user;

  clear_tails(screen);
  int altscreen_active = (screen->buffers[BUFIDX_ALTSCREEN] && screen->buffer == screen->buffers[BUFIDX_ALTSCREEN]);

  int old_rows = screen->rows;
  int old_cols = screen->cols;

  if(new_cols > old_cols) {
    /* Ensure that ->sb_buffer is large enough for a new or and old row */
    if(screen->sb_buffer)
      vterm_allocator_free(screen->vt, screen->sb_buffer);

    screen->sb_buffer = vterm_allocator_malloc(screen->vt, sizeof(VTermScreenCell) * new_cols);
  }

  rewind_order(screen);
  // The rows below are read in the order of the buffer.
  for(int bufidx = 1; bufidx >= 0; bufidx--) {
    if(!screen->buffers[bufidx])
      continue;
    screen->buffer = screen->buffers[bufidx];
    screen->order = screen->orders[bufidx];
    size_t stride = sizeof(ScreenCell) * old_cols;
    ScreenCell *linear = vterm_allocator_malloc(screen->vt, stride * old_rows);
    for(int row = 0; row < old_rows; row++)
      memcpy(linear + row * old_cols, getcell(screen, row, 0), stride);
    vterm_allocator_free(screen->vt, screen->buffer);
    vterm_allocator_free(screen->vt, screen->order);
    screen->buffer = screen->buffers[bufidx] = linear;
    screen->order = screen->orders[bufidx] = new_order(screen, old_rows);
  }
  resize_buffer(screen, 0, new_rows, new_cols, !altscreen_active, fields);
  if(screen->buffers[BUFIDX_ALTSCREEN])
    resize_buffer(screen, 1, new_rows, new_cols, altscreen_active, fields);
  else if(new_rows != old_rows) {
    /* We don't need a full resize of the altscreen because it isn't enabled
     * but we should at least keep the lineinfo the right size */
    vterm_allocator_free(screen->vt, fields->lineinfos[BUFIDX_ALTSCREEN]);

    VTermLineInfo *new_lineinfo = vterm_allocator_malloc(screen->vt, sizeof(new_lineinfo[0]) * new_rows);
    for(int row = 0; row < new_rows; row++)
      new_lineinfo[row] = (VTermLineInfo){ 0 };

    fields->lineinfos[BUFIDX_ALTSCREEN] = new_lineinfo;
  }

  if(new_rows != old_rows)
    for(int bufidx = 0; bufidx < 2; bufidx++)
      if(screen->orders[bufidx]) {
        vterm_allocator_free(screen->vt, screen->orders[bufidx]);
        screen->orders[bufidx] = new_order(screen, new_rows);
      }
  screen->buffer = altscreen_active ? screen->buffers[BUFIDX_ALTSCREEN] : screen->buffers[BUFIDX_PRIMARY];
  screen->order = screen->orders[altscreen_active ? BUFIDX_ALTSCREEN : BUFIDX_PRIMARY];

  screen->rows = new_rows;
  screen->cols = new_cols;

  if(new_cols <= old_cols) {
    if(screen->sb_buffer)
      vterm_allocator_free(screen->vt, screen->sb_buffer);

    screen->sb_buffer = vterm_allocator_malloc(screen->vt, sizeof(VTermScreenCell) * new_cols);
  }

  /* TODO: Maaaaybe we can optimise this if there's no reflow happening */
  damagescreen(screen);

  if(screen->callbacks && screen->callbacks->resize)
    return (*screen->callbacks->resize)(new_rows, new_cols, screen->cbdata);

  return 1;
}

static int setlineinfo(int row, const VTermLineInfo *newinfo, const VTermLineInfo *oldinfo, void *user)
{
  VTermScreen *screen = user;

  if(newinfo->doublewidth != oldinfo->doublewidth ||
     newinfo->doubleheight != oldinfo->doubleheight) {
    int index = screen->order[row];
    if(index < VTERM_TRACKED_ROWS) {
      if(screen->tail[index].plain)
        expand_row(screen, index);
      screen->tail[index] = (RowTail){0};
    }
    for(int col = 0; col < screen->cols; col++) {
      ScreenCell *cell = getcell(screen, row, col);
      cell->pen.dwl = newinfo->doublewidth;
      cell->pen.dhl = newinfo->doubleheight;
    }

    VTermRect rect = {
      .start_row = row,
      .end_row   = row + 1,
      .start_col = 0,
      .end_col   = newinfo->doublewidth ? screen->cols / 2 : screen->cols,
    };
    damagerect(screen, rect);

    if(newinfo->doublewidth) {
      rect.start_col = screen->cols / 2;
      rect.end_col   = screen->cols;

      erase_internal(rect, 0, user);
    }
  }

  return 1;
}

static int sb_clear(void *user) {
  VTermScreen *screen = user;

  if(screen->callbacks && screen->callbacks->sb_clear)
    if((*screen->callbacks->sb_clear)(screen->cbdata))
      return 1;

  return 0;
}

static VTermStateCallbacks state_cbs = {
  .putglyph    = &putglyph,
  .movecursor  = &movecursor,
  .scrollrect  = &scrollrect,
  .erase       = &erase,
  .setpenattr  = &setpenattr,
  .settermprop = &settermprop,
  .bell        = &bell,
  .resize      = &resize,
  .setlineinfo = &setlineinfo,
  .sb_clear    = &sb_clear,
};

bool vterm_screen_cursor_unobserved(const VTermState *state)
{
  const VTermScreen *screen = state->vt->screen;
  return state->callbacks == &state_cbs && screen && state->cbdata == screen &&
         (!screen->callbacks || !screen->callbacks->movecursor);
}

static VTermScreen *screen_new(VTerm *vt)
{
  VTermState *state = vterm_obtain_state(vt);
  if(!state)
    return NULL;

  VTermScreen *screen = vterm_allocator_malloc(vt, sizeof(VTermScreen));
  int rows, cols;

  vterm_get_size(vt, &rows, &cols);

  memset(screen->tail, 0, sizeof screen->tail);
  screen->vt = vt;
  screen->state = state;

  screen->damage_merge = VTERM_DAMAGE_CELL;
  screen->damaged.start_row = -1;
  screen->pending_scrollrect.start_row = -1;

  screen->rows = rows;
  screen->cols = cols;

  screen->global_reverse = false;
  screen->reflow = false;

  screen->callbacks = NULL;
  screen->cbdata    = NULL;

  screen->buffers[BUFIDX_PRIMARY] = alloc_buffer(screen, rows, cols);

  screen->buffer = screen->buffers[BUFIDX_PRIMARY];
  screen->order = screen->orders[BUFIDX_PRIMARY] = new_order(screen, rows);

  screen->sb_buffer = vterm_allocator_malloc(screen->vt, sizeof(VTermScreenCell) * cols);

  vterm_state_set_callbacks(screen->state, &state_cbs, screen);

  return screen;
}

INTERNAL void vterm_screen_free(VTermScreen *screen)
{
  vterm_allocator_free(screen->vt, screen->buffers[BUFIDX_PRIMARY]);
  if(screen->buffers[BUFIDX_ALTSCREEN])
    vterm_allocator_free(screen->vt, screen->buffers[BUFIDX_ALTSCREEN]);
  for(int bufidx = 0; bufidx < 2; bufidx++)
    if(screen->orders[bufidx])
      vterm_allocator_free(screen->vt, screen->orders[bufidx]);

  vterm_allocator_free(screen->vt, screen->sb_buffer);

  vterm_allocator_free(screen->vt, screen);
}

void vterm_screen_reset(VTermScreen *screen, int hard)
{
  screen->damaged.start_row = -1;
  screen->pending_scrollrect.start_row = -1;
  vterm_state_reset(screen->state, hard);
  vterm_screen_flush_damage(screen);
}

static size_t _get_chars(const VTermScreen *screen, const int utf8, void *buffer, size_t len, const VTermRect rect)
{
  size_t outpos = 0;
  int padding = 0;

#define PUT(c)                                             \
  if(utf8) {                                               \
    size_t thislen = utf8_seqlen(c);                       \
    if(buffer && outpos + thislen <= len)                  \
      outpos += fill_utf8((c), (char *)buffer + outpos);   \
    else                                                   \
      outpos += thislen;                                   \
  }                                                        \
  else {                                                   \
    if(buffer && outpos + 1 <= len)                        \
      ((uint32_t*)buffer)[outpos++] = (c);                 \
    else                                                   \
      outpos++;                                            \
  }

  for(int row = rect.start_row; row < rect.end_row; row++) {
    int end = rect.end_col < screen->cols ? rect.end_col : screen->cols;
    if(rect.start_col < 0 || rect.start_col >= end) continue;
    ScreenCell *cell = getcell(screen,row,rect.start_col);
    if(!cell) continue;
    for(int col = rect.start_col; col < end; col++, cell++) {

      if(cell->chars[0] == 0)
        // Erased cell, might need a space
        padding++;
      else if(cell->chars[0] == (uint32_t)-1)
        // Gap behind a double-width char, do nothing
        ;
      else {
        while(padding) {
          PUT(UNICODE_SPACE);
          padding--;
        }
        for(int i = 0; i < VTERM_MAX_CHARS_PER_CELL && cell->chars[i]; i++) {
          PUT(cell->chars[i]);
        }
      }
    }

    if(row < rect.end_row - 1) {
      PUT(UNICODE_LINEFEED);
      padding = 0;
    }
  }

  return outpos;
}

size_t vterm_screen_get_chars(const VTermScreen *screen, uint32_t *chars, size_t len, const VTermRect rect)
{
  return _get_chars(screen, 0, chars, len, rect);
}

size_t vterm_screen_get_text(const VTermScreen *screen, char *str, size_t len, const VTermRect rect)
{
  return _get_chars(screen, 1, str, len, rect);
}

/* Copy internal to external representation of a screen cell */
__attribute__((always_inline)) int vterm_screen_get_cell(const VTermScreen *screen, VTermPos pos, VTermScreenCell *cell)
{
  ScreenCell *intcell = getcell(screen, pos.row, pos.col);
  if(!intcell)
    return 0;

  vterm_history_cell(intcell, 0, screen->cols - pos.col, screen->global_reverse, cell);
  return 1;
}

const void *vterm_screen_row(const VTermScreen *screen, int row)
{
  return getcell(screen, row, 0);
}

void vterm_screen_invalidate_colors(VTermScreen *screen)
{
  for(int i=0; i<VTERM_TRACKED_ROWS; i++)
    screen->tail[i].stamp = 0;
}

// Stop before the first changed row, without assigning stamps on a miss.
int vterm_screen_matching_rows(const VTermScreen *screen, const uint64_t *stamps, int first, int end)
{
  if(first < 0) return 0;
  if(end > screen->rows) end = screen->rows;
  if(end > VTERM_TRACKED_ROWS) end = VTERM_TRACKED_ROWS;
  int row = first;
  while(row < end) {
    int index = screen->order[row];
    if(index >= VTERM_TRACKED_ROWS || !stamps[row] || stamps[row] != screen->tail[index].stamp)
      break;
    row++;
  }
  return row - first;
}

uint64_t vterm_screen_row_stamp(VTermScreen *screen, int row, int *physical)
{
  if(row < 0 || row >= screen->rows || screen->order[row] >= VTERM_TRACKED_ROWS)
    return 0;
  *physical = screen->order[row];
  RowTail *tail = &screen->tail[*physical];
  // Assign on display, never per glyph. A renderer may outlive its original screen.
  static atomic_uint_fast64_t next = 1;
  if(!tail->stamp)
    tail->stamp = atomic_fetch_add_explicit(&next, 1, memory_order_relaxed);
  return tail->stamp;
}

const unsigned char *vterm_screen_ascii_row(const VTermScreen *screen, int row, int *used, VTermScreenCell *style)
{
  if(row < 0 || row >= screen->rows) return NULL;
  int index = screen->order[row];
  if(index >= VTERM_TRACKED_ROWS) return NULL;
  const RowTail *tail = &screen->tail[index];
  if(tail->runs || (tail->plain ? tail->plain == 4 && tail->used : !tail->valid || tail->used)) return NULL;
  if(tail->used && tail->used < screen->cols && memcmp(&tail->ink, &tail->blank, sizeof tail->ink))
    return NULL;
  vterm_history_pen(tail->used ? &tail->ink : &tail->blank, screen->global_reverse, style);
  *used = tail->used;
  return (const unsigned char *)(screen->buffer + index * screen->cols);
}

void vterm_history_pen(const void *pen, bool reverse, VTermScreenCell *style)
{
  ScreenCell cell = {0};
  // The pen immediately follows packed text and may be unaligned.
  memcpy(&cell.pen, pen, sizeof cell.pen);
  vterm_history_cell(&cell, 0, 1, reverse, style);
}

const unsigned char *vterm_screen_text_runs(const VTermScreen *screen, int row, VTermTextRuns *runs)
{
  if(row < 0 || row >= screen->rows) return NULL;
  int index = screen->order[row];
  if(index >= VTERM_TRACKED_ROWS) return NULL;
  const RowTail *tail = &screen->tail[index];
  if(!tail->plain || !tail->used) return NULL;
  const unsigned char *text = (const unsigned char *)(screen->buffer + index * screen->cols);
  *runs = (VTermTextRuns){ .saved = text + runs_at(screen, tail), .count = tail->runs,
      .ink = &tail->ink, .blank = &tail->blank, .used = tail->used,
      .bytes = tail->plain, .reverse = screen->global_reverse };
  return text;
}

int vterm_next_text_run(VTermTextRuns *runs, int cols, VTermScreenCell *style)
{
  if(runs->count) {
    uint32_t end;
    // Odd row widths can leave the templates unaligned.
    memcpy(&end, runs->saved, sizeof end);
    if(runs->bytes == 4) {
      // A packed full cell may retain combining marks in its template.
      uint32_t second;
      memcpy(&second, runs->saved + sizeof end, sizeof second);
      if(second) return 0;
    }
    vterm_history_pen(runs->saved + offsetof(ScreenCell, pen), runs->reverse, style);
    runs->saved += sizeof(ScreenCell);
    runs->count--;
    return end;
  }
  if(runs->ink) {
    vterm_history_pen(runs->ink, runs->reverse, style);
    runs->ink = NULL;
    return runs->used;
  }
  if(!runs->blank) return 0;
  vterm_history_pen(runs->blank, runs->reverse, style);
  runs->blank = NULL;
  return cols;
}

// Only saved 32-bit runs can contain combining marks. The first word
// is the exclusive end column. The row holds the first scalar of each cell.
int vterm_next_marked_run(VTermTextRuns *runs, VTermScreenCell *style)
{
  if(!runs->count || runs->bytes != 4) return 0;
  ScreenCell run;
  memcpy(&run, runs->saved, sizeof run);
  if(!run.chars[1]) return 0;
  vterm_history_cell(&run, 0, 1, runs->reverse, style);
  runs->saved += sizeof run;
  runs->count--;
  return run.chars[0];
}

int vterm_screen_blank_start(const VTermScreen *screen, int row)
{
  if(row >= 0 && row < screen->rows) {
    int index = screen->order[row];
    if(index < VTERM_TRACKED_ROWS && screen->tail[index].valid && screen->tail[index].used < screen->cols)
      return screen->tail[index].used;
  }
  return screen->cols;
}

int vterm_screen_saved_blank_start(const VTermScreen *screen, const void *row)
{
  uintptr_t at = (uintptr_t)row - (uintptr_t)screen->buffer, size = screen->cols * sizeof(ScreenCell);
  size_t index = at / size;
  // Resizing passes rows of the old buffer.
  if(index < VTERM_TRACKED_ROWS && index < screen->rows && at % size == 0 &&
     screen->tail[index].valid && !screen->tail[index].plain && screen->tail[index].used < screen->cols)
    return screen->tail[index].used;
  return screen->cols;
}

// Plain text consumers need neither the pen nor the full cell copy.
const uint32_t *vterm_row_chars(const void *row, int col)
{
  const ScreenCell *cell = (const ScreenCell *)row + col;
  return cell->pen.conceal ? NULL : cell->chars;
}

void vterm_history_cell(const void *row, int col, int cols, bool reverse, VTermScreenCell *cell)
{
  const ScreenCell *intcell = (const ScreenCell *)row + col;
  memcpy(cell->chars, intcell->chars, sizeof cell->chars);

  // Snapshot once so writes to public bitfields cannot force pen reloads.
  const ScreenPen pen = intcell->pen;
  cell->attrs.bold      = pen.bold;
  cell->attrs.underline = pen.underline;
  cell->attrs.italic    = pen.italic;
  cell->attrs.blink     = pen.blink;
  cell->attrs.reverse   = pen.reverse ^ reverse;
  cell->attrs.conceal   = pen.conceal;
  cell->attrs.strike    = pen.strike;
  cell->attrs.font      = pen.font;
  cell->attrs.small     = pen.small;
  cell->attrs.baseline  = pen.baseline;

  cell->attrs.dwl = pen.dwl;
  cell->attrs.dhl = pen.dhl;

  cell->fg = pen.fg;
  cell->bg = pen.bg;

  if(col < cols - 1 &&
     intcell[1].chars[0] == (uint32_t)-1)
    cell->width = 2;
  else
    cell->width = 1;
}

int vterm_screen_is_eol(const VTermScreen *screen, VTermPos pos)
{
  /* This cell is EOL if this and every cell to the right is black */
  for(; pos.col < screen->cols; pos.col++) {
    ScreenCell *cell = getcell(screen, pos.row, pos.col);
    if(cell->chars[0] != 0)
      return 0;
  }

  return 1;
}

VTermScreen *vterm_obtain_screen(VTerm *vt)
{
  if(vt->screen)
    return vt->screen;

  VTermScreen *screen = screen_new(vt);
  vt->screen = screen;

  return screen;
}

void vterm_screen_enable_reflow(VTermScreen *screen, bool reflow)
{
  screen->reflow = reflow;
}

#undef vterm_screen_set_reflow
void vterm_screen_set_reflow(VTermScreen *screen, bool reflow)
{
  vterm_screen_enable_reflow(screen, reflow);
}

void vterm_screen_enable_altscreen(VTermScreen *screen, int altscreen)
{
  if(!screen->buffers[BUFIDX_ALTSCREEN] && altscreen) {
    int rows, cols;
    vterm_get_size(screen->vt, &rows, &cols);

    screen->buffers[BUFIDX_ALTSCREEN] = alloc_buffer(screen, rows, cols);
    screen->orders[BUFIDX_ALTSCREEN] = new_order(screen, rows);
  }
}

void vterm_screen_set_callbacks(VTermScreen *screen, const VTermScreenCallbacks *callbacks, void *user)
{
  screen->callbacks = callbacks;
  screen->cbdata = user;
}

void *vterm_screen_get_cbdata(VTermScreen *screen)
{
  return screen->cbdata;
}

void vterm_screen_set_unrecognised_fallbacks(VTermScreen *screen, const VTermStateFallbacks *fallbacks, void *user)
{
  vterm_state_set_unrecognised_fallbacks(screen->state, fallbacks, user);
}

void *vterm_screen_get_unrecognised_fbdata(VTermScreen *screen)
{
  return vterm_state_get_unrecognised_fbdata(screen->state);
}

void vterm_screen_flush_damage(VTermScreen *screen)
{
  if(screen->pending_scrollrect.start_row != -1) {
    vterm_scroll_rect(screen->pending_scrollrect, screen->pending_scroll_downward, screen->pending_scroll_rightward,
        moverect_user, erase_user, screen);

    screen->pending_scrollrect.start_row = -1;
  }

  if(screen->damaged.start_row != -1) {
    if(screen->callbacks && screen->callbacks->damage)
      (*screen->callbacks->damage)(screen->damaged, screen->cbdata);

    screen->damaged.start_row = -1;
  }
}

void vterm_screen_set_damage_merge(VTermScreen *screen, VTermDamageSize size)
{
  vterm_screen_flush_damage(screen);
  screen->damage_merge = size;
}

static int attrs_differ(VTermAttrMask attrs, ScreenCell *a, ScreenCell *b)
{
  if((attrs & VTERM_ATTR_BOLD_MASK)       && (a->pen.bold != b->pen.bold))
    return 1;
  if((attrs & VTERM_ATTR_UNDERLINE_MASK)  && (a->pen.underline != b->pen.underline))
    return 1;
  if((attrs & VTERM_ATTR_ITALIC_MASK)     && (a->pen.italic != b->pen.italic))
    return 1;
  if((attrs & VTERM_ATTR_BLINK_MASK)      && (a->pen.blink != b->pen.blink))
    return 1;
  if((attrs & VTERM_ATTR_REVERSE_MASK)    && (a->pen.reverse != b->pen.reverse))
    return 1;
  if((attrs & VTERM_ATTR_CONCEAL_MASK)    && (a->pen.conceal != b->pen.conceal))
    return 1;
  if((attrs & VTERM_ATTR_STRIKE_MASK)     && (a->pen.strike != b->pen.strike))
    return 1;
  if((attrs & VTERM_ATTR_FONT_MASK)       && (a->pen.font != b->pen.font))
    return 1;
  if((attrs & VTERM_ATTR_FOREGROUND_MASK) && !vterm_color_is_equal(&a->pen.fg, &b->pen.fg))
    return 1;
  if((attrs & VTERM_ATTR_BACKGROUND_MASK) && !vterm_color_is_equal(&a->pen.bg, &b->pen.bg))
    return 1;
  if((attrs & VTERM_ATTR_SMALL_MASK)    && (a->pen.small != b->pen.small))
    return 1;
  if((attrs & VTERM_ATTR_BASELINE_MASK)    && (a->pen.baseline != b->pen.baseline))
    return 1;

  return 0;
}

int vterm_screen_get_attrs_extent(const VTermScreen *screen, VTermRect *extent, VTermPos pos, VTermAttrMask attrs)
{
  ScreenCell *target = getcell(screen, pos.row, pos.col);

  // TODO: bounds check
  extent->start_row = pos.row;
  extent->end_row   = pos.row + 1;

  if(extent->start_col < 0)
    extent->start_col = 0;
  if(extent->end_col < 0)
    extent->end_col = screen->cols;

  int col;

  for(col = pos.col - 1; col >= extent->start_col; col--)
    if(attrs_differ(attrs, target, getcell(screen, pos.row, col)))
      break;
  extent->start_col = col + 1;

  for(col = pos.col + 1; col < extent->end_col; col++)
    if(attrs_differ(attrs, target, getcell(screen, pos.row, col)))
      break;
  extent->end_col = col - 1;

  return 1;
}

void vterm_screen_convert_color_to_rgb(const VTermScreen *screen, VTermColor *col)
{
  vterm_state_convert_color_to_rgb(screen->state, col);
}

static void reset_default_colours(VTermScreen *screen, ScreenCell *buffer)
{
  for(int row = 0; row <= screen->rows - 1; row++)
    for(int col = 0; col <= screen->cols - 1; col++) {
      ScreenCell *cell = &buffer[row * screen->cols + col];
      if(VTERM_COLOR_IS_DEFAULT_FG(&cell->pen.fg))
        cell->pen.fg = screen->pen.fg;
      if(VTERM_COLOR_IS_DEFAULT_BG(&cell->pen.bg))
        cell->pen.bg = screen->pen.bg;
    }
}

void vterm_screen_set_default_colors(VTermScreen *screen, const VTermColor *default_fg, const VTermColor *default_bg)
{
  vterm_state_set_default_colors(screen->state, default_fg, default_bg);

  if(default_fg && VTERM_COLOR_IS_DEFAULT_FG(&screen->pen.fg)) {
    screen->pen.fg = *default_fg;
    screen->pen.fg.type = (screen->pen.fg.type & ~VTERM_COLOR_DEFAULT_MASK)
                        | VTERM_COLOR_DEFAULT_FG;
  }

  if(default_bg && VTERM_COLOR_IS_DEFAULT_BG(&screen->pen.bg)) {
    screen->pen.bg = *default_bg;
    screen->pen.bg.type = (screen->pen.bg.type & ~VTERM_COLOR_DEFAULT_MASK)
                        | VTERM_COLOR_DEFAULT_BG;
  }

  clear_tails(screen);
  reset_default_colours(screen, screen->buffers[0]);
  if(screen->buffers[1])
    reset_default_colours(screen, screen->buffers[1]);
}
