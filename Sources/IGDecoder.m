#import "IGDecoder.h"
#include <unistd.h>

typedef struct {
    uint8_t reg;
    uint8_t value;
} Register;

@implementation IGDecoder {
    IGUSB *_usb;
    uint8_t _address;
    NSString *_identity;
}

- (instancetype)initWithUSB:(IGUSB *)usb {
    self = [super init];
    if (self) {
        _usb = usb;
    }
    return self;
}

- (NSString *)identity {
    return _identity;
}

- (BOOL)waitForI2C:(NSError **)error {
    uint8_t state = 0;
    for (unsigned attempt = 0; attempt < 8; ++attempt) {
        if (![_usb readRegister:0x05 value:&state error:error]) {
            return NO;
        }
        if (state == 0) {
            return YES;
        }
        if (state == 0x10) {
            break;
        }
        usleep(5000);
    }
    if (error) *error = IGError([NSString stringWithFormat:@"Decoder I²C address 0x%02x returned status 0x%02x.",
                                _address >> 1, state]);
    return NO;
}

- (BOOL)readDecoder:(uint8_t)reg value:(uint8_t *)value error:(NSError **)error {
    return [_usb vendorRequest:3 read:NO index:_address bytes:&reg length:1 error:error] &&
           [self waitForI2C:error] &&
           [_usb vendorRequest:2 read:YES index:_address bytes:value length:1 error:error] &&
           [self waitForI2C:error];
}

- (BOOL)writeDecoder:(Register)reg error:(NSError **)error {
    uint8_t bytes[] = {reg.reg, reg.value};
    return [_usb vendorRequest:2 read:NO index:_address bytes:bytes length:sizeof(bytes) error:error] &&
           [self waitForI2C:error];
}

- (BOOL)identifyDecoder:(NSError **)error {
    // The SAA7113's two possible strapped I²C addresses, in bridge notation.
    const uint8_t addresses[] = {0x4a, 0x48};
    for (unsigned a = 0; a < sizeof(addresses); ++a) {
        _address = addresses[a];
        char version[7] = {0};
        for (uint8_t digit = 0; digit < sizeof(version) - 1; ++digit) {
            uint8_t value = 0;
            if (![self writeDecoder:(Register){0, digit} error:NULL] ||
                ![self readDecoder:0 value:&value error:NULL]) {
                break;
            }
            version[digit] = "0123456789abcdef"[value & 0x0f];
        }
        if (strcmp(version + 1, "f7113") == 0) {
            _identity = [NSString stringWithFormat:@"SAA7113 at I²C 0x%02x", _address >> 1];
            return YES;
        }
    }
    if (error) *error = IGError(@"The iGrabber bridge did not respond with an SAA7113 decoder ID.");
    return NO;
}

- (BOOL)configureForStandard:(IGStandard)standard input:(IGVideoInput)input error:(NSError **)error {
    uint8_t chip = 0;
    if (![_usb readRegister:0x0a value:&chip error:error]) {
        return NO;
    }
    if (chip != 0x22) {
        if (error) *error = IGError([NSString stringWithFormat:@"Expected an EM2860 bridge, got chip ID 0x%02x.", chip]);
        return NO;
    }
    if (![_usb writeRegister:0x06 value:0x40 error:error] ||
        ![_usb writeRegister:0x0f value:0xa7 error:error]) {
        return NO;
    }
    usleep(50000);
    if (![self identifyDecoder:error]) {
        return NO;
    }

    // SAA7113 ITU-R BT.656 output with the board's composite 0 or S-Video 3 input.
    BOOL pal = standard == IGStandardPAL;
    const Register decoder[] = {
        {0x01, 0x08}, {0x03, 0x30},
        {0x04, 0x00}, {0x05, 0x00}, {0x06, 0x89}, {0x07, 0x0d},
        {0x08, pal ? 0x28 : 0x68},
        {0x0a, 0x80}, {0x0b, 0x40}, {0x0c, 0x40}, {0x0d, 0x00},
        {0x0e, 0x07}, {0x0f, 0x28}, {0x10, 0x08}, {0x11, 0x0c},
        {0x12, 0x07}, {0x13, 0x00}, {0x15, pal ? 0x37 : 0x03},
        {0x16, pal ? 0x16 : 0x11}, {0x17, pal ? 0x99 : 0x9c},
        {0x5a, pal ? 0x03 : 0x06},
    };
    for (size_t i = 0; i < sizeof(decoder) / sizeof(decoder[0]); ++i) {
        if (![self writeDecoder:decoder[i] error:error]) {
            return NO;
        }
    }

    // Native active raster. Interlaced input, no VBI, scaler and compression disabled.
    const Register bridge[] = {
        {0x10, 0x10}, {0x11, 0x11}, {0x27, 0x34},
        {0x28, 1}, {0x29, (720 - 4) / 4}, {0x2a, 1}, {0x2b, (pal ? 576 - 4 : 480 - 4) / 4},
        {0x1b, 0}, {0x1c, 0}, {0x1d, 0}, {0x1e, 720 / 4}, {0x1f, (pal ? 576 : 480) / 4},
        {0x30, 0}, {0x31, 0}, {0x32, 0}, {0x33, 0}, {0x26, 0},
        {0x14, 0x20}, {0x15, 0x20}, {0x16, 0x20}, {0x17, 0x20},
        {0x18, 0}, {0x19, 0}, {0x1a, 0},
        {0x20, 0x10}, {0x21, 0}, {0x22, 0x10}, {0x23, 0}, {0x24, 0}, {0x25, 0},
    };
    for (size_t i = 0; i < sizeof(bridge) / sizeof(bridge[0]); ++i) {
        if (![_usb writeRegister:bridge[i].reg value:bridge[i].value error:error]) {
            return NO;
        }
    }
    BOOL sVideo = input == IGVideoInputSVideo;
    uint8_t audio = 0;
    return [_usb readRegister:0x0e value:&audio error:error] &&
           [_usb writeRegister:0x0e value:(audio & 0x3f) | 0x80 error:error] &&
           [self writeDecoder:(Register){0x02, sVideo ? 0xc9 : 0xc0} error:error] &&
           [self writeDecoder:(Register){0x09, sVideo ? 0x81 : 0x01} error:error];
}

- (BOOL)setStreaming:(BOOL)enabled error:(NSError **)error {
    uint8_t suspend = 0;
    if (![_usb readRegister:0x0c value:&suspend error:error] ||
        ![_usb writeRegister:0x0c value:(suspend & 0xef) | (enabled ? 0x10 : 0x00) error:error]) {
        return NO;
    }
    if (enabled && ![_usb writeRegister:0x48 value:0 error:error]) {
        return NO;
    }
    return [_usb writeRegister:0x12 value:enabled ? 0x67 : 0x27 error:error];
}

- (BOOL)readSignalStatus:(uint8_t *)status error:(NSError **)error {
    return [self readDecoder:0x1f value:status error:error];
}
@end
