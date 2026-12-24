#import <AVFoundation/AVFoundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Bấm chụp. iOS báo cách chụp không hợp lệ bằng ngoại lệ Objective-C, thứ mà Swift không bắt được nên app sẽ văng.
/// Ở đây bắt lại: trả về lý do (khi đó `delegate` không được gọi lần nào), nil nếu iOS đã nhận lệnh chụp.
FOUNDATION_EXPORT NSString *_Nullable DCCapturePhoto(AVCapturePhotoOutput *output, AVCapturePhotoSettings *settings,
                                                     id<AVCapturePhotoCaptureDelegate> delegate);

NS_ASSUME_NONNULL_END
