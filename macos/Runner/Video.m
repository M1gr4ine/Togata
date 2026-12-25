#import "Video.h"
#include <mpv/render.h>

@interface TogataVideo ()
- (void)requestFrame;
@end

static void mpvUpdate(void *context) {
  [(__bridge TogataVideo *)context requestFrame];
}

@implementation TogataVideo {
  __weak FlutterEngine *_engine;
  dispatch_queue_t _queue;
  dispatch_block_t _onError;
  mpv_render_context *_renderer;
  CVPixelBufferPoolRef _pool;
  CVPixelBufferRef _frame;
  int _size[2];
  BOOL _failed;
  BOOL _traceFrame;
}

- (instancetype)initWithEngine:(FlutterEngine *)engine onError:(dispatch_block_t)onError {
  if (self = [super init]) {
    _queue = dispatch_queue_create("app.togata.video", DISPATCH_QUEUE_SERIAL);
    _engine = engine;
    _onError = [onError copy];
    _textureID = [engine registerTexture:self];
    _traceFrame = [NSProcessInfo.processInfo.arguments containsObject:@"--diagnostics"];
  }
  return self;
}

- (int)attach:(mpv_handle *)player {
  __block int status;
  dispatch_sync(_queue, ^{
    mpv_render_param params[] = {
      {MPV_RENDER_PARAM_API_TYPE, MPV_RENDER_API_TYPE_SW},
      {MPV_RENDER_PARAM_INVALID, NULL}
    };
    status = mpv_render_context_create(&self->_renderer, player, params);
    if (status >= 0) {
      self->_failed = NO;
      mpv_render_context_set_update_callback(self->_renderer, mpvUpdate, (__bridge void *)self);
    }
  });
  return status;
}

- (void)detach {
  // The isolate destroys the player immediately after this returns.
  dispatch_sync(_queue, ^{
    mpv_render_context_set_update_callback(self->_renderer, NULL, NULL);
    mpv_render_context_free(self->_renderer);
    self->_renderer = NULL;
    [self publish:NULL];
    if (self->_pool) {
      CVPixelBufferPoolRelease(self->_pool);
      self->_pool = NULL;
    }
  });
}

- (void)resize:(CGSize)size {
  if (size.width < 1 || size.height < 1) return;
  dispatch_async(_queue, ^{
    self->_size[0] = (int)size.width;
    self->_size[1] = (int)size.height;
    if (self->_pool) {
      CVPixelBufferPoolRelease(self->_pool);
      self->_pool = NULL;
    }
    if (self->_renderer) [self render];
  });
}

- (void)requestFrame {
  dispatch_async(_queue, ^{
    if (self->_renderer && (mpv_render_context_update(self->_renderer) & MPV_RENDER_UPDATE_FRAME)) {
      [self render];
    }
  });
}

- (void)publish:(CVPixelBufferRef)next {
  @synchronized (self) {
    if (_frame) CVPixelBufferRelease(_frame);
    _frame = next;
  }
  if (next) {
    dispatch_async(dispatch_get_main_queue(), ^{
      [self->_engine textureFrameAvailable:self.textureID];
    });
  }
}

- (CVPixelBufferRef)copyPixelBuffer {
  @synchronized (self) {
    if (_frame && _traceFrame) {
      fputs("Togata: Flutter received video texture\n", stderr);
      _traceFrame = NO;
    }
    return _frame ? CVPixelBufferRetain(_frame) : NULL;
  }
}

- (CVPixelBufferRef)newBuffer {
  if (!_pool) {
    NSDictionary *attributes = @{
      (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
      (__bridge NSString *)kCVPixelBufferWidthKey: @(_size[0]),
      (__bridge NSString *)kCVPixelBufferHeightKey: @(_size[1]),
      (__bridge NSString *)kCVPixelBufferBytesPerRowAlignmentKey: @64,
      (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey: @YES,
      (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{}
    };
    if (CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)attributes, &_pool) != kCVReturnSuccess) {
      return NULL;
    }
  }
  CVPixelBufferRef next = NULL;
  CVPixelBufferPoolCreatePixelBuffer(NULL, _pool, &next);
  return next;
}

- (void)render {
  if (_failed) return;
  CVPixelBufferRef buffer = [self newBuffer];
  if (buffer && CVPixelBufferLockBaseAddress(buffer, 0) == kCVReturnSuccess) {
    size_t stride = CVPixelBufferGetBytesPerRow(buffer);
    uint8_t *base = CVPixelBufferGetBaseAddress(buffer);
    mpv_render_param params[] = {
      {MPV_RENDER_PARAM_SW_SIZE, _size},
      {MPV_RENDER_PARAM_SW_FORMAT, "bgr0"},
      {MPV_RENDER_PARAM_SW_STRIDE, &stride},
      {MPV_RENDER_PARAM_SW_POINTER, base},
      {MPV_RENDER_PARAM_INVALID, NULL}
    };
    int status = mpv_render_context_render(_renderer, params);
    if (status >= 0) {
      // libmpv leaves the fourth byte unspecified, but Flutter composites BGRA.
      for (int y = 0; y < _size[1]; ++y) {
        uint32_t *row = (uint32_t *)(base + y * stride);
        for (int x = 0; x < _size[0]; ++x) row[x] |= 0xff000000;
      }
    }
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    if (status >= 0) {
      [self publish:buffer];
      return;
    }
  }
  if (buffer) CVPixelBufferRelease(buffer);
  _failed = YES;
  dispatch_async(dispatch_get_main_queue(), _onError);
}
@end
