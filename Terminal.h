#pragma once
#include <vterm.h>

enum { HistoryLimit = 4096, Background = 0x11151C, Foreground = 0xDFE6F1 };
typedef struct {
    void *cells;
    int cols;
    uint32_t capacity;
    bool reverse, packed, uniform;
    uint8_t widePacked; // Bytes for each character of a packed row with more than ASCII, else zero.
    unsigned short encoded, packedCols, pageOffset;
    uint16_t textCols, textLen, textCapacity;
    // Derived only from this immutable history row. Width zero invalidates the copy.
    uint64_t missedSearch;
    uint16_t *text;
} Line;

typedef struct {
    VTerm *vt;
    VTermState *state;
    VTermScreen *screen;
    VTerm *decoder;
    Line *decoded;
    struct ScrollRow *scrollRows;
    void *unpacked;
    size_t unpackedSize;
    int rows, cols, history, head, offset, mouse, cursorShape;
    bool cursorVisible, alternate, bell;
    int query;
    int limit;
    uint32_t foreground, background, cursor, selection;
    unsigned long long scrolled;
    uint64_t historyRevision, screenRevision;
    int misses; // Row scans in a row that skipped nothing.
    Line *lines;
    struct RowPage *page, *spare;
    struct Batch *batch; // Rows that go to the history behind those still on the screen.
#ifdef M4TERM_TEST
    bool failHistoryPages;
#endif
} Terminal;

void terminalInit(Terminal *, int rows, int cols);
void terminalClear(Terminal *);
void terminalReset(Terminal *);
void terminalFree(Terminal *);
void terminalResize(Terminal *, int rows, int cols);
void terminalFeed(Terminal *, const char *, size_t);
VTermScreenCell terminalCell(Terminal *, int row, int col);
uint32_t terminalRGB(Terminal *, VTermColor);
// Borrowed until the next history lookup or terminal mutation.
const void *terminalRow(Terminal *t, int row, int *cols);
Line *terminalHistoryLine(Terminal *t, int row);
const unsigned char *terminalAsciiRow(Terminal *t, int row, int *used, VTermScreenCell *style);
const unsigned char *terminalTextRuns(Terminal *t, int row, VTermTextRuns *runs);
