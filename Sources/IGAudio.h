#import <Foundation/Foundation.h>
#include "IGPacketQueue.h"

typedef struct {
    uint64_t samples;
    uint64_t timestampDiscontinuities;
    uint64_t droppedSamples;
    uint64_t renderErrors;
    uint64_t missingTimestamps;
} IGAudioStats;

@interface IGAudio : NSObject
@property (nonatomic, readonly) unsigned sampleRate;
@property (nonatomic, readonly) IGPacketQueue *packets;
// Read after calling stop.
@property (nonatomic, readonly) IGAudioStats stats;
- (instancetype)initWithError:(NSError **)error;
- (BOOL)start:(NSError **)error;
- (void)stop;
@end
