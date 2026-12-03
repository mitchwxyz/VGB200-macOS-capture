#import <Foundation/Foundation.h>
#import "IGPacketQueue.h"
#import "IGVideo.h"

@interface IGNUTWriter : NSObject
- (instancetype)initWithFD:(int)fd
              videoFormat:(IGVideoFormat)format
                audioRate:(unsigned)audioRate
                  epochNS:(uint64_t)epoch
                    error:(NSError **)error;
- (BOOL)writePacket:(const IGPacket *)packet video:(BOOL)video error:(NSError **)error;
- (BOOL)finish:(NSError **)error;
@end
