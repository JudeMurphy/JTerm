#define main terminalMain
#import "../App.m"
#undef main
#include <assert.h>
#import <objc/runtime.h>
#include "vterm_internal.h"

static void tick(double seconds) {
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while (until.timeIntervalSinceNow>0) @autoreleasepool {
        NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:until inMode:NSDefaultRunLoopMode dequeue:YES];
        if (e) [NSApp sendEvent:e];
        [NSApp updateWindows];
    }
}

static bool search_candidate(const void *row, size_t len, uint8_t a, uint8_t b, uint64_t required) {
    return search_row(row,len,a | (b<<8),required,NULL,0);
}

@interface Renderer (Testing)
- (uint32_t)glyph:(VTermScreenCell)cell;
@end

static void checkPreparedPipeline(Renderer *renderer) {
    id pipeline = [renderer valueForKey:@"pipeline"];
    assert(pipeline && [Renderer respondsToSelector:@selector(preparePipeline:)]);
    dispatch_apply(2, DISPATCH_APPLY_AUTO, ^(size_t index) {
        assert([Renderer preparePipeline:NULL] == pipeline);
    });
}

static void checkGlyphs(Renderer *renderer) {
    VTermScreenCell cell = {.chars={0x754c}, .width=2};
    unsigned wide = [renderer glyph:cell];
    assert(wide && wide==[renderer glyph:cell]);
    cell.width=1;
    assert([renderer glyph:cell]!=wide);
    cell.width=2;
    cell.attrs.bold=1;
    assert([renderer glyph:cell]!=wide);
    cell.attrs.bold=0;
    cell.chars[1]=0x301;
    assert([renderer glyph:cell]!=wide);
    cell.chars[1]=0;
    cell.chars[0]+=256;
    assert([renderer glyph:cell]!=wide);
    cell.chars[0]-=256;
    assert([renderer glyph:cell]==wide);
}

static void checkUnicodeFilter(void) {
    NSMutableString *ascii = [NSMutableString stringWithString:@"ffi ss fl"];
    NSMutableCharacterSet *exact = [NSMutableCharacterSet new];
    Terminal expanded;
    terminalInit(&expanded,2,12);
    for (int c=32; c<127; c++) [ascii appendFormat:@"%c",c];
    // Check every scalar in the filter's range against Foundation on this OS.
    for (uint32_t c=128; c<=0x1faff; c++) @autoreleasepool {
        if (c>=0xd800 && c<=0xdfff) continue;
        unichar units[2] = {c};
        if (c>0xffff) CFStringGetSurrogatePairForLongCharacter(c,units);
        NSString *s = [NSString stringWithCharacters:units length:c>0xffff ? 2 : 1];
        const char *bytes = s.UTF8String;
        if (!bytes) continue;
        // Every scalar the ASCII filter can rule out must retain all of
        // Foundation's possible case-folded and canonical ASCII characters.
        if (!search_candidate(bytes,strlen(bytes),0,0,UINT64_MAX)) {
            NSString *folded = [s stringByFoldingWithOptions:NSCaseInsensitiveSearch locale:nil];
            for (NSString *form in @[s.decomposedStringWithCanonicalMapping, folded.decomposedStringWithCanonicalMapping]) {
                for (NSUInteger i=0; i<form.length; i++) {
                    unichar unit = [form characterAtIndex:i];
                    if (unit<=32 || unit>=128) continue;
                    char byte = unit;
                    assert(search_candidate(bytes,strlen(bytes),0,0,search_mask(&byte,1)));
                }
            }
        }
        uint32_t probe = unicode_probe(bytes,strlen(bytes));
        if (!probe) continue;
        assert(unicode_candidate(bytes,strlen(bytes),probe));
        if (probe>128) {
            assert(probe==c && !vterm_unicode_is_combining(c));
            assert([s.decomposedStringWithCanonicalMapping isEqual:s]);
            [exact addCharactersInRange:NSMakeRange(c,1)];
            // A preceding joiner stays on its base. The probed scalar starts
            // a new cell even if followed by a variation selector.
            char joined[24];
            int length = snprintf(joined,sizeof joined,"A\u200d%s\ufe0f\r\n\r\n",bytes);
            terminalFeed(&expanded,joined,length);
            Line *line = terminalHistoryLine(&expanded,-1);
            assert(line && !line->encoded && cellCandidate(line,0,probe));
            int cols;
            const uint32_t *glyph = vterm_row_chars(terminalRow(&expanded,-1,&cols),1);
            assert(glyph && glyph[0]==c && glyph[1]==0xfe0f);
        }
        NSString *folded = [s stringByFoldingWithOptions:NSCaseInsensitiveSearch locale:nil];
        if (probe>128) assert([folded isEqual:s]);
        assert(![folded.decomposedStringWithCanonicalMapping canBeConvertedToEncoding:NSASCIIStringEncoding]);
        assert([ascii rangeOfString:s options:NSCaseInsensitiveSearch].location==NSNotFound);
    }
    terminalFree(&expanded);
    // No other scalar may introduce an exact symbol by decomposition or folding.
    // Separate adjacent scalars and batch them to keep this exhaustive check cheap.
    for (uint32_t base=0; base<0x110000; base+=1024) @autoreleasepool {
        unichar units[3*1024];
        NSUInteger n = 0;
        for (uint32_t c=base; c<base+1024; c++) {
            if ((c>=0xd800 && c<=0xdfff) || [exact longCharacterIsMember:c]) continue;
            units[n++] = ' ';
            if (c<=0xffff) units[n++] = c;
            else {
                CFStringGetSurrogatePairForLongCharacter(c,units+n);
                n += 2;
            }
        }
        NSString *s = [NSString stringWithCharacters:units length:n];
        NSString *folded = [s stringByFoldingWithOptions:NSCaseInsensitiveSearch locale:nil];
        assert([s.decomposedStringWithCanonicalMapping rangeOfCharacterFromSet:exact].location==NSNotFound);
        assert([folded.decomposedStringWithCanonicalMapping rangeOfCharacterFromSet:exact].location==NSNotFound);
    }
    for (NSString *needle in @[@"ガ", @"한", @"日"])
        assert(unicode_probe(needle.UTF8String,strlen(needle.UTF8String))==128);
    for (NSString *needle in @[@"K", @"ſ", @"ß", @"ﬃ", @"é", @"e\u0301", @"A\ufe0f", @"\u3099"])
        assert(!unicode_probe(needle.UTF8String,strlen(needle.UTF8String)));
    assert(!unicode_probe("\xed\xa0\x80",3));
    for (int i=0; i<65; i++) {
        char sample[65];
        memset(sample,'a',65);
        assert(!unicode_candidate(sample,65,128));
        sample[i]=(char)0x80;
        assert(unicode_candidate(sample,65,128));
        assert(!unicode_candidate(sample,65,0x274c));
        sample[i]=(char)0x8c;
        assert(unicode_candidate(sample,65,0x274c));
    }
}

static bool plain_candidate(const void *row, size_t len, const void *query, size_t size) {
    uint64_t masks[128];
    uint64_t goal = literal_pattern(query,size,&masks);
    return !goal || search_row(row,len,0,0,&masks,goal);
}

static void checkSearchMask(void) {
    uint64_t error = search_mask("error",5);
    for (int width=3; width<=64; width++) {
        char needle[64];
        memset(needle,'Q',width);
        for (int i=0; i+width<=81; i++) {
            char row[81];
            memset(row,'x',sizeof row);
            memset(row+i,'q',width);
            assert(plain_candidate(row,sizeof row,needle,width));
            row[i]='y';
            assert(!plain_candidate(row,sizeof row,needle,width));
            row[i]=27;
            assert(plain_candidate(row,sizeof row,needle,width));
        }
    }
    assert(plain_candidate("yes",3,"yes   ",6));
    assert(plain_candidate("A",1,"A",1));
    assert(plain_candidate("x",1,"12345678901234567890123456789012345678901234567890123456789012345",65));
    assert(plain_candidate("K",3,"kelvin",6));
    assert(!plain_candidate("profiles",8,"error",5));
    for (NSString *query in @[@"src/lib.rs", @"overlap", @"aabaaa", @"[a-z].file",
                            [@"x" stringByPaddingToLength:64 withString:@"yz" startingAtIndex:0]]) {
        NSUInteger n = query.length;
        const char *q = query.UTF8String;
        uint32_t fragment;
        memcpy(&fragment,q+(n-4)*2/3,4);
        uint64_t masks[128], goal = literal_pattern(q,n,&masks);
        assert(goal==(UINT64_C(1)<<(n-1)));
        for (NSUInteger i=0; i<=n; i++) {
            NSString *row = [NSString stringWithFormat:@"aaa%@\033[38;2;89;0;32m%@\033[0m:17",
                               [query substringToIndex:i], [query.uppercaseString substringFromIndex:i]];
            assert(search_row(row.UTF8String,strlen(row.UTF8String),fragment,search_mask(q,n),&masks,goal));
        }
    }
    for (NSString *row in @[@"\033[35mcrates/a/src/lib_test.rs\033[0m", @"src/li\033[31mB.c\033[m"])
        assert(!plain_candidate(row.UTF8String,strlen(row.UTF8String),"src/lib.rs",10));
    for (NSString *row in @[@"src/\033[", @"src/\033[2J", @"\033[8msrc/lib.rs\033[0m"])
        assert(plain_candidate(row.UTF8String,strlen(row.UTF8String),"src/lib.rs",10));
    for (NSString *s in @[@"✅ PASS 日本語", @"café Δοκιμή →", @"成功", @"테스트"])
        assert(!search_candidate(s.UTF8String,strlen(s.UTF8String),'r','o',error));
    for (NSString *s in @[@"✅ eRRor", @"eRR\033[31moR", @"ERR\u0301OR", @"☃ ERROR"])
        assert(search_candidate(s.UTF8String,strlen(s.UTF8String),'r','o',error));
    for (NSString *s in @[@"Straße", @"ſomething", @"oﬃce", @"Kelvin", @"İ", @"Å", @"Å",
                          @"Ελληνικά TEST", @"✅ 日本語 ErRoR", @"profiles", @"HELLO", @"écho"]) {
        const char *bytes = s.UTF8String;
        for (NSString *q in @[@"ss", @"STRASSE", @"some", @"office", @"KELVIN", @"I", @"A", @"echo",
                              @"test", @"Error", @"hello", @"profiles", @"FILE"]) {
            if ([s rangeOfString:q options:NSCaseInsensitiveSearch].location==NSNotFound) continue;
            const char *key = q.UTF8String;
            NSUInteger i = (q.length-1)/2;
            assert(search_candidate(bytes,strlen(bytes),key[i],key[i+1],search_mask(key,q.length)));
            assert(plain_candidate(bytes,strlen(bytes),key,q.length));
        }
    }
}

@implementation TerminalView (LifetimeTests)
+ (void)checkCloseWithPendingSubtitle {
    Terminal t = {0};
    __weak TerminalView *released;
    @autoreleasepool {
        TerminalView *view = [[TerminalView alloc] initWithFrame:NSZeroRect];
        view->_t = &t;
        released = view;
        [view sessionUpdated];
        assert(view->_directoryUpdatePending);
    }
    assert(!released);
}
@end

static void checkCompactText(void) {
    Terminal t;
    terminalInit(&t,2,40);
    const char *rows = "AB\tC\033[32mde\033[0m\r\n\r\n";
    terminalFeed(&t,rows,strlen(rows));
    Line *line = terminalHistoryLine(&t,-1);
    unichar text[64];
    int map[64];
    for (int width=40; width<=60; width+=20) {
        if (width!=40) terminalResize(&t,2,width);
        assert(rowText(&t,-1,0,width,text,map,YES,YES)==width);
        assert(!line->textCols);
        for (int c=0; c<width; c++)
            assert(map[c]==c && text[c]==(c<11 ? "AB      Cde"[c] : ' '));
    }
    assert(!cellCandidate(line,0,128));
    assert(cellCandidate(line,'c'|('D'<<8),0));
    terminalFree(&t);
}

static void checkCombiningRows(void) {
    Terminal t;
    terminalInit(&t,2,12);
    unichar direct[12], replay[12*2*VTERM_MAX_CHARS_PER_CELL];
    int count = 0;
    for (uint32_t cp=0xa0; cp<=0x10ffff; cp++) {
        if (!vterm_unicode_is_combining(cp)) continue;
        unichar units[2] = {cp};
        if (cp>0xffff) CFStringGetSurrogatePairForLongCharacter(cp,units);
        NSString *mark = [NSString stringWithCharacters:units length:cp>0xffff ? 2 : 1];
        char line[16];
        int len = snprintf(line,sizeof line,"a%sz",mark.UTF8String);
        size_t n = plain_row(line,len,direct,12,false);
        if (!n) continue;
        terminalFeed(&t,"\r\033[2K",5);
        terminalFeed(&t,line,len);
        assert(cellText(&t,0,0,12,replay,NULL,false)==n);
        assert(!memcmp(direct,replay,n*sizeof *direct));
        direct[n-1] = 0xbeef;
        assert(!plain_row(line,len,direct,n-1,false) && direct[n-1]==0xbeef);
        count++;
    }
    assert(count>100);
    terminalFree(&t);
}

static void checkViewport(TerminalView *view, NSString *marker) {
    Terminal *t = view.session.terminal;
    NSRange range = NSMakeRange((HistoryLimit-view.offset)*t->cols,t->rows*t->cols);
    NSString *text = view.accessibilityValue;
    assert([text isEqual:[view textInRange:range cacheRows:NO]]);
    assert(text==view.accessibilityValue);
    if (marker) assert([text containsString:marker]);
}

static void checkSnap(TerminalView *view, NSUInteger column) {
    [view setValue:@"snap" forKey:@"query"];
    for (int i=0; i<2; i++) {
        [view followPrompt];
        [view findPrevious:NO];
        NSRange hit = [[view valueForKey:@"selection"] rangeValue];
        assert(hit.location%view.session.terminal->cols==column && hit.length==4);
        assert([[view textInRange:hit] isEqual:@"Snap"]);
    }
}

static void setDiskAccess(BOOL allowed) {
    method_setImplementation(class_getInstanceMethod(App.class, @selector(hasFullDiskAccess)),
        imp_implementationWithBlock(^BOOL(id app) { return allowed; }));
}

static void checkPermissionSetup(App *app) {
    setDiskAccess(YES);
    [Prefs removeObjectForKey:@"ReviewedPermissions"];
    NSAlert *alert = [app permissionAlertForLaunch:YES];
    assert(alert);
    finishPermissionSetup(NSAlertFirstButtonReturn);
    assert(![app permissionAlertForLaunch:YES]);
    setDiskAccess(NO);
    for (int launch = 0; launch < 2; ++launch) {
        NSAlert *disk = [app permissionAlertForLaunch:YES];
        assert([disk.messageText containsString:@"Full Disk Access"] && disk.buttons.count == 2);
        assert([disk.buttons[0].identifier isEqual:@"Privacy_AllFiles"]);
    }
    setDiskAccess(YES);
    assert([app permissionAlertForLaunch:NO]);
    finishPermissionSetup(NSAlertSecondButtonReturn);
    assert([app permissionAlertForLaunch:YES]);
    [Prefs removeObjectForKey:@"ReviewedPermissions"];
    [alert layout];
    NSGridView *grid = (NSGridView *)alert.accessoryView;
    NSView *content = alert.window.contentView;
    [content layoutSubtreeIfNeeded];
    assert(!alert.window.visible && NSContainsRect(content.bounds, [grid convertRect:grid.bounds toView:content]));
    assert([alert.buttons[0].title isEqual:@"Continue"]);
    assert([alert.buttons[1].title isEqual:@"Ask Next Time"]);
    assert(grid.numberOfColumns == 2 && grid.frame.size.width > 300 && grid.frame.size.height > 200);
    NSMutableSet *settings = [NSMutableSet setWithArray:@[@"Privacy_FilesAndFolders", @"Privacy_Automation", @"Privacy_AllFiles"]];
    if (@available(macOS 15.0, *)) [settings addObject:@"Privacy_LocalNetwork"];
    NSMutableSet *requests = [NSMutableSet setWithArray:@[@"Privacy_ScreenCapture", @"Privacy_ListenEvent",
        @"Privacy_Accessibility", @"Privacy_Camera", @"Privacy_Microphone"]];
    for (NSInteger row = 0; row < grid.numberOfRows; ++row) {
        NSButton *button = (NSButton *)[grid cellAtColumnIndex:1 rowIndex:row].contentView;
        assert(button.target == app && [app respondsToSelector:button.action]);
        NSMutableSet *group = button.action == @selector(openPrivacy:) ? settings : requests;
        assert(button.action == @selector(openPrivacy:) || button.action == @selector(requestPermission:));
        assert([group containsObject:button.identifier]);
        [group removeObject:button.identifier];
    }
    assert(!settings.count && !requests.count && alert.buttons.count == 2);
    for (NSString *key in @[@"NSCameraUsageDescription", @"NSMicrophoneUsageDescription",
                             @"NSAppleEventsUsageDescription", @"NSLocalNetworkUsageDescription"])
        assert([NSBundle.mainBundle.infoDictionary[key] length]);
    fprintf(stderr,"Permission setup checked without requesting access\n");
}

static void runChecks(App *app) {
    [Prefs setBool:YES forKey:@"ReviewedPermissions"];
    [TerminalView checkCloseWithPendingSubtitle];
    [Prefs setBool:NO forKey:@"Restore"];
    [Prefs setBool:NO forKey:@"SaveText"];
    // Drive the normal launch callback once. AppKit may deliver it asynchronously.
    NSApp.delegate = app;
    [NSApp finishLaunching];
    tick(.25);
    NSWindow *parent = NSApp.orderedWindows.firstObject;
    TerminalView *view = (TerminalView *)parent.contentView;
    assert(view.session);
    checkPreparedPipeline([view valueForKey:@"renderer"]);
    checkGlyphs([view valueForKey:@"renderer"]);
    NSString *version = NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"];
    assert(([parent.title isEqual:[NSString stringWithFormat:@"JTerm v%@",version]]));
    // The first start of a new build can take longer. Wait for the shell's folder, not for a time.
    for (int i=0; i<500 && ![parent.subtitle isEqual:@"~"]; i++) tick(.01);
    assert([parent.subtitle isEqual:@"~"]);
    [view.session send:@"printf 'M4-%s\\n' CHECK\r"];
    tick(.2);
    assert([view.history containsString:@"M4-CHECK"]);
    assert(view.session.tty.length);
    // A question would keep the app waiting. This answers it with no.
    [NSApp performSelector:@selector(abortModal) withObject:nil afterDelay:.5 inModes:@[NSModalPanelRunLoopMode]];
    [view pasteString:@"printf 'PA-%s\\n' ONE\nprintf 'PA-%s\\n' TWO"];
    [NSObject cancelPreviousPerformRequestsWithTarget:NSApp selector:@selector(abortModal) object:nil];
    [view.session send:@"\r"];
    for (int i=0; i<500 && ![view.history containsString:@"PA-TWO"]; i++) tick(.01);
    assert([view.history containsString:@"PA-ONE"] && [view.history containsString:@"PA-TWO"]);
    fprintf(stderr,"Paste with line breaks passed\n");
    [view findText:nil];
    NSSearchField *field = (NSSearchField *)view.subviews.lastObject;
    assert([field isKindOfClass:NSSearchField.class] && field.currentEditor);
    [field.currentEditor insertText:@"m4-check"];
    [field.currentEditor doCommandBySelector:@selector(insertNewline:)];
    assert(field.hidden && parent.firstResponder == view);
    NSRange found = [[view valueForKey:@"selection"] rangeValue];
    assert([[view textInRange:found] isEqual:@"M4-CHECK"]);
    [view findText:nil];
    assert(view.subviews.lastObject == field && [field.stringValue isEqual:@"m4-check"]);
    [field.currentEditor doCommandBySelector:@selector(cancelOperation:)];
    assert(field.hidden && parent.firstResponder == view);
    fprintf(stderr,"Inline Find, reuse and keyboard focus passed\n");
    @autoreleasepool {
    NSString *script = [NSString stringWithFormat:
        @"tell application \"%@\"\n"
        @"set t to do script \"printf 'script-%%s\\\\n' OK\" in front window\n"
        @"if tty of t is not tty of selected tab of front window then error \"target mismatch\"\n"
        @"return tty of t\n"
        @"end tell", NSBundle.mainBundle.bundlePath];
    NSDictionary *scriptError = nil;
    NSAppleEventDescriptor *reply = [[[NSAppleScript alloc] initWithSource:script] executeAndReturnError:&scriptError];
    if (scriptError) NSLog(@"Script error %@",scriptError);
    tick(.2);
    assert([reply.stringValue isEqual:view.session.tty] && [view.history componentsSeparatedByString:@"script-OK"].count == 2);
    fprintf(stderr,"AppleScript do script and selected tab passed\n");

    }
    [view.session send:@"cd /private/tmp\r"];
    tick(.15);
    assert([view.session.directory isEqual:@"/private/tmp"]);
    assert([parent.subtitle isEqual:@"/private/tmp"]);
    NSURL *file = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:@"JTermChecks.terminal"]];
    NSError *err = nil;
    assert(writeProfile(defaultProfile(),file,&err));
    NSDictionary *roundTrip = readProfile(file);
    assert([roundTrip[@"TextColor"] isEqual:defaultProfile()[@"TextColor"]]);
    [NSFileManager.defaultManager removeItemAtURL:file error:nil];
    [view applyProfile:profiles()[@"Paper"]];
    [view toggleSplit:nil];
    tick(.12);
    assert(view.isSplit && view.session.terminal->rows<20);
    NSWindow *tab = [app openWindow:parent state:@{@"path":view.session.directory,@"title":@"JTerm  —  zsh"}];
    tick(.2);
    assert(parent.shellTabs.count==2);
    assert([tab.title isEqual:parent.title]);
    tab.title = @"Project";
    NSArray *layout = [app layoutWithText:NO];
    assert(layout.count==1 && [layout[0][@"tabs"] count]==2);
    assert(!layout[0][@"tabs"][0][@"text"]);
    [tab close];
    [view closeSplit:nil];
    tick(.1);
    [app restoreLayout:layout];
    tick(.2);
    NSWindow *restored = nil;
    for (NSWindow *w in NSApp.orderedWindows)
        if (w != parent && w.shellTabs.count == 2) { restored = w; break; }
    assert(restored != parent && restored.shellTabs.count==2);
    assert([restored.shellTabs.firstObject.window.title isEqual:parent.title]);
    assert([restored.shellTabs.lastObject.window.title isEqual:@"Project"]);
    assert(restored.shellTabs.firstObject.isSplit);
    assert([restored.shellTabs.firstObject.session.directory isEqual:@"/private/tmp"]);
    for (NSWindow *w in restored.tabbedWindows.copy) [w close];
    tick(.15);
    fprintf(stderr,"PTY, directory, UTF-8, profile, split, tab and restoration checks passed\n");
    @autoreleasepool {
        [view.session send:@"printf 'bulk-%04d-abcdefg\\n' {1..8192}\r"];
        for (int i=0; i<100 && ![[view accessibilityValue] containsString:@"bulk-8192-abcdefg"]; i++) tick(.03);
        NSArray *rows = [view.history componentsSeparatedByString:@"\n"];
        NSUInteger start = [rows indexOfObject:@"bulk-5000-abcdefg"];
        assert(start!=NSNotFound && rows.count>=start+3193);
        for (int i=0; i<=3192; i++)
            assert(([rows[start+i] isEqual:[NSString stringWithFormat:@"bulk-%04d-abcdefg",5000+i]]));
        fprintf(stderr,"Ordered PTY burst and scrollback passed\n");
    }
    @autoreleasepool {
        Terminal *t = view.session.terminal;
        NSMutableString *log = [NSMutableString stringWithString:@"\r\n"];
        for (int i=0; i<256; i++) {
            if (i==32) [log appendString:@"\033[8mNeedle\033[0m!\r\n"];
            else if (i==64) [log appendString:@"界😀e\u0301 Ne\033[32med\033[0mLe  \r\n"];
            else if (i==65) [log appendString:@"Long_0123456789ab\033[32mcdef0123456789\033[0m\r\n"];
            else if (i==66) [log appendString:@"Zed\tYen\r\n"];
            else if (i==67) [log appendString:@"\033[8m❌\033[0m hidden\r\n"];
            else if (i==68) [log appendString:@"visible \033[31m❌\033[0m 日本語 🧪\r\n"];
            else if (i==69) [log appendString:@"same low surrogate 🪨 ⚠️\r\n"];
            else if (i==70) [log appendString:@"\033[31m🚨\033[0m ALARM\r\n"];
            else if (i==71) [log appendString:@"reviewer 👩‍💻 done\r\n"];
            else if (i==72) [log appendString:@"Compiling profiles_1111 v0.12.3\r\n"];
            else if (i==73) [log appendString:@"日本語 build eRrOr\r\n"];
            else if (i==74) [log appendString:@"final ERROR\r\n"];
            else if (i==75) [log appendString:@"\033[35msrc/lib_test.rs\033[0m\r\n"];
            else if (i==76) [log appendString:@"\033[8msrc/lib.rs\033[0m hidden\r\n"];
            else if (i==77) [log appendString:@"crates/main/src/li\033[35mb.RS\033[0m:32\r\n"];
            else [log appendFormat:@"log row %d\r\n",i];
        }
        NSData *bytes = [log dataUsingEncoding:NSUTF8StringEncoding];
        terminalFeed(t,bytes.bytes,bytes.length);
        [view sessionUpdated];
        [view followPrompt];
        assert([view.history containsString:@"\n      !\n"]);
        assert([view.history containsString:@"\n界😀e\u0301 NeedLe\n"]);
        [view setValue:@"needle" forKey:@"query"];
        [view findPrevious:NO];
        NSRange match = [[view valueForKey:@"selection"] rangeValue];
        assert([[view textInRange:match] isEqual:@"NeedLe"]);
        [view findPrevious:YES];
        assert(NSEqualRanges(match,[[view valueForKey:@"selection"] rangeValue]));
        [view setValue:@"😀é" forKey:@"query"];
        [view findPrevious:YES];
        match = [[view valueForKey:@"selection"] rangeValue];
        assert([[view textInRange:match] isEqual:@"😀e\u0301"]);
        [view followPrompt];
        [view setValue:@"long_0123456789ABCDEF0123456789   " forKey:@"query"];
        [view findPrevious:NO];
        match = [[view valueForKey:@"selection"] rangeValue];
        assert(match.length==34);
        assert([[view textInRange:match] isEqual:@"Long_0123456789abcdef0123456789"]);
        [view setValue:@"zed     yen" forKey:@"query"];
        [view findPrevious:NO];
        match = [[view valueForKey:@"selection"] rangeValue];
        assert([[view textInRange:match] isEqual:@"Zed     Yen"]);
        for (NSString *needle in @[@"❌", @"日本語", @"🧪", @"⚠️", @"🚨 ALARM", @"👩‍💻"]) {
            [view setValue:needle forKey:@"query"];
            for (int j=0; j<2; j++) {
                [view followPrompt];
                [view findPrevious:NO];
                match = [[view valueForKey:@"selection"] rangeValue];
                assert([[view textInRange:match] isEqual:needle]);
            }
        }
        [view setValue:@"error" forKey:@"query"];
        [view followPrompt];
        for (NSString *expected in @[@"eRrOr", @"ERROR", @"eRrOr"]) {
            [view findPrevious:NO];
            match = [[view valueForKey:@"selection"] rangeValue];
            assert([[view textInRange:match] isEqual:expected]);
        }
        [view setValue:@"src/lib.rs" forKey:@"query"];
        [view followPrompt];
        [view findPrevious:NO];
        match = [[view valueForKey:@"selection"] rangeValue];
        assert([[view textInRange:match] isEqual:@"src/lib.RS"]);
        checkUnicodeFilter();
        checkSearchMask();
        checkCompactText();
        checkCombiningRows();
        [view followPrompt];
        // Search again after a full turn of the history ring. Previously negative
        // rows must be searchable as soon as their contents change.
        [view setValue:@"needle" forKey:@"query"];
        [view findPrevious:NO];
        [view followPrompt];
        [log setString:@""];
        for (int j=0; j<HistoryLimit+200; j++) {
            if (j==512) [log appendString:@"fresh NEEDLE\r\n"];
            else if (j%5==0) [log appendString:@"\033[1;32mPASS\033[0m test\r\n"];
            else if (j%7==0) [log appendString:@"café 日本語 Δοκιμή →\r\n"];
            else if (j%11==0) [log appendString:@"e\u0301\033[8mhidden\033[0m😀\r\n"];
            else if (j%13==0) [log appendString:@"\033[32mPASS\033[0m cafe\u0301/re\u0301sume\u0301.txt\r\n"];
            else [log appendString:@"new row\r\n"];
        }
        bytes = [log dataUsingEncoding:NSUTF8StringEncoding];
        terminalFeed(t,bytes.bytes,bytes.length);
        [view sessionUpdated];
        [view findPrevious:NO];
        match = [[view valueForKey:@"selection"] rangeValue];
        assert([[view textInRange:match] isEqual:@"NEEDLE"]);
        assert([view.history containsString:@"fresh NEEDLE\n"]);
        int cols = t->cols;
        [view followPrompt];
        terminalFeed(t,"\rvisibleA",9);
        assert([view.history containsString:@"visibleA"]);
        checkViewport(view,@"visibleA");
        NSString *before = view.accessibilityValue;
        view.offset = 3;
        checkViewport(view,nil);
        assert(![before isEqual:view.accessibilityValue]);
        view.offset = 0;
        checkViewport(view,@"visibleA");
        terminalFeed(t,"\rvisibleB",9);
        checkViewport(view,@"visibleB");
        assert(![before containsString:@"visibleB"]);
        assert([view.history containsString:@"visibleB"] && ![view.history containsString:@"visibleA"]);
        [view setValue:@"visibleB" forKey:@"query"];
        for (int i=0; i<2; i++) {
            [view followPrompt];
            [view findPrevious:NO];
            match = [[view valueForKey:@"selection"] rangeValue];
            assert([[view textInRange:match] isEqual:@"visibleB"]);
        }
        // Push the only match off the screen. A previously empty search must find it in history.
        for (int j=0; j<t->rows+2; j++) terminalFeed(t,"\r\nplain",7);
        [view sessionUpdated];
        [view followPrompt];
        [view findPrevious:NO];
        match = [[view valueForKey:@"selection"] rangeValue];
        assert([[view textInRange:match] isEqual:@"visibleB"] && match.location<HistoryLimit*cols);
        NSRange all = NSMakeRange((HistoryLimit-t->history)*cols,(t->history+t->rows)*cols);
        assert([[view textInRange:all] isEqual:[view textInRange:all cacheRows:YES]]);
        [view selectAll:nil];
        assert(NSEqualRanges([[view valueForKey:@"selection"] rangeValue],all));
        terminalFeed(t,"edited",6);
        assert([[view textInRange:all] containsString:@"edited"]);
        NSRange partial = NSMakeRange(all.location+3,all.length-5);
        NSString *selected = [view textInRange:partial];
        assert(selected==[view textInRange:partial]);
        assert([selected isEqual:[view textInRange:partial cacheRows:NO]]);
        NSRange shifted = NSMakeRange(partial.location+1,partial.length);
        assert([[view textInRange:shifted] isEqual:[view textInRange:shifted cacheRows:NO]]);
        assert([[view textInRange:partial] isEqual:selected]);
        terminalFeed(t,"\033[?1049hALT",11);
        assert([view.history containsString:@"ALT"] && ![view.history containsString:@"visibleB"]);
        terminalFeed(t,"\033[?1049l",8);
        assert([[view textInRange:all] isEqual:[view textInRange:all cacheRows:YES]]);
        // Check the direct Rust path against libvterm's column map for every saved row.
        unichar direct[VTERM_MAX_CHARS_PER_CELL*2*cols], replay[sizeof direct/sizeof *direct];
        int map[sizeof direct/sizeof *direct];
        int compared = 0;
        for (int row=-t->history; row<0; row++) {
            Line *line = terminalHistoryLine(t,row);
            if (!line->encoded) continue;
            size_t trimmed = plain_row(line->cells,line->encoded,direct,cols,false);
            if (trimmed) {
                NSUInteger actual = cellText(t,row,0,cols,replay,map,false);
                assert(actual==trimmed && !memcmp(direct,replay,trimmed*sizeof *direct));
            }
            size_t n = plain_row(line->cells,line->encoded,direct,cols,true);
            if (!n) continue;
            assert(cellText(t,row,0,cols,replay,map,true)==n);
            assert(!memcmp(direct,replay,n*sizeof *direct));
            assert(trimmed<=n);
            for (size_t i=trimmed; i<n; i++) assert(replay[i]==' ');
            compared++;
        }
        assert(compared>100);
        const char accent[] = "cafe\u0301";
        assert(plain_row(accent,sizeof accent-1,direct,5,false)==5 && direct[4]==0x301);
        assert(!plain_row(accent,sizeof accent-1,direct,4,false));
        assert(!plain_row(accent,sizeof accent-1,direct,cols,true));
        for (NSString *s in @[@"\u0301", @"a\u0301\u0308", @"a\033[0m\u0301", @"a\u0301\033[8mhidden"])
            assert(!plain_row(s.UTF8String,strlen(s.UTF8String),direct,cols,false));
        const char colored[] = "\033[1;32mPASS\033[0m test";
        assert(plain_row(colored,sizeof colored-1,direct,cols,true)==cols);
        uint64_t mask = search_mask(colored,sizeof colored-1);
        uint64_t needed = search_mask("pass TEST  ",11);
        assert((mask&needed)==needed && !(mask&search_mask("z",1)));
        assert(search_mask("日本語",9)==UINT64_MAX);
        for (unsigned char c='A'; c<='Z'; c++) {
            unsigned char lower=c+32;
            assert(search_mask(&c,1) && search_mask(&c,1)==search_mask(&lower,1));
        }
        assert([[[NSString alloc] initWithCharacters:direct length:9] isEqual:@"PASS test"]);
        const char emoji[] = "A😀B";
        assert(plain_row(emoji,sizeof emoji-1,direct,cols,false)==4);
        assert([[[NSString alloc] initWithCharacters:direct length:4] isEqual:@"A😀B"]);
        // Exercise every vector boundary and the overlapping final vector.
        for (int len=2; len<=65; len++) {
            unsigned char pair[65];
            uint64_t ab = search_mask("Ab",2);
            memset(pair,'x',len);
            pair[0]='b'; pair[len-1]='a';
            assert(!search_candidate(pair,len,'A','b',ab));
            for (int i=0; i<len; i++) {
                memset(pair,'x',len);
                pair[i]=0x80;
                assert(search_candidate(pair,len,'A','b',ab));
                pair[i]='a';
                assert(search_candidate(pair,len,'A',0,search_mask("a",1)));
                if (i+1<len) {
                    pair[i+1]='B';
                    assert(search_candidate(pair,len,'A','b',ab));
                }
                if (i+7<=len) {
                    memcpy(pair+i,"a\033[31mB",7);
                    assert(search_candidate(pair,len,'A','b',ab));
                }
            }
        }
        // A four-byte probe can reject a shared prefix only if the rest
        // cannot be split by SGR or affected by Unicode case folding.
        uint32_t fragment;
        memcpy(&fragment,"lib.",4);
        for (int len=4; len<=65; len++) {
            unsigned char bytes[65];
            for (int i=0; i<len; i++) {
                memset(bytes,'x',len);
                bytes[i]=0x80;
                assert(search_row(bytes,len,fragment,0,NULL,0));
                if (i+4>len) continue;
                memcpy(bytes+i,"LiB_",4);
                assert(!search_row(bytes,len,fragment,0,NULL,0));
                bytes[i+3]='.';
                assert(search_row(bytes,len,fragment,0,NULL,0));
                for (int split=1; split<4 && i+9<=len; split++) {
                    memcpy(bytes+i,"LiB.",split);
                    memcpy(bytes+i+split,"\033[31m",5);
                    memcpy(bytes+i+split+5,&"LiB."[split],4-split);
                    assert(search_row(bytes,len,fragment,0,NULL,0));
                }
            }
        }
        assert(search_candidate("K",3,'k','K',search_mask("k",1)));
        assert(search_candidate("Hello",5,' ','O',search_mask(" o",2)));
        const char rgb[] = "\033[38;2;88;180;28mPASS\033[0m\033[48;5;18m test\033[0m";
        assert(plain_row(rgb,sizeof rgb-1,direct,cols,true)==cols);
        assert([[[NSString alloc] initWithCharacters:direct length:9] isEqual:@"PASS test"]);
        for (NSString *s in @[@"\033[8;31msecret", @"\033[1;08msecret", @"\033[38;5;8mtext"])
            assert(!plain_row(s.UTF8String,s.length,direct,cols,true));
        const char hidden[] = "\033[1;008msecret\033[0m";
        assert(!plain_row(hidden,sizeof hidden-1,direct,cols,true));
        Terminal plain;
        terminalInit(&plain,2,40);
        const char *samples = "src/lib_test.rs\r\nsrc/Li\033[32mB.rs\r\n\r\n";
        terminalFeed(&plain,samples,strlen(samples));
        assert(!cellCandidate(terminalHistoryLine(&plain,-2),fragment,0));
        assert(cellCandidate(terminalHistoryLine(&plain,-1),fragment,0));
        assert(cellCandidate(terminalHistoryLine(&plain,-2),'L' | ('I'<<8),0));
        terminalFree(&plain);
        terminalResize(t,t->rows,5);
        assert(![view.history containsString:@"fresh NEEDLE"]);
        terminalResize(t,t->rows,cols);
        assert([view.history containsString:@"fresh NEEDLE\n"]);
        // Cached wide histories must still see new screen content and resizes.
        for (int width=320; width<=640; width*=2) {
            terminalResize(t,t->rows,width);
            for (int i=0; i<2; i++) {
                terminalFeed(t,"!",1);
                assert([view.history isEqual:[view textInRange:view.allRows cacheRows:NO]]);
            }
        }
        terminalResize(t,t->rows,cols);
        // Direct mutations need to invalidate both views before sessionUpdated runs.
        [view toggleSplit:nil];
        TerminalView *mirror = [view valueForKey:@"top"];
        assert(view.isSplit && mirror.session==view.session);
        terminalFeed(t,"\rSnapA",6);
        NSString *snapshot = view.history;
        assert(snapshot==view.history && [snapshot containsString:@"SnapA"]);
        NSString *other = mirror.history;
        assert([snapshot isEqual:other] && other==mirror.history);
        checkSnap(view,0);
        checkSnap(mirror,0);
        checkViewport(view,@"SnapA");
        checkViewport(mirror,@"SnapA");
        terminalFeed(t,"\r---SnapB",9);
        checkSnap(view,3);
        checkSnap(mirror,3);
        checkViewport(view,@"SnapB");
        checkViewport(mirror,@"SnapB");
        assert([snapshot containsString:@"SnapA"] && ![snapshot containsString:@"SnapB"]);
        assert([view.history containsString:@"SnapB"] && [mirror.history isEqual:view.history]);
        terminalFeed(t,"\033[?1049h\rALT--SnapC",19);
        checkSnap(view,5);
        checkSnap(mirror,5);
        checkViewport(mirror,@"SnapC");
        assert(![mirror.history containsString:@"SnapB"] && [view.history isEqual:mirror.history]);
        terminalFeed(t,"\033[?1049l",8);
        checkSnap(view,3);
        checkSnap(mirror,3);
        assert([mirror.history containsString:@"SnapB"] && [view.history isEqual:mirror.history]);
        terminalReset(t);
        checkViewport(view,nil);
        assert(![view.history containsString:@"SnapB"] && [mirror.history isEqual:view.history]);
        assert(![[view valueForKey:@"stepCount"] unsignedIntValue]);
        assert(![[mirror valueForKey:@"stepCount"] unsignedIntValue]);
        assert([mirror.history isEqual:[view textInRange:view.allRows cacheRows:NO]]);
        [view closeSplit:nil];
        terminalClear(t);
        [view followPrompt];
        assert(![view.history containsString:@"fresh NEEDLE"]);
        terminalFeed(t,"\rLive",5);
        NSString *live = view.history;
        assert(live==view.history && [live containsString:@"Live"]);
        terminalFeed(t,"\rDone",5);
        assert([view.history containsString:@"Done"] && ![view.history containsString:@"Live"]);
        NSString *ascii = @"K S SS FFI";
        terminalFeed(t,"\rK S SS FFI",11);
        for (NSString *q in @[@"K", @"ſ", @"ß", @"ﬃ"]) {
            NSRange expected = [ascii rangeOfString:q options:NSCaseInsensitiveSearch];
            if (expected.location==NSNotFound) continue;
            [view setValue:q forKey:@"query"];
            [view followPrompt];
            [view findPrevious:NO];
            match = [[view valueForKey:@"selection"] rangeValue];
            assert(match.location%cols==expected.location && match.length==expected.length);
        }
        // Identical view and query, but different starting ranges, directions and edits.
        terminalFeed(t,"\rXA XA XA",9);
        [view setValue:@"xa" forKey:@"query"];
        for (int trial=0; trial<2; trial++) {
            [view followPrompt];
            int columns[] = {0,3,6,3,0,6};
            for (int n=0; n<6; n++) {
                [view findPrevious:n>=3];
                match = [[view valueForKey:@"selection"] rangeValue];
                assert(match.location%cols==columns[n] && match.length==2);
            }
        }
        terminalFeed(t,"\r-----XA--",10);
        [view followPrompt];
        [view findPrevious:NO];
        match = [[view valueForKey:@"selection"] rangeValue];
        assert(match.location%cols==5 && match.length==2);
        // Overlap makes the reverse search from the first hit wrap to the last hit.
        terminalFeed(t,"\rbanana",7);
        [view setValue:@"ana" forKey:@"query"];
        [view followPrompt];
        for (int i=0; i<6; i++) {
            [view findPrevious:i%2];
            match = [[view valueForKey:@"selection"] rangeValue];
            assert(match.location%cols==(i%2 ? 3 : 1) && match.length==3);
        }
        NSUInteger base = match.location-match.location%cols;
        for (int i=0; i<4; i++) {
            NSRange start = NSMakeRange(base,1+i%2);
            [view setValue:[NSValue valueWithRange:start] forKey:@"selection"];
            [view findPrevious:NO];
            match = [[view valueForKey:@"selection"] rangeValue];
            assert(match.location==base+(i%2 ? 3 : 1) && match.length==3);
        }
        // More distinct steps than the ring can hold, then repeat through eviction.
        NSString *dense = [@"\r" stringByPaddingToLength:FindStepLimit+5 withString:@"Q" startingAtIndex:0];
        terminalFeed(t,dense.UTF8String,dense.length);
        [view setValue:@"q" forKey:@"query"];
        [view followPrompt];
        for (int i=0; i<2*(FindStepLimit+4); i++) {
            [view findPrevious:NO];
            match = [[view valueForKey:@"selection"] rangeValue];
            assert(match.location%cols==i%(FindStepLimit+4));
        }
        assert([[view valueForKey:@"stepCount"] unsignedIntValue]==FindStepLimit);
        // A wide terminal full of short lines should cache the trimmed
        // history without storing a padded copy of each row.
        terminalResize(t,t->rows,320);
        NSMutableString *shortRows = [NSMutableString string];
        for (int i=0; i<4200; i++) [shortRows appendFormat:@"File %04d\r\n",i];
        terminalFeed(t,shortRows.UTF8String,shortRows.length);
        NSString *trimmed = view.history;
        assert([trimmed isEqual:[view textInRange:view.allRows cacheRows:NO]]);
        assert([trimmed containsString:@"File 4199\n"]);
        Line *line = terminalHistoryLine(t,-100);
        assert(line && line->encoded && !line->textCols);
        terminalClear(t);
        // Allow the saved prefix but decline a second copy beyond the shared budget.
        [view syncHistory];
        assert(![[view valueForKey:@"stepCount"] unsignedIntValue]);
        NSMutableString *wide = [NSMutableString string];
        NSString *row = [@"X" stringByPaddingToLength:300 withString:@"X" startingAtIndex:0];
        for (int i=0; i<2200; i++) [wide appendFormat:@"%@\r\n",row];
        terminalFeed(t,wide.UTF8String,wide.length);
        NSRange large = NSMakeRange(view.allRows.location,1800*320);
        assert([view textInRange:large].length>HistoryTextLimit/2);
        assert([view valueForKey:@"rangeText"]);
        assert(view.history.length>HistoryTextLimit/2);
        assert([view valueForKey:@"historyText"] && ![view valueForKey:@"historySnapshot"]);
        assert(![view valueForKey:@"rangeText"]);
        terminalResize(t,t->rows,cols);
        terminalClear(t);
        fprintf(stderr,"Concealment, Unicode columns, wrapped Find and split-view history refresh passed\n");
    }
    if (getenv("M4TERM_LEAK_CHECK")) {
        fprintf(stderr,"Starting baseline scan %d\n",NSProcessInfo.processInfo.processIdentifier);
        tick(7);
    }
    for (int i=0; i<30; i++) {
        __weak Session *weakSession;
        @autoreleasepool {
            NSWindow *window = [app openWindow:nil state:nil];
            TerminalView *v = (TerminalView *)window.contentView;
            weakSession = v.session;
            [v.session send:i%5==0 ? @"while true; do print 'close during output'; done\r" : @"printf 'trial\\n'\r"];
            if (i%3==0) [v toggleSplit:nil];
            tick(.06);
            [window close];
        }
        tick(.04);
        assert(weakSession==nil);
    }
    fprintf(stderr,"30 closed sessions released\n");
    if (getenv("M4TERM_LEAK_CHECK")) tick(12);
    [parent close];
}

int main(void) {
    @autoreleasepool {
        setenv("TERM","xterm-256color",1);
        [NSApplication sharedApplication];
        App *app = [App new];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        checkPermissionSetup(app);
        if (![NSProcessInfo.processInfo.arguments containsObject:@"--check-permissions"]) runChecks(app);
    }
}
