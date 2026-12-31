#import "Togata.h"
#import "Video.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <Network/Network.h>

@interface TogataDelegate ()
- (void)openFromTray:(id)sender;
@end

typedef void (*WindowListener)(int32_t event, const uint16_t *text);
static WindowListener listener;
static NSWindow *window;
static FlutterEngine *engine;
static TogataVideo *video;
static id displayActivity;
static NSMutableArray<NSURL *> *pendingFiles;
static nw_path_monitor_t networkMonitor;
static uint64_t networkEpoch;
static NSStatusItem *statusItem;
static BOOL trayFullScreen;
static BOOL fullScreenTransition;
static BOOL compactWindow;
static struct {
  NSRect frame;
  NSSize minimum;
  NSWindowLevel level;
  NSWindowStyleMask style;
  NSWindowCollectionBehavior collection;
  NSWindowTitleVisibility title;
  NSTitlebarSeparatorStyle separator;
  BOOL transparentTitlebar;
} beforeCompact;

static void onMain(dispatch_block_t work) {
  if (NSThread.isMainThread) work();
  else dispatch_sync(dispatch_get_main_queue(), work);
}

void configureTogata(NSWindow *mainWindow, FlutterEngine *flutter) {
  window = mainWindow;
  engine = flutter;
  pendingFiles = [NSMutableArray array];
}

static void notifyWindow(int32_t event) {
  if (listener) listener(event, NULL);
}

static void removeTrayIcon(void) {
  if (statusItem) {
    [NSStatusBar.systemStatusBar removeStatusItem:statusItem];
    statusItem = nil;
  }
}

static void restoreWindow(void) {
  const BOOL resumeFullScreen = statusItem && trayFullScreen;
  trayFullScreen = NO;
  if (window.miniaturized) [window deminiaturize:nil];
  if (@available(macOS 14.0, *)) [NSApp activate];
  else [NSApp activateIgnoringOtherApps:YES];
  [window makeKeyAndOrderFront:nil];
  removeTrayIcon();
  if (resumeFullScreen) [window toggleFullScreen:nil];
}

static void hideInTray(void) {
  NSStatusBar *bar = NSStatusBar.systemStatusBar;
  NSStatusItem *item = [bar statusItemWithLength:NSSquareStatusItemLength];
  NSImage *icon = [NSApp.applicationIconImage copy];
  if (!item.visible || !item.button || !icon) {
    if (item) [bar removeStatusItem:item];
    trayFullScreen = NO;
    notifyWindow(17);
    return;
  }
  icon.size = NSMakeSize(18, 18);
  item.button.image = icon;
  item.button.toolTip = @"Togata";
  NSMenu *menu = [[NSMenu alloc] init];
  [menu addItemWithTitle:@"打开 Togata" action:@selector(openFromTray:) keyEquivalent:@""].target = NSApp.delegate;
  [menu addItemWithTitle:@"退出 Togata" action:@selector(terminate:) keyEquivalent:@""].target = NSApp;
  item.menu = menu;
  statusItem = item;
  [window orderOut:nil];
  notifyWindow(18);
}

static void hideWindowButtons(BOOL hidden) {
  [window standardWindowButton:NSWindowCloseButton].hidden = hidden;
  [window standardWindowButton:NSWindowMiniaturizeButton].hidden = hidden;
  [window standardWindowButton:NSWindowZoomButton].hidden = hidden;
}

static void enterCompactWindow(void) {
  if (compactWindow) {
    notifyWindow(19);
    return;
  }
  NSScreen *screen = window.screen;
  if (statusItem || fullScreenTransition || (window.styleMask & NSWindowStyleMaskFullScreen) || !screen) {
    notifyWindow(20);
    return;
  }
  beforeCompact.frame = window.frame;
  beforeCompact.minimum = window.contentMinSize;
  beforeCompact.level = window.level;
  beforeCompact.style = window.styleMask;
  beforeCompact.collection = window.collectionBehavior;
  beforeCompact.title = window.titleVisibility;
  beforeCompact.separator = window.titlebarSeparatorStyle;
  beforeCompact.transparentTitlebar = window.titlebarAppearsTransparent;

  compactWindow = YES;
  // A titled window can still become key while drawing video over the titlebar.
  window.styleMask |= NSWindowStyleMaskFullSizeContentView;
  window.titlebarAppearsTransparent = YES;
  window.titleVisibility = NSWindowTitleHidden;
  window.titlebarSeparatorStyle = NSTitlebarSeparatorStyleNone;
  hideWindowButtons(YES);
  window.collectionBehavior = (beforeCompact.collection & ~NSWindowCollectionBehaviorFullScreenPrimary) |
      NSWindowCollectionBehaviorFullScreenNone;
  window.contentMinSize = NSMakeSize(320, 180);
  window.level = NSFloatingWindowLevel;
  const NSRect visible = screen.visibleFrame;
  [window setFrame:NSMakeRect(NSMaxX(visible) - 480 - 24, NSMinY(visible) + 24, 480, 270) display:YES];
  notifyWindow(19);
}

static void leaveCompactWindow(void) {
  if (compactWindow) {
    compactWindow = NO;
    window.styleMask = beforeCompact.style;
    window.titlebarAppearsTransparent = beforeCompact.transparentTitlebar;
    window.titleVisibility = beforeCompact.title;
    window.titlebarSeparatorStyle = beforeCompact.separator;
    hideWindowButtons(NO);
    window.collectionBehavior = beforeCompact.collection;
    window.contentMinSize = beforeCompact.minimum;
    window.level = beforeCompact.level;
    // AppKit determines the zoomed state from the restored frame and the screen's standard frame.
    [window setFrame:beforeCompact.frame display:YES];
  }
  notifyWindow(20);
}

static void notifyText(int32_t event, NSString *text, int32_t failure) {
  if (!listener) return;
  // NativeCallable.listener delivers asynchronously. Dart frees the UTF-16 copy.
  uint16_t *payload = calloc(text.length + 1, sizeof(uint16_t));
  if (!payload) {
    notifyWindow(failure);
    return;
  }
  [text getCharacters:payload range:NSMakeRange(0, text.length)];
  listener(event, payload);
}

static void openFiles(NSArray<NSURL *> *files, BOOL addToLibrary) {
  if (!listener) {
    [pendingFiles addObjectsFromArray:files];
    return;
  }
  NSMutableArray<NSString *> *paths = [NSMutableArray array];
  for (NSURL *file in files) {
    if (!file.isFileURL || [file.path rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) {
      notifyWindow(11);
      return;
    }
    [paths addObject:file.path];
  }
  notifyText(addToLibrary || files.count > 1 ? 10 : 1, [paths componentsJoinedByString:@"\n"], 11);
}

static void browse(int32_t command) {
  NSOpenPanel *panel = NSOpenPanel.openPanel;
  panel.canChooseDirectories = NO;
  panel.allowsMultipleSelection = command == 10;
  NSArray *extensions = command == 7
      ? @[@"srt", @"ass", @"ssa", @"vtt"]
      : @[@"mkv", @"mp4", @"m4v", @"webm", @"mov", @"avi", @"flv", @"mpeg",
          @"mpg", @"m2ts", @"ts", @"wmv", @"ogv", @"vob", @"av1"];
  if (command == 6) {
    extensions = [extensions arrayByAddingObjectsFromArray:@[@"torrent", @"m3u", @"m3u8", @"json", @"txt"]];
  }
  NSMutableArray *types = [NSMutableArray array];
  for (NSString *ext in extensions) {
    [types addObject:[UTType typeWithFilenameExtension:ext]];
  }
  panel.allowedContentTypes = types;
  [panel beginSheetModalForWindow:window completionHandler:^(NSModalResponse response) {
    if (response == NSModalResponseOK) openFiles(panel.URLs, command == 10);
  }];
}

static void browseFolder(void) {
  NSOpenPanel *panel = NSOpenPanel.openPanel;
  panel.title = @"选择下载文件夹";
  panel.canChooseFiles = NO;
  panel.canChooseDirectories = YES;
  panel.canCreateDirectories = YES;
  panel.allowsMultipleSelection = NO;
  [panel beginSheetModalForWindow:window completionHandler:^(NSModalResponse response) {
    if (response == NSModalResponseCancel) {
      notifyWindow(14);
      return;
    }
    NSURL *url = panel.URL;
    NSString *path = url.path;
    if (response != NSModalResponseOK || !url.isFileURL || !path.isAbsolutePath) {
      notifyWindow(15);
      return;
    }
    notifyText(14, path, 15);
  }];
}

void listenWindow(WindowListener callback) {
  onMain(^{
    listener = callback;
    if (!callback) {
      ++networkEpoch;
      if (networkMonitor) {
        nw_path_monitor_cancel(networkMonitor);
        networkMonitor = nil;
      }
    } else if (!networkMonitor) {
      const uint64_t epoch = ++networkEpoch;
      networkMonitor = nw_path_monitor_create();
      if (networkMonitor) {
        // Handler and listener replacement are serialized on the main queue.
        // A queued callback from a cancelled monitor cannot reach a new listener.
        __block nw_path_t previousPath = nil;
        nw_path_monitor_set_update_handler(networkMonitor, ^(nw_path_t path) {
          if (epoch != networkEpoch) return;
          if (previousPath && !nw_path_is_equal(previousPath, path)) notifyWindow(13);
          previousPath = path;
        });
        nw_path_monitor_set_queue(networkMonitor, dispatch_get_main_queue());
        nw_path_monitor_start(networkMonitor);
      }
    }
    if (callback && pendingFiles.count) {
      openFiles(pendingFiles, NO);
      [pendingFiles removeAllObjects];
    }
  });
}

static void keepAwake(BOOL active) {
  if (active && !displayActivity) {
    displayActivity = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityIdleDisplaySleepDisabled
                                                                  reason:@"Togata 放映"];
  } else if (!active && displayActivity) {
    [NSProcessInfo.processInfo endActivity:displayActivity];
    displayActivity = nil;
  }
}

void windowCommand(int32_t command) {
  dispatch_async(dispatch_get_main_queue(), ^{
    switch (command) {
      case 1: [window miniaturize:nil]; break;
      case 2:
        if (!compactWindow) [window zoom:nil];
        break;
      case 3:
        removeTrayIcon();
        keepAwake(NO);
        if (video) [engine unregisterTexture:video.textureID];
        [NSApp terminate:nil];
        break;
      case 4:
        if (!compactWindow) [window toggleFullScreen:nil];
        break;
      case 5: {
        NSEvent *event = NSApp.currentEvent;
        if (event.type == NSEventTypeLeftMouseDragged && !(window.styleMask & NSWindowStyleMaskFullScreen)) {
          [window performWindowDragWithEvent:event];
        }
        break;
      }
      case 6: case 7: case 10: browse(command); break;
      case 8: case 9: keepAwake(command == 8); break;
      case 11: browseFolder(); break;
      case 12:
        if (statusItem) {
          notifyWindow(18);
        } else if (!trayFullScreen) {
          // Leave the dedicated full-screen Space before ordering its window out.
          if (fullScreenTransition) {
            notifyWindow(17);
          } else if (window.styleMask & NSWindowStyleMaskFullScreen) {
            trayFullScreen = YES;
            [window toggleFullScreen:nil];
          } else {
            hideInTray();
          }
        }
        break;
      case 13:
        if (statusItem) restoreWindow();
        break;
      case 14: enterCompactWindow(); break;
      case 15: leaveCompactWindow(); break;
    }
  });
}

int32_t openWebsite(const uint16_t *address) {
  size_t length = 0;
  while (address[length]) ++length;
  NSString *text = [NSString stringWithCharacters:address length:length];
  NSURL *url = [NSURL URLWithString:text];
  __block BOOL success = NO;
  onMain(^{ success = [NSWorkspace.sharedWorkspace openURL:url]; });
  return success;
}

int32_t cacheBudget(void) {
  int32_t mib = (int32_t)(NSProcessInfo.processInfo.physicalMemory / (1024ULL * 1024 * 24 * 64)) * 64;
  return MIN(1024, MAX(256, mib));
}

static void resizeVideo(void) {
  NSView *view = window.contentView;
  [video resize:[view convertRectToBacking:view.bounds].size];
}

intptr_t videoWindow(void) {
  onMain(^{
    if (!video) {
      video = [[TogataVideo alloc] initWithEngine:engine onError:^{ notifyWindow(12); }];
      resizeVideo();
    }
  });
  return video.textureID;
}

int32_t attachVideo(mpv_handle *player) {
  return [video attach:player];
}

void detachVideo(void) {
  [video detach];
}

@implementation TogataDelegate
- (void)applicationWillFinishLaunching:(NSNotification *)notification {
  [super applicationWillFinishLaunching:notification];
  window.delegate = self;
  [window registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
}

- (void)application:(NSApplication *)application openURLs:(NSArray<NSURL *> *)urls {
  if (statusItem) restoreWindow();
  openFiles(urls, NO);
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)application hasVisibleWindows:(BOOL)visible {
  if (!statusItem) return YES;
  restoreWindow();
  return NO;
}

- (void)openFromTray:(id)sender { restoreWindow(); }

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
  return NSDragOperationCopy;
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
  NSArray *files = [sender.draggingPasteboard readObjectsForClasses:@[NSURL.class]
                                                            options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
  if (!files.count) return NO;
  openFiles(files, NO);
  return YES;
}

- (void)windowDidResize:(NSNotification *)notification { resizeVideo(); }
- (void)windowDidChangeBackingProperties:(NSNotification *)notification { resizeVideo(); }
- (BOOL)windowShouldZoom:(NSWindow *)sender toFrame:(NSRect)frame { return !compactWindow; }
- (void)windowWillEnterFullScreen:(NSNotification *)notification { fullScreenTransition = YES; }
- (void)windowWillExitFullScreen:(NSNotification *)notification { fullScreenTransition = YES; }
- (void)windowDidFailToEnterFullScreen:(NSWindow *)sender { fullScreenTransition = NO; }
- (void)windowDidEnterFullScreen:(NSNotification *)notification {
  fullScreenTransition = NO;
  notifyWindow(4);
}
- (void)windowDidExitFullScreen:(NSNotification *)notification {
  fullScreenTransition = NO;
  notifyWindow(5);
  if (trayFullScreen) hideInTray();
}

- (void)windowDidFailToExitFullScreen:(NSWindow *)sender {
  fullScreenTransition = NO;
  if (!trayFullScreen) return;
  trayFullScreen = NO;
  notifyWindow(17);
}

- (BOOL)windowShouldClose:(NSWindow *)sender {
  if (listener && sender.miniaturized) restoreWindow();
  notifyWindow(2);
  return listener == NULL;
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
  if (!listener) return NSTerminateNow;
  notifyWindow(16);
  return NSTerminateCancel;
}
@end
