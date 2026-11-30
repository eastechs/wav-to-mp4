import json
import math
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import time
import wave


cli = Path(sys.argv[1]).resolve()


def run(*args, directory, error=None):
    result = subprocess.run(
        [str(cli), *map(str, args)], cwd=directory, capture_output=True,
        text=True, timeout=45,
    )
    if error is None:
        assert result.returncode == 0, result.stderr
    else:
        assert result.returncode == 1, result
        assert error in result.stderr, result
    return result


def write_wav(path, *, rate, channels, width, frames):
    with wave.open(str(path), "wb") as source:
        source.setparams((channels, width, rate, 0, "NONE", "not compressed"))
        peak = (1 << (width * 8 - 2)) - 1
        samples = bytearray()
        for index in range(frames):
            sample = round(peak * math.sin(2 * math.pi * 440 * index / rate))
            samples.extend(sample.to_bytes(width, "little", signed=True) * channels)
        source.writeframes(samples)


def check_mp4(path, dimensions, seconds, *, audio_tolerance=1 / 30):
    result = subprocess.run(
        ["ffprobe", "-v", "error", "-show_streams", "-of", "json", str(path)],
        check=True, capture_output=True, text=True, timeout=10,
    )
    tracks = json.loads(result.stdout)["streams"]
    assert len(tracks) == 2, tracks
    video = next(track for track in tracks if track["codec_type"] == "video")
    audio = next(track for track in tracks if track["codec_type"] == "audio")
    assert video["codec_name"] == "h264", video
    assert (video["width"], video["height"]) == dimensions, video
    assert int(video["nb_frames"]) == math.ceil(seconds * 30), video
    assert abs(float(video["duration"]) - seconds) < 1 / 30, video
    assert audio["codec_name"] == "aac" and audio["profile"] == "LC", audio
    assert audio["sample_rate"] == "48000" and audio["channels"] == 2, audio
    assert abs(float(audio["start_time"])) <= 1 / 48000, audio
    assert abs(float(audio["duration"]) - seconds) < audio_tolerance, audio


with tempfile.TemporaryDirectory(prefix="wav-to-mp4-test-") as directory:
    root = Path(directory)
    assert "INPUT.wav OUTPUT.mp4" in run("--help", directory=root).stdout
    run("--aspect", "wide", directory=root, error="Aspect must be")
    run("--title", directory=root, error="requires a value")
    run("--unknown", directory=root, error="Unknown option")
    run("--start-color", "#aaa aa", directory=root, error="Colors must use")

    short = root / "-shōrt sound.wav"
    write_wav(short, rate=44100, channels=1, width=2, frames=17991)
    result = run("--", short.name, "square.mp4", directory=root)
    assert Path(result.stdout.strip()).samefile(root / "square.mp4")
    check_mp4(root / "square.mp4", (1080, 1080), 17991 / 44100)

    higher = root / "studio.wav"
    write_wav(higher, rate=96000, channels=2, width=3, frames=78241)
    run("--aspect", "landscape", "--title", "A long title with space for multiple lines",
        "--subtitle", "Stereo 24-bit source", "--start-color", "#104040", "--end-color", "#104040",
        higher.name, "landscape.MP4", directory=root)
    check_mp4(root / "landscape.MP4", (1920, 1080), 78241 / 96000)

    # IEEE float WAV with a fact chunk, WAVE_FORMAT_IEEE_FLOAT and one channel.
    float_wav = root / "float.wav"
    samples = b"".join(struct.pack("<f", 0.5 * math.sin(i / 4)) for i in range(4801))
    chunks = (
        b"WAVEfmt " + struct.pack("<IHHIIHH", 16, 3, 1, 8000, 32000, 4, 32)
        + b"fact" + struct.pack("<II", 4, 4801)
        + b"data" + struct.pack("<I", len(samples)) + samples
    )
    float_wav.write_bytes(b"RIFF" + struct.pack("<I", len(chunks)) + chunks)
    run("--aspect", "vertical", float_wav.name, "vertical.mp4", directory=root)
    check_mp4(root / "vertical.mp4", (1080, 1920), 4801 / 8000)

    tiny = root / "one frame.wav"
    write_wav(tiny, rate=48000, channels=1, width=2, frames=1)
    run(tiny.name, "one-frame.mp4", directory=root)
    check_mp4(root / "one-frame.mp4", (1080, 1080), 1 / 48000, audio_tolerance=0.07)

    existing = root / "keep.mp4"
    existing.write_bytes(b"keep these bytes")
    run("--", short.name, existing.name, directory=root, error="Output already exists")
    assert existing.read_bytes() == b"keep these bytes"
    link = root / "link.mp4"
    link.symlink_to("missing.mp4")
    run("--", short.name, link.name, directory=root, error="Output already exists")
    assert link.is_symlink() and not link.exists()

    broken = root / "broken.wav"
    broken.write_bytes(b"not a WAV")
    run(broken.name, "broken.mp4", directory=root, error="Opening input WAV failed")
    assert not (root / "broken.mp4").exists()
    empty = root / "empty.wav"
    write_wav(empty, rate=48000, channels=1, width=2, frames=0)
    run(empty.name, "empty.mp4", directory=root, error="contains no audio frames")

    demo = Path(__file__).resolve().parents[1] / "examples" / "afterglow.wav"
    interrupted = root / "interrupted.mp4"
    with subprocess.Popen(
        [str(cli), str(demo), str(interrupted)], cwd=root, stdout=subprocess.PIPE,
        stderr=subprocess.PIPE, text=True,
    ) as process:
        try:
            deadline = time.monotonic() + 5
            while not list(root.glob(".wav-to-mp4.*")) and process.poll() is None:
                assert time.monotonic() < deadline, "The renderer never started staging"
                time.sleep(0.01)
            assert process.poll() is None, "The renderer exited before cancellation"
            process.terminate()
            _, stderr = process.communicate(timeout=10)
            assert process.returncode == 130, stderr
        finally:
            if process.poll() is None:
                process.kill()
    assert not interrupted.exists()
    assert not list(root.glob(".wav-to-mp4.*"))

print("CLI checks passed")
