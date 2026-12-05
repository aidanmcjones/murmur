#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Runs `block` and returns the NSException it raised, or nil. Swift cannot catch
/// Objective-C exceptions, and AVAudioEngine raises them (e.g. installTap with a
/// format that no longer matches the hardware), which would otherwise abort the app.
NSException * _Nullable ObjCCatch(NS_NOESCAPE void (^block)(void));

NS_ASSUME_NONNULL_END
