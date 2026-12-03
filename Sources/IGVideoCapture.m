#import "IGDecoder.h"
#import "IGVideo.h"
#import <mach/mach_time.h>
#include <unistd.h>

enum {
    MicroframesPerUSBFrame = 8,
    USBFramesPerBuffer = 8,
    TransactionsPerBuffer = USBFramesPerBuffer * MicroframesPerUSBFrame,
    BuffersInFlight = 16,
    USBFrameLead = 16,
};

@implementation IGVideoCapture {
    IGStandard _standard;
    IGVideoInput _input;
    IGVideoFormat _format;
    IGFrameHandler _handler;
    dispatch_queue_t _queue;
    IGUSB *_usb;
    IGDecoder *_decoder;
    IOUSBHostPipe *_pipe;
    IGVideoEndpoint _endpoint;
    IGFields *_fields;
    BOOL _running;
    BOOL _bridgeConfigured;
    NSError *_streamError;
    uint64_t _nextUSBFrame;
}

- (instancetype)initWithStandard:(IGStandard)standard
                           input:(IGVideoInput)input
                          format:(IGVideoFormat)format
                    frameHandler:(IGFrameHandler)handler {
    self = [super init];
    if (self) {
        _standard = standard;
        _input = input;
        _format = format;
        _handler = [handler copy];
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,
                                                                            QOS_CLASS_USER_INITIATED, 0);
        _queue = dispatch_queue_create("iGrabber USB video", attr);
    }
    return self;
}

- (IGVideoStats)stats {
    __block IGVideoStats result = {0};
    dispatch_sync(_queue, ^{ if (self->_fields) result = self->_fields.stats; });
    return result;
}

- (NSString *)decoder {
    return _decoder.identity;
}

- (NSError *)streamError {
    __block NSError *result = nil;
    dispatch_sync(_queue, ^{ result = self->_streamError; });
    return result;
}

- (BOOL)submitBuffer:(NSMutableData *)buffer transactions:(NSMutableData *)transactions error:(NSError **)error {
    IOUSBHostIsochronousTransaction *list = transactions.mutableBytes;
    for (unsigned i = 0; i < TransactionsPerBuffer; ++i) {
        list[i] = (IOUSBHostIsochronousTransaction){
            .requestCount = _endpoint.bytesPerInterval,
            .offset = i * _endpoint.bytesPerInterval,
        };
    }
    __weak IGVideoCapture *weakSelf = self;
    uint64_t current = [_usb.interface frameNumberWithTime:NULL];
    BOOL schedulingGap = _nextUSBFrame && _nextUSBFrame <= current;
    if (!_nextUSBFrame || schedulingGap) {
        _nextUSBFrame = current + USBFrameLead;
    }
    uint64_t start = _nextUSBFrame;
    _nextUSBFrame += USBFramesPerBuffer;
    return [_pipe enqueueIORequestWithData:buffer transactionList:list transactionListCount:TransactionsPerBuffer
                          firstFrameNumber:start options:IOUSBHostIsochronousTransferOptionsNone error:error
                         completionHandler:^(IOReturn status, IOUSBHostIsochronousTransaction *completed) {
        // The block keeps both buffers alive through the asynchronous completion.
        [weakSelf processBuffer:buffer transactions:transactions completed:completed status:status schedulingGap:schedulingGap];
    }];
}

- (void)processBuffer:(NSMutableData *)buffer
         transactions:(NSMutableData *)transactions
            completed:(const IOUSBHostIsochronousTransaction *)list
               status:(IOReturn)status schedulingGap:(BOOL)schedulingGap {
    if (!_running) {
        return;
    }
    if (schedulingGap || (status != kIOReturnSuccess && status != kIOReturnUnderrun)) {
        [_fields losePacket];
    }
    if (status == kIOReturnNoDevice || status == kIOReturnNotResponding || status == kIOReturnAborted) {
        NSString *message = status == kIOReturnAborted ? @"iGrabber USB video was interrupted" :
                                                        @"iGrabber stopped responding over USB";
        _streamError = IGError([NSString stringWithFormat:@"%@ (0x%08x).", message, status]);
        _running = NO;
        return;
    }

    const uint8_t *bytes = buffer.bytes;
    for (unsigned i = 0; i < TransactionsPerBuffer; ++i) {
        IOUSBHostIsochronousTransaction tx = list[i];
        if ((tx.status != kIOReturnSuccess && tx.status != kIOReturnUnderrun) ||
            tx.completeCount > tx.requestCount) {
            [_fields losePacket];
            continue;
        }
        uint64_t timestamp = tx.timeStamp ? tx.timeStamp : mach_absolute_time();
        [_fields receivePacket:bytes + tx.offset size:tx.completeCount hostTimeNS:IGHostTimeNS(timestamp)];
    }

    NSError *error = nil;
    if (![self submitBuffer:buffer transactions:transactions error:&error]) {
        _streamError = IGError([NSString stringWithFormat:@"Could not resubmit isochronous video (%@, 0x%08x).",
                                error.localizedDescription, (unsigned)(uint32_t)error.code]);
        _running = NO;
    }
}

- (BOOL)start:(NSError **)error {
    if (_usb) {
        if (error) *error = IGError(@"Video capture is already open.");
        return NO;
    }
    _usb = [[IGUSB alloc] initWithQueue:_queue error:error];
    if (!_usb) {
        return NO;
    }
    _decoder = [[IGDecoder alloc] initWithUSB:_usb];
    if (![_usb findVideoEndpoint:&_endpoint error:error] ||
        ![_decoder configureForStandard:_standard input:_input error:error]) {
        [self stop];
        return NO;
    }
    _bridgeConfigured = YES;
    if (![_usb.interface selectAlternateSetting:_endpoint.alternate error:error] ||
        !(_pipe = [_usb.interface copyPipeWithAddress:_endpoint.address error:error])) {
        [self stop];
        return NO;
    }
    // Have the first USB reads in progress before the bridge starts sending field data.
    usleep((USBFrameLead + USBFramesPerBuffer) * 1000);
    NSError *runningError = self.streamError;
    if (runningError || ![_decoder setStreaming:YES error:error]) {
        if (runningError && error) *error = runningError;
        [self stop];
        return NO;
    }

    __block NSError *submissionError = nil;
    __block BOOL submitted = YES;
    dispatch_sync(_queue, ^{
        self->_fields = [[IGFields alloc] initWithFormat:self->_format frameHandler:self->_handler];
        self->_streamError = nil;
        self->_running = YES;
        self->_nextUSBFrame = 0;
        for (unsigned i = 0; i < BuffersInFlight; ++i) {
            NSMutableData *buffer = [NSMutableData dataWithLength:TransactionsPerBuffer * self->_endpoint.bytesPerInterval];
            NSMutableData *transactions = [NSMutableData dataWithLength:TransactionsPerBuffer * sizeof(IOUSBHostIsochronousTransaction)];
            if (![self submitBuffer:buffer transactions:transactions error:&submissionError]) {
                submitted = NO;
                self->_running = NO;
                break;
            }
        }
    });
    if (!submitted) {
        if (error) *error = IGError([NSString stringWithFormat:@"Could not queue isochronous video (%@, 0x%08x).",
                                    submissionError.localizedDescription, (unsigned)(uint32_t)submissionError.code]);
        [self stop];
        return NO;
    }
    return YES;
}

- (BOOL)readSignalStatus:(uint8_t *)status error:(NSError **)error {
    if (!_usb) {
        if (error) *error = IGError(@"Video capture is closed.");
        return NO;
    }
    return [_decoder readSignalStatus:status error:error];
}

- (void)stop {
    dispatch_sync(_queue, ^{ self->_running = NO; });
    [_pipe abortWithOption:IOUSBHostAbortOptionSynchronous error:NULL];
    _pipe = nil;
    if (_bridgeConfigured) {
        [_decoder setStreaming:NO error:NULL];
        [_usb.interface selectAlternateSetting:0 error:NULL];
        _bridgeConfigured = NO;
    }
    [_usb close];
    _usb = nil;
}

@end
