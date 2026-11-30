#include "audiogram.h"

#include <cerrno>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <stdexcept>
#include <string>
#include <sys/stat.h>

namespace {

volatile std::sig_atomic_t cancelled = 0;

void handleSignal(int) { cancelled = 1; }

constexpr const char *usage = R"(Usage: wav-to-mp4 [options] INPUT.wav OUTPUT.mp4

Render an animated waveform with H.264 video and stereo AAC audio.

  --aspect square|vertical|landscape   Canvas shape (default: square)
  --title TEXT                        Title (default: input filename without extension)
  --subtitle TEXT                     Optional subtitle
  --start-color '#RRGGBB'              First background color (default: #101B46)
  --end-color '#RRGGBB'                Second background color (default: #6134A8)
  -h, --help                          Show this help

Use -- before paths beginning with a dash. The output must be a new file.
)";

NSString *argument(const char *value) {
  NSString *text = [NSString stringWithUTF8String:value];
  if (text == nil) fail(@"Arguments must be valid UTF-8");
  return text;
}

NSString *textOption(NSString *value) {
  NSString *text = [value.precomposedStringWithCanonicalMapping
      stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  if (text.length > 256) fail(@"Titles and subtitles must fit within 256 UTF-16 code units");
  return text;
}

NSString *colorOption(NSString *value) {
  if (value.length != 7 || [value characterAtIndex:0] != '#') {
    fail(@"Colors must use #RRGGBB");
  }
  for (NSUInteger index = 1; index < value.length; ++index) {
    unichar digit = [value characterAtIndex:index];
    if (!((digit >= '0' && digit <= '9') || (digit >= 'A' && digit <= 'F') ||
          (digit >= 'a' && digit <= 'f'))) {
      fail(@"Colors must use #RRGGBB");
    }
  }
  return value.uppercaseString;
}

class StagingDirectory {
 public:
  explicit StagingDirectory(NSURL *parent) {
    NSURL *pattern = [parent URLByAppendingPathComponent:@".wav-to-mp4.XXXXXXXX"];
    std::string path(pattern.fileSystemRepresentation);
    if (mkdtemp(path.data()) == nullptr) {
      fail([NSString stringWithFormat:@"Could not create temporary output: %s", strerror(errno)]);
    }
    url = [NSURL fileURLWithFileSystemRepresentation:path.c_str() isDirectory:YES relativeToURL:nil];
  }

  StagingDirectory(const StagingDirectory &) = delete;
  StagingDirectory &operator=(const StagingDirectory &) = delete;

  ~StagingDirectory() {
    [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
  }

  NSURL *url;
};

int run(int argc, const char *argv[]) {
  RenderOptions options;
  NSMutableArray<NSString *> *paths = [NSMutableArray arrayWithCapacity:2];
  BOOL acceptsOptions = YES;
  for (int index = 1; index < argc; ++index) {
    NSString *option = argument(argv[index]);
    if (acceptsOptions && [option isEqualToString:@"--"]) {
      acceptsOptions = NO;
      continue;
    }
    if (!acceptsOptions || ![option hasPrefix:@"-"]) {
      [paths addObject:option];
      continue;
    }
    if ([option isEqualToString:@"--help"] || [option isEqualToString:@"-h"]) {
      std::fputs(usage, stdout);
      return 0;
    }
    if (![@[@"--aspect", @"--title", @"--subtitle", @"--start-color", @"--end-color"]
             containsObject:option]) {
      fail([NSString stringWithFormat:@"Unknown option %@", option]);
    }
    if (++index == argc) fail([NSString stringWithFormat:@"%@ requires a value", option]);
    NSString *value = argument(argv[index]);
    if ([option isEqualToString:@"--aspect"]) {
      options.width = 1080;
      options.height = 1080;
      if ([value isEqualToString:@"vertical"]) options.height = 1920;
      else if ([value isEqualToString:@"landscape"]) options.width = 1920;
      else if (![value isEqualToString:@"square"]) {
        fail(@"Aspect must be square, vertical, or landscape");
      }
    } else if ([option isEqualToString:@"--title"]) {
      options.title = textOption(value);
    } else if ([option isEqualToString:@"--subtitle"]) {
      options.subtitle = textOption(value);
    } else if ([option isEqualToString:@"--start-color"]) {
      options.startColor = colorOption(value);
    } else if ([option isEqualToString:@"--end-color"]) {
      options.endColor = colorOption(value);
    }
  }

  if (paths.count != 2 || [paths[0] length] == 0 || [paths[1] length] == 0) {
    fail(@"Provide an input WAV and output MP4. Run wav-to-mp4 --help for usage.");
  }
  NSURL *source = [NSURL fileURLWithPath:paths[0] isDirectory:NO];
  NSURL *destination = [NSURL fileURLWithPath:paths[1] isDirectory:NO];
  if (![destination.pathExtension.lowercaseString isEqualToString:@"mp4"]) {
    fail(@"Output filename must end in .mp4");
  }
  destination = [destination.URLByDeletingLastPathComponent.URLByResolvingSymlinksInPath
      URLByAppendingPathComponent:destination.lastPathComponent isDirectory:NO];

  struct stat metadata {};
  if (stat(source.fileSystemRepresentation, &metadata) != 0 || !S_ISREG(metadata.st_mode)) {
    fail(@"Input WAV must be a readable regular file");
  }
  if (lstat(destination.fileSystemRepresentation, &metadata) == 0) {
    fail(@"Output already exists");
  }
  if (errno != ENOENT) fail(@"Output path is unavailable");

  if (options.title == nil) options.title = textOption(source.URLByDeletingPathExtension.lastPathComponent);
  if (options.title.length == 0) options.title = @"Untitled audio";

  StagingDirectory staging(destination.URLByDeletingLastPathComponent);
  NSURL *encoded = [staging.url URLByAppendingPathComponent:@"audio.m4a"];
  NSURL *output = [staging.url URLByAppendingPathComponent:@"video.mp4"];
  renderAudiogram(source, encoded, output, options);
  checkCancelled();
  if (renamex_np(output.fileSystemRepresentation, destination.fileSystemRepresentation,
                 RENAME_EXCL) != 0) {
    if (errno == EEXIST) fail(@"Output already exists");
    fail([NSString stringWithFormat:@"Could not save the output: %s", strerror(errno)]);
  }
  std::puts(destination.fileSystemRepresentation);
  return 0;
}

}  // namespace

void fail(NSString *message) {
  throw std::runtime_error(message.UTF8String ?: "Rendering failed");
}

void checkCancelled() {
  if (cancelled) fail(@"Rendering cancelled");
}

int main(int argc, const char *argv[]) {
  @autoreleasepool {
    struct sigaction action {};
    action.sa_handler = handleSignal;
    sigemptyset(&action.sa_mask);
    sigaction(SIGINT, &action, nullptr);
    sigaction(SIGTERM, &action, nullptr);
    try {
      return run(argc, argv);
    } catch (const std::exception &error) {
      std::fprintf(stderr, "wav-to-mp4: %s\n", error.what());
      return cancelled ? 130 : 1;
    }
  }
}
