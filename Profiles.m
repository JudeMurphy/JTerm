#import "Profiles.h"

NSColor *termColor(unsigned rgb) {
    return [NSColor colorWithSRGBRed:(rgb>>16)/255. green:((rgb>>8)&255)/255. blue:(rgb&255)/255. alpha:1];
}
static NSNumber *colorValue(NSColor *c) {
    c = [c colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    if (!c) return nil;
    return @(((int)round(c.redComponent*255)<<16) | ((int)round(c.greenComponent*255)<<8) | (int)round(c.blueComponent*255));
}
static NSDictionary *base(void) {
    return @{@"name":@"Graphite",@"size":@15,@"font":@"System Mono",@"TextColor":@(Foreground),
             @"BackgroundColor":@(Background),@"CursorColor":@0x7AE8C3,@"SelectionColor":@0x345777};
}

NSDictionary *profiles(void) {
    NSMutableDictionary *all = [@{@"Graphite":base(),
        @"Paper":@{@"name":@"Paper",@"size":@15,@"font":@"System Mono",@"TextColor":@0x1A2332,
             @"BackgroundColor":@0xF4F6F9,@"CursorColor":@0x1F7566,@"SelectionColor":@0x355577}} mutableCopy];
    [all addEntriesFromDictionary:[Prefs dictionaryForKey:@"Profiles"]];
    return all;
}

NSDictionary *defaultProfile(void) {
    return profiles()[[Prefs stringForKey:@"DefaultProfile"] ?: @"Graphite"] ?: base();
}

static id decoded(id data, Class type) {
    if (![data isKindOfClass:NSData.class] || [data length]>65536) return nil;
    return [NSKeyedUnarchiver unarchivedObjectOfClass:type fromData:data error:nil];
}

NSDictionary *readProfile(NSURL *url) {
    NSNumber *size;
    if (![url getResourceValue:&size forKey:NSURLFileSizeKey error:nil] || size.integerValue>1048576) return nil;
    NSDictionary *source = [NSDictionary dictionaryWithContentsOfURL:url error:nil];
    if (![source[@"type"] isEqual:@"Window Settings"]) return nil;
    NSMutableDictionary *p = [base() mutableCopy];
    p[@"name"] = url.lastPathComponent.stringByDeletingPathExtension;
    for (NSString *key in @[@"TextColor",@"BackgroundColor",@"CursorColor",@"SelectionColor"]) {
        NSNumber *value = colorValue(decoded(source[key],NSColor.class));
        if (value) p[key] = value;
    }
    NSFont *font = decoded(source[@"Font"],NSFont.class);
    if (font && font.pointSize>=10 && font.pointSize<=30) {
        p[@"size"] = @(font.pointSize);
        p[@"font"] = font.fontName;
    }
    return p;
}

BOOL writeProfile(NSDictionary *p, NSURL *url, NSError **error) {
    NSMutableDictionary *output = [@{@"name":p[@"name"],@"type":@"Window Settings"} mutableCopy];
    CGFloat size = [p[@"size"] doubleValue];
    NSFont *font = [NSFont fontWithName:p[@"font"] size:size] ?: [NSFont monospacedSystemFontOfSize:size weight:0];
    for (NSString *key in @[@"TextColor",@"BackgroundColor",@"CursorColor",@"SelectionColor",@"Font"]) {
        id value = [key isEqual:@"Font"] ? (id)font : termColor([p[key] unsignedIntValue]);
        NSData *data = [NSKeyedArchiver archivedDataWithRootObject:value requiringSecureCoding:YES error:error];
        if (!data) return NO;
        output[key] = data;
    }
    return [output writeToURL:url error:error];
}

NSString *askText(NSString *title, NSString *value, NSString *action) {
    NSAlert *alert = [NSAlert new];
    alert.messageText = title;
    NSTextField *field = [NSTextField textFieldWithString:value ?: @""];
    field.frame = NSMakeRect(0,0,340,26);
    alert.accessoryView = field;
    [alert addButtonWithTitle:action];
    [alert addButtonWithTitle:@"Cancel"];
    alert.window.initialFirstResponder = field;
    return alert.runModal == NSAlertFirstButtonReturn ? field.stringValue : nil;
}

NSDictionary *editProfile(NSDictionary *p) {
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"Terminal settings";
    alert.informativeText = @"Save under a new name to create a profile. The history limit applies to new sessions.";
    NSTextField *name = [NSTextField textFieldWithString:p[@"name"]];
    [name.widthAnchor constraintGreaterThanOrEqualToConstant:185].active = YES;
    NSPopUpButton *font = [NSPopUpButton new];
    [font addItemsWithTitles:@[@"System Mono",@"Menlo",@"Monaco",@"Courier New"]];
    if (![font itemWithTitle:p[@"font"]]) [font addItemWithTitle:p[@"font"]];
    [font selectItemWithTitle:p[@"font"]];
    NSTextField *size = [NSTextField textFieldWithString:[p[@"size"] stringValue]];
    NSTextField *limit = [NSTextField textFieldWithString:@([Prefs integerForKey:@"HistoryRows"]).stringValue];
    NSMutableArray *rows = [@[@[[NSTextField labelWithString:@"Profile"],name],
        @[[NSTextField labelWithString:@"Font"],font],@[[NSTextField labelWithString:@"Size (10–30)"],size]] mutableCopy];
    NSArray *colors = @[@"TextColor",@"BackgroundColor",@"CursorColor",@"SelectionColor"];
    NSMutableDictionary *wells = [NSMutableDictionary dictionary];
    for (NSString *key in colors) {
        NSColorWell *well = [NSColorWell new];
        well.color = termColor([p[key] unsignedIntValue]);
        [well.heightAnchor constraintEqualToConstant:24].active = YES;
        wells[key] = well;
        [rows addObject:@[[NSTextField labelWithString:[key stringByReplacingOccurrencesOfString:@"Color" withString:@""]],well]];
    }
    [rows addObject:@[[NSTextField labelWithString:@"History (0–4096)"],limit]];
    NSArray *options = @[@"Restore",@"Inherit",@"Meta",@"Audible",@"Visual",@"SaveText"];
    NSArray *labels = @[@"Restore windows on launch",@"Inherit current directory",@"Use Option as Meta",@"Audible bell",@"Visual bell",@"Keep plain text on disk"];
    NSMutableArray<NSButton *> *checks = [NSMutableArray array];
    for (NSUInteger i=0; i<options.count; i++) {
        NSButton *b = [NSButton checkboxWithTitle:labels[i] target:nil action:nil];
        b.state = [Prefs boolForKey:options[i]];
        [checks addObject:b];
        [rows addObject:@[[NSTextField labelWithString:i==5 ? @"Scrollback" : @""],b]];
    }
    NSGridView *grid = [NSGridView gridViewWithViews:rows];
    [grid columnAtIndex:0].xPlacement = NSGridCellPlacementTrailing;
    grid.rowSpacing = 6;
    grid.frame = (NSRect){NSZeroPoint,grid.fittingSize};
    alert.accessoryView = grid;
    [alert addButtonWithTitle:@"Save as Default"];
    [alert addButtonWithTitle:@"Cancel"];
    if (alert.runModal != NSAlertFirstButtonReturn) return nil;
    if (!name.stringValue.length || size.integerValue<10 || size.integerValue>30 ||
        limit.integerValue<0 || limit.integerValue>HistoryLimit) { NSBeep(); return nil; }
    NSMutableDictionary *result = [@{@"name":name.stringValue,@"size":@(size.integerValue),@"font":font.titleOfSelectedItem} mutableCopy];
    for (NSString *key in colors) result[key] = colorValue([wells[key] color]) ?: p[key];
    [Prefs setInteger:limit.integerValue forKey:@"HistoryRows"];
    for (NSUInteger i=0; i<options.count; i++) [Prefs setBool:checks[i].state forKey:options[i]];
    [Prefs setObject:result[@"name"] forKey:@"DefaultProfile"];
    return result;
}
