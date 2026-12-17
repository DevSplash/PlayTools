#import "MetalCaptureHook.h"

#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <objc/runtime.h>
#import <stdlib.h>

typedef void (*PTMetalCommitIMP)(id, SEL);
typedef void (*PTMetalPresentDrawableIMP)(id, SEL, id);
typedef void (*PTMetalPresentDrawableTimeIMP)(id, SEL, id, CFTimeInterval);
typedef id (*PTMetalNextDrawableIMP)(id, SEL);
typedef void (*PTMetalSetFramebufferOnlyIMP)(id, SEL, BOOL);
typedef void (*PTMetalDrawablePresentIMP)(id, SEL);
typedef void (*PTMetalDrawablePresentTimeIMP)(id, SEL, CFTimeInterval);

static char PTAssociatedDrawableKey;

static PTMetalCommitIMP PTOriginalCommit;
static PTMetalPresentDrawableIMP PTOriginalPresentDrawable;
static PTMetalPresentDrawableTimeIMP PTOriginalPresentDrawableAtTime;
static PTMetalPresentDrawableTimeIMP PTOriginalPresentDrawableAfterMinimumDuration;
static PTMetalNextDrawableIMP PTOriginalNextDrawable;
static PTMetalSetFramebufferOnlyIMP PTOriginalSetFramebufferOnly;
static PTMetalDrawablePresentIMP PTOriginalDrawablePresent;
static PTMetalDrawablePresentTimeIMP PTOriginalDrawablePresentAtTime;
static PTMetalDrawablePresentTimeIMP PTOriginalDrawablePresentAfterMinimumDuration;

static PTMetalCommitCallback PTCommitCallback;
static PTMetalDrawableCallback PTPresentCallback;

static Class PTInstalledCommandBufferClass;
static BOOL PTDrawableHookInstalled;

#pragma mark - Helpers

static BOOL PTTypeMatches(const char *typeString, char expected) {
    if (typeString == NULL || typeString[0] == '\0') {
        return NO;
    }
    char actual = typeString[0];
    if (expected == 'B') {
        return actual == 'B' || actual == 'c';
    }
    return actual == expected;
}

static BOOL PTMethodMatches(Method method,
                            char expectedReturnType,
                            unsigned int expectedArgCount,
                            char arg2Type,
                            char arg3Type) {
    if (method == NULL) {
        return NO;
    }
    if (method_getNumberOfArguments(method) != expectedArgCount) {
        return NO;
    }

    char *returnType = method_copyReturnType(method);
    BOOL ok = PTTypeMatches(returnType, expectedReturnType);
    free(returnType);
    if (!ok) {
        return NO;
    }

    if (expectedArgCount >= 3 && arg2Type != '\0') {
        char *type2 = method_copyArgumentType(method, 2);
        ok = PTTypeMatches(type2, arg2Type);
        free(type2);
        if (!ok) {
            return NO;
        }
    }

    if (expectedArgCount >= 4 && arg3Type != '\0') {
        char *type3 = method_copyArgumentType(method, 3);
        ok = PTTypeMatches(type3, arg3Type);
        free(type3);
        if (!ok) {
            return NO;
        }
    }

    return YES;
}

static BOOL PTReplaceInstanceMethod(Class targetClass,
                                    SEL selector,
                                    IMP replacement,
                                    IMP _Nullable *outOriginal,
                                    char expectedReturnType,
                                    unsigned int expectedArgCount,
                                    char arg2Type,
                                    char arg3Type) {
    Method method = class_getInstanceMethod(targetClass, selector);
    if (!PTMethodMatches(method, expectedReturnType, expectedArgCount, arg2Type, arg3Type)) {
        return NO;
    }

    IMP original = method_getImplementation(method);
    const char *types = method_getTypeEncoding(method);
    if (original == NULL || types == NULL) {
        return NO;
    }
    if (original == replacement) {
        return YES;
    }

    // Store original IMP before publishing the replacement to avoid any race on other threads.
    if (outOriginal != NULL) {
        *outOriginal = original;
    }
    __sync_synchronize();
    class_replaceMethod(targetClass, selector, replacement, types);
    return YES;
}

static void PTInstallDrawablePresentHook(Class drawableClass);

#pragma mark - Swizzled Methods

static void PTMetalSetFramebufferOnly(id layer, SEL selector, BOOL framebufferOnly) {
    (void)framebufferOnly;
    PTMetalSetFramebufferOnlyIMP original = PTOriginalSetFramebufferOnly;
    if (original != NULL) {
        original(layer, selector, NO);
    }
}

static id PTMetalNextDrawable(id layer, SEL selector) {
    if ([layer isKindOfClass:[CAMetalLayer class]]) {
        CAMetalLayer *metalLayer = (CAMetalLayer *)layer;
        if (metalLayer.framebufferOnly) {
            PTMetalSetFramebufferOnlyIMP setFB = PTOriginalSetFramebufferOnly;
            if (setFB != NULL) {
                setFB(metalLayer, @selector(setFramebufferOnly:), NO);
            } else {
                metalLayer.framebufferOnly = NO;
            }
        }
    }

    PTMetalNextDrawableIMP original = PTOriginalNextDrawable;
    id drawable = original != NULL ? original(layer, selector) : nil;
    if (drawable != nil && !PTDrawableHookInstalled) {
        PTInstallDrawablePresentHook(object_getClass(drawable));
    }
    return drawable;
}

static void PTMetalPresentDrawable(id commandBuffer, SEL selector, id drawable) {
    if (drawable != nil) {
        objc_setAssociatedObject(
            commandBuffer,
            &PTAssociatedDrawableKey,
            drawable,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC
        );
    }

    PTMetalPresentDrawableIMP original = PTOriginalPresentDrawable;
    if (original != NULL) {
        original(commandBuffer, selector, drawable);
    }
}

static void PTMetalPresentDrawableAtTime(id commandBuffer,
                                         SEL selector,
                                         id drawable,
                                         CFTimeInterval presentationTime) {
    if (drawable != nil) {
        objc_setAssociatedObject(
            commandBuffer,
            &PTAssociatedDrawableKey,
            drawable,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC
        );
    }

    PTMetalPresentDrawableTimeIMP original = PTOriginalPresentDrawableAtTime;
    if (original != NULL) {
        original(commandBuffer, selector, drawable, presentationTime);
    }
}

static void PTMetalPresentDrawableAfterMinimumDuration(id commandBuffer,
                                                       SEL selector,
                                                       id drawable,
                                                       CFTimeInterval duration) {
    if (drawable != nil) {
        objc_setAssociatedObject(
            commandBuffer,
            &PTAssociatedDrawableKey,
            drawable,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC
        );
    }

    PTMetalPresentDrawableTimeIMP original = PTOriginalPresentDrawableAfterMinimumDuration;
    if (original != NULL) {
        original(commandBuffer, selector, drawable, duration);
    }
}

static void PTMetalCommit(id commandBuffer, SEL selector) {
    id drawable = objc_getAssociatedObject(commandBuffer, &PTAssociatedDrawableKey);
    if (drawable != nil) {
        objc_setAssociatedObject(
            commandBuffer,
            &PTAssociatedDrawableKey,
            nil,
            OBJC_ASSOCIATION_ASSIGN
        );
    }

    PTMetalCommitCallback callback = PTCommitCallback;
    if (callback != nil) {
        callback(commandBuffer, drawable);
    }

    PTMetalCommitIMP original = PTOriginalCommit;
    if (original != NULL) {
        original(commandBuffer, selector);
    }
}

static void PTMetalDrawablePresent(id drawable, SEL selector) {
    PTMetalDrawableCallback callback = PTPresentCallback;
    if (callback != nil) {
        callback(drawable);
    }

    PTMetalDrawablePresentIMP original = PTOriginalDrawablePresent;
    if (original != NULL) {
        original(drawable, selector);
    }
}

static void PTMetalDrawablePresentAtTime(id drawable,
                                         SEL selector,
                                         CFTimeInterval presentationTime) {
    PTMetalDrawableCallback callback = PTPresentCallback;
    if (callback != nil) {
        callback(drawable);
    }

    PTMetalDrawablePresentTimeIMP original = PTOriginalDrawablePresentAtTime;
    if (original != NULL) {
        original(drawable, selector, presentationTime);
    }
}

static void PTMetalDrawablePresentAfterMinimumDuration(id drawable,
                                                       SEL selector,
                                                       CFTimeInterval duration) {
    PTMetalDrawableCallback callback = PTPresentCallback;
    if (callback != nil) {
        callback(drawable);
    }

    PTMetalDrawablePresentTimeIMP original = PTOriginalDrawablePresentAfterMinimumDuration;
    if (original != NULL) {
        original(drawable, selector, duration);
    }
}

#pragma mark - Hook Installers

static void PTInstallDrawablePresentHook(Class drawableClass) {
    if (drawableClass == Nil) {
        return;
    }

    @synchronized(CAMetalLayer.class) {
        if (PTDrawableHookInstalled) {
            return;
        }

        if (!PTReplaceInstanceMethod(
                drawableClass,
                @selector(present),
                (IMP)PTMetalDrawablePresent,
                (IMP *)&PTOriginalDrawablePresent,
                'v',
                2,
                '\0',
                '\0')) {
            return;
        }

        PTReplaceInstanceMethod(
            drawableClass,
            @selector(presentAtTime:),
            (IMP)PTMetalDrawablePresentAtTime,
            (IMP *)&PTOriginalDrawablePresentAtTime,
            'v',
            3,
            'd',
            '\0'
        );

        PTReplaceInstanceMethod(
            drawableClass,
            @selector(presentAfterMinimumDuration:),
            (IMP)PTMetalDrawablePresentAfterMinimumDuration,
            (IMP *)&PTOriginalDrawablePresentAfterMinimumDuration,
            'v',
            3,
            'd',
            '\0'
        );

        PTDrawableHookInstalled = YES;
    }
}

BOOL PTInstallMetalCaptureHooks(Class commandBufferClass,
                                PTMetalCommitCallback commitCallback,
                                PTMetalDrawableCallback presentCallback) {
    if (commandBufferClass == Nil || commitCallback == nil || presentCallback == nil) {
        return NO;
    }

    @synchronized(CAMetalLayer.class) {
        if (PTInstalledCommandBufferClass != Nil) {
            return PTInstalledCommandBufferClass == commandBufferClass;
        }

        Method commitMethod = class_getInstanceMethod(commandBufferClass, @selector(commit));
        Method nextDrawableMethod =
            class_getInstanceMethod(CAMetalLayer.class, @selector(nextDrawable));
        if (!PTMethodMatches(commitMethod, 'v', 2, '\0', '\0') ||
            !PTMethodMatches(nextDrawableMethod, '@', 2, '\0', '\0')) {
            return NO;
        }

        PTCommitCallback = [commitCallback copy];
        PTPresentCallback = [presentCallback copy];

        PTReplaceInstanceMethod(
            CAMetalLayer.class,
            @selector(setFramebufferOnly:),
            (IMP)PTMetalSetFramebufferOnly,
            (IMP *)&PTOriginalSetFramebufferOnly,
            'v',
            3,
            'B',
            '\0'
        );

        PTReplaceInstanceMethod(
            CAMetalLayer.class,
            @selector(nextDrawable),
            (IMP)PTMetalNextDrawable,
            (IMP *)&PTOriginalNextDrawable,
            '@',
            2,
            '\0',
            '\0'
        );

        PTReplaceInstanceMethod(
            commandBufferClass,
            @selector(presentDrawable:),
            (IMP)PTMetalPresentDrawable,
            (IMP *)&PTOriginalPresentDrawable,
            'v',
            3,
            '@',
            '\0'
        );

        PTReplaceInstanceMethod(
            commandBufferClass,
            @selector(presentDrawable:atTime:),
            (IMP)PTMetalPresentDrawableAtTime,
            (IMP *)&PTOriginalPresentDrawableAtTime,
            'v',
            4,
            '@',
            'd'
        );

        PTReplaceInstanceMethod(
            commandBufferClass,
            @selector(presentDrawable:afterMinimumDuration:),
            (IMP)PTMetalPresentDrawableAfterMinimumDuration,
            (IMP *)&PTOriginalPresentDrawableAfterMinimumDuration,
            'v',
            4,
            '@',
            'd'
        );

        PTReplaceInstanceMethod(
            commandBufferClass,
            @selector(commit),
            (IMP)PTMetalCommit,
            (IMP *)&PTOriginalCommit,
            'v',
            2,
            '\0',
            '\0'
        );

        PTInstalledCommandBufferClass = commandBufferClass;
        return YES;
    }
}
