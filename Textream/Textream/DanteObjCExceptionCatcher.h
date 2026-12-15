//
//  DanteObjCExceptionCatcher.h
//  Textream
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Bridges Objective-C `@try/@catch` into Swift `throws` so Apple framework APIs
/// that signal runtime errors via `NSException` (such as `AVAudioNode.installTap`
/// raising `com.apple.coreaudio.avfaudio` / `"Input HW format is invalid"` during
/// Bluetooth HFP or CoreAudio HAL route transitions) convert into a catchable
/// Swift `Error` instead of crashing the app.
@interface DanteObjCExceptionCatcher : NSObject

+ (BOOL)execute:(NS_NOESCAPE void (^)(void))block
          error:(NSError * _Nullable * _Nullable)error;

@end

NS_ASSUME_NONNULL_END
