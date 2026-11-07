#import "BatonObjCExceptions.h"

NSException *_Nullable BatonCatchObjCException(NS_NOESCAPE void (^block)(void)) {
    @try {
        block();
        return nil;
    } @catch (NSException *exception) {
        return exception;
    }
}
