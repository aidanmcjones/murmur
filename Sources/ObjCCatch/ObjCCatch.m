#import "ObjCCatch.h"

NSException * _Nullable ObjCCatch(NS_NOESCAPE void (^block)(void)) {
    @try {
        block();
        return nil;
    } @catch (NSException *e) {
        return e;
    }
}
