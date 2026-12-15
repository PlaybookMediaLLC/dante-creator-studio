//
//  DanteObjCExceptionCatcher.m
//  TextreamiOS
//

#import "DanteObjCExceptionCatcher.h"

@implementation DanteObjCExceptionCatcher

+ (BOOL)execute:(NS_NOESCAPE void (^)(void))block
          error:(NSError * _Nullable * _Nullable)error {
    @try {
        block();
        return YES;
    } @catch (NSException *exception) {
        if (error != NULL) {
            NSMutableDictionary<NSErrorUserInfoKey, id> *userInfo = [NSMutableDictionary dictionary];
            NSString *reason = exception.reason;
            NSString *name = exception.name;
            if (reason != nil && reason.length > 0) {
                userInfo[NSLocalizedDescriptionKey] = reason;
            } else if (name != nil && name.length > 0) {
                userInfo[NSLocalizedDescriptionKey] = name;
            } else {
                userInfo[NSLocalizedDescriptionKey] = @"Objective-C exception";
            }
            if (name != nil) {
                userInfo[@"NSExceptionName"] = name;
            }
            if (exception.userInfo != nil) {
                userInfo[@"NSExceptionUserInfo"] = exception.userInfo;
            }
            *error = [NSError errorWithDomain:@"com.dante.objc-exception"
                                         code:1
                                     userInfo:userInfo];
        }
        return NO;
    }
}

@end
