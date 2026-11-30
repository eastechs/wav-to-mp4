# wav-to-mp4

Turn a WAV file into an MP4 with an animated waveform, a title, and a playback
timer. The renderer comes from [Wavefield](https://wavefieldapp.com/) and uses
Apple’s media frameworks. It runs locally as one executable.

## Download for Mac

[Download wav-to-mp4 for Apple Silicon (.dmg)](https://github.com/eastechs/wav-to-mp4/releases/download/v0.1.0/wav-to-mp4-0.1.0-macos-arm64.dmg)

Requires macOS 15 or newer. The signed, notarized disk image includes the CLI,
a sample WAV, and Quick Start instructions.

## Afterglow demo

![Afterglow audiogram with a moving waveform playhead and timer](examples/afterglow.gif)

[Afterglow MP4 with sound](examples/afterglow.mp4)

## Build

Use an Apple Silicon Mac running macOS 15 or newer with Xcode or the Xcode
Command Line Tools installed. From this folder, run `make`. The executable
is `build/wav-to-mp4`.

## Usage

```sh
./build/wav-to-mp4 input.wav output.mp4
```

The default canvas is 1080 × 1080 and the default title is the input filename
without its extension. The destination must be a new file.

| Option | What it changes |
| --- | --- |
| `--aspect square\|vertical\|landscape` | Choose 1080 × 1080, 1080 × 1920, or 1920 × 1080. |
| `--title TEXT` | Set the title. |
| `--subtitle TEXT` | Add a subtitle. |
| `--start-color '#RRGGBB'` | Set the first background color. |
| `--end-color '#RRGGBB'` | Set the second background color. Use the same color for both stops to get a solid background. |
| `--help` | Show the command options. |

The input can be a nonempty mono or stereo PCM WAV at 8–192 kHz. Output uses
30 fps H.264 video and 48 kHz stereo AAC-LC audio. Very short clips can have
a little extra silence at the end from AAC packet alignment.

## Example

Render the demo from the [sample WAV](examples/afterglow.wav).

```sh
./build/wav-to-mp4 --aspect vertical --title Afterglow \
  --subtitle "A short synth study" examples/afterglow.wav afterglow.mp4
```

## Verify the build

Run `make test` on macOS with Python 3 and `ffprobe` on your PATH. The checks
render all three canvas shapes, inspect the resulting video and audio tracks,
and check that invalid input, cancellation, and existing destinations are
handled safely.

## License

[MIT](LICENSE) © 2026 Eastechs.
