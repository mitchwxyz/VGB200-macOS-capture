#import "IGFFmpeg.h"
#import "IGUSB.h"
#include <crt_externs.h>
#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>

BOOL IGLaunchFFmpeg(IGRecordingSettings settings, NSString *output, pid_t *pid, int *fd, NSError **error) {
    int ends[2];
    if (pipe(ends) < 0) {
        if (error) *error = IGError([NSString stringWithFormat:@"Could not create FFmpeg's input pipe (%s).", strerror(errno)]);
        return NO;
    }
    const char *executable = getenv("FFMPEG");
    if (!executable || !*executable) executable = "ffmpeg";
    NSString *path = output.isAbsolutePath ? output :
        [NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:output];
    const char *fieldFilter = settings.format.topFieldFirst ? "setfield=tff" : "setfield=bff";
    const char *order = settings.format.topFieldFirst ? "tt" : "bb";
    const char *primaries = settings.standard == IGStandardPAL ? "bt470bg" : "smpte170m";
    const char *args[] = {executable, "-nostdin", "-hide_banner", "-loglevel", "warning", "-n",
        "-f", "nut", "-probesize", "32768", "-analyzeduration", "500000", "-i", "pipe:0",
        "-map", "0:v:0", "-map", "0:a:0", "-fps_mode", "passthrough", "-enc_time_base", "demux",
        "-vf", fieldFilter, "-field_order", order, "-pix_fmt", "yuv422p",
        "-color_range", "tv", "-colorspace", "smpte170m", "-color_primaries", primaries, "-color_trc", "smpte170m",
        "-c:v", "ffv1", "-level", "3", "-coder", "1", "-context", "1", "-slices", "16", "-slicecrc", "1",
        "-c:a", "copy", "-f", "matroska", path.fileSystemRepresentation, NULL};

    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attr;
    posix_spawn_file_actions_init(&actions);
    posix_spawnattr_init(&attr);
    posix_spawn_file_actions_adddup2(&actions, ends[0], STDIN_FILENO);
    posix_spawn_file_actions_addclose(&actions, ends[0]);
    posix_spawn_file_actions_addclose(&actions, ends[1]);
    // FFmpeg can finish its media when the input pipe closes on Ctrl-C.
    posix_spawnattr_setpgroup(&attr, 0);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP);
    int result = posix_spawnp(pid, executable, &actions, &attr, (char *const *)args, *_NSGetEnviron());
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&actions);
    close(ends[0]);
    if (result != 0) {
        close(ends[1]);
        if (error) *error = IGError([NSString stringWithFormat:@"Could not start stock FFmpeg (%s).", strerror(result)]);
        return NO;
    }
    *fd = ends[1];
    return YES;
}

BOOL IGFinishFFmpeg(pid_t pid, int fd, NSError **error) {
    close(fd);
    int status = 0;
    pid_t result;
    do {
        result = waitpid(pid, &status, 0);
    } while (result < 0 && errno == EINTR);
    if (result != pid) {
        if (error) *error = IGError([NSString stringWithFormat:@"Could not wait for FFmpeg (%s).", strerror(errno)]);
        return NO;
    }
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        int reason = WIFSIGNALED(status) ? 128 + WTERMSIG(status) : WEXITSTATUS(status);
        if (error) *error = IGError([NSString stringWithFormat:@"FFmpeg ended with status %d.", reason]);
        return NO;
    }
    return YES;
}
