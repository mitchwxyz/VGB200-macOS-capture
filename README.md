# VGB200 iGrabber capture on macOS

Capture analog video and stereo audio from a VGB200 iGrabber (`1f4d:1abe`) on an Apple silicon Mac. The helper reads video over USB and audio through the macOS USB audio driver; FFmpeg saves both tracks in a lossless Matroska file.

- https://augustint.com/download/manuals/VGB200_EN.pdf
- https://augustint.com/download/Software/VGB200/

## Getting started

You need an Apple silicon Mac, the macOS developer tools and SDK, and FFmpeg package (including `ffmpeg`, `ffplay`, and the FFmpeg libraries). Connect the iGrabber and an analog video and audio source. Run the following commands from the project directory in Terminal.

Build the helper:

```sh
make
```

Run `help` to see the available commands and capture options:

```sh
./build/igrabber help
```

If FFmpeg is installed outside the Homebrew prefix, set `FFMPEG_PREFIX` when building, for example `make FFMPEG_PREFIX=/path/to/ffmpeg`. The helper runs `ffmpeg` from `PATH` by default; set the `FFMPEG` environment variable to use a different executable.

## Record a capture

For example, record 30 seconds of NTSC composite video and audio to `capture.mkv`:

```sh
./build/igrabber record --ntsc --seconds 30 capture.mkv
```

Leave off `--seconds 30` to record until Ctrl-C. For a PAL source, replace `--ntsc` with `--pal`; for S-Video, add `--svideo`. Composite and NTSC are the defaults.

NTSC is 720×480 at 30000/1001 fps; PAL is 720×576 at 25 fps. The assembler weaves both spatial fields into each frame and defaults to bottom field first for NTSC-M and top field first for PAL. Use `--tff` or `--bff` to override the convention after checking a source with known field motion.

Run the helper from a Mac terminal that can access the USB device and the iGrabber audio input. The audio device appears as `iGrabber Device`. The helper reads stereo signed 16-bit PCM at its current hardware sample rate. The USB descriptors advertise 48, 44.1, 32, 16 and 8 kHz.

`record` sends timestamped packed YUYV and PCM to stock FFmpeg over a NUT pipe. It uses the first complete video field pair as the start of the recording and discards audio from before that timestamp. Audio timing follows Core Audio’s native sample counter. The helper maps USB video times onto that clock using the smoothed difference between audio sample time and its host timestamps. FFmpeg repacks the samples into planar `yuv422p` for FFV1 and copies the PCM into the same Matroska file. The helper reports incomplete fields, USB errors, queue overruns and audio discontinuities on stderr. `stream` writes the NUT transport to stdout for use with a separate FFmpeg command.

If the iGrabber stops responding during a recording, the helper closes the partial recording and reports the USB error. Reconnect the device before starting another capture.

## Watch live with ffplay

Run the commands from the project directory after building with `make`. Make sure `ffplay` and `ffmpeg` are on your `PATH`. Run `./build/igrabber help` for the full list of capture options.

The examples use NTSC composite. Replace `--ntsc` with `--pal` for a PAL source. Add `--svideo` for the S-Video input.

### Play directly from the capture pipe

```sh
./build/igrabber stream --ntsc | ffplay -f nut -i pipe:0
```

`stream` sends raw interlaced 4:2:2 video and stereo PCM audio together in a NUT container over standard output. `ffplay` opens a video window and plays the audio. Capture status and counters appear in the terminal. Press Ctrl-C in the terminal to stop the pipeline.

To reduce buffering, add `-fflags nobuffer -flags low_delay` before `-i pipe:0`.

For deinterlaced playback, add `-vf 'bwdif=mode=send_field:parity=bff'` to `ffplay`. Use `parity=tff` for PAL or another top-field-first source.

### Play on the network

In the first terminal, pipe the capture into FFmpeg’s HTTP listener.

```sh
./build/igrabber stream --ntsc |
  ffmpeg -f nut -i pipe:0 -c copy -f nut -listen 1 \
    http://127.0.0.1:8081/live.nut
```

In a second terminal, open the stream with `ffplay`.

```sh
ffplay http://127.0.0.1:8081/live.nut
```

`-c copy` forwards the video and audio without re-encoding. The listener accepts one playback connection per run. Restart the capture pipeline in the first terminal to connect again.

## Validate an analog capture

To check whether the decoder detects a video signal, run `./build/igrabber diagnose --ntsc` (or use `--pal`). It runs for five seconds by default; `signal=unlocked` means video sync is missing and the picture may be blank or unstable. To inspect the USB device, run `./build/igrabber probe`.

`make test` checks field assembly, YUYV sample values, and handling of a missing USB packet in both formats. `check_master.py` checks FFmpeg’s output codecs, native raster, cadence, decoded field flags, and audio packet continuity. Pass the recorder log to compare the USB transport counts against the master.

For example, check the earlier NTSC recording (requires Python 3 and `ffprobe` on `PATH`):

```sh
python3 Tools/check_master.py capture.mkv --standard ntsc
```

For an optional hour-long sync check, play a known interlaced source with motion on every field, distinct left and right audio, and simultaneous visual and audible markers near the start and end. Record at least 3,602 seconds. Supply the measured onset times in seconds for video, left audio, and right audio at both ends. The checker requires 60 minutes of shared video and audio and sync within one frame on both channels.

```sh
./build/igrabber record --ntsc --seconds 3602 hour.mkv 2>hour.log
python3 Tools/check_master.py hour.mkv --standard ntsc --log hour.log --hour \
  --sync-start "$START_VIDEO" "$START_LEFT" "$START_RIGHT" \
  --sync-end "$END_VIDEO" "$END_LEFT" "$END_RIGHT"
```

## Verification on the target Mac

- Claimed the video interface and read bridge ID `0x22` and the SAA7113 at I²C address `0x25`. The video endpoint is `0x82` and the native stereo PCM interface uses `0x83`. Apple’s USB audio driver remained attached while the vendor video interface streamed. Stock FFmpeg also opened the audio input during the video test.
- Recorded ten-second NTSC and PAL smoke tests with FFV1 `yuv422p` and 48 kHz stereo PCM. FFprobe reported the native sizes and rates, and decoded bottom-first NTSC and top-first PAL. The helper logged no incomplete fields, USB errors, or audio discontinuities during these runs. The SAA7113 reported an unlocked input, so these captures establish transport behavior only.
- Short S-Video tests also returned complete fields with the decoder unlocked. The NTSC S-Video test reported one repeated field ID. A locked source is needed to test field motion and continuity on that input.

## Hardware references

The Linux board entry identifies the EM2860, SAA7113 and the composite and S-Video routes. The Linux bridge and decoder sources describe the USB vendor requests, field headers, active raster and video timings. [Linux board definitions](https://github.com/torvalds/linux/blob/master/drivers/media/usb/em28xx/em28xx-cards.c) · [Linux video driver](https://github.com/torvalds/linux/blob/master/drivers/media/usb/em28xx/em28xx-video.c) · [Linux SAA711x driver](https://github.com/torvalds/linux/blob/master/drivers/media/i2c/saa7115.c) · [V4L2 field order](https://www.kernel.org/doc/html/latest/userspace-api/media/v4l/field-order.html)
