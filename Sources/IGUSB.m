#import "IGUSB.h"
#import <IOKit/IOKitLib.h>

NSError *IGError(NSString *description) {
    return [NSError errorWithDomain:@"iGrabber" code:1
                           userInfo:@{NSLocalizedDescriptionKey: description}];
}

static NSNumber *usbProperty(io_service_t service, CFStringRef key) {
    return CFBridgingRelease(IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0));
}

@implementation IGUSB {
    IOUSBHostInterface *_interface;
}

- (instancetype)initWithQueue:(dispatch_queue_t)queue error:(NSError **)error {
    self = [super init];
    if (!self) {
        return nil;
    }
    io_iterator_t matches = IO_OBJECT_NULL;
    kern_return_t status = IOServiceGetMatchingServices(kIOMainPortDefault,
                                                        IOServiceMatching("IOUSBHostInterface"), &matches);
    if (status != KERN_SUCCESS) {
        if (error) *error = IGError([NSString stringWithFormat:@"USB lookup failed (0x%08x)", status]);
        return nil;
    }
    io_service_t service = IO_OBJECT_NULL;
    io_service_t candidate = IO_OBJECT_NULL;
    while ((candidate = IOIteratorNext(matches))) {
        if ([usbProperty(candidate, CFSTR("idVendor")) isEqual:@0x1f4d] &&
            [usbProperty(candidate, CFSTR("idProduct")) isEqual:@0x1abe] &&
            [usbProperty(candidate, CFSTR("bInterfaceNumber")) isEqual:@0] &&
            [usbProperty(candidate, CFSTR("bInterfaceClass")) isEqual:@0xff]) {
            if (service) {
                IOObjectRelease(service);
                IOObjectRelease(candidate);
                IOObjectRelease(matches);
                if (error) *error = IGError(@"More than one iGrabber is attached. Connect a single iGrabber.");
                return nil;
            }
            service = candidate;
        } else {
            IOObjectRelease(candidate);
        }
    }
    IOObjectRelease(matches);
    if (!service) {
        if (error) *error = IGError(@"iGrabber 1f4d:1abe video interface 0 was not found.");
        return nil;
    }
    NSError *usbError = nil;
    _interface = [[IOUSBHostInterface alloc] initWithIOService:service
                                                      options:IOUSBHostObjectInitOptionsNone
                                                        queue:queue
                                                        error:&usbError
                                              interestHandler:nil];
    IOObjectRelease(service);
    if (!_interface) {
        if (error) *error = IGError([NSString stringWithFormat:@"Claiming video interface 0 failed (%@, 0x%08x).",
                                    usbError.localizedDescription, (unsigned)(uint32_t)usbError.code]);
        return nil;
    }
    return self;
}

- (void)close {
    [_interface destroy];
    _interface = nil;
}

- (void)dealloc {
    [self close];
}

- (void)visitDescriptors:(void (^)(const IOUSBInterfaceDescriptor *, const uint8_t *, size_t))visit {
    const IOUSBConfigurationDescriptor *config = _interface.configurationDescriptor;
    if (!config) {
        return;
    }
    const uint8_t *bytes = (const uint8_t *)config;
    size_t total = CFSwapInt16LittleToHost(config->wTotalLength);
    const IOUSBInterfaceDescriptor *interface = NULL;
    for (size_t offset = 0; offset + 2 <= total;) {
        size_t length = bytes[offset];
        if (length < 2 || length > total - offset) {
            break;
        }
        uint8_t type = bytes[offset + 1];
        if (type == kIOUSBDescriptorTypeInterface && length >= sizeof(*interface)) {
            interface = (const IOUSBInterfaceDescriptor *)(bytes + offset);
        }
        if (interface) visit(interface, bytes + offset, length);
        offset += length;
    }
}

static uint16_t bytesPerInterval(const IOUSBEndpointDescriptor *ep) {
    uint16_t raw = CFSwapInt16LittleToHost(ep->wMaxPacketSize);
    return (raw & 0x7ff) * (1 + ((raw >> 11) & 3));
}

- (void)printDescriptors {
    [self visitDescriptors:^(const IOUSBInterfaceDescriptor *interface, const uint8_t *descriptor, size_t length) {
        if (descriptor[1] == kIOUSBDescriptorTypeInterface && length >= sizeof(*interface)) {
            printf("interface=%u alt=%u class=0x%02x subclass=0x%02x endpoints=%u\n",
                   interface->bInterfaceNumber, interface->bAlternateSetting, interface->bInterfaceClass,
                   interface->bInterfaceSubClass, interface->bNumEndpoints);
        } else if (descriptor[1] == kIOUSBDescriptorTypeEndpoint && length >= 7) {
            const IOUSBEndpointDescriptor *ep = (const IOUSBEndpointDescriptor *)descriptor;
            printf("  endpoint=0x%02x type=%u wMaxPacketSize=0x%04x bytes/interval=%u bInterval=%u\n",
                   ep->bEndpointAddress, ep->bmAttributes & 3, CFSwapInt16LittleToHost(ep->wMaxPacketSize),
                   bytesPerInterval(ep), ep->bInterval);
        } else if (interface->bInterfaceClass == 1 && interface->bInterfaceSubClass == 2 &&
                   descriptor[1] == 0x24 && length >= 8 && descriptor[2] == 2 && descriptor[3] == 1) {
            printf("  USB Audio Type I channels=%u bits=%u subframe_bytes=%u", descriptor[4], descriptor[6], descriptor[5]);
            for (size_t i = 0; i < descriptor[7] && 8 + 3 * (i + 1) <= length; ++i) {
                const uint8_t *rate = descriptor + 8 + 3 * i;
                printf(" %uHz", rate[0] | (unsigned)rate[1] << 8 | (unsigned)rate[2] << 16);
            }
            printf("\n");
        }
    }];
}

- (BOOL)findVideoEndpoint:(IGVideoEndpoint *)endpoint error:(NSError **)error {
    __block IGVideoEndpoint best = {0};
    [self visitDescriptors:^(const IOUSBInterfaceDescriptor *interface, const uint8_t *descriptor, size_t length) {
        if (descriptor[1] != kIOUSBDescriptorTypeEndpoint || length < 7 || interface->bInterfaceNumber != 0) return;
        const IOUSBEndpointDescriptor *ep = (const IOUSBEndpointDescriptor *)descriptor;
        if (ep->bEndpointAddress != 0x82 ||
            (ep->bmAttributes & 3) != kIOUSBEndpointDescriptorTransferTypeIsochronous || ep->bInterval != 1) {
            return;
        }
        uint16_t capacity = bytesPerInterval(ep);
        if (capacity > best.bytesPerInterval) {
            best = (IGVideoEndpoint){interface->bAlternateSetting, ep->bEndpointAddress, capacity, ep->bInterval};
        }
    }];
    if (!best.bytesPerInterval) {
        if (error) *error = IGError(@"No high-speed isochronous video endpoint 0x82 on interface 0.");
        return NO;
    }
    *endpoint = best;
    return YES;
}

- (BOOL)vendorRequest:(uint8_t)request
                 read:(BOOL)read
                index:(uint16_t)index
                bytes:(void *)bytes
               length:(uint16_t)length
                error:(NSError **)error {
    IOUSBDeviceRequest setup = {
        .bmRequestType = read ? 0xc0 : 0x40,
        .bRequest = request,
        .wIndex = index,
        .wLength = length,
    };
    NSMutableData *data = read ? [NSMutableData dataWithLength:length] :
                                [NSMutableData dataWithBytes:bytes length:length];
    NSUInteger actual = 0;
    NSError *usbError = nil;
    BOOL ok = [_interface sendDeviceRequest:setup data:data bytesTransferred:&actual
                          completionTimeout:1 error:&usbError];
    if (!ok || actual != length) {
        if (error) {
            NSString *detail = ok ? [NSString stringWithFormat:@"%zu of %u bytes", actual, length] :
                [NSString stringWithFormat:@"%@ (0x%08x)", usbError.localizedDescription,
                 (unsigned)(uint32_t)usbError.code];
            *error = IGError([NSString stringWithFormat:@"USB %@ request 0x%02x index 0x%04x failed (%@).",
                               read ? @"read" : @"write", request, index, detail]);
        }
        return NO;
    }
    if (read) {
        memcpy(bytes, data.bytes, length);
    }
    return YES;
}

- (BOOL)readRegister:(uint8_t)reg value:(uint8_t *)value error:(NSError **)error {
    return [self vendorRequest:0 read:YES index:reg bytes:value length:1 error:error];
}

- (BOOL)writeRegister:(uint8_t)reg value:(uint8_t)value error:(NSError **)error {
    return [self vendorRequest:0 read:NO index:reg bytes:&value length:1 error:error];
}

@end
