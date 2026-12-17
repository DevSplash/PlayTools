#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^PTMetalCommitCallback)(id commandBuffer, id _Nullable drawable);
typedef void (^PTMetalDrawableCallback)(id drawable);

/// Installs Objective-C Metal hooks used by MaaTools frame capture.
/// - Forces CAMetalLayer.framebufferOnly = NO so drawable textures allow blit readback.
/// - Tracks drawables presented through MTLCommandBuffer and notifies right before commit.
/// - Lazily hooks CAMetalDrawable presentation methods on the first nextDrawable call.
FOUNDATION_EXPORT BOOL PTInstallMetalCaptureHooks(
    Class commandBufferClass,
    PTMetalCommitCallback commitCallback,
    PTMetalDrawableCallback presentCallback
);

NS_ASSUME_NONNULL_END
