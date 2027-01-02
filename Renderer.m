#import "Renderer.h"
#import <Metal/Metal.h>
#import <CoreText/CoreText.h>

typedef struct {
    uint16_t x, y;
    uint32_t ink, paper, style;
} Cell;

static inline Cell baseCell(Terminal *t, VTermScreenCell src) {
    return (Cell){ .x=UINT16_MAX,
        .ink=terminalRGB(t,src.attrs.reverse ? src.bg : src.fg),
        .paper=terminalRGB(t,src.attrs.reverse ? src.fg : src.bg),
        .style=(src.attrs.underline ? 1 : 0) | (src.attrs.strike ? 2 : 0) };
}

// Missing glyphs fall back to the cell path, including atlas reset and retry.
static inline BOOL paintAscii(Terminal *t, Cell *line, const uint32_t ascii[4][128],
                              const unsigned char *text, int col, int end, int used, VTermScreenCell style) {
    Cell base = baseCell(t,style);
    const uint32_t *atlas = ascii[style.attrs.bold + 2*style.attrs.italic];
    int limit = style.attrs.conceal ? col : MIN(used,end);
    for (; col<limit; col++) {
        uint32_t pos = text[col] <= ' ' ? UINT16_MAX : atlas[text[col]];
        if (!pos) return NO;
        line[col] = base;
        line[col].x = (uint16_t)pos;
        line[col].y = pos >> 16;
    }
    for (; col<end; col++) line[col] = base;
    return YES;
}

typedef struct {
    const unsigned char *text;
    int used, bytes;
} Codepoints;

static inline uint32_t pointAt(Codepoints points, int col) {
    if (col >= points.used) return 0;
    if (points.bytes == 2) {
        uint16_t half;
        memcpy(&half,points.text+2*col,sizeof half);
        return half == UINT16_MAX ? UINT32_MAX : half;
    }
    uint32_t ch;
    memcpy(&ch,points.text+4*col,sizeof ch);
    return ch;
}

static inline void paintSelection(Terminal *t, Cell *c) {
    c->paper = t->selection;
    c->ink = 0xFFFFFF;
}

static inline void paintCursor(Terminal *t, Cell *c) {
    if (t->cursorShape == VTERM_PROP_CURSORSHAPE_BAR_LEFT) c->style |= 4;
    else if (t->cursorShape == VTERM_PROP_CURSORSHAPE_UNDERLINE) c->style |= 8;
    else { c->paper = t->cursor; c->ink = t->background; }
}

typedef struct {
    uint32_t left, top, width, height, cols, rows, background, cursor;
} Layout;
typedef struct {
    uint32_t chars[VTERM_MAX_CHARS_PER_CELL];
    int font, width;
} GlyphKey;
typedef struct {
    GlyphKey key;
    uint32_t slot;
} MarkedGlyph;
typedef struct {
    uint64_t key;
    uint32_t slot;
} SingleGlyph;

NSString *cellString(VTermScreenCell cell) {
    if (!cell.chars[0]) return @" ";
    if (cell.chars[0] == UINT32_MAX) return @"";
    if (cell.chars[0] < 128 && !cell.chars[1]) {
        static NSString *ascii[128];
        unsigned ch = cell.chars[0];
        if (!ascii[ch]) ascii[ch] = [NSString stringWithFormat:@"%c",ch];
        return ascii[ch];
    }
    int n = 0;
    while (n < VTERM_MAX_CHARS_PER_CELL && cell.chars[n]) n++;
    return [[NSString alloc] initWithBytes:cell.chars length:n*4 encoding:NSUTF32LittleEndianStringEncoding] ?: @"�";
}

typedef struct {
    uint64_t stamp;
    int row, col, shape;
    uint32_t color;
} CursorRow;

typedef struct {
    CursorRow cursor;
    uint64_t stamp[VTERM_TRACKED_ROWS];
    uint64_t screen, revision;
    int offset;
    NSRange selection;
    uint32_t selectionColor;
} GridCache;

// Live row stamps include the current highlight. When dragging, keep the
// fully highlighted rows and invalidate only rows whose coverage changed.
static void updateSelection(GridCache *cache, Terminal *t, NSRange selection) {
    NSRange old = cache->selection;
    BOOL recolor = cache->selectionColor != t->selection;
    if (!recolor && NSEqualRanges(old,selection)) return;
    for (int r=0; r<MIN(t->rows,VTERM_TRACKED_ROWS); r++) {
        NSRange line = NSMakeRange((r+HistoryLimit)*t->cols,t->cols);
        NSRange a = NSIntersectionRange(old,line), b = NSIntersectionRange(selection,line);
        if (a.length != b.length || (a.length && (a.location != b.location || recolor))) {
            cache->stamp[r] = 0;
            if (cache->cursor.row == r) cache->cursor.stamp = 0;
        }
    }
    cache->selection = selection;
    cache->selectionColor = t->selection;
}

// The first live row stamp also changes on palette edits and screen replacement.
static NSRange reuseHistory(Terminal *t, int offset, Cell *out, GridCache *cache,
                            const Cell *source, const GridCache *previous) {
    int physical;
    uint64_t tag = vterm_screen_row_stamp(t->screen,0,&physical);
    if (tag && tag == cache->screen && t->historyRevision == cache->revision && offset == cache->offset)
        return NSMakeRange(0,MIN(t->rows,offset));

    cache->screen = tag;
    cache->revision = t->historyRevision;
    cache->offset = offset;
    if (!tag || !source || tag != previous->screen || t->historyRevision != previous->revision)
        return NSMakeRange(0,0);

    // Row r now shows the same saved text as r-shift in the preceding frame.
    int shift = offset - previous->offset;
    int first = MAX(0,shift), end = MIN(MIN(t->rows,offset),t->rows+shift);
    if (first >= end) return NSMakeRange(0,0);
    size_t cols = t->cols;
    memcpy(out+first*cols,source+(first-shift)*cols,(end-first)*cols*sizeof(Cell));
    if (first < VTERM_TRACKED_ROWS)
        memset(cache->stamp+first,0,(MIN(end,VTERM_TRACKED_ROWS)-first)*sizeof(uint64_t));
    return NSMakeRange(first,end-first);
}

// Every tab with the same font and pixel size draws from one set of glyphs.
@interface Atlas : NSObject
@end
@implementation Atlas {
@public
    id<MTLTexture> texture;
    NSMutableDictionary<NSData *, NSNumber *> *glyphs;
    NSFont *fonts[4];
    int width, height, next, across, capacity;
    uint32_t ascii[4][128];
    SingleGlyph recent[64][4];
    MarkedGlyph marked[32][2];
    CGContextRef bitmap;
    uint64_t version; // Changes when saved positions become invalid.
    __weak Renderer *filler;
}

+ (Atlas *)atlasWithFont:(NSString *)name size:(CGFloat)size device:(id<MTLDevice>)device {
    // Released with its last tab. Only the main thread draws.
    static NSMapTable<NSArray *, Atlas *> *shared;
    if (!shared) shared = [NSMapTable strongToWeakObjectsMapTable];
    NSArray *key = @[name ?: @"", @(size)];
    Atlas *atlas = [shared objectForKey:key];
    if (!atlas) {
        atlas = [[Atlas alloc] initWithFont:name size:size device:device];
        [shared setObject:atlas forKey:key];
    }
    return atlas;
}

- (instancetype)initWithFont:(NSString *)name size:(CGFloat)size device:(id<MTLDevice>)device {
    if (!(self = [super init])) return nil;
    for (int i = 0; i < 2; i++) {
        fonts[i] = [NSFont monospacedSystemFontOfSize:size weight:i ? NSFontWeightBold : NSFontWeightRegular];
        NSFont *custom = [NSFont fontWithName:name size:size];
        if (custom) fonts[i] = i ? [NSFontManager.sharedFontManager convertFont:custom toHaveTrait:NSBoldFontMask] : custom;
        fonts[i+2] = [NSFontManager.sharedFontManager convertFont:fonts[i] toHaveTrait:NSItalicFontMask];
    }
    width = ceil([@"M" sizeWithAttributes:@{NSFontAttributeName:fonts[0]}].width);
    height = ceil(size * 1.38);
    bitmap = CGBitmapContextCreate(NULL, width*2, height, 8, 0, NSColorSpace.sRGBColorSpace.CGColorSpace,
                                   kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGContextSetShouldSmoothFonts(bitmap, false);
    [self resetForCells:0 device:device];
    return self;
}

- (void)dealloc {
    if (bitmap) CGContextRelease(bitmap);
}

- (void)resetForCells:(int)count device:(id<MTLDevice>)device {
    static uint64_t versions;
    version = ++versions;
    memset(ascii, 0, sizeof ascii);
    memset(recent, 0, sizeof recent);
    memset(marked, 0, sizeof marked);
    glyphs = [NSMutableDictionary dictionary];
    next = 1;
    int side = MAX(1024, height * 24);
    while ((side / (width*2)) * (side / height) <= count) side += 256;
    across = side / (width*2);
    capacity = across * (side / height);
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
        width:side height:side mipmapped:NO];
    // Discrete Mac GPUs need a CPU-writable managed texture for the glyph atlas.
    desc.storageMode = [device supportsFamily:MTLGPUFamilyApple1] ?
        MTLStorageModeShared : MTLStorageModeManaged;
    desc.usage = MTLTextureUsageShaderRead;
    texture = [device newTextureWithDescriptor:desc];
}
@end

// Keep four recent variants together. A different font, or another script
// sharing a low byte, need not displace the only copy of a hot glyph.
static inline SingleGlyph *glyphSet(Atlas *atlas, uint32_t ch) {
    return atlas->recent[(ch ^ (ch >> 6) ^ (ch >> 12)) & 63];
}

static inline uint64_t glyphKey(uint32_t ch, int font, int width) {
    return (uint64_t)ch << 16 | font << 8 | width;
}

static inline uint32_t findGlyph(SingleGlyph *set, uint64_t key) {
    for (int i=0; i<4; i++) if (set[i].key == key) return set[i].slot;
    return 0;
}

// Cache the whole shaped sequence, including its font and cell width.
// An index collision can evict a glyph but never substitute it.
static inline MarkedGlyph *markedSet(Atlas *atlas, const uint32_t *chars, int font) {
    return atlas->marked[(chars[0]*11 + chars[1]*2 + chars[2]*5 + font*7) & 31];
}

static inline uint32_t findMarked(const MarkedGlyph *set, const uint32_t *chars, int font, int width) {
    for (int i=0; i<2; i++) {
        const GlyphKey *key = &set[i].key;
        if (key->font == font && key->width == width && !memcmp(key->chars,chars,sizeof key->chars))
            return set[i].slot;
    }
    return 0;
}

// Single code points share the atlas with the full cell path. If a glyph is
// missing, that path handles shaping, cache collisions and atlas resets.
static BOOL paintPoints(Terminal *t, Cell *line, Atlas *atlas, int width, Codepoints points,
                        int col, int end, VTermScreenCell style) {
    Cell base = baseCell(t,style);
    int font = style.attrs.bold + 2*style.attrs.italic;
    int limit = MIN(points.used,end);
    for (; col<limit; col++) {
        uint32_t ch = pointAt(points,col);
        if (ch == UINT32_MAX) return NO;
        bool wide = pointAt(points,col+1) == UINT32_MAX;
        Cell cell = base;
        if (ch && ch != ' ' && !style.attrs.conceal) {
            uint32_t slot;
            if (ch < 128) {
                if (wide) return NO;
                slot = atlas->ascii[font][ch];
            } else {
                slot = findGlyph(glyphSet(atlas,ch),glyphKey(ch,font,1+wide));
            }
            if (!slot) return NO;
            cell.x = (uint16_t)slot;
            cell.y = slot >> 16;
            if (ch >= 0x1F000 && ch <= 0x1FAFF) cell.style |= 16;
        }
        line[col] = cell;
        if (wide) {
            if (++col >= limit) break;
            if (cell.x != UINT16_MAX) cell.x += width;
            line[col] = cell;
        }
    }
    for (; col<end; col++) line[col] = base;
    return YES;
}

// A saved run can share combining marks across different base characters.
// The next run may begin with the trailing half of a wide glyph.
static BOOL paintMarks(Terminal *t, Cell *line, Atlas *atlas, int width, Codepoints points,
                       int col, int end, VTermScreenCell style) {
    Cell base = baseCell(t,style);
    int font = style.attrs.bold + 2*style.attrs.italic;
    for (; col<end; col++) {
        uint32_t ch = pointAt(points,col);
        if (ch == UINT32_MAX) return NO;
        bool wide = pointAt(points,col+1) == UINT32_MAX;
        line[col] = base;
        if (ch && ch != ' ' && !style.attrs.conceal) {
            style.chars[0] = ch;
            MarkedGlyph *set = markedSet(atlas,style.chars,font);
            uint32_t slot = findMarked(set,style.chars,font,1+wide);
            if (!slot) return NO;
            line[col].x = (uint16_t)slot;
            line[col].y = slot >> 16;
            if (ch >= 0x1F000 && ch <= 0x1FAFF) line[col].style |= 16;
        }
        if (wide && ++col < end) {
            line[col] = line[col-1];
            if (line[col].x != UINT16_MAX) line[col].x += width;
        }
    }
    return YES;
}

static BOOL paintRuns(Terminal *t, int row, Cell *line, Atlas *atlas, int width, Codepoints *points) {
    VTermTextRuns runs;
    const unsigned char *text = terminalTextRuns(t,row,&runs);
    if (!text) return NO;
    if (runs.bytes > 1) *points = (Codepoints){text,runs.used,runs.bytes};
    VTermScreenCell style = {0};
    for (int col=0; col<t->cols; ) {
        int end = vterm_next_text_run(&runs,t->cols,&style);
        bool marked = !end;
        if (marked) end = vterm_next_marked_run(&runs,&style);
        if (end <= col || end > t->cols) return NO;
        if (col && runs.bytes == 4 && pointAt(*points,col) == UINT32_MAX) {
            line[col] = line[col-1];
            if (line[col].x != UINT16_MAX) line[col].x += width;
            col++;
        }
        if (marked) {
            if (!paintMarks(t,line,atlas,width,*points,col,end,style)) return NO;
        } else if (runs.bytes == 1) {
            if (!paintAscii(t,line,atlas->ascii,text,col,end,runs.used,style)) return NO;
        } else if (!paintPoints(t,line,atlas,width,*points,col,end,style)) return NO;
        col = end;
    }
    return YES;
}

@implementation Renderer {
    CAMetalLayer *_layer;
    id<MTLCommandQueue> _queue;
    id<MTLComputePipelineState> _pipeline;
    Atlas *_atlas;
    uint64_t _atlasVersion;
    int _width, _height;
    id<MTLBuffer> _grids[3];
    id<MTLCommandBuffer> _frames[3];
    GridCache _cache[3];
    int _lastRow[VTERM_TRACKED_ROWS];
    uint32_t _foreground, _background;
    int _frame, _gridCols;
}

+ (id<MTLComputePipelineState>)makePipeline:(NSError **)error {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    if (!device) {
        if (error) *error = [NSError errorWithDomain:@"JTerm" code:1 userInfo:
            @{NSLocalizedDescriptionKey:@"JTerm requires a Metal-capable graphics device."}];
        return nil;
    }

    NSURL *url = [NSBundle.mainBundle URLForResource:@"Grid" withExtension:@"metal"];
    NSString *src = [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:error];
    if (!src) return nil;
    id<MTLLibrary> library = [device newLibraryWithSource:src options:nil error:error];
    if (!library) return nil;
    return [device newComputePipelineStateWithFunction:[library newFunctionWithName:@"terminal"] error:error];
}

+ (id<MTLComputePipelineState>)preparePipeline:(NSError **)error {
    // Share one successful compilation. A failed warmup can retry with error reporting.
    static id<MTLComputePipelineState> pipeline;
    @synchronized (Renderer.class) {
        if (!pipeline) pipeline = [self makePipeline:error];
        return pipeline;
    }
}

- (instancetype)initWithLayer:(CAMetalLayer *)layer error:(NSError **)error {
    if (!(self = [super init])) return nil;
    _pipeline = [Renderer preparePipeline:error];
    if (!_pipeline) return nil;
    static id<MTLCommandQueue> queue;
    if (!queue) queue = [_pipeline.device newCommandQueue];
    _queue = queue;
    _layer = layer;
    _layer.device = _pipeline.device;
    _layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    _layer.framebufferOnly = NO;
    _layer.opaque = YES;
    _layer.colorspace = NSColorSpace.sRGBColorSpace.CGColorSpace;
    return self;
}

- (void)resetAtlasForCells:(int)count {
    // Two tabs that fill it in turn need room for both, up to about 32 MiB.
    if (_atlas->filler && _atlas->filler != self && _atlas->texture.width <= 2048)
        count = MAX(count,2*_atlas->capacity);
    _atlas->filler = self;
    [_atlas resetForCells:count device:_layer.device];
}

- (void)setFontSize:(CGFloat)points scale:(CGFloat)scale {
    _layer.contentsScale = scale;
    _atlas = [Atlas atlasWithFont:_fontName size:points*scale device:_layer.device];
    _width = _atlas->width;
    _height = _atlas->height;
    _cellSize = NSMakeSize(_width/scale, _height/scale);
}

// Avoid allocating a dictionary key for repeated scalars and combining sequences.
- (uint32_t)glyph:(VTermScreenCell)cell {
    unsigned ch = cell.chars[0];
    int font = cell.attrs.bold + 2 * cell.attrs.italic;
    if (cell.chars[1]) {
        MarkedGlyph *set = markedSet(_atlas,cell.chars,font);
        unsigned slot = findMarked(set,cell.chars,font,cell.width);
        if (slot) return slot;
        slot = [self atlasSlot:cell];
        set[1] = set[0];
        set[0] = (MarkedGlyph){.key={.font=font,.width=cell.width},.slot=slot};
        memcpy(set[0].key.chars,cell.chars,sizeof cell.chars);
        return slot;
    }
    if (ch < 128) return [self atlasSlot:cell];
    SingleGlyph *set = glyphSet(_atlas,ch);
    uint64_t key = glyphKey(ch,font,cell.width);
    unsigned slot = findGlyph(set,key);
    if (slot) return slot;
    slot = [self atlasSlot:cell];
    memmove(set+1,set,3*sizeof *set);
    set[0] = (SingleGlyph){key,slot};
    return slot;
}

- (uint32_t)atlasSlot:(VTermScreenCell)cell {
    int font = cell.attrs.bold + 2 * cell.attrs.italic;
    unsigned ch = cell.chars[0];
    BOOL ascii = ch < 128 && !cell.chars[1] && cell.width == 1;
    NSData *key = nil;
    if (!ascii) {
        GlyphKey k = {.font=font, .width=cell.width};
        for (int i=0; i<VTERM_MAX_CHARS_PER_CELL && cell.chars[i]; i++) k.chars[i] = cell.chars[i];
        key = [NSData dataWithBytes:&k length:sizeof k];
        NSNumber *hit = _atlas->glyphs[key];
        if (hit) return hit.unsignedIntValue;
    }
    if (_atlas->next >= _atlas->capacity) return 0;
    NSFont *face = _atlas->fonts[font];
    NSAttributedString *s = [[NSAttributedString alloc] initWithString:cellString(cell)
        attributes:@{NSFontAttributeName:face, NSForegroundColorAttributeName:NSColor.whiteColor}];
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)s);
    CGFloat advance = CTLineGetTypographicBounds(line,NULL,NULL,NULL);
    CGFloat w = _width * cell.width;
    CGFloat baseline = round((_height - face.ascender - face.descender)/2);
    CGContextRef bitmap = _atlas->bitmap;
    CGContextClearRect(bitmap, CGRectMake(0,0,_width*2,_height));
    CGContextSetTextMatrix(bitmap,CGAffineTransformIdentity);
    CGContextSetTextPosition(bitmap,MAX(0,round((w-advance)/2)),baseline);
    CTLineDraw(line,bitmap);
    CFRelease(line);
    int slot = _atlas->next++;
    int x = (slot % _atlas->across)*_width*2, y = (slot / _atlas->across)*_height;
    [_atlas->texture replaceRegion:MTLRegionMake2D(x,y,_width*2,_height) mipmapLevel:0
                withBytes:CGBitmapContextGetData(bitmap) bytesPerRow:CGBitmapContextGetBytesPerRow(bitmap)];
    // Slot zero is reserved. Cache the two 16-bit atlas coordinates used by the shader.
    uint32_t position = (uint32_t)y << 16 | (uint16_t)x;
    if (ascii) _atlas->ascii[font][ch] = position;
    else _atlas->glyphs[key] = @(position);
    return position;
}

- (void)draw:(Terminal *)t offset:(int)offset selection:(NSRange)selection focused:(BOOL)focused {
    if (!_width || !_height || !_atlas->texture) return;
    CGSize size = _layer.drawableSize;
    int left = MAX(0, (size.width - _width*t->cols)/2);
    int top = MAX(0, (size.height - _height*t->rows)/2);
    Layout layout = {left,top,_width,_height,t->cols,t->rows,t->background,t->cursor};
    int slot = _frame;
    // A complete history page can still be in another idle grid. Prefer it
    // and let reuseHistory check the screen and palette after invalidation.
    if (offset >= t->rows && offset <= t->history && !selection.length) {
        for (int i=0; i<3; i++) {
            if (_cache[i].screen && _cache[i].offset == offset &&
                _cache[i].revision == t->historyRevision &&
                (!_frames[i] || _frames[i].status >= MTLCommandBufferStatusCompleted)) {
                slot = i;
                break;
            }
        }
    }
    _frame = (slot+1)%3;
    NSUInteger bytes = t->rows*t->cols*sizeof(Cell);
    if (_grids[slot].length != bytes || (_frames[slot] && _frames[slot].status < MTLCommandBufferStatusCompleted)) {
        memset(&_cache[slot], 0, sizeof _cache[slot]);
        _grids[slot] = [_layer.device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    }
    if (_gridCols != t->cols || _foreground != t->foreground || _background != t->background) {
        memset(_cache, 0, sizeof _cache);
        _gridCols = t->cols;
        _foreground = t->foreground;
        _background = t->background;
    }
    int previous = (slot+2)%3;
    const Cell *source = _grids[previous].contents;
    id<MTLBuffer> grid = _grids[slot];
    if (!grid) return;
    Cell *cells = grid.contents;
    VTermPos cursor;
    vterm_state_get_cursorpos(t->state,&cursor);
    // A cache miss on a full texture must not leave holes in this frame.
    NSRange reuse;
retry:
    if (_atlasVersion != _atlas->version) {
        // Another tab can have started the glyphs anew.
        memset(_cache, 0, sizeof _cache);
        _atlasVersion = _atlas->version;
    }
    if (selection.length || _cache[slot].selection.length)
        updateSelection(&_cache[slot],t,offset ? NSMakeRange(0,0) : selection);
    CursorRow old = _cache[slot].cursor;
    _cache[slot].cursor.stamp = 0;
    if (offset > 0 && offset <= t->history && !selection.length)
        reuse = reuseHistory(t,offset,cells,&_cache[slot],source,&_cache[previous]);
    else {
        _cache[slot].screen = 0;
        // Check the longer stretch of unchanged live rows on either side of the cursor.
        int first = 0, end = t->rows;
        if (focused && t->cursorVisible) {
            if (cursor.row < t->rows/2) first = cursor.row+1;
            else end = cursor.row;
        }
        int same = !offset ?
            vterm_screen_matching_rows(t->screen,_cache[slot].stamp,first,end) : 0;
        reuse = NSMakeRange(first,same);
    }
    for (int r=0; r<t->rows; r++) {
        if (r == reuse.location) {
            r += reuse.length;
            if (r == t->rows) break;
        }
        int row = r - offset;
        NSUInteger start = (row+HistoryLimit)*t->cols;
        BOOL selected = selection.length && selection.location < start+t->cols && NSMaxRange(selection) > start;
        int caret = focused && t->cursorVisible && row == cursor.row ? cursor.col : -1;
        if (r < VTERM_TRACKED_ROWS) {
            int physical;
            uint64_t stamp = !selected || !offset ? vterm_screen_row_stamp(t->screen,row,&physical) : 0;
            // Keep the cursor stamp separate so a scroll never copies a painted cursor as plain text.
            if (stamp && caret >= 0) {
                _cache[slot].cursor = (CursorRow){stamp,r,caret,t->cursorShape,t->cursor};
                if (old.stamp == stamp && old.row == r && old.col == caret &&
                    old.shape == t->cursorShape && old.color == t->cursor) continue;
                stamp = 0;
            }
            if (stamp && _cache[slot].stamp[r] == stamp) continue;
            _cache[slot].stamp[r] = stamp;
            if (stamp && !selected) {
                int from = _lastRow[physical];
                _lastRow[physical] = r;
                // Full-width scrolling rotates physical rows. Both readers leave the last grid intact.
                // A highlighted source row cannot be copied as plain text.
                if (source && _cache[previous].stamp[from] == stamp &&
                    (!_cache[previous].selection.length || !NSIntersectionRange(_cache[previous].selection,
                        NSMakeRange((from+HistoryLimit)*t->cols,t->cols)).length)) {
                    memcpy(cells+r*t->cols, source+from*t->cols, t->cols*sizeof(Cell));
                    continue;
                }
            }
        }
        VTermScreenCell style = {0};
        int used;
        const unsigned char *text = terminalAsciiRow(t,row,&used,&style);
        Cell *line = cells + r*t->cols;
        Codepoints points = {0};
        if (text ? paintAscii(t,line,_atlas->ascii,text,0,t->cols,used,style)
                 : paintRuns(t,row,line,_atlas,_width,&points)) {
            // Like the cell path, copy a wide glyph's highlight and cursor from its first half.
            if (selected) {
                int from = MAX(start,selection.location)-start;
                int to = MIN(start+t->cols,NSMaxRange(selection))-start;
                if (pointAt(points,from) == UINT32_MAX) from++;
                if (pointAt(points,to) == UINT32_MAX) to++;
                for (int i=from; i<to; i++) paintSelection(t,&line[i]);
            }
            if (caret >= 0 && caret < t->cols && pointAt(points,caret) != UINT32_MAX) {
                paintCursor(t,&line[caret]);
                if (pointAt(points,caret+1) == UINT32_MAX) paintCursor(t,&line[caret+1]);
            }
            continue;
        }
        int blankStart = selected ? t->cols : vterm_screen_blank_start(t->screen,row);
        int end = blankStart < t->cols ? blankStart+1 : t->cols;
        for (int col=0; col<end; col++) {
            VTermScreenCell src = terminalCell(t,row,col);
            Cell *c = &cells[r*t->cols+col];
            if (src.chars[0] == UINT32_MAX && col) {
                *c = *(c-1);
                if (c->x != UINT16_MAX) c->x += _width;
                continue;
            }
            *c = baseCell(t,src);
            if (NSLocationInRange(start+col,selection)) paintSelection(t,c);
            if (col == caret && col < blankStart) paintCursor(t,c);
            if (!src.attrs.conceal && src.chars[0] && src.chars[0] != ' ' && src.chars[0] != UINT32_MAX) {
                unsigned slot = 0;
                if (src.chars[0] < 128 && !src.chars[1] && src.width == 1)
                    slot = _atlas->ascii[src.attrs.bold + 2 * src.attrs.italic][src.chars[0]];
                if (!slot) slot = [self glyph:src];
                if (!slot) {
                    [self resetAtlasForCells:t->rows*t->cols];
                    if (!_atlas->texture) return;
                    goto retry;
                }
                c->x = (uint16_t)slot;
                c->y = slot >> 16;
                if (src.chars[0] >= 0x1F000 && src.chars[0] <= 0x1FAFF) c->style |= 16;
            }
        }
        // Reuse this frame's first erased cell, including its current background.
        if (end < t->cols) {
            Cell blank = line[end-1];
            for (int col=end; col<t->cols; col++) line[col] = blank;
        }
        if (caret >= blankStart && caret < t->cols) paintCursor(t,&cells[r*t->cols+caret]);
    }
    id<CAMetalDrawable> drawable = [_layer nextDrawable];
    if (!drawable) return;
    id<MTLCommandBuffer> cmd = [_queue commandBuffer];
    id<MTLComputeCommandEncoder> enc = [cmd computeCommandEncoder];
    [enc setComputePipelineState:_pipeline];
    [enc setBuffer:grid offset:0 atIndex:0];
    [enc setBytes:&layout length:sizeof layout atIndex:1];
    [enc setTexture:_atlas->texture atIndex:0];
    [enc setTexture:drawable.texture atIndex:1];
    // Whole groups, since older Intel GPUs reject partial ones. The shader skips the overhang.
    [enc dispatchThreadgroups:MTLSizeMake((drawable.texture.width+15)/16,(drawable.texture.height+15)/16,1)
        threadsPerThreadgroup:MTLSizeMake(16,16,1)];
    [enc endEncoding];
    [cmd presentDrawable:drawable];
    _frames[slot] = cmd;
    [cmd commit];
}
@end
