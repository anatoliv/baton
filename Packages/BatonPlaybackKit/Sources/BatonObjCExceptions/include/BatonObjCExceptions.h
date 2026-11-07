#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Runs `block` and returns the Objective-C exception it raised, or nil if it returned normally.
///
/// Swift cannot catch an `NSException`, and must not let one pass through its frames. Use this
/// only around a single framework call that reports failure by raising, such as
/// `-[AVAudioPlayerNode play]`, and keep Swift code that does anything else out of the block.
FOUNDATION_EXPORT NSException *_Nullable BatonCatchObjCException(NS_NOESCAPE void (^block)(void))
    NS_SWIFT_NAME(batonCatchObjCException(_:));

NS_ASSUME_NONNULL_END
