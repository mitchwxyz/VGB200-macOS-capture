#import "IGUSB.h"
#import "IGRecording.h"
#include <signal.h>
#include <unistd.h>

enum {
    DefaultDiagnosticSeconds = 5,
    MaximumCaptureSeconds = 86400,
};

static volatile sig_atomic_t stopping;

static void requestStop(int unused) {
    (void)unused;
    stopping = 1;
}

static int probe(void) {
    NSError *error = nil;
    IGUSB *usb = [[IGUSB alloc] initWithQueue:nil error:&error];
    uint8_t chip = 0;
    if (!usb || ![usb readRegister:0x0a value:&chip error:&error]) {
        fprintf(stderr, "%s\n", error.localizedDescription.UTF8String);
        return 1;
    }
    printf("Claimed iGrabber 1f4d:1abe video interface 0. Bridge chip ID 0x%02x.\n", chip);
    [usb printDescriptors];
    return 0;
}

static int diagnose(IGRecordingSettings settings) {
    IGVideoFormat format = settings.format;
    IGVideoCapture *capture = [[IGVideoCapture alloc] initWithStandard:settings.standard input:settings.input format:format
                                                         frameHandler:^(__unused const uint8_t *bytes,
                                                                        __unused size_t size,
                                                                        __unused uint64_t ns) {}];
    NSError *error = nil;
    if (![capture start:&error]) {
        fprintf(stderr, "%s\n", error.localizedDescription.UTF8String);
        return 1;
    }
    fprintf(stderr, "%s, %ux%u, %s\n", capture.decoder.UTF8String, format.width, format.height,
            settings.input == IGVideoInputSVideo ? "S-Video" : "composite");
    for (unsigned tick = 0; tick < settings.seconds * 10 && !stopping && !capture.streamError; ++tick) {
        usleep(100000);
        if (tick == 4 || tick % 50 == 49) {
            uint8_t status = 0;
            if ([capture readSignalStatus:&status error:&error]) {
                fprintf(stderr, "decoder status=0x%02x signal=%s\n", status,
                        (status & 0xc1) == 0x81 ? "locked" : "unlocked");
            } else {
                fprintf(stderr, "%s\n", error.localizedDescription.UTF8String);
            }
        }
    }
    [capture stop];
    IGVideoStats stats = capture.stats;
    IGReportVideo(stats);
    NSError *streamError = capture.streamError;
    if (streamError) {
        fprintf(stderr, "%s\n", streamError.localizedDescription.UTF8String);
    }
    return !stats.frames || streamError ? 1 : 0;
}

static void usage(FILE *output, const char *name) {
    fprintf(output, "Usage\n"
                    "  %s help\n"
                    "  %s probe\n"
                    "  %s diagnose [capture options]\n"
                    "  %s stream [capture options] | ffplay -f nut -i pipe:0\n"
                    "  %s record [capture options] OUTPUT.mkv\n",
            name, name, name, name, name);
}

static void printHelp(const char *name) {
    usage(stdout, name);
    fprintf(stdout,
            "\nCommands and outputs\n"
            "  help, --help, -h\n"
            "      Print this guide to stdout.\n"
            "  probe\n"
            "      Print the USB bridge ID, interfaces, endpoints, and supported audio\n"
            "      formats to stdout.\n"
            "  diagnose\n"
            "      Check analog video. Print decoder lock status and USB field counts\n"
            "      to stderr. The default check lasts %d seconds.\n"
            "  stream\n"
            "      Write a binary NUT stream to stdout with raw interlaced 4:2:2 video\n"
            "      and stereo PCM. Pipe it to ffplay or FFmpeg, or save it to a .nut file.\n"
            "  record OUTPUT.mkv\n"
            "      Save a lossless Matroska file at the given path with interlaced\n"
            "      4:2:2 FFV1 video and stereo PCM audio.\n"
            "\nCapture options for diagnose, stream, and record\n"
            "  --ntsc         720x480 at 29.97 interlaced frames/s, bottom field first\n"
            "                 (default video standard).\n"
            "  --pal          720x576 at 25 interlaced frames/s, top field first.\n"
            "  --svideo       Select S-Video. The default input is composite (yellow RCA).\n"
            "  --tff          Override the field order to top field first.\n"
            "  --bff          Override the field order to bottom field first.\n"
            "  --seconds N    Set the capture duration in whole seconds (1 to %d).\n"
            "                 Streams and recordings run until Ctrl-C by default.\n"
            "\nReading the diagnostics\n"
            "  signal=locked means the decoder sees analog video sync.\n"
            "  signal=unlocked means sync is missing. The picture can be blank or unstable.\n"
            "  The final summary on stderr includes frame counts, field gaps, and USB\n"
            "  errors. Streams and recordings also report audio discontinuities.\n",
            DefaultDiagnosticSeconds, MaximumCaptureSeconds);
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc == 2 && (!strcmp(argv[1], "help") || !strcmp(argv[1], "--help") || !strcmp(argv[1], "-h"))) {
            printHelp(argv[0]);
            return 0;
        }
        if (argc == 2 && !strcmp(argv[1], "probe")) {
            return probe();
        }
        BOOL diagnostic = argc >= 2 && !strcmp(argv[1], "diagnose");
        BOOL stream = argc >= 2 && !strcmp(argv[1], "stream");
        BOOL record = argc >= 2 && !strcmp(argv[1], "record");
        if (!diagnostic && !stream && !record) {
            usage(stderr, argv[0]);
            return 2;
        }
        IGRecordingSettings settings = {.standard = IGStandardNTSC, .seconds = diagnostic ? DefaultDiagnosticSeconds : 0};
        NSNumber *topFirst = nil;
        NSString *output = nil;
        for (int i = 2; i < argc; ++i) {
            if (!strcmp(argv[i], "--ntsc")) {
                settings.standard = IGStandardNTSC;
            } else if (!strcmp(argv[i], "--pal")) {
                settings.standard = IGStandardPAL;
            } else if (!strcmp(argv[i], "--svideo")) {
                settings.input = IGVideoInputSVideo;
            } else if (!strcmp(argv[i], "--tff")) {
                topFirst = @YES;
            } else if (!strcmp(argv[i], "--bff")) {
                topFirst = @NO;
            } else if (!strcmp(argv[i], "--seconds") && i + 1 < argc) {
                char *end = NULL;
                unsigned long duration = strtoul(argv[++i], &end, 10);
                if (!duration || duration > MaximumCaptureSeconds || *end) {
                    fprintf(stderr, "Expected a duration in seconds from 1 to %d.\n", MaximumCaptureSeconds);
                    return 2;
                }
                settings.seconds = (unsigned)duration;
            } else if (record && !output && argv[i][0] != '-') {
                output = [NSFileManager.defaultManager stringWithFileSystemRepresentation:argv[i] length:strlen(argv[i])];
            } else {
                usage(stderr, argv[0]);
                return 2;
            }
        }
        if (record && !output) {
            usage(stderr, argv[0]);
            return 2;
        }
        if (stream && isatty(STDOUT_FILENO)) {
            fprintf(stderr, "Redirect or pipe the binary NUT output.\n");
            return 2;
        }
        settings.format = IGFormatForStandard(settings.standard);
        if (topFirst) settings.format.topFieldFirst = topFirst.boolValue;
        signal(SIGINT, requestStop);
        signal(SIGTERM, requestStop);
        return diagnostic ? diagnose(settings) : IGRecord(settings, output, &stopping);
    }
}
