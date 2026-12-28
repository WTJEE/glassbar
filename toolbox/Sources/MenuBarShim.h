// Based on HBNativeVisibilityShim from Hidden Bar (https://github.com/consolelabs/hidden), MIT License.
// Copyright (c) 2019 Dwarves Foundation, Copyright (c) 2026 Console Labs. License text in LICENSE-HiddenBar.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

BOOL MenuBarHidingAvailable(void);

/// Keeps only the given system items and apps in the menu bar until the returned object is released with
/// MenuBarHidingEnd, or until this process exits. The completion runs on the main queue.
void MenuBarHidingBegin(NSArray<NSNumber *> *systemItems, NSArray<NSString *> *apps,
                        void (^completion)(id _Nullable hold));

void MenuBarHidingEnd(id hold);

NS_ASSUME_NONNULL_END
