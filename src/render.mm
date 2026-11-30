#include "audiogram.h"

#import <AVFoundation/AVFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <CoreVideo/CoreVideo.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdlib>
#include <memory>
#include <thread>
#include <type_traits>

namespace {

template <typename Ref>
using Owned = std::unique_ptr<std::remove_pointer_t<Ref>, decltype(&CFRelease)>;

template <typename Ref>
Owned<Ref> owned(Ref value) {
  return Owned<Ref>(value, CFRelease);
}

struct Layout {
  CGFloat width;
  CGFloat height;
  CGFloat inset;
  CGFloat gap;
  CGFloat barWidth;
  std::size_t barCount;
  CGRect title;
  CGRect subtitle;
  CGRect waveform;
  CGFloat timeBaseline;
};

CGRect fromTop(CGFloat canvasHeight, CGFloat x, CGFloat y, CGFloat width, CGFloat height) {
  return CGRectMake(x, canvasHeight - y - height, width, height);
}

Layout makeLayout(const RenderOptions &options) {
  const CGFloat width = options.width;
  const CGFloat height = options.height;
  const bool vertical = height > width;
  const bool hasSubtitle = options.subtitle.length > 0;
  const CGFloat inset = std::round(width * 0.08);
  const CGFloat contentWidth = width - inset * 2;
  const CGFloat gap = std::max(4.0, std::round(width * 0.0035));
  const CGFloat targetBarWidth = std::max(5.0, std::round(width * 0.006));
  const auto count = static_cast<std::size_t>((contentWidth + gap) / (targetBarWidth + gap));
  const CGFloat barWidth = (contentWidth - gap * (count - 1)) / count;
  return {
      width, height, inset, gap, barWidth, count,
      fromTop(height, inset, height * 0.17, contentWidth, height * (hasSubtitle ? 0.25 : 0.46)),
      fromTop(height, inset, height * 0.435, contentWidth, height * 0.065),
      fromTop(height, inset, height * (vertical ? 0.75 : 0.71), contentWidth,
              height * (vertical ? 0.10 : 0.11)),
      height * 0.085,
  };
}

Owned<CTFrameRef> fitText(NSString *text, CGRect bounds, CTFontUIFontType fontType,
                         CGFloat initialSize, CGFloat tracking, CGFloat alpha,
                         bool alignBottom = false) {
  if (text.length == 0) return owned(static_cast<CTFrameRef>(nullptr));
  auto color = owned(CGColorCreateGenericRGB(1, 1, 1, alpha));
  for (CGFloat size = initialSize; size >= 10; size -= 2) {
    auto font = owned(CTFontCreateUIFontForLanguage(fontType, size, nullptr));
    NSDictionary *attributes = @{
      (__bridge NSString *)kCTFontAttributeName : (__bridge id)font.get(),
      (__bridge NSString *)kCTForegroundColorAttributeName : (__bridge id)color.get(),
      (__bridge NSString *)kCTKernAttributeName : @(size * tracking),
    };
    NSAttributedString *attributed =
        [[NSAttributedString alloc] initWithString:text attributes:attributes];
    auto setter = owned(CTFramesetterCreateWithAttributedString(
        (__bridge CFAttributedStringRef)attributed));
    const CGSize suggested = CTFramesetterSuggestFrameSizeWithConstraints(
        setter.get(), CFRangeMake(0, 0), nullptr, bounds.size, nullptr);
    if (suggested.height <= 0) continue;
    // Leave space for descenders that CoreText can round outside its suggested height.
    const CGFloat height = std::min(bounds.size.height, std::ceil(suggested.height) + 2);
    const CGFloat y = alignBottom ? CGRectGetMinY(bounds) : CGRectGetMidY(bounds) - height / 2;
    CGRect box = CGRectMake(bounds.origin.x, y, bounds.size.width, height);
    auto path = owned(CGPathCreateWithRect(box, nullptr));
    auto frame = owned(CTFramesetterCreateFrame(setter.get(), CFRangeMake(0, 0), path.get(), nullptr));
    if (CTFrameGetVisibleStringRange(frame.get()).length == static_cast<CFIndex>(text.length)) {
      return frame;
    }
  }
  fail(@"Text does not fit the selected canvas");
}

Owned<CGColorRef> colorFromHex(NSString *hex) {
  const auto value = std::strtoul(hex.UTF8String + 1, nullptr, 16);
  return owned(CGColorCreateGenericRGB(((value >> 16) & 0xff) / 255.0,
                                      ((value >> 8) & 0xff) / 255.0,
                                      (value & 0xff) / 255.0, 1));
}

NSString *clockText(double seconds) {
  const auto centiseconds = static_cast<long long>(std::floor(seconds * 100));
  return [NSString stringWithFormat:@"%lld:%02lld.%02lld",
          centiseconds / 6000, (centiseconds / 100) % 60, centiseconds % 100];
}

class FrameRenderer {
 public:
  FrameRenderer(const RenderOptions &options, const Layout &layout)
      : layout_(layout),
        solid_([options.startColor isEqualToString:options.endColor]),
        start_(colorFromHex(options.startColor)),
        end_(colorFromHex(options.endColor)),
        colorSpace_(owned(CGColorSpaceCreateDeviceRGB())),
        white_(owned(CGColorCreateGenericRGB(1, 1, 1, 1))),
        unplayed_(owned(CGColorCreateGenericRGB(1, 1, 1, 0.35))),
        title_(fitText(options.title, layout.title, kCTFontUIFontEmphasizedSystem,
                       options.title.length > 44 ? 110 : 158, -0.035, 1,
                       options.subtitle.length > 0)),
        subtitle_(fitText(options.subtitle, layout.subtitle, kCTFontUIFontSystem, 47, 0, 0.85)),
        time_(owned(CTFontCreateWithName(CFSTR("Menlo-Regular"), 35, nullptr))) {
    const CGFloat stops[] = {0, 1};
    const CGFloat glow[] = {1, 1, 1, 0.1, 1, 1, 1, 0};
    gradient_.reset(CGGradientCreateWithColors(
        colorSpace_.get(), (__bridge CFArrayRef)@[(__bridge id)start_.get(), (__bridge id)end_.get()],
        stops));
    highlight_.reset(CGGradientCreateWithColorComponents(colorSpace_.get(), glow, stops, 2));
  }

  void draw(CVPixelBufferRef pixels, const Waveform &waveform, std::int64_t frameIndex,
            std::int64_t totalFrames) const {
    if (CVPixelBufferLockBaseAddress(pixels, 0) != kCVReturnSuccess) {
      fail(@"Could not lock the video frame");
    }
    auto context = owned(CGBitmapContextCreate(
        CVPixelBufferGetBaseAddress(pixels), layout_.width, layout_.height, 8,
        CVPixelBufferGetBytesPerRow(pixels), colorSpace_.get(),
        kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little));
    if (!context) {
      CVPixelBufferUnlockBaseAddress(pixels, 0);
      fail(@"Could not draw a video frame");
    }
    const double progress = totalFrames == 1 ? 1 : static_cast<double>(frameIndex) / (totalFrames - 1);
    drawBackground(context.get(), progress);
    CGContextSetTextMatrix(context.get(), CGAffineTransformIdentity);
    CTFrameDraw(title_.get(), context.get());
    if (subtitle_) CTFrameDraw(subtitle_.get(), context.get());
    drawWaveform(context.get(), waveform.peaks, progress);
    const double elapsed = frameIndex + 1 == totalFrames
        ? waveform.duration() : static_cast<double>(frameIndex) / frameRate;
    drawTime(context.get(), elapsed, waveform.duration());
    context.reset();
    CVPixelBufferUnlockBaseAddress(pixels, 0);
  }

 private:
  void drawBackground(CGContextRef context, double progress) const {
    if (solid_) {
      CGContextSetFillColorWithColor(context, start_.get());
      CGContextFillRect(context, CGRectMake(0, 0, layout_.width, layout_.height));
      return;
    }
    CGContextDrawLinearGradient(context, gradient_.get(), CGPointMake(0, layout_.height),
                                CGPointMake(layout_.width, 0), 0);
    const CGPoint center = CGPointMake(layout_.width * (0.25 + 0.5 * progress),
        layout_.height * (0.72 - 0.34 * std::sin(progress * M_PI)));
    CGContextDrawRadialGradient(context, highlight_.get(), center, 0, center,
                                layout_.width * 0.7, kCGGradientDrawsAfterEndLocation);
  }

  void drawWaveform(CGContextRef context, const std::vector<float> &peaks, double progress) const {
    const CGRect waveform = layout_.waveform;
    const CGFloat playhead = waveform.origin.x + waveform.size.width * progress;
    for (std::size_t index = 0; index < peaks.size(); ++index) {
      const CGFloat height = waveform.size.height * std::max(0.04f, peaks[index]);
      const CGFloat x = waveform.origin.x + index * (layout_.barWidth + layout_.gap);
      const CGFloat y = CGRectGetMidY(waveform) - height / 2;
      CGContextSetFillColorWithColor(
          context, x + layout_.barWidth / 2 <= playhead ? white_.get() : unplayed_.get());
      auto bar = owned(CGPathCreateWithRoundedRect(CGRectMake(x, y, layout_.barWidth, height),
                                                  layout_.barWidth / 2, layout_.barWidth / 2, nullptr));
      CGContextAddPath(context, bar.get());
      CGContextFillPath(context);
    }
    CGContextSetStrokeColorWithColor(context, white_.get());
    CGContextSetShadowWithColor(context, CGSizeZero, 12, white_.get());
    CGContextSetLineWidth(context, std::max<CGFloat>(2, layout_.width * 0.0035));
    CGContextMoveToPoint(context, playhead, CGRectGetMinY(waveform) - waveform.size.height * 0.07);
    CGContextAddLineToPoint(context, playhead, CGRectGetMaxY(waveform) + waveform.size.height * 0.07);
    CGContextStrokePath(context);
    CGContextSetShadowWithColor(context, CGSizeZero, 0, nullptr);
  }

  void drawTime(CGContextRef context, double elapsed, double duration) const {
    NSString *text = [NSString stringWithFormat:@"%@ / %@", clockText(elapsed), clockText(duration)];
    NSDictionary *attributes = @{
      (__bridge NSString *)kCTFontAttributeName : (__bridge id)time_.get(),
      (__bridge NSString *)kCTForegroundColorAttributeName : (__bridge id)white_.get(),
    };
    NSAttributedString *attributed =
        [[NSAttributedString alloc] initWithString:text attributes:attributes];
    auto line = owned(CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)attributed));
    CGContextSetTextPosition(context, layout_.inset, layout_.timeBaseline);
    CTLineDraw(line.get(), context);
  }

  Layout layout_;
  bool solid_;
  Owned<CGColorRef> start_;
  Owned<CGColorRef> end_;
  Owned<CGColorSpaceRef> colorSpace_;
  Owned<CGColorRef> white_;
  Owned<CGColorRef> unplayed_;
  Owned<CTFrameRef> title_;
  Owned<CTFrameRef> subtitle_;
  Owned<CTFontRef> time_;
  Owned<CGGradientRef> gradient_{nullptr, CFRelease};
  Owned<CGGradientRef> highlight_{nullptr, CFRelease};
};

void writeTracks(AVAssetReader *reader, AVAssetReaderTrackOutput *readerOutput,
                 AVAssetWriter *writer, AVAssetWriterInput *video, AVAssetWriterInput *audio,
                 AVAssetWriterInputPixelBufferAdaptor *adaptor,
                 const FrameRenderer &renderer, const Waveform &waveform) {
  using namespace std::chrono_literals;
  const auto frameCount = (waveform.frameCount * frameRate + waveform.sampleRate - 1) /
                          waveform.sampleRate;
  std::int64_t frameIndex = 0;
  bool audioFinished = false;
  bool audioWritten = false;
  auto lastWrite = std::chrono::steady_clock::now();
  while (frameIndex < frameCount || !audioFinished) {
    @autoreleasepool {
      checkCancelled();
      if (writer.status != AVAssetWriterStatusWriting) {
        fail(writer.error.localizedDescription ?: @"MP4 writer stopped");
      }
      bool progressed = false;
      if (!audioFinished && audio.readyForMoreMediaData) {
        auto sample = owned([readerOutput copyNextSampleBuffer]);
        if (sample) {
          if (![audio appendSampleBuffer:sample.get()]) {
            fail(writer.error.localizedDescription ?: @"Could not append audio");
          }
          audioWritten = true;
        } else {
          if (reader.status != AVAssetReaderStatusCompleted || !audioWritten) {
            fail(reader.error.localizedDescription ?: @"Could not read encoded audio");
          }
          [audio markAsFinished];
          audioFinished = true;
        }
        progressed = true;
      }
      if (frameIndex < frameCount && video.readyForMoreMediaData) {
        CVPixelBufferRef buffer = nullptr;
        const CVReturn status = CVPixelBufferPoolCreatePixelBuffer(
            kCFAllocatorDefault, adaptor.pixelBufferPool, &buffer);
        auto pixels = owned(buffer);
        if (status != kCVReturnSuccess || !pixels) fail(@"Could not allocate a video frame");
        renderer.draw(pixels.get(), waveform, frameIndex, frameCount);
        if (![adaptor appendPixelBuffer:pixels.get()
                   withPresentationTime:CMTimeMake(frameIndex, frameRate)]) {
          fail(writer.error.localizedDescription ?: @"Could not append a video frame");
        }
        if (++frameIndex == frameCount) [video markAsFinished];
        progressed = true;
      }
      if (progressed) {
        lastWrite = std::chrono::steady_clock::now();
      } else {
        if (std::chrono::steady_clock::now() - lastWrite > 30s) fail(@"MP4 writer stopped progressing");
        std::this_thread::sleep_for(2ms);
      }
    }
  }
  [writer endSessionAtSourceTime:CMTimeMake(frameCount, frameRate)];
}

}  // namespace

void renderAudiogram(NSURL *source, NSURL *encoded, NSURL *output, const RenderOptions &options) {
  const Layout layout = makeLayout(options);
  const FrameRenderer renderer(options, layout);
  const Waveform waveform = prepareAudio(source, encoded, layout.barCount);
  checkCancelled();

  AVURLAsset *asset = [AVURLAsset URLAssetWithURL:encoded
      options:@{AVURLAssetPreferPreciseDurationAndTimingKey : @YES}];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  NSArray<AVAssetTrack *> *tracks = [asset tracksWithMediaType:AVMediaTypeAudio];
  AVAssetTrack *track = tracks.firstObject;
  NSArray *descriptions = track.formatDescriptions;
#pragma clang diagnostic pop
  if (tracks.count != 1 || descriptions.count != 1) fail(@"Temporary AAC audio is invalid");

  NSError *error = nil;
  AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&error];
  if (reader == nil) fail(error.localizedDescription ?: @"Could not create the audio reader");
  reader.timeRange = CMTimeRangeMake(kCMTimeZero, CMTimeMake(waveform.frameCount, waveform.sampleRate));
  AVAssetReaderTrackOutput *readerOutput =
      [[AVAssetReaderTrackOutput alloc] initWithTrack:track outputSettings:nil];
  readerOutput.alwaysCopiesSampleData = NO;
  if (![reader canAddOutput:readerOutput]) fail(@"Could not attach the audio reader output");
  [reader addOutput:readerOutput];

  AVAssetWriter *writer = [[AVAssetWriter alloc] initWithURL:output fileType:AVFileTypeMPEG4 error:&error];
  if (writer == nil) fail(error.localizedDescription ?: @"Could not create the MP4 writer");
  writer.shouldOptimizeForNetworkUse = YES;
  AVAssetWriterInput *video = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
      outputSettings:@{
        AVVideoCodecKey : AVVideoCodecTypeH264,
        AVVideoWidthKey : @(options.width),
        AVVideoHeightKey : @(options.height),
        AVVideoCompressionPropertiesKey : @{
          AVVideoAverageBitRateKey : @8000000,
          AVVideoExpectedSourceFrameRateKey : @(frameRate),
          AVVideoMaxKeyFrameIntervalKey : @(frameRate * 2),
          AVVideoProfileLevelKey : AVVideoProfileLevelH264HighAutoLevel,
        },
      }];
  AVAssetWriterInputPixelBufferAdaptor *adaptor =
      [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:video
          sourcePixelBufferAttributes:@{
            (NSString *)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA),
            (NSString *)kCVPixelBufferWidthKey : @(options.width),
            (NSString *)kCVPixelBufferHeightKey : @(options.height),
          }];
  AVAssetWriterInput *audio = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio
      outputSettings:nil sourceFormatHint:(__bridge CMFormatDescriptionRef)descriptions.firstObject];
  if (![writer canAddInput:video] || ![writer canAddInput:audio]) fail(@"Could not attach MP4 tracks");
  [writer addInput:video];
  [writer addInput:audio];

  try {
    if (![reader startReading] || ![writer startWriting]) {
      fail(reader.error.localizedDescription ?: writer.error.localizedDescription ?: @"Could not start rendering");
    }
    [writer startSessionAtSourceTime:kCMTimeZero];
    writeTracks(reader, readerOutput, writer, video, audio, adaptor, renderer, waveform);
    checkCancelled();
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    [writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(finished); }];
    while (dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC))) {
      checkCancelled();
    }
    if (writer.status != AVAssetWriterStatusCompleted) {
      fail(writer.error.localizedDescription ?: @"MP4 finalization failed");
    }
  } catch (...) {
    if (reader.status == AVAssetReaderStatusReading) [reader cancelReading];
    if (writer.status == AVAssetWriterStatusWriting) [writer cancelWriting];
    throw;
  }
}
