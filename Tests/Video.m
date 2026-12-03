#import "IGVideo.h"
#include <assert.h>

static NSData *pattern(IGVideoFormat format, unsigned frame) {
    size_t rowBytes = 2 * format.width;
    NSMutableData *result = [NSMutableData dataWithLength:rowBytes * format.height];
    uint8_t *data = result.mutableBytes;
    for (unsigned row = 0; row < format.height; ++row) {
        for (size_t x = 0; x < rowBytes; x += 4) {
            uint8_t *pixel = data + row * rowBytes + x;
            pixel[0] = 16 + (x + 5 * row + 33 * frame) % 219;
            pixel[1] = 16 + (7 * x + 11 * row + 23 * frame) % 224;
            pixel[2] = 16 + (3 * x + 9 * row + 41 * frame) % 219;
            pixel[3] = 16 + (5 * x + 13 * row + 29 * frame) % 224;
        }
    }
    return result;
}

static void sendField(IGFields *assembler, IGVideoFormat format, NSData *frame, unsigned parity,
                      uint64_t timestamp, BOOL dropPacket) {
    size_t rowBytes = 2 * format.width;
    size_t fieldSize = rowBytes * format.height / 2;
    // Use a packet payload size that leaves a different offset inside each active line.
    uint8_t packet[4 + 2371];
    NSMutableData *field = [NSMutableData dataWithLength:fieldSize + 4];
    uint8_t *dest = field.mutableBytes;
    const uint8_t *source = frame.bytes;
    for (unsigned y = 0; y < format.height / 2; ++y) {
        memcpy(dest + y * rowBytes, source + (2 * y + parity) * rowBytes, rowBytes);
    }
    const uint8_t start[] = {0x22, 0x5a, (uint8_t)parity, 0};
    memcpy(packet, start, sizeof(start));
    for (size_t offset = 0; offset < field.length;) {
        size_t length = MIN(sizeof(packet) - 4, field.length - offset);
        memcpy(packet + 4, dest + offset, length);
        if (dropPacket && offset == sizeof(packet) - 4) {
            [assembler losePacket];
        } else {
            [assembler receivePacket:packet size:length + 4 hostTimeNS:timestamp];
        }
        offset += length;
        timestamp += 125000;
        memset(packet, 0x88, 4);
    }
}

static void checkStandard(IGStandard standard) {
    IGVideoFormat format = IGFormatForStandard(standard);
    NSArray<NSData *> *frames = @[pattern(format, 0), pattern(format, 1), pattern(format, 2)];
    const uint64_t start = 1000000000;
    uint64_t fieldPeriod = 500000000ULL * format.fpsDenominator / format.fpsNumerator;
    __block unsigned emitted = 0;
    IGFields *assembler = [[IGFields alloc] initWithFormat:format frameHandler:^(const uint8_t *bytes, size_t size,
                                                                               uint64_t timestamp) {
        unsigned index = emitted++ == 0 ? 0 : 2;
        assert(emitted <= 2);
        assert(timestamp == start + index * 2 * fieldPeriod);
        NSData *expected = frames[index];
        assert(expected.length == size && memcmp(bytes, expected.bytes, size) == 0);
    }];

    unsigned first = format.topFieldFirst ? 0 : 1;
    for (unsigned i = 0; i < frames.count; ++i) {
        sendField(assembler, format, frames[i], first, start + 2 * i * fieldPeriod, i == 1);
        sendField(assembler, format, frames[i], first ^ 1, start + (2 * i + 1) * fieldPeriod, NO);
    }
    uint8_t boundary[] = {0x22, 0x5a, (uint8_t)first, 0};
    [assembler receivePacket:boundary size:sizeof(boundary) hostTimeNS:start + 6 * fieldPeriod];
    IGVideoStats stats = assembler.stats;
    assert(emitted == 2 && stats.frames == 2 && stats.completeFields == 5 && stats.incompleteFields == 1);
    assert(stats.usbErrors == 1 && stats.malformedPackets == 0 && stats.parityErrors == 0 && stats.timestampGaps == 0);
    assert(stats.fieldTailBytes == 20 && stats.longestFieldTail == 4);
}

int main(void) {
    @autoreleasepool {
        checkStandard(IGStandardNTSC);
        checkStandard(IGStandardPAL);
        puts("NTSC and PAL USB field assembly and YUYV byte checks passed.");
    }
    return 0;
}
