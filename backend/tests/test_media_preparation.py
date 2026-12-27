from __future__ import annotations

import json
import re
import shutil
import struct
from fractions import Fraction

import pytest

from app.media import YOUTUBE_STREAM_PROFILE, prepare_mp4, run_command


async def test_media_inspection_disables_network_and_forces_mp4_demuxer(tmp_path, monkeypatch):
    calls = []

    async def command(*args, **_kwargs):
        calls.append(args)
        return json.dumps(
            {
                "format": {"duration": "1.5"},
                "streams": [
                    {"codec_type": "video", "codec_name": "h264", "codec_tag_string": "avc1"},
                    {"codec_type": "audio", "codec_name": "aac", "codec_tag_string": "mp4a"},
                ],
            }
        ).encode()

    monkeypatch.setattr("app.media.run_command", command)
    result = await prepare_mp4(tmp_path / "source.mp4", tmp_path / "video.mp4")
    assert result["duration_seconds"] == 1.5
    assert len(calls) == 2
    for args in calls:
        assert args[args.index("-protocol_whitelist") + 1] == "file"
        assert args[args.index("-f") + 1] == "mov"
    assert "+faststart" in calls[1]
    assert calls[1][calls[1].index("-c") + 1] == "copy"
    assert "-vf" not in calls[1]
    assert "-force_key_frames" not in calls[1] and "-x264-params" not in calls[1]


@pytest.mark.parametrize("codec,tag", [("hevc", "hvc1"), ("h264", "encv")])
@pytest.mark.parametrize("profile", [None, YOUTUBE_STREAM_PROFILE])
async def test_unsupported_or_encrypted_media_cannot_be_prepared(tmp_path, monkeypatch, codec, tag, profile):
    calls = []

    async def command(*args, **_kwargs):
        calls.append(args)
        return json.dumps(
            {"streams": [{"codec_type": "video", "codec_name": codec, "codec_tag_string": tag}]}
        ).encode()

    monkeypatch.setattr("app.media.run_command", command)
    with pytest.raises(ValueError):
        await prepare_mp4(tmp_path / "source.mp4", tmp_path / "video.mp4", profile=profile)
    assert len(calls) == 1


async def test_stream_profile_keeps_file_only_protocols_and_bounds_encoder(tmp_path, monkeypatch):
    calls = []

    async def command(*args, **_kwargs):
        calls.append(args)
        return json.dumps({"streams": [{"codec_type": "video", "codec_name": "h264"}]}).encode()

    monkeypatch.setattr("app.media.run_command", command)
    await prepare_mp4(tmp_path / "source.mp4", tmp_path / "video.mp4", profile=YOUTUBE_STREAM_PROFILE)
    for args in calls:
        assert args[args.index("-protocol_whitelist") + 1] == "file"
        assert args[args.index("-f") + 1] == "mov"
    encoding = calls[1]
    for option, value in (("-c:v", "libx264"), ("-pix_fmt", "yuv420p"), ("-b:v", "1200k"),
                          ("-maxrate", "1200k"), ("-bufsize", "2400k"), ("-threads", "2"),
                          ("-c:a", "aac"), ("-b:a", "96k")):
        assert encoding[encoding.index(option) + 1] == value
    assert "+faststart" in encoding


@pytest.mark.skipif(not (shutil.which("ffmpeg") and shutil.which("ffprobe")), reason="ffmpeg required")
@pytest.mark.parametrize("width,height,fps", [(960, 1080, 60), (640, 480, 24)])
async def test_real_stream_profile_caps_dimensions_and_fps_without_changing_default(
    tmp_path, width, height, fps
):
    source, profiled, imported = (tmp_path / name for name in ("source.mp4", "profiled.mp4", "imported.mp4"))
    await run_command(
        "ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i",
        f"testsrc2=size={width}x{height}:rate={fps}", "-f", "lavfi", "-i",
        "sine=frequency=440:sample_rate=44100", "-t", "1.2", "-c:v", "libx264",
        "-preset", "ultrafast", "-threads", "2", "-pix_fmt", "yuv420p", "-c:a", "aac", str(source),
    )
    await prepare_mp4(source, profiled, profile=YOUTUBE_STREAM_PROFILE)
    await prepare_mp4(source, imported)

    async def inspect(path):
        raw = await run_command("ffprobe", "-v", "error", "-protocol_whitelist", "file", "-f", "mov",
                                "-show_streams", "-of", "json", str(path))
        streams = json.loads(raw)["streams"]
        return next(stream for stream in streams if stream["codec_type"] == "video"), streams

    encoded, streams = await inspect(profiled)
    original, _ = await inspect(imported)
    assert encoded["codec_name"] == "h264" and encoded["pix_fmt"] == "yuv420p"
    assert encoded["height"] <= min(height, 720)
    assert Fraction(encoded["avg_frame_rate"]) <= min(fps, 30)
    assert next(stream for stream in streams if stream["codec_type"] == "audio")["codec_name"] == "aac"
    assert (original["width"], original["height"], Fraction(original["avg_frame_rate"])) == (
        width, height, fps
    )


@pytest.mark.skipif(not (shutil.which("ffmpeg") and shutil.which("ffprobe")), reason="ffmpeg required")
@pytest.mark.parametrize("fps", [24, 30])
async def test_real_profile_has_two_second_closed_keyframes_and_faststart_without_changing_imports(
    tmp_path, fps
):
    source, profiled, imported = (tmp_path / name for name in ("source.mp4", "profiled.mp4", "imported.mp4"))
    await run_command(
        "ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i",
        f"testsrc2=size=640x360:rate={fps}", "-f", "lavfi", "-i",
        "sine=frequency=440:sample_rate=44100", "-t", "6.4", "-c:v", "libx264",
        "-preset", "ultrafast", "-threads", "2", "-pix_fmt", "yuv420p", "-c:a", "aac", str(source),
    )
    await prepare_mp4(source, profiled, profile=YOUTUBE_STREAM_PROFILE)
    await prepare_mp4(source, imported)

    async def keys(path):
        raw = await run_command(
            "ffprobe", "-v", "error", "-select_streams", "v:0", "-skip_frame", "nokey",
            "-show_frames", "-show_entries", "frame=best_effort_timestamp_time", "-of", "json", str(path),
        )
        return [float(frame["best_effort_timestamp_time"]) for frame in json.loads(raw)["frames"]]

    keyframes = await keys(profiled)
    assert len(keyframes) >= 4 and keyframes[0] <= 1 / fps
    assert max(right - left for left, right in zip(keyframes, keyframes[1:], strict=False)) <= 2.1
    assert 6.4 - keyframes[-1] <= 2.1
    assert await keys(imported) == await keys(source)  # The default path still copies the original GOPs.

    # Every random-access frame is an IDR, rather than an open-GOP I-frame
    # depending on pictures from the previous group. Inspect actual H.264 NALs.
    idr = await run_command(
        "ffmpeg", "-nostdin", "-v", "error", "-i", str(profiled), "-map", "0:v:0", "-c:v", "copy",
        "-bsf:v", "h264_mp4toannexb,filter_units=pass_types=5", "-f", "h264", "pipe:1",
    )
    nal_headers = re.findall(rb"\x00\x00(?:\x00)?\x01(.)", idr, flags=re.DOTALL)
    assert len([value for value in nal_headers if value[0] & 31 == 5]) == len(keyframes)

    raw = await run_command("ffprobe", "-v", "error", "-show_streams", "-of", "json", str(profiled))
    streams = json.loads(raw)["streams"]
    video = next(stream for stream in streams if stream["codec_type"] == "video")
    audio = next(stream for stream in streams if stream["codec_type"] == "audio")
    assert video["codec_name"] == "h264" and video["pix_fmt"] == "yuv420p"
    assert video["height"] <= 720 and Fraction(video["avg_frame_rate"]) == fps
    assert int(video["bit_rate"]) <= 1_200_000 * 1.1  # Allow short-file VBV startup variation.
    assert audio["codec_name"] == "aac" and int(audio["bit_rate"]) <= 96_000 * 1.1

    boxes = []
    with profiled.open("rb") as handle:
        while handle.tell() + 8 <= profiled.stat().st_size:
            offset = handle.tell()
            size, kind = struct.unpack(">I4s", handle.read(8))
            if size == 1:
                size = struct.unpack(">Q", handle.read(8))[0]
            assert size >= 8
            boxes.append(kind)
            handle.seek(offset + size)
    assert boxes.index(b"moov") < boxes.index(b"mdat")
