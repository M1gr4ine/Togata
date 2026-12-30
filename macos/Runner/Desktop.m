#import "Togata.h"
#import "Video.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <Network/Network.h>

typedef void (*WindowListener)(int32_t event, const uint16_t *text);
static WindowListener listener;
static NSWindow *window;
static FlutterEngine *engine;
static TogataVideo *video;
static id displayActivity;
static NSMutableArray<NSURL *> *pendingFiles;
static nw_path_monitor_t networkMonitor;
static uint64_t networkEpoch;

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
        nw_path_monitor_set_update_handler(networkMonitor, ^(nw_path_t path) {
          (void)path;
          if (epoch == networkEpoch) notifyWindow(13);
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
      case 2: [window zoom:nil]; break;
      case 3:
        keepAwake(NO);
        if (video) [engine unregisterTexture:video.textureID];
        [NSApp terminate:nil];
        break;
      case 4: [window toggleFullScreen:nil]; break;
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
  openFiles(urls, NO);
}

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
- (void)windowDidEnterFullScreen:(NSNotification *)notification { notifyWindow(4); }
- (void)windowDidExitFullScreen:(NSNotification *)notification { notifyWindow(5); }

- (BOOL)windowShouldClose:(NSWindow *)sender {
  notifyWindow(2);
  return listener == NULL;
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
  if (!listener) return NSTerminateNow;
  notifyWindow(2);
  return NSTerminateCancel;
}
@end
