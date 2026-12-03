#import <Foundation/Foundation.h>
#import <IOUSBHost/IOUSBHost.h>

typedef struct {
    uint8_t alternate;
    uint8_t address;
    uint16_t bytesPerInterval;
    uint8_t interval;
} IGVideoEndpoint;

@interface IGUSB : NSObject
@property (nonatomic, readonly) IOUSBHostInterface *interface;

- (instancetype)initWithQueue:(dispatch_queue_t)queue error:(NSError **)error;
- (void)close;
- (void)printDescriptors;
- (BOOL)findVideoEndpoint:(IGVideoEndpoint *)endpoint error:(NSError **)error;
- (BOOL)vendorRequest:(uint8_t)request
                 read:(BOOL)read
                index:(uint16_t)index
                bytes:(void *)bytes
               length:(uint16_t)length
                error:(NSError **)error;
- (BOOL)readRegister:(uint8_t)reg value:(uint8_t *)value error:(NSError **)error;
- (BOOL)writeRegister:(uint8_t)reg value:(uint8_t)value error:(NSError **)error;
@end

NSError *IGError(NSString *description);
