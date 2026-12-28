// See MenuBarShim.h for origin and license. Objective-C, because a changed private API may throw.
#import "MenuBarShim.h"
#import <dlfcn.h>
#import <objc/message.h>

static Class Configuration(void) { return NSClassFromString(@"MBAssessmentModeConfiguration"); }
static Class Assertion(void) { return NSClassFromString(@"MBAssessmentModeAssertion"); }
static SEL InitSel(void) { return NSSelectorFromString(@"initWithAllowedSystemItems:allowedBundleIdentifiers:"); }
static SEL ActivateSel(void) { return NSSelectorFromString(@"activateWithConfiguration:completionHandler:"); }
static SEL InvalidateSel(void) { return NSSelectorFromString(@"invalidate"); }

BOOL MenuBarHidingAvailable(void) {
    if (!dlopen("/System/Library/PrivateFrameworks/MenuBarClientCore.framework/MenuBarClientCore", RTLD_NOW | RTLD_LOCAL)) return NO;
    return [Configuration() instancesRespondToSelector:InitSel()]
        && [Assertion() instancesRespondToSelector:ActivateSel()]
        && [Assertion() instancesRespondToSelector:InvalidateSel()];
}

void MenuBarHidingBegin(NSArray<NSNumber *> *systemItems, NSArray<NSString *> *apps, void (^completion)(id _Nullable)) {
    void (^finish)(id) = ^(id hold) { dispatch_async(dispatch_get_main_queue(), ^{ completion(hold); }); };
    if (!MenuBarHidingAvailable()) return finish(nil);
    @try {
        id configuration = ((id (*)(id, SEL, NSArray *, NSArray *))objc_msgSend)([Configuration() alloc], InitSel(), systemItems, apps);
        id hold = [[Assertion() alloc] init];
        if (!configuration || !hold) return finish(nil);
        ((void (*)(id, SEL, id, void (^)(NSError *)))objc_msgSend)(hold, ActivateSel(), configuration, ^(NSError *error) {
            finish(error ? nil : hold);
        });
    } @catch (NSException *exception) {
        finish(nil);
    }
}

void MenuBarHidingEnd(id hold) {
    @try {
        if ([hold respondsToSelector:InvalidateSel()]) ((void (*)(id, SEL))objc_msgSend)(hold, InvalidateSel());
    } @catch (NSException *exception) {
    }
}
