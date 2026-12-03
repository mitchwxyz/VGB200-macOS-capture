#import <Foundation/Foundation.h>

typedef NS_ENUM(unsigned, IGStandard) {
    IGStandardNTSC,
    IGStandardPAL,
};

typedef NS_ENUM(unsigned, IGVideoInput) {
    IGVideoInputComposite,
    IGVideoInputSVideo,
};

typedef struct {
    unsigned width;
    unsigned height;
    unsigned fpsNumerator;
    unsigned fpsDenominator;
    BOOL topFieldFirst;
} IGVideoFormat;

typedef struct {
    uint64_t packets;
    uint64_t usbErrors;
    uint64_t malformedPackets;
    uint64_t fieldTailBytes;
    uint64_t longestFieldTail;
    uint64_t fieldStarts[2];
    uint64_t completeFields;
    uint64_t incompleteFields;
    uint64_t startupIncompleteFields;
    uint64_t lastIncompleteBytes;
    uint64_t lastIncompleteHostNS;
    uint64_t parityErrors;
    uint64_t timestampGaps;
    uint64_t frames;
    uint64_t firstFrameNS;
    uint64_t lastFrameNS;
} IGVideoStats;

IGVideoFormat IGFormatForStandard(IGStandard standard);
uint64_t IGHostTimeNS(uint64_t hostTime);

// The frame is packed YUYV. Its storage belongs to the capture object until the block returns.
typedef void (^IGFrameHandler)(const uint8_t *yuyv, size_t size, uint64_t presentationNS);

@interface IGFields : NSObject
@property (nonatomic, readonly) IGVideoStats stats;
- (instancetype)initWithFormat:(IGVideoFormat)format frameHandler:(IGFrameHandler)handler;
- (void)receivePacket:(const uint8_t *)bytes size:(size_t)size hostTimeNS:(uint64_t)timestamp;
- (void)losePacket;
@end

@interface IGVideoCapture : NSObject
@property (nonatomic, readonly) IGVideoStats stats;
@property (nonatomic, readonly) NSString *decoder;
@property (nonatomic, readonly) NSError *streamError;

- (instancetype)initWithStandard:(IGStandard)standard
                           input:(IGVideoInput)input
                         format:(IGVideoFormat)format
                    frameHandler:(IGFrameHandler)handler;
- (BOOL)start:(NSError **)error;
- (BOOL)readSignalStatus:(uint8_t *)status error:(NSError **)error;
// Call from outside the frame handler.
- (void)stop;
@end
