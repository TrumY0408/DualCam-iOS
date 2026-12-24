#import "PhotoGuard.h"

NSString *DCCapturePhoto(AVCapturePhotoOutput *output, AVCapturePhotoSettings *settings,
                         id<AVCapturePhotoCaptureDelegate> delegate) {
    @try {
        [output capturePhotoWithSettings:settings delegate:delegate];
        return nil;
    } @catch (NSException *exception) {
        return [NSString stringWithFormat:@"%@: %@", exception.name, exception.reason ?: @""];
    }
}
