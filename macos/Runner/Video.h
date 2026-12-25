#import <FlutterMacOS/FlutterMacOS.h>
#import <CoreVideo/CoreVideo.h>
#include <mpv/client.h>

@interface TogataVideo : NSObject <FlutterTexture>
@property(nonatomic, readonly) int64_t textureID;
- (instancetype)initWithEngine:(FlutterEngine *)engine onError:(dispatch_block_t)onError;
- (void)resize:(CGSize)size;
- (int)attach:(mpv_handle *)player;
- (void)detach;
@end
