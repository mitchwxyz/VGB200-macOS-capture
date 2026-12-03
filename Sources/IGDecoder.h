#import "IGUSB.h"
#import "IGVideo.h"

@interface IGDecoder : NSObject
@property (nonatomic, readonly) NSString *identity;
- (instancetype)initWithUSB:(IGUSB *)usb;
- (BOOL)configureForStandard:(IGStandard)standard input:(IGVideoInput)input error:(NSError **)error;
- (BOOL)setStreaming:(BOOL)enabled error:(NSError **)error;
- (BOOL)readSignalStatus:(uint8_t *)status error:(NSError **)error;
@end
