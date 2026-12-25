#import <Cocoa/Cocoa.h>
#import <FlutterMacOS/FlutterMacOS.h>

@interface TogataDelegate : FlutterAppDelegate <NSWindowDelegate, NSDraggingDestination>
@end

void configureTogata(NSWindow *window, FlutterEngine *engine);
