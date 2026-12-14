#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Executes an Objective-C block and converts any thrown NSException into an NSError.
/// Needed around AVAudioEngine / AVAudioNode.installTap, which raise NSException on
/// Bluetooth format transitions and cannot be caught by Swift do/catch.
BOOL AimeCatchObjCException(void (NS_NOESCAPE ^block)(void), NSError * _Nullable * _Nullable error);

NS_ASSUME_NONNULL_END
