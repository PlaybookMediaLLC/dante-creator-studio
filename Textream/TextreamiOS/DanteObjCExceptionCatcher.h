//
//  DanteObjCExceptionCatcher.h
//  TextreamiOS
//

#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Installs an `AVAudioNode` tap directly inside Objective-C `@try/@catch` with
/// zero Swift stack frames between `@try` and `AVFAudio`, so Objective-C
/// `NSException`s (such as `com.apple.coreaudio.avfaudio` /
/// `"Input HW format is invalid"` during Bluetooth HFP or audio route
/// transitions) convert cleanly into a catchable Swift `Error` with zero ARC
/// leaks and full Swift ABI compliance.
@interface DanteObjCExceptionCatcher : NSObject

+ (BOOL)installTapOnNode:(AVAudioNode *)node
                     bus:(NSInteger)bus
              bufferSize:(AVAudioFrameCount)bufferSize
                  format:(nullable AVAudioFormat *)format
                   block:(AVAudioNodeTapBlock)block
                   error:(NSError * _Nullable * _Nullable)error;

@end

NS_ASSUME_NONNULL_END
