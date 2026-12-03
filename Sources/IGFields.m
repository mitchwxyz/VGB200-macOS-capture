#import "IGVideo.h"
#import <mach/mach_time.h>

IGVideoFormat IGFormatForStandard(IGStandard standard) {
    if (standard == IGStandardPAL) {
        return (IGVideoFormat){720, 576, 25, 1, YES};
    }
    return (IGVideoFormat){720, 480, 30000, 1001, NO};
}

uint64_t IGHostTimeNS(uint64_t hostTime) {
    static mach_timebase_info_data_t scale;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ mach_timebase_info(&scale); });
    return (uint64_t)((__uint128_t)hostTime * scale.numer / scale.denom);
}

@implementation IGFields {
    IGVideoFormat _format;
    IGFrameHandler _handler;
    NSMutableData *_frame;
    size_t _stride;
    size_t _fieldSize;
    size_t _received;
    size_t _tailBytes;
    int _parity;
    BOOL _badField;
    BOOL _firstFieldComplete;
    uint64_t _fieldStart;
    uint64_t _frameStart;
    IGVideoStats _stats;
}

- (instancetype)initWithFormat:(IGVideoFormat)format frameHandler:(IGFrameHandler)handler {
    self = [super init];
    if (self) {
        _format = format;
        _handler = [handler copy];
        _stride = format.width * 2;
        _fieldSize = _stride * format.height / 2;
        _frame = [NSMutableData dataWithLength:2 * _fieldSize];
        _parity = -1;
    }
    return self;
}

- (IGVideoStats)stats {
    return _stats;
}

- (void)losePacket {
    ++_stats.usbErrors;
    if (_parity >= 0 && _received < _fieldSize) {
        _badField = YES;
    }
}

- (void)finishFieldBefore:(int)nextParity at:(uint64_t)timestamp {
    if (_parity < 0) {
        return;
    }
    uint64_t nominalFieldNS = 500000000ULL * _format.fpsDenominator / _format.fpsNumerator;
    BOOL adjacent = timestamp > _fieldStart && timestamp - _fieldStart < 3 * nominalFieldNS / 2;
    if (!adjacent) {
        ++_stats.timestampGaps;
    }
    if (_parity == nextParity) {
        ++_stats.parityErrors;
    }
    BOOL complete = !_badField && _received == _fieldSize;
    _stats.longestFieldTail = MAX(_stats.longestFieldTail, _tailBytes);
    if (complete) {
        ++_stats.completeFields;
    } else {
        ++_stats.incompleteFields;
        _stats.startupIncompleteFields += _stats.frames == 0;
        _stats.lastIncompleteBytes = _received;
        _stats.lastIncompleteHostNS = _fieldStart;
    }

    int firstParity = _format.topFieldFirst ? 0 : 1;
    if (_parity == firstParity) {
        _firstFieldComplete = complete && adjacent && nextParity != _parity;
        _frameStart = _fieldStart;
        return;
    }
    if (complete && _firstFieldComplete) {
        if (_stats.frames == 0) {
            _stats.firstFrameNS = _frameStart;
        }
        _stats.lastFrameNS = _frameStart;
        ++_stats.frames;
        _handler(_frame.bytes, _frame.length, _frameStart);
    }
    _firstFieldComplete = NO;
}

- (void)receivePacket:(const uint8_t *)bytes size:(size_t)size hostTimeNS:(uint64_t)timestamp {
    if (size == 0) {
        return;
    }
    ++_stats.packets;
    if (size >= 4 && bytes[0] == 0x22 && bytes[1] == 0x5a) {
        int parity = bytes[2] & 1;
        [self finishFieldBefore:parity at:timestamp];
        ++_stats.fieldStarts[parity];
        _parity = parity;
        _fieldStart = timestamp;
        _received = 0;
        _tailBytes = 0;
        _badField = NO;
    } else if (size < 4 || memcmp(bytes, "\x88\x88\x88\x88", 4) != 0) {
        ++_stats.malformedPackets;
        _badField = YES;
        return;
    }
    if (_parity < 0 || _badField) {
        return;
    }
    bytes += 4;
    size -= 4;
    // The bridge can finish sending padding before it announces the next field.
    size_t activeSize = MIN(size, _fieldSize - _received);
    _tailBytes += size - activeSize;
    _stats.fieldTailBytes += size - activeSize;
    size = activeSize;
    uint8_t *frame = _frame.mutableBytes;
    while (size) {
        size_t line = _received / _stride;
        size_t column = _received % _stride;
        size_t chunk = MIN(size, _stride - column);
        memcpy(frame + (2 * line + _parity) * _stride + column, bytes, chunk);
        _received += chunk;
        bytes += chunk;
        size -= chunk;
    }
}

@end
