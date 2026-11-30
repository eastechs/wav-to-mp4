#pragma once

#import <Foundation/Foundation.h>

#include <cstdint>
#include <vector>

inline constexpr int frameRate = 30;
inline constexpr int audioSampleRate = 48'000;
inline constexpr int audioBitRate = 192'000;

struct RenderOptions {
  int width = 1080;
  int height = 1080;
  NSString *title = nil;
  NSString *subtitle = @"";
  NSString *startColor = @"#101B46";
  NSString *endColor = @"#6134A8";
};

struct Waveform {
  std::int64_t frameCount;
  int sampleRate;
  std::vector<float> peaks;

  double duration() const { return static_cast<double>(frameCount) / sampleRate; }
};

[[noreturn]] void fail(NSString *message);
void checkCancelled();
Waveform prepareAudio(NSURL *source, NSURL *encoded, std::size_t barCount);
void renderAudiogram(NSURL *source, NSURL *encoded, NSURL *output, const RenderOptions &options);
