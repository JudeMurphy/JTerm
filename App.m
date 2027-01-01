#import <QuartzCore/QuartzCore.h>
#import <ApplicationServices/ApplicationServices.h>
#import <AVFoundation/AVFoundation.h>
#import "Renderer.h"
#import "Session.h"
#import "Profiles.h"

static const CGFloat PaddingX = 16, PaddingY = 12;
static const NSUInteger HistoryTextLimit = 1024*1024;

typedef struct {
    NSRange from, to;
    BOOL previous;
} FindStep;
enum { FindStepLimit = 32 };

static BOOL confirmClose(void) {
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"Close the active session?";
    alert.informativeText = @"A foreground command is running. Closing the terminal may interrupt it.";
    [alert addButtonWithTitle:@"Cancel"];
    [alert addButtonWithTitle:@"Close"];
    return alert.runModal == NSAlertSecondButtonReturn;
}

static VTermModifier modifiers(NSEvent *e) {
    return (e.modifierFlags & NSEventModifierFlagControl ? VTERM_MOD_CTRL : 0) |
           (e.modifierFlags & NSEventModifierFlagShift ? VTERM_MOD_SHIFT : 0) |
           (e.modifierFlags & NSEventModifierFlagOption ? VTERM_MOD_ALT : 0);
}

@interface TerminalView : NSView <NSTextInputClient, SessionDisplay, NSDraggingDestination, NSSearchFieldDelegate>
@property(readonly) Session *session;
@property(readonly) NSDictionary *profile;
@property(readonly) NSString *history;
@property(readonly) BOOL isSplit;
@property int offset;
- (void)applyProfile:(NSDictionary *)p;
- (void)pasteString:(NSString *)s;
- (NSString *)textInRange:(NSRange)range;
@end

@implementation TerminalView {
    Renderer *_renderer;
    CAMetalLayer *_canvas;
    Terminal *_t;
    CGFloat _points, _wheel;
    NSRange _selection;
    NSInteger _anchor;
    NSString *_marked, *_query, *_searched;
    int _searchCols;
    uint64_t _searchID, _historyRevision, _screenRevision;
    NSString *_historyText, *_historySnapshot, *_rangeText;
    NSRange _textRange;
    BOOL _historyMiss;
    FindStep _steps[FindStepLimit];
    unsigned _stepCount, _stepHead;
    NSSearchField *_findField;
    NSMutableIndexSet *_marks;
    unsigned long long _scrolled;
    TerminalView *_top;
    CALayer *_divider;
    BOOL _mirror;
    BOOL _directoryUpdatePending;
    int _mirrorOffset;
}

- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)wantsUpdateLayer { return YES; }


- (BOOL)startAt:(NSString *)directory profile:(NSDictionary *)profile error:(NSError **)error {
    [self registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    self.wantsLayer = YES;
    self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawDuringViewResize;
    _canvas = [CAMetalLayer layer];
    _canvas.frame = self.bounds;
    _canvas.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
    [self.layer addSublayer:_canvas];
    _renderer = [[Renderer alloc] initWithLayer:_canvas error:error];
    if (!_renderer) return NO;
    _renderer.fontName = profile[@"font"];
    _points = [profile[@"size"] doubleValue];
    [_renderer setFontSize:_points scale:self.window.backingScaleFactor];
    NSSize cell = _renderer.cellSize;
    if (!_mirror) _session = [[Session alloc] initWithRows:(self.bounds.size.height-2*PaddingY)/cell.height
                                      cols:(self.bounds.size.width-2*PaddingX)/cell.width directory:directory view:self error:error];
    if (!_session) return NO;
    _t = _session.terminal;
    _scrolled = _t->scrolled;
    if (!_mirror) _t->limit = MAX(0,MIN(HistoryLimit,[Prefs integerForKey:@"HistoryRows"]));
    [self applyProfile:profile];
    self.needsDisplay = YES;
    return YES;
}

- (void)updateLayer {
    if (!_t || !self.window || NSIsEmptyRect(self.bounds)) return;
    CAMetalLayer *layer = _canvas;
    CGFloat scale = self.window.backingScaleFactor ?: 2;
    if (layer.contentsScale != scale) [_renderer setFontSize:_points scale:scale];
    CGSize size = self.bounds.size;
    if (_top) {
        size.height = floor(size.height/2);
        _top.frame = NSMakeRect(0,0,size.width,size.height);
        _divider.frame = NSMakeRect(0,size.height-0.5,size.width,1);
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    layer.frame = NSMakeRect(0,self.bounds.size.height-size.height,size.width,size.height);
    layer.drawableSize = CGSizeMake(round(size.width*scale),round(size.height*scale));
    [CATransaction commit];
    NSSize cell = _renderer.cellSize;
    int rows = MAX(2,floor((size.height-2*PaddingY)/cell.height));
    int cols = MAX(4,floor((size.width-2*PaddingX)/cell.width));
    if (!_mirror && (rows != _t->rows || cols != _t->cols)) {
        _selection = NSMakeRange(0,0);
        [_session resizeRows:rows cols:cols];
        [_top followPrompt];
    }
    [_renderer draw:_t offset:self.offset selection:_selection focused:self.window.isKeyWindow && !_mirror];
}

- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    if (_renderer && self.window) {
        [_renderer setFontSize:_points scale:self.window.backingScaleFactor];
        self.needsDisplay = YES;
    }
}

- (void)zoomText:(NSMenuItem *)item {
    if (_mirror) { [(TerminalView *)self.superview zoomText:item]; return; }
    _points = item.tag ? MIN(30,MAX(10,_points+item.tag)) : [defaultProfile()[@"size"] doubleValue];
    NSMutableDictionary *resized = [_profile mutableCopy];
    resized[@"size"] = @(_points);
    _profile = resized;
    [_top applyProfile:_profile];
    [_renderer setFontSize:_points scale:self.window.backingScaleFactor];
    self.needsDisplay = YES;
}

- (void)followPrompt {
    _selection = NSMakeRange(0,0);
    self.offset = 0;
}

- (BOOL)performKeyEquivalent:(NSEvent *)e {
    NSEventModifierFlags flags = e.modifierFlags;
    NSString *text = e.charactersIgnoringModifiers;
    unichar ch = text.length ? [text characterAtIndex:0] : 0;
    if ((flags & NSEventModifierFlagControl) && e.keyCode == 48) {
        if (flags & NSEventModifierFlagShift) [self.window selectPreviousTab:nil];
        else [self.window selectNextTab:nil];
        return YES;
    }
    if (flags & NSEventModifierFlagCommand) {
        if (ch>='1' && ch<='9' && ch-'1'<self.window.tabbedWindows.count) {
            [self.window.tabbedWindows[ch-'1'] makeKeyAndOrderFront:nil];
            return YES;
        }
        int step = flags & NSEventModifierFlagOption ? 1 : MAX(1,_t->rows-1);
        switch (ch) {
            case NSHomeFunctionKey: self.offset = _t->history; return YES;
            case NSEndFunctionKey: self.offset = 0; return YES;
            case NSPageUpFunctionKey: self.offset += step; return YES;
            case NSPageDownFunctionKey: self.offset -= step; return YES;
            case '+': {
                NSMenuItem *bigger = [NSMenuItem new];
                bigger.tag = 1;
                [self zoomText:bigger];
                return YES;
            }
        }
    }
    return [super performKeyEquivalent:e];
}

- (void)keyDown:(NSEvent *)e {
    if (_mirror) { [(TerminalView *)self.superview keyDown:e]; return; }
    if (!_t || (e.modifierFlags & NSEventModifierFlagCommand)) return;
    [self followPrompt];
    if (_marked.length && [self.inputContext handleEvent:e]) return;
    VTermModifier mod = modifiers(e);
    NSString *plain = e.charactersIgnoringModifiers;
    unichar c = plain.length ? [plain characterAtIndex:0] : 0;
    VTermKey key = VTERM_KEY_NONE;
    switch (c) {
        case '\r': case NSEnterCharacter: key = VTERM_KEY_ENTER; break;
        case '\t': case NSBackTabCharacter: key = VTERM_KEY_TAB; break;
        case 0x7f: case 8: key = VTERM_KEY_BACKSPACE; break;
        case 27: key = VTERM_KEY_ESCAPE; break;
        case NSUpArrowFunctionKey: key = VTERM_KEY_UP; break;
        case NSDownArrowFunctionKey: key = VTERM_KEY_DOWN; break;
        case NSLeftArrowFunctionKey: key = VTERM_KEY_LEFT; break;
        case NSRightArrowFunctionKey: key = VTERM_KEY_RIGHT; break;
        case NSHomeFunctionKey: key = VTERM_KEY_HOME; break;
        case NSEndFunctionKey: key = VTERM_KEY_END; break;
        case NSPageUpFunctionKey: key = VTERM_KEY_PAGEUP; break;
        case NSPageDownFunctionKey: key = VTERM_KEY_PAGEDOWN; break;
        case NSDeleteFunctionKey: key = VTERM_KEY_DEL; break;
        case NSInsertFunctionKey: key = VTERM_KEY_INS; break;
        default:
            if (c >= NSF1FunctionKey && c <= NSF12FunctionKey) key = VTERM_KEY_FUNCTION(c-NSF1FunctionKey+1);
    }
    if (key == VTERM_KEY_ENTER && mod == VTERM_MOD_SHIFT) mod = 0;
    if (mod == VTERM_MOD_ALT && (key == VTERM_KEY_LEFT || key == VTERM_KEY_RIGHT))
        [_session send:key == VTERM_KEY_LEFT ? @"\033b" : @"\033f"];
    else if (mod == VTERM_MOD_ALT && !key && [Prefs boolForKey:@"Meta"]) {
        [_session send:[@"\033" stringByAppendingString:plain]];
    } else if (key) vterm_keyboard_key(_t->vt,key,mod);
    else if ((mod & VTERM_MOD_CTRL) && ((c >= '@' && c <= '_') || (c >= 'a' && c <= 'z') || c == ' ')) {
        if (mod & VTERM_MOD_ALT) [_session send:@"\033"];
        vterm_keyboard_unichar(_t->vt,c & 31,0);
    } else if (![self.inputContext handleEvent:e] && e.characters.length) [_session send:e.characters];
}

- (void)insertText:(id)text replacementRange:(NSRange)range {
    _marked = nil;
    [_session send:[text isKindOfClass:NSAttributedString.class] ? [text string] : text];
}
- (void)setMarkedText:(id)text selectedRange:(NSRange)range replacementRange:(NSRange)replace {
    _marked = [text isKindOfClass:NSAttributedString.class] ? [text string] : text;
}
- (void)unmarkText { _marked = nil; }
- (BOOL)hasMarkedText { return _marked.length > 0; }
- (NSRange)markedRange { return _marked.length ? NSMakeRange(0,_marked.length) : NSMakeRange(NSNotFound,0); }
- (NSRange)selectedRange { return NSMakeRange(_marked.length,0); }
- (NSArray *)validAttributesForMarkedText { return @[]; }
- (NSAttributedString *)attributedSubstringForProposedRange:(NSRange)r actualRange:(NSRangePointer)a { return nil; }
- (NSUInteger)characterIndexForPoint:(NSPoint)p { return NSNotFound; }
- (NSRect)firstRectForCharacterRange:(NSRange)r actualRange:(NSRangePointer)a {
    VTermPos p = {0};
    if (_t) vterm_state_get_cursorpos(_t->state,&p);
    NSSize s = _renderer.cellSize;
    NSRect rect = NSMakeRect(PaddingX+p.col*s.width,PaddingY+p.row*s.height,s.width,s.height);
    return [self.window convertRectToScreen:[self convertRect:rect toView:nil]];
}

- (VTermPos)position:(NSEvent *)e {
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    NSSize cell = _renderer.cellSize;
    int col = floor((p.x-(self.bounds.size.width-_t->cols*cell.width)/2)/cell.width);
    int row = floor((p.y-_canvas.frame.origin.y-(_canvas.frame.size.height-_t->rows*cell.height)/2)/cell.height);
    return (VTermPos){MIN(MAX(0,row),_t->rows-1),MIN(MAX(0,col),_t->cols-1)};
}

- (BOOL)reportMouse:(NSEvent *)event {
    if (_mirror || !_t->mouse || (event.modifierFlags & NSEventModifierFlagShift)) return NO;
    VTermPos p = [self position:event];
    vterm_mouse_move(_t->vt,p.row,p.col,modifiers(event));
    return YES;
}

- (void)mouseDown:(NSEvent *)e {
    [self.window makeFirstResponder:self];
    if ([self reportMouse:e]) { vterm_mouse_button(_t->vt,1,true,modifiers(e)); return; }
    VTermPos p = [self position:e];
    int row = p.row - self.offset;
    NSInteger base = (row + HistoryLimit)*_t->cols;
    _anchor = base + p.col;
    _selection = NSMakeRange(0,0);
    if (e.clickCount >= 3) _selection = NSMakeRange(base,_t->cols);
    else if (e.clickCount == 2) {
        int l = p.col, r = p.col;
        while (l > 0 && terminalCell(_t,row,l-1).chars[0] > 32) l--;
        while (r+1 < _t->cols && terminalCell(_t,row,r+1).chars[0] > 32) r++;
        _selection = NSMakeRange(base+l,r-l+1);
    }
    self.needsDisplay = YES;
}
- (void)mouseDragged:(NSEvent *)e {
    if ([self reportMouse:e]) return;
    VTermPos p = [self position:e];
    NSInteger end = (p.row-self.offset+HistoryLimit)*_t->cols+p.col;
    _selection = NSMakeRange(MIN(_anchor,end),labs(end-_anchor)+1);
    self.needsDisplay = YES;
}
- (void)mouseMoved:(NSEvent *)e { if (_t) [self reportMouse:e]; }
- (void)mouseUp:(NSEvent *)e {
    if ([self reportMouse:e]) vterm_mouse_button(_t->vt,1,false,modifiers(e));
}

- (void)scrollWheel:(NSEvent *)e {
    _wheel += e.hasPreciseScrollingDeltas ? e.scrollingDeltaY/_renderer.cellSize.height : e.scrollingDeltaY*3;
    int lines = (int)_wheel;
    _wheel -= lines;
    if ([self reportMouse:e]) {
        for (int i=0; i<abs(lines); i++) vterm_mouse_button(_t->vt,lines>0 ? 4 : 5,true,modifiers(e));
    } else if (_t->alternate) {
        for (int i=0; i<abs(lines); i++) vterm_keyboard_key(_t->vt,lines>0 ? VTERM_KEY_UP : VTERM_KEY_DOWN,0);
    } else {
        self.offset = MAX(0,MIN(_t->history,self.offset+lines));
        self.needsDisplay = YES;
    }
}

extern uint64_t search_mask(const void *, size_t);
extern uint32_t unicode_probe(const void *, size_t);
extern bool unicode_candidate(const void *, size_t, uint32_t);
extern bool search_row(const void *, size_t, uint32_t, uint64_t, const uint64_t (*)[128], uint64_t);
extern uint64_t literal_pattern(const void *, size_t, uint64_t (*)[128]);
extern size_t plain_row(const void *, size_t, unichar *, size_t, bool);

// Probe expanded cells before allocating or caching text. Unicode needs Foundation.
static bool cellCandidate(Line *line, uint32_t fragment, uint32_t unicode) {
    if (line->widePacked) return true; // Probe only after terminalRow decodes this row.
    if (line->packed) return !unicode && search_row(line->cells,line->packedCols,fragment,0,NULL,0);
    if (unicode>128) {
        for (int i=0; i<line->cols; i++) {
            const uint32_t *chars = vterm_row_chars(line->cells,i);
            if (chars && chars[0]==unicode) return true;
        }
        return false;
    }
    if (unicode==128) {
        for (int i=0; i<line->cols; i++) {
            const uint32_t *chars = vterm_row_chars(line->cells,i);
            if (chars && (chars[0]>=128 || (chars[0] && chars[1]))) return true;
        }
        return false;
    }
    if ((fragment&255)<=' ' || ((fragment>>8)&255)<=' ') return true;
    // Expanded cells already omit style bytes. Compare the rolling suffix.
    unsigned mask = fragment>>24 ? UINT32_MAX : 0xffff0000;
    unsigned wanted = ((fragment>>24 ? fragment : fragment<<16) | 0x20202020) & mask;
    unsigned prior = 0;
    for (int i=0; i<line->cols; i++) {
        const uint32_t *chars = vterm_row_chars(line->cells,i);
        unsigned c = chars ? chars[0] : 0;
        if (c>=128 || (c && chars[1])) return true;
        prior = (prior>>8) | ((c|32)<<24);
        if ((prior&mask)==wanted) return true;
    }
    return false;
}

// Write one multi-unit glyph without constructing an NSString for each cell.
static NSUInteger glyphText(Terminal *t, int row, int col, const uint32_t *chars, unichar *text) {
    NSUInteger n = 0;
    for (int i=0; i<VTERM_MAX_CHARS_PER_CELL && chars[i]; i++) {
        uint32_t ch = chars[i];
        if (ch>0x10ffff || (ch>=0xd800 && ch<=0xdfff) || ch==0xfeff || ch==0xfffe || ch==0xffff) {
            NSString *glyph = cellString(terminalCell(t,row,col));
            [glyph getCharacters:text range:NSMakeRange(0,glyph.length)];
            return glyph.length;
        }
        if (ch<=0xffff) text[n++] = ch;
        else {
            CFStringGetSurrogatePairForLongCharacter(ch,text+n);
            n += 2;
        }
    }
    return n;
}

// Find indexes UTF-16 units, while selections use terminal columns.
static NSUInteger cellText(Terminal *t, int row, int lo, int hi, unichar *text, int *map, bool pad) {
    int cols;
    const void *cells = terminalRow(t,row,&cols);
    if (!pad) {
        if (!cells) return 0;
        hi = MIN(hi,cols);
        while (hi>lo) {
            const uint32_t *chars = vterm_row_chars(cells,hi-1);
            if (chars && chars[0]) break;
            hi--;
        }
    }
    NSUInteger n = 0;
    for (int c=lo; c<hi; c++) {
        const uint32_t *chars = cells && c<cols ? vterm_row_chars(cells,c) : NULL;
        uint32_t ch = chars ? chars[0] : 0;
        if (!ch) ch = ' ';
        else if (ch == UINT32_MAX) continue;
        else if (ch > 0xffff || chars[1]) {
            NSUInteger units = glyphText(t,row,c,chars,text+n);
            if (map) for (NSUInteger j=0; j<units; j++) map[n+j] = c;
            n += units;
            continue;
        }
        if (map) map[n] = c;
        text[n++] = ch;
    }
    return n;
}

static NSUInteger rowText(Terminal *t, int row, int lo, int hi, unichar *text, int *map, BOOL cache, BOOL searching) {
    Line *saved = !lo && hi == t->cols && hi > 0 ? terminalHistoryLine(t,row) : NULL;
    if (saved && saved->packed) {
        const unsigned char *bytes = saved->cells;
        int n = MIN(hi,saved->packedCols);
        for (int c=0; c<n; c++) text[c] = bytes[c] ?: ' ';
        for (int c=n; c<hi; c++) text[c] = ' ';
        if (map) for (int c=0; c<hi; c++) map[c] = c;
        return hi;
    }
    if (saved && !map && saved->textCols == hi) {
        memcpy(text,saved->text,saved->textLen*sizeof(*text));
        return saved->textLen;
    }
    // Find can match padding, while a text export immediately trims it.
    bool pad = searching || (cache && saved && hi<=512);
    NSUInteger n = saved && !map && saved->encoded && saved->cols == hi ?
        plain_row(saved->cells,saved->encoded,text,hi,pad) : 0;
    if (!n) n = cellText(t,row,lo,hi,text,map,pad);
    // Find keeps up to 1 KiB per saved row. History exports already retain the joined text.
    if (cache && saved && hi <= 512 && n && n <= 512 && saved->textCols != hi) {
        if (saved->textCapacity < n) {
            void *p = realloc(saved->text,n*sizeof(*text));
            if (!p) return n;
            saved->text = p;
            saved->textCapacity = n;
        }
        memcpy(saved->text,text,n*sizeof(*text));
        saved->textLen = n;
        saved->textCols = hi;
    }
    return n;
}

- (NSRange)allRows {
    int history = _t->alternate ? 0 : _t->history;
    return NSMakeRange((HistoryLimit-history)*_t->cols,(_t->rows+history)*_t->cols);
}

- (NSString *)textInRange:(NSRange)range {
    [self syncHistory];
    if (_rangeText && NSEqualRanges(_textRange,range)) return _rangeText;
    if (NSEqualRanges(range,self.allRows)) return self.history;
    if (range.length<=_t->cols) return [self textInRange:range cacheRows:YES];
    NSUInteger budget = HistoryTextLimit-_historyText.length-_historySnapshot.length;
    // Adjacent viewports can share rows. A larger selection can keep one joined copy.
    BOOL cacheRows = range.length<=_t->rows*_t->cols || range.length>budget;
    NSString *text = [self textInRange:range cacheRows:cacheRows];
    if (text.length>budget) return text;
    _textRange = range;
    _rangeText = text.copy;
    return _rangeText;
}

- (NSString *)textInRange:(NSRange)range cacheRows:(BOOL)cache {
    NSMutableString *text = nil;
    NSUInteger rowCapacity = VTERM_MAX_CHARS_PER_CELL*2*_t->cols+1, used = 0;
    // Keep a full row of headroom without flushing once per row on wide grids.
    unichar buffer[4096+rowCapacity];
    for (NSUInteger i=range.location; i<NSMaxRange(range); ) {
        int row = (int)(i/_t->cols) - HistoryLimit;
        int lo = i%_t->cols;
        int hi = MIN((NSUInteger)_t->cols,lo+NSMaxRange(range)-i);
        unichar *line = buffer+used;
        NSUInteger n = rowText(_t,row,lo,hi,line,NULL,cache,NO);
        while (n && line[n-1]==' ') n--;
        i += hi-lo;
        if (i < NSMaxRange(range)) {
            BOOL continued = row+1 >= 0 && row+1<_t->rows && vterm_state_get_lineinfo(_t->state,row+1)->continuation;
            if (!continued) line[n++] = '\n';
        }
        used += n;
        if (used+rowCapacity > sizeof buffer/sizeof *buffer || i == NSMaxRange(range)) {
            if (!text && i == NSMaxRange(range)) return [NSString stringWithCharacters:buffer length:used];
            if (!text) text = [NSMutableString string];
            CFStringAppendCharacters((__bridge CFMutableStringRef)text,buffer,used);
            used = 0;
        }
    }
    return text ?: @"";
}
- (void)copy:(id)sender {
    if (!_selection.length) return;
    NSString *text = [self textInRange:_selection];
    [NSPasteboard.generalPasteboard clearContents];
    [NSPasteboard.generalPasteboard setString:text forType:NSPasteboardTypeString];
}
- (void)selectAll:(id)sender {
    _selection = self.allRows;
    self.needsDisplay = YES;
}
- (void)paste:(id)sender {
    NSString *s = [NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString];
    [self pasteString:s];
}
- (void)pasteString:(NSString *)s {
    if (!s.length) return;
    if ([s lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 8*1024*1024) { NSBeep(); return; }
    NSMutableCharacterSet *controls = [NSCharacterSet.controlCharacterSet mutableCopy];
    [controls removeCharactersInString:@"\n\r\t"];
    s = [[s componentsSeparatedByCharactersInSet:controls] componentsJoinedByString:@""];
    s = [s stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
    if (![_session canQueue:[s lengthOfBytesUsingEncoding:NSUTF8StringEncoding]+12]) { NSBeep(); return; }
    [self followPrompt];
    vterm_keyboard_start_paste(_t->vt);
    [_session send:[s stringByReplacingOccurrencesOfString:@"\n" withString:@"\r"]];
    vterm_keyboard_end_paste(_t->vt);
}
- (int)offset { return _mirror ? _mirrorOffset : _t->offset; }
- (void)setOffset:(int)n {
    n = _t->alternate ? 0 : MAX(0,MIN(_t->history,n));
    if (_mirror) _mirrorOffset = n;
    else _t->offset = n;
    self.needsDisplay = YES;
}

// The ring can change without scrolling when rows are popped, resized or cleared.
- (void)syncHistory {
    if (_screenRevision == _t->screenRevision && _historyRevision == _t->historyRevision) return;
    _screenRevision = _t->screenRevision;
    _historySnapshot = nil;
    _rangeText = nil;
    _stepCount = _stepHead = 0;
    if (_historyRevision == _t->historyRevision) return;
    _historyRevision = _t->historyRevision;
    _historyText = nil;
    _historyMiss = NO;
}

- (void)sessionUpdated {
    if (!_mirror && !_directoryUpdatePending) {
        // Coalesce output bursts so we don't query the shell for every PTY read.
        _directoryUpdatePending = YES;
        __weak TerminalView *weakView = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            TerminalView *view = weakView;
            if (!view) return;
            view->_directoryUpdatePending = NO;
            NSString *path = view.session.directory.stringByAbbreviatingWithTildeInPath;
            if (![view.window.subtitle isEqual:path]) view.window.subtitle = path;
        });
    }
    [self syncHistory];
    if (_t->bell) {
        _t->bell = false;
        if ([Prefs boolForKey:@"Audible"]) NSBeep();
        if ([Prefs boolForKey:@"Visual"]) {
            CABasicAnimation *flash = [CABasicAnimation animationWithKeyPath:@"opacity"];
            flash.fromValue = @0.35;
            flash.toValue = @1;
            flash.duration = 0.18;
            [_canvas addAnimation:flash forKey:@"bell"];
        }
    }
    unsigned long long delta = _t->scrolled - _scrolled;
    _scrolled = _t->scrolled;
    if (_mirror) self.offset = _mirrorOffset ? _mirrorOffset+(int)delta : 0;
    if (_selection.length && delta) {
        NSUInteger shift = delta*_t->cols;
        if (_selection.location >= shift + (HistoryLimit-_t->history)*_t->cols) {
            _selection.location -= shift;
            _anchor -= shift;
        } else _selection = NSMakeRange(0,0);
    }
    [_top sessionUpdated];
    self.needsDisplay = YES;
}

- (void)applyProfile:(NSDictionary *)p {
    _profile = p;
    if (_points != [p[@"size"] doubleValue] || ![_renderer.fontName isEqual:p[@"font"]]) {
        _points = [p[@"size"] doubleValue];
        _renderer.fontName = p[@"font"];
        [_renderer setFontSize:_points scale:self.window.backingScaleFactor ?: 2];
    }
    _t->foreground = [p[@"TextColor"] unsignedIntValue];
    _t->background = [p[@"BackgroundColor"] unsignedIntValue];
    _t->cursor = [p[@"CursorColor"] unsignedIntValue];
    _t->selection = [p[@"SelectionColor"] unsignedIntValue];
    self.window.backgroundColor = termColor(_t->background);
    [_top applyProfile:p];
    self.needsDisplay = YES;
}

- (void)toggleSplit:(id)sender {
    if (_mirror) { [(TerminalView *)self.superview toggleSplit:sender]; return; }
    if (_top) {
        [self.window makeFirstResponder:self];
        [_divider removeFromSuperlayer];
        _divider = nil;
        [_top removeFromSuperview];
        _top = nil;
    } else {
        NSRect rect = self.bounds;
        rect.size.height = floor(rect.size.height/2);
        _top = [[TerminalView alloc] initWithFrame:rect];
        _top->_mirror = YES;
        _top->_session = _session;
        [self addSubview:_top positioned:NSWindowBelow relativeTo:_findField];
        NSError *error = nil;
        if (![_top startAt:nil profile:_profile error:&error]) {
            [self toggleSplit:nil];
            if (error) [NSApp presentError:error];
            return;
        }
        _divider = [CALayer layer];
        _divider.backgroundColor = [NSColor colorWithWhite:.5 alpha:.55].CGColor;
        _divider.zPosition = 5;
        [self.layer addSublayer:_divider];
        _top.offset = MAX(1,_t->rows/2);
    }
    self.needsDisplay = YES;
}

- (BOOL)isSplit { return _top != nil; }
- (void)closeSplit:(id)sender { if (_mirror || _top) [self toggleSplit:sender]; }

- (void)clearBuffer:(id)sender {
    terminalClear(_t);
    [_marks removeAllIndexes];
    [self followPrompt];
    if (!_t->alternate && !_session.busy) [_session send:@"\014"];
    [(TerminalView *)self.window.contentView sessionUpdated];
}
- (void)resetTerminal:(id)sender {
    terminalReset(_t);
    [self followPrompt];
    if (!_session.busy) [_session send:@"\014"];
}

- (void)mark:(id)sender {
    VTermPos pos;
    vterm_state_get_cursorpos(_t->state,&pos);
    if (!_marks) _marks = [NSMutableIndexSet indexSet];
    if (_t->scrolled > _t->history)
        [_marks removeIndexesInRange:NSMakeRange(0,_t->scrolled-_t->history)];
    [_marks addIndex:_t->scrolled+pos.row];
}
- (void)goToMark:(NSMenuItem *)item {
    if (!_marks.count) { NSBeep(); return; }
    NSUInteger row = _t->scrolled-self.offset;
    NSUInteger result = item.tag<0 ? [_marks indexLessThanIndex:row] : [_marks indexGreaterThanIndex:row];
    if (result == NSNotFound || result+_t->history < _t->scrolled) { NSBeep(); return; }
    self.offset = result >= _t->scrolled ? 0 : (int)(_t->scrolled-result);
}

- (NSString *)history {
    [self syncHistory];
    if (_historySnapshot) return _historySnapshot;
    int history = _t->alternate ? 0 : _t->history;
    int cols = _t->cols;
    NSRange screen = NSMakeRange(HistoryLimit*cols,_t->rows*cols);
    // An edit can change both the live cells and their join with immutable saved rows.
    NSString *text = [self textInRange:screen cacheRows:YES];
    if (history) {
        NSString *prefix = _historyText;
        if (!prefix) {
            // A wide grid can still contain short lines. Budget the retained text
            // after trimming padding, and keep per-row reuse for oversized exports.
            NSUInteger estimate = history*cols;
            if (cols<=512 && estimate>HistoryTextLimit) {
                for (int i=-history; i<0 && estimate>HistoryTextLimit; i++) {
                    Line *saved = terminalHistoryLine(_t,i);
                    if (saved->encoded && saved->encoded<cols) estimate -= cols-saved->encoded-1;
                }
            }
            prefix = [self textInRange:NSMakeRange((HistoryLimit-history)*cols,history*cols)
                             cacheRows:estimate > HistoryTextLimit];
            if (prefix.length <= HistoryTextLimit) _historyText = prefix;
        }
        NSString *join = vterm_state_get_lineinfo(_t->state,0)->continuation ? @"" : @"\n";
        text = [prefix stringByAppendingString:[join stringByAppendingString:text]];
    }
    // Prioritize a full history read over a partial range within the shared budget.
    if (_historyText.length+text.length <= HistoryTextLimit) _historySnapshot = text.copy;
    if (_historyText.length+_historySnapshot.length+_rangeText.length > HistoryTextLimit) _rangeText = nil;
    return _historySnapshot ?: text;
}

- (void)findText:(NSMenuItem *)sender {
    NSInteger direction = [sender isKindOfClass:NSMenuItem.class] ? sender.tag : 0;
    if (direction && _query.length) {
        [self findPrevious:direction<0];
        return;
    }
    // Reuse one inline field. Tearing down a modal alert leaks AppKit accessibility observers.
    if (!_findField) {
        _findField = [[NSSearchField alloc] initWithFrame:NSMakeRect(NSWidth(self.bounds)-296,12,280,28)];
        _findField.autoresizingMask = NSViewMinXMargin | NSViewMaxYMargin;
        _findField.placeholderString = @"Find in terminal";
        _findField.accessibilityLabel = @"Find in terminal";
        _findField.delegate = self;
        [self addSubview:_findField];
    }
    _findField.stringValue = _query ?: @"";
    _findField.hidden = NO;
    [_findField selectText:nil];
}

- (void)controlTextDidEndEditing:(NSNotification *)note { _findField.hidden = YES; }

- (BOOL)control:(NSControl *)control textView:(NSTextView *)editor doCommandBySelector:(SEL)command {
    if (command != @selector(insertNewline:) && command != @selector(cancelOperation:)) return NO;
    NSString *text = editor.string.copy;
    [self.window makeFirstResponder:self];
    _findField.hidden = YES;
    if (command == @selector(insertNewline:) && text.length) {
        _query = text;
        [self findPrevious:NO];
    }
    return YES;
}

- (void)findPrevious:(BOOL)previous {
    // Both split views search the same ring on the main thread. Assign distinct
    // query IDs so a miss can only skip a complete, unchanged history row.
    [self syncHistory];
    static uint64_t nextID;
    if (_searchCols != _t->cols || ![_searched isEqualToString:_query]) {
        _searched = [_query copy];
        _searchCols = _t->cols;
        _searchID = ++nextID;
        _historyMiss = NO;
        _stepCount = _stepHead = 0;
    }
    // Cache only observed steps. Reversing a search is not necessarily its
    // inverse when matches overlap or the first selection cuts through a hit.
    for (unsigned i=0; i<_stepCount; i++) {
        FindStep step = _steps[i];
        if (step.previous == previous && NSEqualRanges(step.from,_selection)) {
            _selection = step.to;
            self.offset = _t->rows/2+HistoryLimit-(int)(_selection.location/_t->cols);
            return;
        }
    }
    BOOL skip = _historyMiss && (!_selection.length || _selection.location >= HistoryLimit*_t->cols);
    int first = _t->alternate || skip ? 0 : -_t->history, count = _t->rows-first;
    NSInteger start = _selection.length ? (NSInteger)(_selection.location/_t->cols)-HistoryLimit :
        (previous ? _t->rows-1 : first);
    start = MAX(first,MIN(start,_t->rows-1));
    const char *bytes = _query.UTF8String;
    const char *query = [_query canBeConvertedToEncoding:NSASCIIStringEncoding] ? bytes : NULL;
    uint32_t unicode = !query && bytes ? unicode_probe(bytes,[_query lengthOfBytesUsingEncoding:NSUTF8StringEncoding]) : 0;
    unichar unit = unicode<=0xffff ? unicode : 0xdc00+(unicode & 1023);
    uint64_t required = query ? search_mask(query,_query.length) : 0;
    // A middle pair avoids common prefixes. A one-character query checks just its first byte.
    NSUInteger length = query ? _query.length : 0;
    uint64_t masks[128];
    uint64_t goal = query ? literal_pattern(query,length,&masks) : 0;
    NSUInteger key = length > 1 ? (length-1)/2 : 0;
    // 128 cannot match any ASCII cell.
    uint8_t lead = length ? query[key] : 128, second = length>1 ? query[key+1] : 0;
    uint32_t fragment = lead | (second<<8);
    // Bias toward the filename while avoiding shared prefixes and extensions.
    if (goal && length>=4) memcpy(&fragment,query+(length-4)*2/3,4);
    if (unicode) second = 128;
    for (int i=0; i<=count; i++) {
        int row = first + (start-first+count+(previous ? -i : i))%count;
        // A forward pass starting at the oldest row reached the screen without a hit.
        if (row==0 && first<0 && !previous && !_selection.length) _historyMiss = YES;
        NSInteger base = (HistoryLimit+row)*_t->cols;
        int lo=0, hi=_t->cols;
        if (i==0 && _selection.length) {
            if (previous) hi = _selection.location%_t->cols;
            else lo = MIN((NSUInteger)_t->cols, NSMaxRange(_selection)-base);
        }
        Line *saved = !lo && hi == _t->cols ? terminalHistoryLine(_t,row) : NULL;
        if (saved && saved->missedSearch == _searchID) continue;
        if (saved && (required || unicode)) {
            bool possible = !saved->encoded ? cellCandidate(saved,fragment,unicode) :
                unicode ? unicode_candidate(saved->cells,saved->encoded,unicode) :
                search_row(saved->cells,saved->encoded,fragment,required,&masks,goal);
            if (!possible) {
                saved->missedSearch = _searchID;
                continue;
            }
        }
        @autoreleasepool {
            int map[VTERM_MAX_CHARS_PER_CELL*2*_t->cols];
            unichar chars[VTERM_MAX_CHARS_PER_CELL*2*_t->cols];
            NSUInteger n = rowText(_t,row,lo,hi,chars,saved ? NULL : map,YES,YES);
            // Foundation handles Unicode case folding and confirms every candidate.
            if (query || unicode) {
                NSUInteger j = 0;
                if (unicode>128) {
                    while (j<n && chars[j]!=unit) j++;
                } else {
                    while (j<n && chars[j]<128 && ((chars[j]|32)!=(lead|32) ||
                           (second && j+1<n && (chars[j+1]|32)!=(second|32)))) j++;
                }
                if (j==n) {
                    if (saved) saved->missedSearch = _searchID;
                    continue;
                }
            }
            NSString *line = [NSString stringWithCharacters:chars length:n];
            NSRange match = [line rangeOfString:_query options:NSCaseInsensitiveSearch|(previous?NSBackwardsSearch:0)];
            if (match.location==NSNotFound || !match.length) {
                if (saved) saved->missedSearch = _searchID;
                continue;
            }
            // Only a confirmed hit needs a UTF-16 to terminal-column map.
            if (saved) rowText(_t,row,lo,hi,chars,map,YES,YES);
            int left = map[match.location], right = map[NSMaxRange(match)-1];
            NSRange hit = NSMakeRange(base+left,right-left+1);
            _steps[_stepHead] = (FindStep){_selection,hit,previous};
            _stepHead = (_stepHead+1)%FindStepLimit;
            if (_stepCount<FindStepLimit) _stepCount++;
            _selection = hit;
            self.offset = _t->rows/2-row;
            return;
        }
    }
    NSBeep();
}

- (void)exportText:(id)sender {
    NSSavePanel *panel = [NSSavePanel savePanel];
    panel.nameFieldStringValue = @"Terminal.txt";
    if (panel.runModal != NSModalResponseOK) return;
    NSError *error;
    NSString *text = _selection.length ? [self textInRange:_selection] : self.history;
    if (![text writeToURL:panel.URL atomically:YES encoding:NSUTF8StringEncoding error:&error]) [NSApp presentError:error];
}
- (void)print:(id)sender {
    NSTextView *view = [[NSTextView alloc] initWithFrame:NSMakeRect(0,0,510,700)];
    view.string = _selection.length ? [self textInRange:_selection] : self.history;
    view.font = [NSFont monospacedSystemFontOfSize:9 weight:0];
    [view print:sender];
}
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    return [sender.draggingPasteboard canReadObjectForClasses:@[NSURL.class] options:@{NSPasteboardURLReadingFileURLsOnlyKey:@YES}]
        ? NSDragOperationCopy : NSDragOperationNone;
}
- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    NSArray *urls = [sender.draggingPasteboard readObjectsForClasses:@[NSURL.class] options:@{NSPasteboardURLReadingFileURLsOnlyKey:@YES}];
    NSMutableArray *paths = [NSMutableArray array];
    for (NSURL *url in urls) {
        if ([url.path rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) return NO;
        NSString *escaped = [url.path stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"];
        [paths addObject:[NSString stringWithFormat:@"'%@'",escaped]];
    }
    if (!paths.count) return NO;
    [self pasteString:[paths componentsJoinedByString:@" "]];
    return YES;
}
- (NSMenu *)menuForEvent:(NSEvent *)event {
    NSMenu *menu = [NSMenu new];
    [menu addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@""];
    [menu addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@""];
    [menu addItemWithTitle:@"Find…" action:@selector(findText:) keyEquivalent:@""];
    [menu addItemWithTitle:@"Clear Scrollback" action:@selector(clearBuffer:) keyEquivalent:@""];
    return menu;
}

- (BOOL)isAccessibilityElement { return YES; }
- (NSString *)accessibilityRole { return NSAccessibilityTextAreaRole; }
- (NSString *)accessibilityLabel { return @"Terminal"; }
- (id)accessibilityValue {
    if (!_t) return @"";
    return [self textInRange:NSMakeRange((HistoryLimit-self.offset)*_t->cols,_t->rows*_t->cols)];
}
@end

@interface App : NSObject <NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate>
- (NSWindow *)openWindow:(NSWindow *)parent state:(NSDictionary *)state;
@end

@implementation App {
    NSMutableSet<NSWindow *> *_windows;
    NSPoint _cascade;
    NSMenu *_groups;
}

static NSString *defaultWindowTitle(void) {
    NSString *version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    return [@"JTerm v" stringByAppendingString:version];
}

static NSMenu *submenu(NSString *title) {
    NSMenuItem *item = [NSApp.mainMenu addItemWithTitle:title action:nil keyEquivalent:@""];
    item.submenu = [[NSMenu alloc] initWithTitle:title];
    return item.submenu;
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    [Prefs registerDefaults:@{@"Restore":@YES,@"Inherit":@YES,@"HistoryRows":@(HistoryLimit),@"Visual":@YES}];
    _windows = [NSMutableSet set];
    NSApp.mainMenu = [NSMenu new];
    NSMenu *app = submenu(@"JTerm");
    [app addItemWithTitle:@"About JTerm" action:@selector(orderFrontStandardAboutPanel:) keyEquivalent:@""];
    [app addItemWithTitle:@"Settings…" action:@selector(settings:) keyEquivalent:@","].target = self;
    [app addItemWithTitle:@"Permissions…" action:@selector(permissions:) keyEquivalent:@""].target = self;
    [app addItem:NSMenuItem.separatorItem];
    [app addItemWithTitle:@"Hide JTerm" action:@selector(hide:) keyEquivalent:@"h"];
    [app addItemWithTitle:@"Quit JTerm" action:@selector(terminate:) keyEquivalent:@"q"];
    NSMenu *shell = submenu(@"Shell");
    [shell addItemWithTitle:@"New Window" action:@selector(newWindow:) keyEquivalent:@"n"].target = self;
    [shell addItemWithTitle:@"New Tab" action:@selector(newTab:) keyEquivalent:@"t"].target = self;
    [shell addItemWithTitle:@"New Command…" action:@selector(newCommand:) keyEquivalent:@"N"].target = self;
    NSMenuItem *ssh = [shell addItemWithTitle:@"New Remote Connection…" action:@selector(newCommand:) keyEquivalent:@"K"];
    ssh.tag = 1; ssh.target = self;
    [shell addItemWithTitle:@"Export Text…" action:@selector(exportText:) keyEquivalent:@"s"];
    [shell addItemWithTitle:@"Print…" action:@selector(print:) keyEquivalent:@"p"];
    [shell addItem:NSMenuItem.separatorItem];
    NSMenuItem *others = [shell addItemWithTitle:@"Close Other Tabs" action:@selector(closeOthers:) keyEquivalent:@"w"];
    others.target = self;
    others.keyEquivalentModifierMask = NSEventModifierFlagCommand|NSEventModifierFlagOption;
    NSMenuItem *all = [shell addItemWithTitle:@"Close All" action:@selector(closeOthers:) keyEquivalent:@"W"];
    all.target = self; all.tag = 2;
    all.keyEquivalentModifierMask = NSEventModifierFlagCommand|NSEventModifierFlagOption|NSEventModifierFlagShift;
    NSMenuItem *whole = [shell addItemWithTitle:@"Close Window" action:@selector(closeOthers:) keyEquivalent:@"W"];
    whole.target = self; whole.tag = 1;
    [shell addItemWithTitle:@"Close" action:@selector(performClose:) keyEquivalent:@"w"];
    NSMenu *edit = submenu(@"Edit");
    [edit addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [edit addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [edit addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    [edit addItem:NSMenuItem.separatorItem];
    [edit addItemWithTitle:@"Find…" action:@selector(findText:) keyEquivalent:@"f"];
    [edit addItemWithTitle:@"Find Next" action:@selector(findText:) keyEquivalent:@"g"].tag = 1;
    [edit addItemWithTitle:@"Find Previous" action:@selector(findText:) keyEquivalent:@"G"].tag = -1;
    [edit addItemWithTitle:@"Clear Scrollback" action:@selector(clearBuffer:) keyEquivalent:@"k"];
    [edit addItemWithTitle:@"Reset Terminal" action:@selector(resetTerminal:) keyEquivalent:@""];
    [edit addItemWithTitle:@"Add Mark" action:@selector(mark:) keyEquivalent:@"u"];
    [edit addItemWithTitle:@"Previous Mark" action:@selector(goToMark:) keyEquivalent:@"["].tag = -1;
    [edit addItemWithTitle:@"Next Mark" action:@selector(goToMark:) keyEquivalent:@"]"].tag = 1;
    NSMenu *view = submenu(@"View");
    [view addItemWithTitle:@"Split Pane" action:@selector(toggleSplit:) keyEquivalent:@"d"];
    [view addItemWithTitle:@"Close Split Pane" action:@selector(closeSplit:) keyEquivalent:@"D"];
    [view addItemWithTitle:@"Toggle Tab Bar" action:@selector(toggleTabBar:) keyEquivalent:@"T"];
    [view addItemWithTitle:@"Show All Tabs" action:@selector(toggleTabOverview:) keyEquivalent:@"|"];
    [view addItemWithTitle:@"Inspector…" action:@selector(inspect:) keyEquivalent:@"i"].target = self;
    [view addItemWithTitle:@"Edit Title…" action:@selector(editTitle:) keyEquivalent:@"I"].target = self;
    [view addItem:NSMenuItem.separatorItem];
    [view addItemWithTitle:@"Larger Text" action:@selector(zoomText:) keyEquivalent:@"="].tag = 1;
    [view addItemWithTitle:@"Smaller Text" action:@selector(zoomText:) keyEquivalent:@"-"].tag = -1;
    [view addItemWithTitle:@"Actual Size" action:@selector(zoomText:) keyEquivalent:@"0"];
    submenu(@"Profiles").delegate = self;
    _groups = submenu(@"Window Groups");
    _groups.delegate = self;
    NSMenu *window = submenu(@"Window");
    NSApp.windowsMenu = window;
    [window addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
    [window addItemWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""];
    [window addItemWithTitle:@"Previous Tab" action:@selector(selectPreviousTab:) keyEquivalent:@"{"];
    [window addItemWithTitle:@"Next Tab" action:@selector(selectNextTab:) keyEquivalent:@"}"];
    if ([Prefs boolForKey:@"Restore"]) [self restoreLayout:[Prefs arrayForKey:@"LastLayout"]];
    if (!_windows.count) [self newWindow:nil];
    [self permissions:nil];
}

- (void)requestPermission:(NSButton *)sender {
    NSString *pane = sender.identifier;
    if ([pane isEqual:@"Privacy_Accessibility"] && !AXIsProcessTrusted()) {
        AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{(__bridge NSString *)kAXTrustedCheckOptionPrompt:@YES});
        return;
    }
    if ([pane isEqual:@"Privacy_ScreenCapture"] && !CGPreflightScreenCaptureAccess()) {
        if (CGRequestScreenCaptureAccess()) return;
    }
    if ([pane isEqual:@"Privacy_ListenEvent"] && !CGPreflightListenEventAccess()) {
        if (CGRequestListenEventAccess()) return;
    }
    AVMediaType media = [pane isEqual:@"Privacy_Camera"] ? AVMediaTypeVideo :
                        [pane isEqual:@"Privacy_Microphone"] ? AVMediaTypeAudio : nil;
    if (media && [AVCaptureDevice authorizationStatusForMediaType:media] == AVAuthorizationStatusNotDetermined) {
        [AVCaptureDevice requestAccessForMediaType:media completionHandler:^(BOOL allowed) {}];
        return;
    }
    [self openPrivacy:sender];
}

- (void)openPrivacy:(NSButton *)sender {
    NSString *pane = sender.identifier;
    NSString *base = @"x-apple.systempreferences:com.apple.preference.security";
    NSURL *url = [NSURL URLWithString:[base stringByAppendingFormat:@"?%@",pane]];
    if (![NSWorkspace.sharedWorkspace openURL:url])
        [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:base]];
}

- (BOOL)hasFullDiskAccess {
    // macOS has no call that asks. Everyone may read this file, but only with Full Disk Access.
    int fd = open("/Library/Application Support/com.apple.TCC/TCC.db", O_RDONLY|O_CLOEXEC);
    if (fd < 0) return errno != EPERM && errno != EACCES;
    close(fd);
    return YES;
}

- (NSAlert *)diskAccessAlert {
    if ([self hasFullDiskAccess]) return nil;
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"Allow Full Disk Access for JTerm?";
    alert.informativeText = @"Turn on JTerm in System Settings → Privacy & Security → Full Disk Access, then reopen JTerm. "
        @"Commands you run can then read private data, including Mail and Messages. "
        @"JTerm asks at every launch until access is on.";
    [alert addButtonWithTitle:@"Open Settings…"].identifier = @"Privacy_AllFiles";
    [alert addButtonWithTitle:@"Not Now"];
    return alert;
}

- (NSAlert *)permissionAlertForLaunch:(BOOL)launch {
    if (launch && [Prefs boolForKey:@"ReviewedPermissions"]) return [self diskAccessAlert];
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"Which permissions should JTerm have?";
    alert.informativeText = @"All access is optional and may extend to commands you run. "
        @"macOS may ask about folders, devices or other apps only when you first use them. "
        @"Change access later in System Settings → Privacy & Security.";
    [alert addButtonWithTitle:@"Continue"];
    [alert addButtonWithTitle:@"Ask Next Time"];
    NSMutableArray *rows = [NSMutableArray array];
    for (NSArray *entry in @[
        @[@"Files & Folders", @"Use protected folders and drives", @"Privacy_FilesAndFolders"],
        @[@"Local Network", @"Find nearby devices and servers", @"Privacy_LocalNetwork"],
        @[@"Automation", @"Send commands to other apps", @"Privacy_Automation"],
        @[@"Full Disk Access", @"Read private data including Mail and Messages", @"Privacy_AllFiles"],
        @[@"Accessibility", @"Control other apps and their windows", @"Privacy_Accessibility"],
        @[@"Screen Recording", @"Capture what appears on your screen", @"Privacy_ScreenCapture"],
        @[@"Input Monitoring", @"Observe keystrokes in other apps", @"Privacy_ListenEvent"],
        @[@"Camera", @"Capture video", @"Privacy_Camera"],
        @[@"Microphone", @"Record audio", @"Privacy_Microphone"]
    ]) {
        if ([entry[2] isEqual:@"Privacy_LocalNetwork"]) {
            if (@available(macOS 15.0, *)) {} else continue;
        }
        BOOL settings = [@[@"Privacy_FilesAndFolders", @"Privacy_LocalNetwork", @"Privacy_Automation",
                           @"Privacy_AllFiles"] containsObject:entry[2]];
        NSString *title = settings ? @"Settings…" : @"Request…";
        NSButton *button = [NSButton buttonWithTitle:title target:self
            action:settings ? @selector(openPrivacy:) : @selector(requestPermission:)];
        button.identifier = entry[2];
        button.accessibilityLabel = [NSString stringWithFormat:@"%@ %@",title,entry[0]];
        NSTextField *name = [NSTextField labelWithString:entry[0]];
        name.font = [NSFont boldSystemFontOfSize:NSFont.systemFontSize];
        NSTextField *detail = [NSTextField labelWithString:entry[1]];
        detail.textColor = NSColor.secondaryLabelColor;
        detail.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
        NSStackView *text = [NSStackView stackViewWithViews:@[name,detail]];
        text.orientation = NSUserInterfaceLayoutOrientationVertical;
        text.alignment = NSLayoutAttributeLeading;
        text.spacing = 1;
        [rows addObject:@[text,button]];
    }
    NSGridView *grid = [NSGridView gridViewWithViews:rows];
    grid.columnSpacing = 20;
    grid.rowSpacing = 9;
    grid.yPlacement = NSGridCellPlacementCenter;
    [grid setFrameSize:grid.fittingSize];
    alert.accessoryView = grid;
    return alert;
}

static void finishPermissionSetup(NSModalResponse response) {
    [Prefs setBool:response == NSAlertFirstButtonReturn forKey:@"ReviewedPermissions"];
}

- (void)permissions:(id)sender {
    NSWindow *window = self.active.window ?: _windows.anyObject;
    if (!window || window.attachedSheet) return;
    NSAlert *alert = [self permissionAlertForLaunch:sender == nil];
    NSButton *first = alert.buttons.firstObject;
    [alert beginSheetModalForWindow:window completionHandler:^(NSModalResponse response) {
        if (!first.identifier) finishPermissionSetup(response);
        else if (response == NSAlertFirstButtonReturn) [self openPrivacy:first];
    }];
}

- (void)newWindow:(id)sender { [self openWindow:nil state:nil]; }
- (void)newTab:(id)sender { [self openWindow:self.active.window state:nil]; }

- (TerminalView *)active { return [_windows containsObject:NSApp.keyWindow] ? (TerminalView *)NSApp.keyWindow.contentView : nil; }

- (void)settings:(id)sender {
    TerminalView *view = self.active;
    NSDictionary *p = editProfile(view.profile ?: defaultProfile());
    if (!p) return;
    [self saveProfile:p];
    [view applyProfile:p];
    if (![Prefs boolForKey:@"SaveText"] || ![Prefs boolForKey:@"Restore"])
        [Prefs removeObjectForKey:@"LastLayout"];
}

- (void)saveProfile:(NSDictionary *)p {
    NSMutableDictionary *saved = [[Prefs dictionaryForKey:@"Profiles"] mutableCopy] ?: [NSMutableDictionary dictionary];
    saved[p[@"name"]] = p;
    [Prefs setObject:saved forKey:@"Profiles"];
}

- (void)menuNeedsUpdate:(NSMenu *)menu {
    [menu removeAllItems];
    BOOL group = menu == _groups;
    NSDictionary *items = group ? [Prefs dictionaryForKey:@"WindowGroups"] : profiles();
    for (NSString *name in [items.allKeys sortedArrayUsingSelector:@selector(localizedStandardCompare:)]) {
        NSMenuItem *item = [menu addItemWithTitle:name action:group ? @selector(loadGroup:) : @selector(changeProfile:) keyEquivalent:@""];
        item.target = self;
        item.representedObject = items[name];
        if (!group) item.state = [name isEqual:self.active.profile[@"name"]];
    }
    if (menu.numberOfItems) [menu addItem:NSMenuItem.separatorItem];
    if (group) {
        [menu addItemWithTitle:@"Save Window Group…" action:@selector(saveGroup:) keyEquivalent:@""].target = self;
        [menu addItemWithTitle:@"Remove Window Group…" action:@selector(removeGroup:) keyEquivalent:@""].target = self;
    } else {
        [menu addItemWithTitle:@"Import Profile…" action:@selector(importProfile:) keyEquivalent:@""].target = self;
        [menu addItemWithTitle:@"Export Profile…" action:@selector(exportProfile:) keyEquivalent:@""].target = self;
        [menu addItemWithTitle:@"Edit Profile…" action:@selector(settings:) keyEquivalent:@""].target = self;
    }
}

- (void)changeProfile:(NSMenuItem *)item { [self.active applyProfile:item.representedObject]; }
- (void)importProfile:(id)sender {
    TerminalView *view = self.active;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    if (panel.runModal != NSModalResponseOK) return;
    NSDictionary *p = readProfile(panel.URL);
    if (!p) {
        NSAlert *alert = [NSAlert new];
        alert.messageText = @"Choose a valid .terminal profile.";
        [alert runModal];
        return;
    }
    if (profiles()[p[@"name"]]) {
        NSString *name = askText(@"Save imported profile as", [p[@"name"] stringByAppendingString:@" Copy"], @"Save");
        if (!name.length || profiles()[name]) return;
        NSMutableDictionary *copy = [p mutableCopy];
        copy[@"name"] = name;
        p = copy;
    }
    [self saveProfile:p];
    [view applyProfile:p];
}
- (void)exportProfile:(id)sender {
    NSDictionary *p = self.active.profile ?: defaultProfile();
    NSSavePanel *panel = [NSSavePanel savePanel];
    panel.nameFieldStringValue = [p[@"name"] stringByAppendingString:@".terminal"];
    if (panel.runModal != NSModalResponseOK) return;
    NSError *error = nil;
    if (!writeProfile(p,panel.URL,&error) && error) [NSApp presentError:error];
}

- (NSArray *)layoutWithText:(BOOL)includeText {
    NSMutableArray *layout = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    for (NSWindow *window in NSApp.orderedWindows.reverseObjectEnumerator) {
        if (![_windows containsObject:window] || [seen containsObject:window]) continue;
        NSMutableArray *tabs = [NSMutableArray array];
        for (NSWindow *tab in window.tabbedWindows ?: @[window]) {
            if (![_windows containsObject:tab]) continue;
            [seen addObject:tab];
            TerminalView *view = (TerminalView *)tab.contentView;
            NSMutableDictionary *entry = [@{@"path":view.session.directory,
                @"profile":view.profile[@"name"],@"size":view.profile[@"size"],@"split":@(view.isSplit),
                @"active":@(tab == (window.tabGroup.selectedWindow ?: window))} mutableCopy];
            if (![tab.title isEqual:defaultWindowTitle()]) entry[@"title"] = tab.title;
            if (includeText && !view.session.terminal->alternate) {
                @autoreleasepool {
                    NSString *text = view.history;
                    if (text.length > 65536) {
                        NSUInteger start = text.length-65536;
                        if (CFStringIsSurrogateLowCharacter([text characterAtIndex:start])) start++;
                        text = [text substringFromIndex:start];
                    }
                    entry[@"text"] = [text stringByTrimmingCharactersInSet:NSCharacterSet.newlineCharacterSet];
                }
            }
            [tabs addObject:entry];
        }
        if (tabs.count) [layout addObject:@{@"frame":NSStringFromRect(window.frame),@"tabs":tabs}];
    }
    return layout;
}
- (void)restoreLayout:(NSArray *)layout {
    for (NSDictionary *group in layout) {
        NSWindow *parent = nil, *active = nil;
        for (NSDictionary *entry in group[@"tabs"]) {
            NSWindow *window = [self openWindow:parent state:entry];
            if (!window) continue;
            if (!parent) {
                parent = window;
                NSRect frame = NSRectFromString(group[@"frame"]);
                if (frame.size.width>=360 && frame.size.height>=200 && frame.size.width<=16384 && frame.size.height<=16384)
                    [window setFrame:[window constrainFrameRect:frame toScreen:window.screen] display:YES];
            }
            if ([entry[@"active"] boolValue]) active = window;
        }
        [(active ?: parent) makeKeyAndOrderFront:nil];
    }
}
- (void)loadGroup:(NSMenuItem *)item { [self restoreLayout:item.representedObject]; }
- (void)saveGroup:(id)sender {
    NSString *name = askText(@"Save windows and working directories",@"",@"Save");
    if (!name.length) return;
    NSMutableDictionary *groups = [[Prefs dictionaryForKey:@"WindowGroups"] mutableCopy] ?: [NSMutableDictionary dictionary];
    if (groups[name]) { NSBeep(); return; }
    groups[name] = [self layoutWithText:NO];
    [Prefs setObject:groups forKey:@"WindowGroups"];
}
- (void)removeGroup:(id)sender {
    NSString *name = askText(@"Enter the saved group name to remove",@"",@"Remove");
    if (!name.length) return;
    NSMutableDictionary *groups = [[Prefs dictionaryForKey:@"WindowGroups"] mutableCopy];
    [groups removeObjectForKey:name];
    if (groups) [Prefs setObject:groups forKey:@"WindowGroups"];
}
- (void)editTitle:(id)sender {
    NSWindow *window = self.active.window;
    NSString *newTitle = askText(@"Window title",window.title,@"Rename");
    if (newTitle.length) window.title = newTitle;
}
- (void)inspect:(id)sender {
    TerminalView *view = self.active;
    if (!view) return;
    Session *s = view.session;
    NSAlert *a = [NSAlert new];
    a.messageText = view.window.title;
    a.informativeText = [NSString stringWithFormat:@"%@  ·  %@\n%d columns × %d rows\n%d of %d history rows\n%@",
        s.process,s.tty,s.terminal->cols,s.terminal->rows,s.terminal->history,s.terminal->limit,s.directory];
    [a runModal];
}
- (void)newCommand:(NSMenuItem *)sender {
    NSString *line = askText(sender.tag ? @"SSH destination (user@host)" : @"Command in a new shell",@"",sender.tag ? @"Connect" : @"Run");
    if (!line.length || [line rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location!=NSNotFound) return;
    if (sender.tag) {
        NSCharacterSet *valid = [NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ.-_@:%"];
        if ([line hasPrefix:@"-"] || [line rangeOfCharacterFromSet:valid.invertedSet].location!=NSNotFound) { NSBeep(); return; }
        line = [@"ssh " stringByAppendingString:line];
    }
    NSWindow *window = [self openWindow:nil state:nil];
    [((TerminalView *)window.contentView).session send:[line stringByAppendingString:@"\r"]];
}
- (void)closeOthers:(NSMenuItem *)item {
    NSWindow *current = self.active.window;
    NSArray *targets = item.tag==2 ? _windows.allObjects : current.tabbedWindows ?: @[current];
    for (NSWindow *tab in targets) {
        if (!item.tag && tab==current) continue;
        if (![self windowShouldClose:tab]) return;
    }
    for (NSWindow *tab in targets) if (item.tag || tab!=current) [tab close];
}
- (void)applicationWillTerminate:(NSNotification *)note {
    if ([Prefs boolForKey:@"Restore"] && _windows.count)
        [Prefs setObject:[self layoutWithText:[Prefs boolForKey:@"SaveText"]] forKey:@"LastLayout"];
    else [Prefs removeObjectForKey:@"LastLayout"];
    for (NSWindow *w in _windows) [((TerminalView *)w.contentView).session close];
}

- (NSWindow *)openWindow:(NSWindow *)parent state:(NSDictionary *)state {
    TerminalView *source = self.active;
    NSString *directory = state[@"path"] ?: ([Prefs boolForKey:@"Inherit"] ? source.session.directory : nil);
    NSDictionary *profile = state ? profiles()[state[@"profile"] ?: @""] : (parent ? source.profile : nil);
    if (!profile) profile = defaultProfile();
    if ([state[@"size"] integerValue]>=10 && [state[@"size"] integerValue]<=30) {
        NSMutableDictionary *copy = [profile mutableCopy];
        copy[@"size"] = state[@"size"];
        profile = copy;
    }
    NSRect frame = parent ? parent.contentView.bounds : NSMakeRect(0,0,992,612);
    NSWindow *window = [[NSWindow alloc] initWithContentRect:frame styleMask:
        NSWindowStyleMaskTitled|NSWindowStyleMaskResizable|NSWindowStyleMaskClosable|NSWindowStyleMaskMiniaturizable
        backing:NSBackingStoreBuffered defer:NO];
    window.releasedWhenClosed = NO;
    NSString *title = state[@"title"];
    window.title = !title || [title isEqual:@"M4Term  —  zsh"] || [title isEqual:@"JTerm  —  zsh"]
        ? defaultWindowTitle() : title;
    window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    window.titlebarSeparatorStyle = NSTitlebarSeparatorStyleNone;
    window.backgroundColor = [NSColor colorWithSRGBRed:17/255. green:21/255. blue:28/255. alpha:1];
    window.contentMinSize = NSMakeSize(360,200);
    window.acceptsMouseMovedEvents = YES;
    window.tabbingMode = NSWindowTabbingModeDisallowed;
    window.tabbingIdentifier = @"JTerm";
    TerminalView *view = [[TerminalView alloc] initWithFrame:frame];
    window.contentView = view;
    NSError *error = nil;
    if (![view startAt:directory profile:profile error:&error]) {
        if (error) [NSApp presentError:error];
        [window close];
        if (!_windows.count) [NSApp terminate:nil];
        return nil;
    }
    if ([Prefs boolForKey:@"SaveText"] && [state[@"text"] length]) {
        // Only feed printable text into the display. Never replay a command or an escape.
        NSString *text = [[state[@"text"] componentsSeparatedByCharactersInSet:NSCharacterSet.controlCharacterSet] componentsJoinedByString:@"\r\n"];
        NSData *data = [[text stringByAppendingString:@"\r\n── Restored scrollback ──\r\n"] dataUsingEncoding:NSUTF8StringEncoding];
        terminalFeed(view.session.terminal,data.bytes,data.length);
    }
    if ([state[@"split"] boolValue]) [view toggleSplit:nil];
    [_windows addObject:window];
    window.delegate = self;
    if (parent) {
        window.tabbingMode = parent.tabbingMode = NSWindowTabbingModePreferred;
        [parent addTabbedWindow:window ordered:NSWindowAbove];
    } else {
        [window center];
        if (_windows.count == 1) _cascade = NSMakePoint(NSMinX(window.frame),NSMaxY(window.frame));
        _cascade = [window cascadeTopLeftFromPoint:_cascade];
    }
    [window makeFirstResponder:view];
    [window makeKeyAndOrderFront:nil];
    window.tabbingMode = NSWindowTabbingModeAutomatic;
    if (parent) parent.tabbingMode = NSWindowTabbingModeAutomatic;
    return window;
}
- (void)windowDidBecomeKey:(NSNotification *)note {
    TerminalView *view = (TerminalView *)[note.object contentView];
    vterm_state_focus_in(view.session.terminal->state);
    view.needsDisplay = YES;
}
- (void)windowDidResignKey:(NSNotification *)note {
    TerminalView *view = (TerminalView *)[note.object contentView];
    vterm_state_focus_out(view.session.terminal->state);
    view.needsDisplay = YES;
}
- (BOOL)windowShouldClose:(NSWindow *)window {
    return !((TerminalView *)window.contentView).session.busy || confirmClose();
}
- (void)windowWillClose:(NSNotification *)note {
    TerminalView *view = (TerminalView *)[note.object contentView];
    [view.session close];
    [(NSWindow *)note.object setDelegate:nil];
    [_windows removeObject:note.object];
}
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    for (NSWindow *window in _windows)
        if (((TerminalView *)window.contentView).session.busy && !confirmClose()) return NSTerminateCancel;
    return NSTerminateNow;
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender { return YES; }
@end

@interface NSWindow (Scripting)
- (NSArray<TerminalView *> *)shellTabs;
- (TerminalView *)currentShell;
@end
@implementation NSWindow (Scripting)
- (NSArray<TerminalView *> *)shellTabs {
    if (![self.contentView isKindOfClass:TerminalView.class]) return @[];
    return [(self.tabbedWindows ?: @[self]) valueForKey:@"contentView"];
}
- (TerminalView *)currentShell {
    return (TerminalView *)(self.tabGroup.selectedWindow ?: self).contentView;
}
- (void)setCurrentShell:(TerminalView *)view {
    if ([self.shellTabs containsObject:view]) [view.window makeKeyAndOrderFront:nil];
}
@end

@implementation TerminalView (Scripting)
- (NSScriptObjectSpecifier *)objectSpecifier {
    NSWindow *window = self.window.tabGroup.selectedWindow ?: self.window;
    NSScriptObjectSpecifier *container = window.objectSpecifier;
    NSUInteger index = [window.shellTabs indexOfObjectIdenticalTo:self];
    if (!container || index==NSNotFound) return nil;
    return [[NSIndexSpecifier alloc] initWithContainerClassDescription:container.keyClassDescription
        containerSpecifier:container key:@"shellTabs" index:index];
}
- (NSString *)visibleText { return self.accessibilityValue; }
- (BOOL)shellBusy { return self.session.busy; }
- (NSString *)shellTTY { return self.session.tty; }
- (NSString *)shellDirectory { return self.session.directory; }
- (NSArray *)shellProcesses { return @[self.session.process]; }
- (BOOL)shellSelected { return self.window.currentShell == self; }
- (void)setShellSelected:(BOOL)select { if (select) [self.window makeKeyAndOrderFront:nil]; }
- (NSString *)shellTitle { return self.window.title; }
- (void)setShellTitle:(NSString *)title { self.window.title = title; }
@end

@interface RunShellCommand : NSScriptCommand
@end
@implementation RunShellCommand
- (id)performDefaultImplementation {
    if (![self.directParameter isKindOfClass:NSString.class] && self.directParameter) { self.scriptErrorNumber = -1700; return nil; }
    id target = self.evaluatedArguments[@"Target"];
    if ([target isKindOfClass:NSScriptObjectSpecifier.class]) target = [target objectsByEvaluatingSpecifier];
    if ([self.directParameter lengthOfBytesUsingEncoding:NSUTF8StringEncoding]>1048576) {
        self.scriptErrorNumber = -1700;
        return nil;
    }
    if (!self.arguments[@"Target"]) target = [(App *)NSApp.delegate openWindow:nil state:nil];
    if ([target isKindOfClass:NSWindow.class]) target = [target currentShell];
    if (![target isKindOfClass:TerminalView.class] || ![target window]) {
        self.scriptErrorNumber = -1728;
        self.scriptErrorString = @"The requested terminal session does not exist.";
        return nil;
    }
    NSString *text = self.directParameter;
    if (text.length) {
        Session *session = ((TerminalView *)target).session;
        if (![session canQueue:[text lengthOfBytesUsingEncoding:NSUTF8StringEncoding]+1]) {
            self.scriptErrorNumber = -1712;
            return nil;
        }
        [session send:[text stringByAppendingString:@"\r"]];
    }
    return target;
}
@end

int main(void) {
    @autoreleasepool {
        setenv("TERM","xterm-256color",1);
        setenv("COLORTERM","truecolor",1);
        setenv("TERM_PROGRAM","JTerm",1);
        setenv("TERM_PROGRAM_VERSION","0.2",1);
        if (!getenv("LANG")) setenv("LANG","en_US.UTF-8",1);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
            @autoreleasepool { [Renderer preparePipeline:NULL]; }
        });
        [NSApplication sharedApplication];
        __attribute__((objc_precise_lifetime)) App *delegate = [App new];
        NSApp.delegate = delegate;
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        [NSApp run];
    }
    return 0;
}
