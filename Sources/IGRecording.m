#import "IGRecording.h"
#import "IGAudio.h"
#import "IGFFmpeg.h"
#import "IGNutWriter.h"
#import "IGUSB.h"
#include <inttypes.h>
#include <mach/mach_time.h>
#include <unistd.h>

void IGReportVideo(IGVideoStats stats) {
    fprintf(stderr, "video frames=%" PRIu64 " fields_top=%" PRIu64 " fields_bottom=%" PRIu64
            " complete=%" PRIu64 " incomplete=%" PRIu64 " startup_incomplete=%" PRIu64
            " parity_errors=%" PRIu64 " field_gaps=%" PRIu64
            " packets=%" PRIu64 " bad_packets=%" PRIu64 " usb_errors=%" PRIu64 "\n",
            stats.frames, stats.fieldStarts[0], stats.fieldStarts[1], stats.completeFields, stats.incompleteFields,
            stats.startupIncompleteFields, stats.parityErrors, stats.timestampGaps, stats.packets, stats.malformedPackets, stats.usbErrors);
    fprintf(stderr, "video trailing_bytes=%" PRIu64 " max_trailing_bytes_per_field=%" PRIu64 "\n",
            stats.fieldTailBytes, stats.longestFieldTail);
    if (stats.incompleteFields) {
        fprintf(stderr, "video last_incomplete_bytes=%" PRIu64 " last_incomplete_host_ns=%" PRIu64 "\n",
                stats.lastIncompleteBytes, stats.lastIncompleteHostNS);
    }
    if (stats.frames > 1 && stats.lastFrameNS > stats.firstFrameNS) {
        double fps = (stats.frames - 1) * 1e9 / (stats.lastFrameNS - stats.firstFrameNS);
        fprintf(stderr, "video host_first_ns=%" PRIu64 " host_last_ns=%" PRIu64 " observed_fps=%.5f\n",
                stats.firstFrameNS, stats.lastFrameNS, fps);
    }
}

typedef struct {
    uint64_t video;
    uint64_t audio;
    uint64_t samples;
    uint64_t prerollSamples;
} MuxCounts;

typedef struct {
    uint64_t anchorNS;
    int64_t anchorSample;
    unsigned sampleRate;
    double correctionNS;
    double maxHostErrorNS;
} AudioClock;

static uint64_t mapAudioTime(AudioClock *clock, IGPacket packet) {
    int64_t position = packet.samplePosition - clock->anchorSample;
    uint64_t continuous = (int64_t)clock->anchorNS + (int64_t)((__int128)position * NSEC_PER_SEC / clock->sampleRate);
    double hostError = (int64_t)continuous - (int64_t)packet.timestampNS;
    // Smooth the HAL's host-time jitter while tracking slow sample clock drift.
    double weight = MIN(1.0, packet.samples / (2.0 * clock->sampleRate));
    clock->correctionNS += weight * (hostError - clock->correctionNS);
    clock->maxHostErrorNS = MAX(clock->maxHostErrorNS, fabs(hostError));
    return continuous;
}

static BOOL drain(IGPacketQueue *video, IGPacketQueue *audio, IGNUTWriter *writer,
                  uint64_t epoch, AudioClock *clock, MuxCounts *counts, NSError **error) {
    for (;;) {
        const IGPacket *frame = IGPacketQueuePeek(video);
        const IGPacket *sound = IGPacketQueuePeek(audio);
        if (!frame && !sound) return YES;
        BOOL takeVideo = frame && (!sound || frame->timestampNS <= sound->timestampNS);
        IGPacket packet = *(takeVideo ? frame : sound);
        if (takeVideo) {
            packet.timestampNS = counts->video == 0 ? epoch : (int64_t)packet.timestampNS + llround(clock->correctionNS);
        } else {
            packet.timestampNS = mapAudioTime(clock, packet);
        }
        if (!takeVideo && packet.timestampNS < epoch) {
            uint64_t delta = epoch - packet.timestampNS;
            uint64_t samplesBeforeVideo = (delta * clock->sampleRate + NSEC_PER_SEC - 1) / NSEC_PER_SEC;
            uint32_t skip = (uint32_t)MIN(samplesBeforeVideo, packet.samples);
            counts->prerollSamples += skip;
            if (skip == packet.samples) {
                IGPacketQueuePop(audio);
                continue;
            }
            size_t skipBytes = (packet.size / packet.samples) * skip;
            packet.samples -= skip;
            packet.bytes += skipBytes;
            packet.size -= skipBytes;
            packet.timestampNS += skip * NSEC_PER_SEC / clock->sampleRate;
        }
        if (![writer writePacket:&packet video:takeVideo error:error]) return NO;
        if (takeVideo) {
            ++counts->video;
        } else {
            ++counts->audio;
            counts->samples += packet.samples;
        }
        IGPacketQueuePop(takeVideo ? video : audio);
    }
}

int IGRecord(IGRecordingSettings settings, NSString *output, volatile sig_atomic_t *stopping) {
    NSError *error = nil;
    IGAudio *audio = [[IGAudio alloc] initWithError:&error];
    if (!audio) {
        fprintf(stderr, "%s\n", error.localizedDescription.UTF8String);
        return 1;
    }
    IGPacketQueue *video = calloc(1, sizeof(*video));
    if (!video || !IGPacketQueueInit(video, 16, settings.format.width * settings.format.height * 2)) {
        free(video);
        fprintf(stderr, "Could not allocate the video queue.\n");
        return 1;
    }
    __block uint64_t overflows = 0;
    IGVideoCapture *capture = [[IGVideoCapture alloc] initWithStandard:settings.standard input:settings.input
                                                               format:settings.format
                                                         frameHandler:^(const uint8_t *bytes, size_t size, uint64_t timestamp) {
        IGPacket *packet = IGPacketQueueReserve(video);
        if (!packet) {
            ++overflows;
            return;
        }
        memcpy(packet->bytes, bytes, size);
        packet->size = size;
        packet->timestampNS = timestamp;
        IGPacketQueuePublish(video);
    }];

    signal(SIGPIPE, SIG_IGN);
    int fd = STDOUT_FILENO;
    pid_t pid = -1;
    uint64_t epoch = 0;
    IGNUTWriter *writer = nil;
    MuxCounts counts = {0};
    AudioClock audioClock = {.sampleRate = audio.sampleRate};
    BOOL ok = [audio start:&error] && [capture start:&error];
    if (ok) {
        uint64_t deadline = IGHostTimeNS(mach_absolute_time()) + 3 * NSEC_PER_SEC;
        const IGPacket *firstFrame = NULL;
        while (!*stopping && IGHostTimeNS(mach_absolute_time()) < deadline && !capture.streamError) {
            firstFrame = IGPacketQueuePeek(video);
            if (firstFrame && IGPacketQueuePeek(audio.packets)) break;
            usleep(2000);
        }
        const IGPacket *firstAudio = IGPacketQueuePeek(audio.packets);
        error = capture.streamError;
        if (!error && firstFrame && firstAudio) {
            epoch = firstFrame->timestampNS;
            audioClock.anchorNS = firstAudio->timestampNS;
            audioClock.anchorSample = firstAudio->samplePosition;
        } else {
            error = error ?: IGError(firstFrame ?
                @"No timestamped iGrabber stereo audio arrived. Check microphone access." :
                @"No complete frame arrived from the iGrabber.");
            ok = NO;
        }
    }
    if (ok && output) {
        ok = IGLaunchFFmpeg(settings, output, &pid, &fd, &error);
    }
    if (ok) {
        writer = [[IGNUTWriter alloc] initWithFD:fd videoFormat:settings.format audioRate:audio.sampleRate
                                         epochNS:epoch error:&error];
        ok = writer != nil;
    }
    if (ok) {
        fprintf(stderr, "%s, %ux%u at %u/%u, %s, PCM stereo at %u Hz\n", capture.decoder.UTF8String,
                settings.format.width, settings.format.height, settings.format.fpsNumerator,
                settings.format.fpsDenominator, settings.format.topFieldFirst ? "top field first" : "bottom field first",
                audio.sampleRate);
    }

    uint64_t start = IGHostTimeNS(mach_absolute_time());
    uint64_t lastVideo = start;
    uint64_t lastAudio = start;
    uint64_t nextReport = start + NSEC_PER_SEC;
    uint64_t unlockedChecks = 0;
    BOOL writerOK = writer != nil;
    while (ok && !*stopping) {
        @autoreleasepool {
            error = capture.streamError;
            if (error) {
                ok = NO;
                break;
            }
            uint64_t now = IGHostTimeNS(mach_absolute_time());
            uint64_t priorVideo = counts.video;
            uint64_t priorAudio = counts.audio;
            writerOK = drain(video, audio.packets, writer, epoch, &audioClock, &counts, &error);
            if (!writerOK) {
                ok = NO;
                break;
            }
            if (counts.video != priorVideo) lastVideo = now;
            if (counts.audio != priorAudio) lastAudio = now;
            if (now - lastVideo > 3 * NSEC_PER_SEC || now - lastAudio > 3 * NSEC_PER_SEC) {
                error = capture.streamError ?: IGError(now - lastVideo > 3 * NSEC_PER_SEC ?
                    @"No complete video frame arrived for three seconds." :
                    @"No timestamped iGrabber stereo audio arrived for three seconds. Check microphone access.");
                ok = NO;
                break;
            }
            if (now >= nextReport) {
                uint8_t status = 0;
                NSError *signalError = nil;
                if ([capture readSignalStatus:&status error:&signalError]) {
                    BOOL locked = (status & 0xc1) == 0x81;
                    unlockedChecks += !locked;
                    fprintf(stderr, "capture_s=%.1f video_frames=%" PRIu64 " audio_samples=%" PRIu64 " signal=%s status=0x%02x\n",
                            (now - start) / 1e9, counts.video, counts.samples, locked ? "locked" : "unlocked", status);
                } else {
                    error = capture.streamError;
                    if (error) {
                        ok = NO;
                        break;
                    }
                    fprintf(stderr, "%s\n", signalError.localizedDescription.UTF8String);
                }
                nextReport = now + 30 * NSEC_PER_SEC;
            }
            if (settings.seconds && now - start >= (uint64_t)settings.seconds * NSEC_PER_SEC) break;
            if (counts.video == priorVideo && counts.audio == priorAudio) usleep(2000);
        }
    }

    [capture stop];
    [audio stop];
    if (ok && writerOK) {
        writerOK = drain(video, audio.packets, writer, epoch, &audioClock, &counts, &error);
        ok = writerOK;
    }
    NSError *trailerError = nil;
    if (writerOK && ![writer finish:&trailerError]) {
        if (error) fprintf(stderr, "%s\n", trailerError.localizedDescription.UTF8String);
        else error = trailerError;
        ok = NO;
    }
    NSError *ffmpegError = nil;
    BOOL ffmpegFinished = pid != -1 && IGFinishFFmpeg(pid, fd, &ffmpegError);
    if (pid != -1 && !ffmpegFinished) {
        if (error) fprintf(stderr, "%s\n", ffmpegError.localizedDescription.UTF8String);
        else error = ffmpegError;
        ok = NO;
    }
    if (!ok && error) {
        fprintf(stderr, "%s\n", error.localizedDescription.UTF8String);
    }
    if (!ok && output && ffmpegFinished && counts.video && counts.audio) {
        fprintf(stderr, "Saved a partial recording to %s.\n", output.fileSystemRepresentation);
    }

    IGVideoStats videoStats = capture.stats;
    IGReportVideo(videoStats);
    IGAudioStats audioStats = audio.stats;
    fprintf(stderr, "audio samples=%" PRIu64 " muxed_samples=%" PRIu64 " preroll_samples=%" PRIu64 " discontinuities=%" PRIu64
            " dropped_samples=%" PRIu64 " render_errors=%" PRIu64 " missing_timestamps=%" PRIu64
            "\nvideo muxed_frames=%" PRIu64 " queue_overflows=%" PRIu64 " unlocked_checks=%" PRIu64 "\n",
            audioStats.samples, counts.samples, counts.prerollSamples, audioStats.timestampDiscontinuities, audioStats.droppedSamples,
            audioStats.renderErrors, audioStats.missingTimestamps, counts.video, overflows, unlockedChecks);
    fprintf(stderr, "audio_clock host_error_max_ms=%.3f video_clock_adjustment_ms=%.3f\n",
            audioClock.maxHostErrorNS / 1e6, audioClock.correctionNS / 1e6);
    IGPacketQueueDestroy(video);
    free(video);
    return ok && counts.video && counts.audio ? 0 : 1;
}
