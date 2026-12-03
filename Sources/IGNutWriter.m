#import "IGNutWriter.h"
#import "IGUSB.h"
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <errno.h>
#include <unistd.h>

static int writeOutput(void *opaque, const uint8_t *bytes, int size) {
    int fd = (int)(intptr_t)opaque;
    int written = 0;
    while (written < size) {
        ssize_t result = write(fd, bytes + written, (size_t)(size - written));
        if (result < 0 && errno == EINTR) {
            continue;
        }
        if (result <= 0) {
            return AVERROR(result < 0 ? errno : EIO);
        }
        written += (int)result;
    }
    return written;
}

static BOOL muxOK(int result, NSString *step, NSError **error) {
    if (result < 0 && error) {
        char detail[AV_ERROR_MAX_STRING_SIZE];
        av_strerror(result, detail, sizeof(detail));
        *error = IGError([NSString stringWithFormat:@"NUT %@ failed (%s).", step, detail]);
    }
    return result >= 0;
}

@implementation IGNUTWriter {
    AVFormatContext *_context;
    AVPacket *_packet;
    AVRational _videoDuration;
    uint64_t _epoch;
    int64_t _lastPTS[2];
    BOOL _finished;
}

- (instancetype)initWithFD:(int)fd
              videoFormat:(IGVideoFormat)format
                audioRate:(unsigned)audioRate
                  epochNS:(uint64_t)epoch
                    error:(NSError **)error {
    self = [super init];
    if (!self) {
        return nil;
    }
    if (!muxOK(avformat_alloc_output_context2(&_context, NULL, "nut", NULL), @"format allocation", error)) {
        return nil;
    }
    _context->flags |= AVFMT_FLAG_CUSTOM_IO | AVFMT_FLAG_FLUSH_PACKETS;
    _context->max_interleave_delta = 250000;
    const int bufferSize = 65536;
    unsigned char *buffer = av_malloc(bufferSize);
    if (buffer) {
        _context->pb = avio_alloc_context(buffer, bufferSize, 1, (void *)(intptr_t)fd, NULL, writeOutput, NULL);
    }
    if (!_context->pb) {
        av_free(buffer);
    }
    _packet = av_packet_alloc();
    AVStream *video = avformat_new_stream(_context, NULL);
    AVStream *audio = avformat_new_stream(_context, NULL);
    if (!_context->pb || !_packet || !video || !audio) {
        if (error) *error = IGError(@"Could not allocate the NUT output streams.");
        return nil;
    }

    video->time_base = (AVRational){1, 1000000};
    video->avg_frame_rate = (AVRational){format.fpsNumerator, format.fpsDenominator};
    video->codecpar->codec_type = AVMEDIA_TYPE_VIDEO;
    video->codecpar->codec_id = AV_CODEC_ID_RAWVIDEO;
    video->codecpar->codec_tag = avcodec_pix_fmt_to_codec_tag(AV_PIX_FMT_YUYV422);
    video->codecpar->format = AV_PIX_FMT_YUYV422;
    video->codecpar->width = (int)format.width;
    video->codecpar->height = (int)format.height;
    video->codecpar->field_order = format.topFieldFirst ? AV_FIELD_TT : AV_FIELD_BB;
    _videoDuration = av_inv_q(video->avg_frame_rate);

    audio->time_base = (AVRational){1, (int)audioRate};
    audio->codecpar->codec_type = AVMEDIA_TYPE_AUDIO;
    audio->codecpar->codec_id = AV_CODEC_ID_PCM_S16LE;
    audio->codecpar->format = AV_SAMPLE_FMT_S16;
    audio->codecpar->sample_rate = (int)audioRate;
    audio->codecpar->bits_per_coded_sample = 16;
    audio->codecpar->block_align = 4;
    av_channel_layout_default(&audio->codecpar->ch_layout, 2);

    _epoch = epoch;
    _lastPTS[0] = AV_NOPTS_VALUE;
    _lastPTS[1] = AV_NOPTS_VALUE;
    int result = avformat_write_header(_context, NULL);
    return muxOK(result < 0 ? result : _context->pb->error, @"header", error) ? self : nil;
}

- (BOOL)writePacket:(const IGPacket *)packet video:(BOOL)video error:(NSError **)error {
    int index = video ? 0 : 1;
    AVRational timeBase = _context->streams[index]->time_base;
    AVRational nanoseconds = {1, 1000000000};
    if (packet->timestampNS < _epoch) {
        if (error) *error = IGError(@"A capture timestamp precedes the recording epoch.");
        return NO;
    }
    int64_t time = av_rescale_q((int64_t)(packet->timestampNS - _epoch), nanoseconds, timeBase);
    if (_lastPTS[index] != AV_NOPTS_VALUE && time <= _lastPTS[index]) {
        if (error) *error = IGError(video ? @"Non-increasing video timestamp." : @"Non-increasing audio timestamp.");
        return NO;
    }
    _lastPTS[index] = time;
    int result = av_new_packet(_packet, (int)packet->size);
    if (!muxOK(result, @"packet allocation", error)) {
        return NO;
    }
    memcpy(_packet->data, packet->bytes, packet->size);
    _packet->stream_index = index;
    _packet->pts = time;
    _packet->dts = time;
    _packet->flags = AV_PKT_FLAG_KEY;
    _packet->duration = video ? av_rescale_q(1, _videoDuration, timeBase) :
                                av_rescale_q(packet->samples, (AVRational){1, _context->streams[index]->codecpar->sample_rate}, timeBase);
    result = av_interleaved_write_frame(_context, _packet);
    return muxOK(result < 0 ? result : _context->pb->error, @"media write", error);
}

- (BOOL)finish:(NSError **)error {
    if (_finished) {
        return YES;
    }
    _finished = YES;
    int result = av_write_trailer(_context);
    return muxOK(result < 0 ? result : _context->pb->error, @"trailer", error);
}

- (void)dealloc {
    av_packet_free(&_packet);
    if (_context && _context->pb) {
        av_freep(&_context->pb->buffer);
        avio_context_free(&_context->pb);
    }
    avformat_free_context(_context);
}

@end
