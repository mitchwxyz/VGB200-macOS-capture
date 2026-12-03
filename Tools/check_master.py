#!/usr/bin/env python3
"""Check recorded cadence, PCM continuity and measured A/V sync markers."""

from __future__ import annotations

import argparse
from dataclasses import dataclass
from fractions import Fraction
import json
from pathlib import Path
import re
import subprocess
import sys


@dataclass
class Track:
    time_base: float
    first: float | None = None
    end: float = 0.0
    packets: int = 0
    samples: int = 0
    discontinuities: int = 0
    worst_error: float = 0.0

    def add(self, pts: int, duration: float, tolerance: float, samples: int = 0):
        timestamp = pts * self.time_base
        if self.first is None:
            self.first = timestamp
        else:
            deviation = abs(timestamp - self.end)
            self.worst_error = max(self.worst_error, deviation)
            self.discontinuities += deviation > tolerance
        self.end = timestamp + duration
        self.packets += 1
        self.samples += samples


def probe(path, *arguments):
    result = subprocess.check_output(["ffprobe", "-v", "error", *arguments, "-of", "json", path], text=True)
    return json.loads(result)


def check_packets(path, video, audio, fps, sample_rate):
    picture = Track(float(Fraction(video["time_base"])))
    sound = Track(float(Fraction(audio["time_base"])))
    command = ["ffprobe", "-v", "error", "-show_entries", "packet=stream_index,pts,size",
               "-of", "compact=p=0", path]
    with subprocess.Popen(command, stdout=subprocess.PIPE, text=True) as process:
        try:
            for line in process.stdout:
                packet = dict(part.split("=", 1) for part in line.strip().split("|") if "=" in part)
                if "stream_index" not in packet:
                    continue
                pts = int(packet["pts"])
                index = int(packet["stream_index"])
                if index == video["index"]:
                    picture.add(pts, 1 / float(fps), 2 * picture.time_base)
                elif index == audio["index"]:
                    size = int(packet["size"])
                    if size <= 0 or size % 4:
                        raise ValueError("A stereo PCM packet contains a partial sample frame.")
                    samples = size // 4
                    sound.add(pts, samples / sample_rate, 1.2 * sound.time_base, samples)
        except (KeyError, ValueError):
            process.kill()
            raise
        if process.wait() != 0:
            raise ValueError("FFprobe could not read the master’s packets.")
    if picture.first is None or sound.first is None:
        raise ValueError("At least one track contains no packets.")
    return picture, sound


def verify(path, standard, hour, log, start_marker, end_marker):
    height, fps, top_first = (576, Fraction(25), 1) if standard == "pal" else (480, Fraction(30000, 1001), 0)
    streams = probe(path, "-show_streams")["streams"]
    if len(streams) != 2 or {stream["codec_type"] for stream in streams} != {"video", "audio"}:
        raise ValueError("Expected one video and one audio track.")
    video = next(stream for stream in streams if stream["codec_type"] == "video")
    audio = next(stream for stream in streams if stream["codec_type"] == "audio")
    if (video["codec_name"], video["width"], video["height"], video["pix_fmt"]) != ("ffv1", 720, height, "yuv422p"):
        raise ValueError("Expected native-sized 4:2:2 FFV1 video.")
    if Fraction(video["r_frame_rate"]) != fps:
        raise ValueError(f"Expected {fps} fps, found {video['r_frame_rate']}.")
    if audio["codec_name"] != "pcm_s16le" or audio["channels"] != 2:
        raise ValueError("Expected two channels of signed 16-bit PCM.")
    sample_rate = int(audio["sample_rate"])
    picture, sound = check_packets(path, video, audio, fps, sample_rate)
    for interval in ("0%+#12", f"{max(0, picture.end - 1):.3f}%+#12"):
        frames = probe(path, "-select_streams", "v:0", "-read_intervals", interval,
                       "-show_entries", "frame=interlaced_frame,top_field_first").get("frames", [])
        if not frames or any(frame.get("interlaced_frame") != 1 or
                             frame.get("top_field_first") != top_first for frame in frames):
            raise ValueError(f"Decoded fields do not have the expected field order near {interval}.")
    print(f"Video {picture.packets} frames at {fps} fps, {picture.discontinuities} timestamp discontinuities, "
          f"worst adjacent timing error {picture.worst_error * 1000:.3f} ms")
    print(f"Audio {sound.samples} stereo sample frames at {sample_rate} Hz, {sound.discontinuities} timestamp "
          f"discontinuities, worst adjacent timing error {sound.worst_error * 1000:.3f} ms")
    if picture.discontinuities or sound.discontinuities:
        raise ValueError("The master contains one or more timestamp discontinuities.")
    common_start = max(picture.first, sound.first)
    common_end = min(picture.end, sound.end)
    print(f"Common recorded duration {common_end - common_start:.3f} seconds")

    if log:
        summary = log.read_text().rsplit("\nvideo frames=", 1)
        if len(summary) != 2:
            raise ValueError("Missing capture summary in the recorder log.")
        counters = {key: int(value) for key, value in re.findall(r"([a-z_]+)=(\d+)", summary[-1])}
        errors = ("parity_errors", "field_gaps", "bad_packets", "usb_errors", "discontinuities",
                  "dropped_samples", "render_errors", "missing_timestamps", "queue_overflows")
        if any(key not in counters or counters[key] for key in errors):
            raise ValueError("The recorder log is missing counters or reports a transport error.")
        if "incomplete" not in counters or counters["incomplete"] != counters.get("startup_incomplete", 0):
            raise ValueError("The recorder logged an incomplete field after capture started.")
        if counters.get("muxed_frames") != picture.packets or counters.get("muxed_samples") != sound.samples:
            raise ValueError("Recorder counts do not match the master’s packet and sample counts.")
        if hour and counters.get("unlocked_checks") != 0:
            raise ValueError("The decoder reported an unlocked signal during the run.")
        print("Recorder and master counts agree. No transport errors during the recording.")

    for label, marker in (("Start", start_marker), ("End", end_marker)):
        if marker is None:
            continue
        v, left, right = marker
        if not all(common_start <= time <= common_end for time in marker):
            raise ValueError(f"{label} sync marker is outside the time shared by video and audio.")
        offsets = left - v, right - v
        print(f"{label} audio minus video, left {offsets[0] * 1000:+.3f} ms, right {offsets[1] * 1000:+.3f} ms")
        if any(abs(offset) > 1 / float(fps) for offset in offsets):
            raise ValueError(f"{label} sync exceeds one native video frame.")
    if hour:
        if not (log and start_marker and end_marker):
            raise ValueError("The hour check requires the recorder log and measured sync markers at both ends.")
        if common_end - common_start < 3600:
            raise ValueError("The audio and video overlap for less than 60 minutes.")
        if start_marker[0] > common_start + 60 or end_marker[0] < common_end - 60:
            raise ValueError("The sync markers must be within the first and last minutes of the run.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("master", type=Path)
    parser.add_argument("--standard", choices=("ntsc", "pal"), required=True)
    parser.add_argument("--log", type=Path, help="stderr from the direct recorder")
    parser.add_argument("--hour", action="store_true", help="require 60 minutes, a transport log and sync measurements")
    parser.add_argument("--sync-start", nargs=3, type=float, metavar=("VIDEO", "LEFT", "RIGHT"), help="onset times in seconds")
    parser.add_argument("--sync-end", nargs=3, type=float, metavar=("VIDEO", "LEFT", "RIGHT"), help="onset times in seconds")
    args = parser.parse_args()
    try:
        verify(str(args.master.resolve()), args.standard, args.hour, args.log, args.sync_start, args.sync_end)
    except (KeyError, OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f"Check failed. {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
