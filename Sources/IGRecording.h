#import "IGVideo.h"
#include <signal.h>

typedef struct {
    IGStandard standard;
    IGVideoInput input;
    IGVideoFormat format;
    unsigned seconds;
} IGRecordingSettings;

int IGRecord(IGRecordingSettings settings, NSString *output, volatile sig_atomic_t *stopping);
void IGReportVideo(IGVideoStats stats);
