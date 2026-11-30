#include "audiogram.h"

#import <AudioToolbox/AudioToolbox.h>

#include <algorithm>
#include <cmath>

namespace {

constexpr UInt32 channels = 2;
constexpr UInt32 blockFrames = 16'384;

void checkAudioStatus(OSStatus status, NSString *operation) {
  if (status != noErr) {
    fail([NSString stringWithFormat:@"%@ failed (%d)", operation, static_cast<int>(status)]);
  }
}

class AudioFile {
 public:
  AudioFile() = default;
  AudioFile(const AudioFile &) = delete;
  AudioFile &operator=(const AudioFile &) = delete;

  ~AudioFile() {
    if (file_ != nullptr) ExtAudioFileDispose(file_);
  }

  ExtAudioFileRef get() const { return file_; }
  ExtAudioFileRef *out() { return &file_; }

  void close(NSString *operation) {
    ExtAudioFileRef file = file_;
    file_ = nullptr;
    checkAudioStatus(ExtAudioFileDispose(file), operation);
  }

 private:
  ExtAudioFileRef file_ = nullptr;
};

template <typename Value>
Value audioProperty(const AudioFile &file, ExtAudioFilePropertyID property, NSString *operation) {
  Value value{};
  UInt32 size = sizeof(value);
  checkAudioStatus(ExtAudioFileGetProperty(file.get(), property, &size, &value), operation);
  return value;
}

void setClientFormat(const AudioFile &file, const AudioStreamBasicDescription &format) {
  checkAudioStatus(ExtAudioFileSetProperty(file.get(), kExtAudioFileProperty_ClientDataFormat,
                                         sizeof(format), &format),
                   @"Configuring stereo PCM");
}

AudioStreamBasicDescription stereoPCM(double sampleRate) {
  AudioStreamBasicDescription format{};
  format.mSampleRate = sampleRate;
  format.mFormatID = kAudioFormatLinearPCM;
  format.mFormatFlags = kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsSignedInteger |
                        kAudioFormatFlagIsPacked;
  format.mChannelsPerFrame = channels;
  format.mBitsPerChannel = sizeof(std::int16_t) * 8;
  format.mBytesPerFrame = channels * sizeof(std::int16_t);
  format.mBytesPerPacket = format.mBytesPerFrame;
  format.mFramesPerPacket = 1;
  return format;
}

void createAAC(AudioFile &output, NSURL *encoded, const AudioStreamBasicDescription &client) {
  AudioStreamBasicDescription format{};
  format.mSampleRate = audioSampleRate;
  format.mFormatID = kAudioFormatMPEG4AAC;
  format.mChannelsPerFrame = channels;
  UInt32 size = sizeof(format);
  checkAudioStatus(
      AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, 0, nullptr, &size, &format),
      @"Preparing the AAC format");
  checkAudioStatus(ExtAudioFileCreateWithURL((__bridge CFURLRef)encoded, kAudioFileM4AType,
                                            &format, nullptr, 0, output.out()),
                   @"Creating temporary AAC audio");
  setClientFormat(output, client);
  AudioConverterRef converter = audioProperty<AudioConverterRef>(
      output, kExtAudioFileProperty_AudioConverter, @"Accessing the AAC encoder");
  if (converter == nullptr) fail(@"AAC encoder is unavailable");
  const UInt32 bitRate = audioBitRate;
  checkAudioStatus(AudioConverterSetProperty(converter, kAudioConverterEncodeBitRate,
                                              sizeof(bitRate), &bitRate),
                   @"Configuring the AAC bit rate");
}

}  // namespace

Waveform prepareAudio(NSURL *source, NSURL *encoded, std::size_t barCount) {
  AudioFile input;
  checkAudioStatus(ExtAudioFileOpenURL((__bridge CFURLRef)source, input.out()), @"Opening input WAV");
  AudioFileID file = audioProperty<AudioFileID>(
      input, kExtAudioFileProperty_AudioFile, @"Reading the input container");
  AudioFileTypeID type{};
  UInt32 typeSize = sizeof(type);
  checkAudioStatus(AudioFileGetProperty(file, kAudioFilePropertyFileFormat, &typeSize, &type),
                   @"Reading the input file type");
  const auto format = audioProperty<AudioStreamBasicDescription>(
      input, kExtAudioFileProperty_FileDataFormat, @"Reading the WAV format");
  if (type != kAudioFileWAVEType || format.mFormatID != kAudioFormatLinearPCM ||
      format.mChannelsPerFrame < 1 || format.mChannelsPerFrame > channels ||
      !std::isfinite(format.mSampleRate) || format.mSampleRate < 8000 ||
      format.mSampleRate > 192000 || std::floor(format.mSampleRate) != format.mSampleRate) {
    fail(@"Input must be a mono or stereo PCM WAV at 8–192 kHz");
  }
  const auto frameCount = audioProperty<SInt64>(
      input, kExtAudioFileProperty_FileLengthFrames, @"Reading the WAV length");
  if (frameCount <= 0) fail(@"Input WAV contains no audio frames");

  const auto client = stereoPCM(format.mSampleRate);
  setClientFormat(input, client);
  AudioFile output;
  createAAC(output, encoded, client);

  Waveform waveform{frameCount, static_cast<int>(format.mSampleRate),
                    std::vector<float>(barCount)};
  std::vector<std::int16_t> samples(blockFrames * channels);
  AudioBufferList buffer{};
  buffer.mNumberBuffers = 1;
  buffer.mBuffers[0].mNumberChannels = channels;
  buffer.mBuffers[0].mData = samples.data();
  std::int64_t offset = 0;
  while (offset < frameCount) {
    checkCancelled();
    UInt32 frames = static_cast<UInt32>(std::min<SInt64>(blockFrames, frameCount - offset));
    buffer.mBuffers[0].mDataByteSize = frames * client.mBytesPerFrame;
    checkAudioStatus(ExtAudioFileRead(input.get(), &frames, &buffer), @"Reading WAV samples");
    if (frames == 0) fail(@"Input WAV ended before its declared length");
    for (UInt32 index = 0; index < frames; ++index) {
      // Classic WAV chunk sizes are 32-bit, so even the full frame index
      // multiplied by the canvas's bar count fits in 64 bits.
      const auto bar = static_cast<std::uint64_t>(offset + index) * barCount / frameCount;
      const int amplitude = std::max(std::abs(static_cast<int>(samples[index * channels])),
                                     std::abs(static_cast<int>(samples[index * channels + 1])));
      waveform.peaks[bar] = std::max(waveform.peaks[bar], amplitude / 32768.0f);
    }
    checkAudioStatus(ExtAudioFileWrite(output.get(), frames, &buffer), @"Writing AAC audio");
    offset += frames;
  }

  // Give the AAC encoder its priming/trailing margin. The muxer limits
  // presentation to the original clip.
  const auto paddingFrames = static_cast<UInt32>(
      std::ceil(2048.0 * format.mSampleRate / audioSampleRate));
  std::fill_n(samples.data(), paddingFrames * channels, 0);
  buffer.mBuffers[0].mDataByteSize = paddingFrames * client.mBytesPerFrame;
  checkAudioStatus(ExtAudioFileWrite(output.get(), paddingFrames, &buffer),
                   @"Writing AAC alignment padding");
  output.close(@"Finalizing AAC audio");
  return waveform;
}
