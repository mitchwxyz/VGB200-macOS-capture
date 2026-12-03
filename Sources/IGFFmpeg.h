#import "IGRecording.h"
#include <sys/types.h>

BOOL IGLaunchFFmpeg(IGRecordingSettings settings, NSString *output, pid_t *pid, int *fd, NSError **error);
BOOL IGFinishFFmpeg(pid_t pid, int fd, NSError **error);
