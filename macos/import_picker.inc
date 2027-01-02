// Included by playback.m, the app's native bridge. This translation unit uses manual reference counting.
#import <AppKit/AppKit.h>

@interface AGImportSelection : NSObject {
@public
    NSOpenPanel *panel;
    NSArray<NSString *> *paths;
    NSString *error;
    BOOL finished;
    BOOL abandoned;
}
@end

@implementation AGImportSelection
- (void)dealloc {
    [panel release];
    [paths release];
    [error release];
    [super dealloc];
}
@end

static BOOL isLibraryWindow(NSWindow *window) {
    return window.isVisible && !window.isMiniaturized && !window.sheetParent && !window.parentWindow &&
        ![window isKindOfClass:NSPanel.class] && window.level == NSNormalWindowLevel &&
        (window.styleMask & NSWindowStyleMaskTitled) && [window.title isEqualToString:@"Afterglow"];
}

static NSWindow *importParent(void) {
    // An Accessibility press can reach a visible background window before AppKit
    // assigns either focus role. Never use an inspector, panel, or sheet as its parent.
    if (NSApp.modalWindow || NSApp.keyWindow.sheetParent) return nil;
    NSWindow *parent = NSApp.keyWindow;
    if (!isLibraryWindow(parent)) parent = NSApp.mainWindow;
    if (!isLibraryWindow(parent)) {
        parent = nil;
        for (NSWindow *candidate in NSApp.windows) {
            if (isLibraryWindow(candidate)) { parent = candidate; break; }
        }
    }
    return parent.attachedSheet ? nil : parent;
}

static void presentImport(AGImportSelection *selection, NSArray<NSString *> *extensions) {
    @synchronized (selection) {
        if (selection->abandoned) return;
    }
    NSWindow *parent = importParent();
    if (!parent) {
        @synchronized (selection) {
            selection->error = [@"The import window is unavailable. Close any open dialog and try again." copy];
            selection->finished = YES;
        }
        return;
    }

    NSOpenPanel *picker = [NSOpenPanel openPanel];
    selection->panel = [picker retain];
    picker.title = @"Import music";
    picker.message = @"Choose music files, M3U playlists or folders. Subfolders are included.";
    picker.prompt = @"Import";
    picker.allowsMultipleSelection = YES;
    picker.canCreateDirectories = NO;
    picker.resolvesAliases = YES;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    picker.allowedFileTypes = extensions;
#pragma clang diagnostic pop
    // Applying file types resets the directory flag on some macOS releases.
    picker.canChooseFiles = YES;
    picker.canChooseDirectories = YES;

    [picker beginSheetModalForWindow:parent completionHandler:^(NSModalResponse response) {
        @autoreleasepool {
            NSMutableArray *selected = [NSMutableArray array];
            if (response == NSModalResponseOK) {
                for (NSURL *url in picker.URLs) {
                    NSString *path = url.path;
                    if (url.isFileURL && path.isAbsolutePath) [selected addObject:path];
                }
            }
            @synchronized (selection) {
                selection->paths = [selected copy];
                if (response == NSModalResponseOK && !selected.count)
                    selection->error = [@"Choose files or folders on your Mac." copy];
                selection->finished = YES;
            }
            [selection->panel release];
            selection->panel = nil;
        }
    }];
}

void *afterglow_import_begin(const char *extensions) {
    @autoreleasepool {
        NSString *csv = [NSString stringWithUTF8String:extensions];
        NSArray<NSString *> *accepted = [csv componentsSeparatedByString:@","];
        AGImportSelection *selection = [[AGImportSelection alloc] init];
        dispatch_async(dispatch_get_main_queue(), ^{ @autoreleasepool { presentImport(selection, accepted); } });
        return selection;
    }
}

// Do not give Saanru a borrowed Foundation pointer beyond the immediate callback.
// Negative means pending, zero means finished (including cancel).
int64_t afterglow_import_poll(void *handle, void (*havePath)(const char *), void (*failed)(const char *)) {
    AGImportSelection *selection = handle;
    @autoreleasepool {
        @synchronized (selection) {
            if (!selection->finished) return -1;
            if (selection->error) failed(selection->error.UTF8String);
            else for (NSString *file in selection->paths) havePath(file.UTF8String);
            return 0;
        }
    }
}

void afterglow_import_drop(void *handle) {
    if (!handle) return;
    AGImportSelection *selection = handle;
    @autoreleasepool {
        BOOL pending;
        @synchronized (selection) {
            selection->abandoned = YES;
            pending = !selection->finished;
        }
        if (pending) {
            dispatch_async(dispatch_get_main_queue(), ^{
                @autoreleasepool {
                    NSOpenPanel *picker = selection->panel;
                    NSWindow *parent = picker.sheetParent;
                    if (parent) [parent endSheet:picker returnCode:NSModalResponseCancel];
                }
            });
        }
        [selection release];
    }
}
