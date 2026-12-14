#import <Cocoa/Cocoa.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/serial/IOSerialKeys.h>
#include <math.h>

static const double GuideBaselineSeconds = 3;
static const double GuideRestSeconds = 1;
static const double GuideShrugSeconds = 2;
static const double GuideHoldSeconds = 3;
static double GuideDurationSeconds(NSInteger repeats) {
  return GuideBaselineSeconds +
         MAX(1, MIN(5, repeats)) *
             (6 * GuideRestSeconds + 3 * (GuideShrugSeconds + GuideHoldSeconds));
}

static NSDictionary<NSString *, NSString *> *GestureCommands(void) {
  return @{@"both_shrug": @"play", @"both_hold": @"answer",
           @"left_shrug": @"left", @"left_hold": @"previous",
           @"right_shrug": @"right", @"right_hold": @"next"};
}

static NSString *GestureName(NSString *code, BOOL en) {
  if ([code isEqual:@"both_shrug"]) return en ? @"Both shoulders" : @"双肩";
  if ([code isEqual:@"both_hold"]) return en ? @"Both shoulders · hold" : @"双肩保持";
  if ([code isEqual:@"left_shrug"]) return en ? @"Left shoulder" : @"左肩";
  if ([code isEqual:@"left_hold"]) return en ? @"Left shoulder · hold" : @"左肩保持";
  if ([code isEqual:@"right_shrug"]) return en ? @"Right shoulder" : @"右肩";
  if ([code isEqual:@"right_hold"]) return en ? @"Right shoulder · hold" : @"右肩保持";
  return en ? @"Try again" : @"未判定";
}

static NSString *PhoneCommandTitle(NSString *command) {
  return @{@"play": @"播放 / 暂停", @"answer": @"接听电话",
           @"left": @"后退", @"previous": @"上一首 / 上一个",
           @"right": @"快进", @"next": @"下一首 / 下一个"}[command];
}

@interface GuideProtocol : NSObject
@property(readonly) NSArray<NSDictionary *> *steps;
@property(readonly) NSDictionary *currentStep;
@property(readonly) NSString *state, *stopReason, *mode;
@property(readonly) NSInteger index;
@property(readonly) NSInteger gestureCount;
@property(readonly) double stepStarted, plannedDuration;
- (void)startAt:(double)now repeats:(NSInteger)repeats;
- (void)startCalibrationAt:(double)now;
- (BOOL)tickAt:(double)now healthy:(BOOL)healthy;
- (void)stopWithReason:(NSString *)reason;
- (double)remainingAt:(double)now;
@end

@implementation GuideProtocol {
  NSArray<NSDictionary *> *_steps;
  NSString *_state, *_stopReason, *_mode;
  NSInteger _index, _gestureCount;
  double _stepStarted, _lastTick;
}
- (instancetype)init {
  if ((self = [super init])) {
    _state = @"idle";
    _stopReason = @"";
    _mode = @"guided_gestures";
    _gestureCount = 6;
    _index = -1;
    _steps = @[];
  }
  return self;
}
- (NSArray *)steps {
  return _steps;
}
- (NSString *)state {
  return _state;
}
- (NSString *)stopReason {
  return _stopReason;
}
- (NSString *)mode {
  return _mode;
}
- (NSInteger)gestureCount {
  return _gestureCount;
}
- (double)plannedDuration {
  double total = 0;
  for (NSDictionary *step in _steps)
    total += [step[@"duration"] doubleValue];
  return total;
}
- (NSInteger)index {
  return _index;
}
- (double)stepStarted {
  return _stepStarted;
}
- (NSDictionary *)currentStep {
  return _index >= 0 && _index < (NSInteger)_steps.count ? _steps[_index] : nil;
}
- (void)startAt:(double)now repeats:(NSInteger)repeats {
  repeats = MAX(1, MIN(5, repeats));
  NSArray *gestures = @[ @"both_shrug", @"both_hold", @"left_shrug",
                         @"left_hold", @"right_shrug", @"right_hold" ];
  [self beginAt:now
        repeats:repeats
       gestures:gestures
       baseline:GuideBaselineSeconds
           mode:@"guided_gestures"];
}
- (void)startCalibrationAt:(double)now {
  [self beginAt:now repeats:3 gestures:@[ @"left_shrug", @"right_shrug", @"both_shrug" ]
       baseline:5 mode:@"wearing_calibration"];
}
- (void)beginAt:(double)now
        repeats:(NSInteger)repeats
       gestures:(NSArray *)gestures
       baseline:(double)baseline
           mode:(NSString *)mode {
  _mode = mode;
  _gestureCount = gestures.count;
  NSMutableArray *steps = [NSMutableArray arrayWithObject:@{
    @"phase" : @"baseline",
    @"gesture" : @"rest",
    @"name" : @"自然站立",
    @"instruction" : @"站好，放松",
    @"duration" : @(baseline),
    @"trial" : @0,
    @"gesture_index" : @0
  }];
  NSInteger gestureIndex = 0;
  for (NSString *gesture in gestures) {
    NSString *name = GestureName(gesture, NO);
    NSString *command = [mode isEqual:@"guided_gestures"]
                            ? PhoneCommandTitle(GestureCommands()[gesture]) : @"";
    ++gestureIndex;
    for (NSInteger trial = 1; trial <= repeats; ++trial)
      for (NSString *phase in @[ @"action", @"rest" ]) {
        NSString *action =
            [NSString stringWithFormat:@"%@ %ld/%ld", name, (long)trial, (long)repeats];
        NSString *instruction = [phase isEqual:@"action"] ? action : @"放松";
        double duration = [phase isEqual:@"rest"]
                              ? GuideRestSeconds
                          : [gesture hasSuffix:@"_hold"] ? GuideHoldSeconds
                                                                  : GuideShrugSeconds;
        [steps addObject:@{
          @"phase" : phase,
          @"gesture" : gesture,
          @"name" : name,
          @"instruction" : instruction,
          @"duration" : @(duration),
          @"trial" : @(trial),
          @"repeats" : @(repeats),
          @"gesture_index" : @(gestureIndex),
          @"command" : command
        }];
      }
  }

  for (NSUInteger i = 0; i + 1 < steps.count; ++i) {
    if (![steps[i][@"phase"] isEqual:@"rest"])
      continue;
    NSDictionary *nextAction = steps[i + 1];
    if (![nextAction[@"phase"] isEqual:@"action"])
      continue;
    NSMutableDictionary *rest = [steps[i] mutableCopy];
    rest[@"instruction"] =
        [NSString stringWithFormat:@"放松 · 下一个：%@", nextAction[@"instruction"]];
    rest[@"next_gesture"] = nextAction[@"gesture"];
    steps[i] = rest;
  }
  _steps = steps;
  _state = @"running";
  _stopReason = @"";
  _index = 0;
  _stepStarted = now;
  _lastTick = now;
}
- (void)stopWithReason:(NSString *)reason {
  if (![_state isEqual:@"running"])
    return;
  _state = @"stopped";
  _stopReason = reason;
}
- (BOOL)tickAt:(double)now healthy:(BOOL)healthy {
  if (![_state isEqual:@"running"])
    return NO;
  if (!healthy) {
    [self stopWithReason:@"signal_lost"];
    return YES;
  }
  if (now - _lastTick > 1.0 || now < _lastTick) {
    [self stopWithReason:@"timer_interrupted"];
    return YES;
  }
  _lastTick = now;
  if (now - _stepStarted < [self.currentStep[@"duration"] doubleValue])
    return NO;
  ++_index;
  _stepStarted = now;
  if (_index >= (NSInteger)_steps.count)
    _state = @"completed";
  return YES;
}
- (double)remainingAt:(double)now {
  return [_state isEqual:@"running"]
             ? MAX(0, [self.currentStep[@"duration"] doubleValue] - (now - _stepStarted))
             : 0;
}
@end

static NSString *ReceiverPython(NSString *logs) {
  NSString *root = logs.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
  return [root stringByAppendingPathComponent:@".venv/bin/python3"];
}

static NSDictionary *LiveLastResult(NSDictionary *state) {
  id value = state[@"last_result"];
  return [value isKindOfClass:NSDictionary.class] ? value : nil;
}
@interface LiveRecognition : NSObject
@property BOOL enabled;
@property NSString *wearingProfilePath;
@property NSTask *task;
@property NSString *token, *statusPath, *errorText;
@property double startedAt;
@end

@implementation LiveRecognition
- (BOOL)startCSV:(NSString *)csv logDirectory:(NSString *)logs {
  NSString *project = logs.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
  NSString *python = ReceiverPython(logs);
  NSString *script = [project stringByAppendingPathComponent:@"usb_receiver/gesture_recognition.py"];
  self.errorText = @"";
  if (!self.wearingProfilePath.length) {
    self.errorText = @"Calibrate before starting Live.";
    return NO;
  }
  if (![NSFileManager.defaultManager isExecutableFileAtPath:python] ||
      ![NSFileManager.defaultManager fileExistsAtPath:script]) {
    self.errorText = @"Missing receiver or Python environment. Run setup.sh.";
    return NO;
  }
  self.token = NSUUID.UUID.UUIDString;
  NSString *prefix = [csv.stringByDeletingPathExtension stringByAppendingString:@".live"];
  self.statusPath = [prefix stringByAppendingString:@".status.json"];
  NSString *errorPath = [prefix stringByAppendingString:@".stderr.log"];
  [NSFileManager.defaultManager createFileAtPath:errorPath contents:nil attributes:nil];
  NSFileHandle *errors = [NSFileHandle fileHandleForWritingAtPath:errorPath];
  self.task = [NSTask new];
  self.task.executableURL = [NSURL fileURLWithPath:python];
  self.task.arguments = @[
    script, @"--csv", csv, @"--status", self.statusPath, @"--events",
    [prefix stringByAppendingString:@".events.jsonl"], @"--token", self.token, @"--parent-pid",
    [NSString stringWithFormat:@"%d", NSProcessInfo.processInfo.processIdentifier],
    @"--wearing-profile", self.wearingProfilePath
  ];
  self.task.standardOutput = errors;
  self.task.standardError = errors;
  NSError *error = nil;
  BOOL success = [self.task launchAndReturnError:&error];
  [errors closeFile];
  if (!success) {
    self.errorText = @"实时识别启动失败，请查看日志";
    return NO;
  }
  self.enabled = YES;
  self.startedAt = NSDate.date.timeIntervalSince1970;
  return YES;
}
- (void)stop {
  if (self.task.running)
    [self.task terminate];
  self.enabled = NO;
  self.task = nil;
}
- (NSDictionary *)snapshot {
  if (!self.enabled)
    return @{@"state" : @"off"};
  if (!self.task.running)
    return @{@"state" : @"error"};
  NSData *data = [NSData dataWithContentsOfFile:self.statusPath];
  NSDictionary *state =
      data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
  double now = NSDate.date.timeIntervalSince1970;
  if ([state[@"token"] isEqual:self.token] && now - [state[@"host_unix_s"] doubleValue] < 1.)
    return state;
  return @{@"state" : now - self.startedAt < 3 ? @"starting" : @"error"};
}
@end

#include <float.h>

typedef struct {
  uint8_t address;
  uint16_t sequence;
  uint32_t ms;
  double axes[6];
} Sample;
#include <fcntl.h>
#include <unistd.h>
#include <termios.h>
#include <sys/ioctl.h>
#include <errno.h>
#include <stdlib.h>

static NSArray<NSString *> *USBPorts(void) {
  io_iterator_t iterator;
  if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOSerialBSDServiceValue),
                                   &iterator) != KERN_SUCCESS)
    return @[];
  NSMutableSet *ports = [NSMutableSet set];
  io_object_t device;
  while ((device = IOIteratorNext(iterator))) {
    NSNumber *vendor = CFBridgingRelease(IORegistryEntrySearchCFProperty(
        device, kIOServicePlane, CFSTR("idVendor"), NULL,
        kIORegistryIterateParents | kIORegistryIterateRecursively));
    NSString *path = CFBridgingRelease(IORegistryEntryCreateCFProperty(
        device, CFSTR(kIOCalloutDeviceKey), NULL, 0));
    IOObjectRelease(device);
    // Silicon Labs, WCH, FTDI and Espressif USB serial adapters.
    if ([path hasPrefix:@"/dev/cu."] && vendor &&
        [@[ @0x10c4, @0x1a86, @0x0403, @0x303a ] containsObject:vendor])
      [ports addObject:path];
  }
  IOObjectRelease(iterator);
  return [ports.allObjects sortedArrayUsingSelector:@selector(compare:)];
}

static BOOL USBInteger(NSString *text, long long minimum, long long maximum, long long *out) {
  const char *value = text.UTF8String;
  if (!value || !*value)
    return NO;
  const char *digits = *value == '-' ? value + 1 : value;
  if (!*digits)
    return NO;
  for (const char *p = digits; *p; ++p)
    if (*p < '0' || *p > '9')
      return NO;
  errno = 0;
  char *end = NULL;
  long long number = strtoll(value, &end, 10);
  if (errno || *end || number < minimum || number > maximum)
    return NO;
  *out = number;
  return YES;
}
static BOOL DecodeUSBLine(NSString *line, Sample *out) {
  NSArray<NSString *> *fields = [line componentsSeparatedByString:@","];
  if (fields.count != 10 || ![fields[0] isEqual:@"D"] ||
      (![fields[2] isEqual:@"0x68"] && ![fields[2] isEqual:@"0x69"]))
    return NO;
  long long values[8];
  if (!USBInteger(fields[1], 0, UINT32_MAX, &values[0]) ||
      !USBInteger(fields[3], 0, UINT16_MAX, &values[1]))
    return NO;
  for (int i = 0; i < 6; ++i)
    if (!USBInteger(fields[i + 4], INT16_MIN, INT16_MAX, &values[i + 2]))
      return NO;
  out->address = [fields[2] isEqual:@"0x68"] ? 0x68 : 0x69;
  out->ms = (uint32_t)values[0];
  out->sequence = (uint16_t)values[1];
  for (int i = 0; i < 6; ++i)
    out->axes[i] = values[i + 2] / (i < 3 ? 8192.0 : 65.5);
  return YES;
}

static NSArray<NSString *> *USBExtractLines(NSMutableData *buffer) {
  NSMutableArray *lines = [NSMutableArray array];
  const uint8_t *bytes = buffer.bytes;
  NSUInteger start = 0;
  for (NSUInteger i = 0; i < buffer.length; ++i)
    if (bytes[i] == '\n') {
      NSUInteger length = i - start;
      if (length && bytes[i - 1] == '\r')
        --length;
      if (length <= 512) {
        NSString *line = [[NSString alloc] initWithBytes:bytes + start
                                                  length:length
                                                encoding:NSASCIIStringEncoding];
        if (line.length)
          [lines addObject:line];
      }
      start = i + 1;
    }
  if (start)
    [buffer replaceBytesInRange:NSMakeRange(0, start) withBytes:NULL length:0];
  if (buffer.length > 8192)
    [buffer setLength:0];
  return lines;
}

static NSDictionary *ParsePhoneStatus(NSString *line) {
  if (![line hasPrefix:@"# PHONE "])
    return nil;
  NSMutableDictionary *result = [NSMutableDictionary dictionary];
  for (NSString *field in [[line substringFromIndex:8] componentsSeparatedByString:@" "]) {
    NSArray *pair = [field componentsSeparatedByString:@"="];
    long long value = 0;
    if (pair.count != 2 || !USBInteger(pair[1], 0, UINT32_MAX, &value) || result[pair[0]])
      return nil;
    result[pair[0]] = @(value);
  }
  for (NSString *key in
       @[ @"connected", @"encrypted", @"subscribed", @"suspended", @"protocol", @"ready" ])
    if (!result[key] || [result[key] integerValue] > 1)
      return nil;
  return result[@"generation"] ? result : nil;
}
static BOOL PhoneLinkReady(NSDictionary *state, double now, double received, int fd) {
  return fd >= 0 && received > 0 && now >= received && now - received < 2.5 &&
         [state[@"connected"] boolValue] && [state[@"encrypted"] boolValue] &&
         [state[@"subscribed"] boolValue] && ![state[@"suspended"] boolValue] &&
         [state[@"protocol"] integerValue] == 1;
}
static BOOL PhoneReady(NSDictionary *state, double now, double received, int fd) {
  return PhoneLinkReady(state, now, received, fd) && [state[@"ready"] boolValue];
}

static BOOL PhoneSupportsCommand(NSDictionary *state, NSString *command) {
  if (![GestureCommands().allValues containsObject:command])
    return NO;
  if ([@[ @"previous", @"next", @"answer" ] containsObject:command] &&
      [state[@"firmware"] integerValue] < 3)
    return NO;
  if ([@[ @"left", @"right" ] containsObject:command])
    return [state[@"keyboard_sub"] boolValue];
  if ([command isEqual:@"answer"])
    return [state[@"ancs_ready"] boolValue] && [state[@"answer_available"] boolValue];
  return [state[@"media_sub"] boolValue];
}

static BOOL GestureNumber(id value) {
  return [value isKindOfClass:NSNumber.class] && isfinite([value doubleValue]);
}
static BOOL GestureFresh(NSDictionary *state, double now) {
  return [state isKindOfClass:NSDictionary.class] && GestureNumber(state[@"host_unix_s"]) &&
         now - [state[@"host_unix_s"] doubleValue] >= 0 &&
         now - [state[@"host_unix_s"] doubleValue] < 0.6;
}

@interface GesturePhoneGate : NSObject
@property BOOL enabled;
@property NSString *token, *reason;
@property NSInteger generation, seen;
@property double armedAt, lastPoll;
- (BOOL)arm:(NSDictionary *)state now:(double)now;
- (void)stop:(NSString *)reason;
- (NSString *)commandFor:(NSDictionary *)state now:(double)now sensorsFresh:(BOOL)fresh;
@end
@implementation GesturePhoneGate
- (void)stop:(NSString *)reason {
  self.enabled = NO;
  self.reason = reason;
}
- (BOOL)arm:(NSDictionary *)state now:(double)now {
  [self stop:@"等待识别就绪"];
  if (!GestureFresh(state, now) || ![state[@"state"] isEqual:@"ready"] ||
      ![state[@"token"] isKindOfClass:NSString.class] || ![state[@"token"] length] ||
      !GestureNumber(state[@"generation"]) || !GestureNumber(state[@"count"]))
    return NO;
  self.token = state[@"token"];
  self.generation = [state[@"generation"] integerValue];
  self.seen = [state[@"count"] integerValue];
  self.armedAt = now;
  self.lastPoll = now;
  self.enabled = YES;
  self.reason = @"";
  return YES;
}
- (NSString *)commandFor:(NSDictionary *)state now:(double)now sensorsFresh:(BOOL)fresh {
  if (!self.enabled)
    return nil;
  if (!fresh || !GestureFresh(state, now) || now - self.lastPoll < 0 || now - self.lastPoll > 0.6 ||
      ![state[@"token"] isEqual:self.token] || !GestureNumber(state[@"generation"]) ||
      [state[@"generation"] integerValue] != self.generation ||
      ![@[ @"ready", @"collecting", @"release" ] containsObject:state[@"state"] ?: @""]) {
    [self stop:[state[@"reason"] isEqual:@"unresolved_recovery"]
                   ? @"未判定后已重新归零；等待就绪后自动恢复"
                   : @"数据中断或已归零，等待自动恢复"];
    return nil;
  }
  self.lastPoll = now;
  if (!GestureNumber(state[@"count"])) {
    [self stop:@"识别结果无效"];
    return nil;
  }
  NSInteger count = [state[@"count"] integerValue];
  if (count == self.seen)
    return nil;

  if (count != self.seen + 1) {
    [self stop:@"识别更新中断，等待自动恢复"];
    return nil;
  }
  self.seen = count;
  NSDictionary *result = LiveLastResult(state);
  if (![state[@"state"] isEqual:@"release"] || !GestureNumber(result[@"index"]) ||
      [result[@"index"] integerValue] != count || !GestureFresh(result, now) ||
      [result[@"host_unix_s"] doubleValue] < self.armedAt || !GestureNumber(state[@"device_s"]) ||
      !GestureNumber(result[@"device_s"]) ||
      [state[@"device_s"] doubleValue] - [result[@"device_s"] doubleValue] < 0 ||
      [state[@"device_s"] doubleValue] - [result[@"device_s"] doubleValue] > 0.5) {
    [self stop:@"识别结果已过期，等待下一个动作"];
    return nil;
  }

  return GestureCommands()[result[@"prediction"] ?: @""];
}
@end

@interface ShoulderView : NSView
@property(copy) NSString *gesture;
@property BOOL chinese;
@end
@implementation ShoulderView
- (void)drawRect:(NSRect)dirtyRect {
  [NSGraphicsContext saveGraphicsState];
  CGFloat scale = MIN(self.bounds.size.width / 360., self.bounds.size.height / 230.);
  NSAffineTransform *transform = [NSAffineTransform transform];
  [transform translateXBy:(self.bounds.size.width - 360 * scale) / 2
                      yBy:(self.bounds.size.height - 230 * scale) / 2];
  [transform scaleBy:scale];
  [transform concat];
  NSColor *line = [NSColor.secondaryLabelColor colorWithAlphaComponent:0.65];
  NSColor *fill = [NSColor.quaternaryLabelColor colorWithAlphaComponent:0.12];
  NSBezierPath *head = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(152, 146, 56, 66)];
  [fill setFill];
  [head fill];
  [line setStroke];
  head.lineWidth = 2;
  [head stroke];
  NSBezierPath *body = [NSBezierPath bezierPath];
  [body moveToPoint:NSMakePoint(159, 144)];
  [body lineToPoint:NSMakePoint(159, 127)];
  [body curveToPoint:NSMakePoint(108, 110)
       controlPoint1:NSMakePoint(153, 119)
       controlPoint2:NSMakePoint(124, 118)];
  [body curveToPoint:NSMakePoint(76, 57)
       controlPoint1:NSMakePoint(83, 101)
       controlPoint2:NSMakePoint(78, 83)];
  [body lineToPoint:NSMakePoint(72, 26)];
  [body lineToPoint:NSMakePoint(288, 26)];
  [body lineToPoint:NSMakePoint(284, 57)];
  [body curveToPoint:NSMakePoint(252, 110)
       controlPoint1:NSMakePoint(282, 83)
       controlPoint2:NSMakePoint(277, 101)];
  [body curveToPoint:NSMakePoint(201, 127)
       controlPoint1:NSMakePoint(236, 118)
       controlPoint2:NSMakePoint(207, 119)];
  [body lineToPoint:NSMakePoint(201, 144)];
  [fill setFill];
  [body fill];
  [line setStroke];
  body.lineWidth = 2;
  body.lineJoinStyle = NSLineJoinStyleRound;
  [body stroke];
  BOOL both = [self.gesture hasPrefix:@"both_"];
  BOOL hold = [self.gesture hasSuffix:@"_hold"];
  for (int side = 0; side < 2; ++side) {
    BOOL active = both || [self.gesture hasPrefix:side == 0 ? @"left_" : @"right_"];
    CGFloat x = side == 0 ? 113 : 247;
    NSColor *color = active ? NSColor.systemTealColor
                            : [NSColor.tertiaryLabelColor colorWithAlphaComponent:0.45];
    [[color colorWithAlphaComponent:active ? 0.22 : 0.10] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(x - 28, 96, 56, 24) xRadius:12
                                     yRadius:12] fill];
    if (active) {
      NSBezierPath *arrow = [NSBezierPath bezierPath];
      arrow.lineWidth = 3;
      arrow.lineCapStyle = NSLineCapStyleRound;
      [arrow moveToPoint:NSMakePoint(x, 132)];
      [arrow lineToPoint:NSMakePoint(x, 166)];
      [arrow moveToPoint:NSMakePoint(x - 7, 159)];
      [arrow lineToPoint:NSMakePoint(x, 166)];
      [arrow lineToPoint:NSMakePoint(x + 7, 159)];
      if (hold) {
        [arrow moveToPoint:NSMakePoint(x - 12, 176)];
        [arrow lineToPoint:NSMakePoint(x + 12, 176)];
      }
      [color setStroke];
      [arrow stroke];
    }
    NSString *label = self.chinese ? (side == 0 ? @"左" : @"右") : (side == 0 ? @"LEFT" : @"RIGHT");
    NSDictionary *attributes = @{
      NSFontAttributeName : [NSFont systemFontOfSize:10 weight:NSFontWeightMedium],
      NSForegroundColorAttributeName : NSColor.secondaryLabelColor
    };
    NSSize size = [label sizeWithAttributes:attributes];
    [label drawAtPoint:NSMakePoint(x - size.width / 2, 6) withAttributes:attributes];
  }
  [NSGraphicsContext restoreGraphicsState];
}
@end

@interface LiveCanvasView : NSView
@end
@implementation LiveCanvasView
- (BOOL)isOpaque {
  return YES;
}
- (void)drawRect:(NSRect)dirtyRect {
  [NSColor.windowBackgroundColor setFill];
  NSRectFill(self.bounds);
}
@end

@interface LiveWindowController : NSWindowController <NSWindowDelegate>
@property(weak) id actionTarget;
@property NSTextField *headline, *hint, *controlLabel;
@property ShoulderView *shoulders;
@property NSImageView *apronIcon, *phoneIcon;
@property NSButton *runButton, *resetButton, *calibrateButton, *collectionButton;
@property NSSwitch *phoneSwitch;
@property NSSegmentedControl *languagePicker;
- (instancetype)initWithTarget:(id)target;
@end
@implementation LiveWindowController
- (NSTextField *)label:(NSString *)value size:(CGFloat)size weight:(NSFontWeight)weight {
  NSTextField *label = [NSTextField wrappingLabelWithString:value];
  label.font = [NSFont systemFontOfSize:size weight:weight];
  label.alignment = NSTextAlignmentCenter;
  label.translatesAutoresizingMaskIntoConstraints = NO;
  return label;
}
- (instancetype)initWithTarget:(id)target {
  NSWindow *window = [[NSWindow alloc]
      initWithContentRect:NSMakeRect(0, 0, 680, 710)
                styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                          NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                  backing:NSBackingStoreBuffered
                    defer:NO];
  if (!(self = [super initWithWindow:window]))
    return nil;
  window.contentView = [[LiveCanvasView alloc] initWithFrame:window.contentView.bounds];
  self.actionTarget = target;
  window.title = @"StitchSense · Live";
  window.contentMinSize = NSMakeSize(640, 650);
  window.releasedWhenClosed = NO;
  window.delegate = self;
  self.headline = [self label:@"Waiting for sensors" size:32 weight:NSFontWeightSemibold];
  self.hint = [self label:@"" size:14 weight:NSFontWeightRegular];
  self.hint.textColor = NSColor.secondaryLabelColor;
  self.shoulders = [ShoulderView new];
  self.shoulders.translatesAutoresizingMaskIntoConstraints = NO;
  self.controlLabel = [self label:@"Phone control" size:14 weight:NSFontWeightMedium];
  self.phoneSwitch = [NSSwitch new];
  self.phoneSwitch.target = target;
  self.phoneSwitch.action = @selector(toggleGesturePhone:);
  [self.phoneSwitch setAccessibilityLabel:@"Phone control"];
  self.phoneSwitch.toolTip = @"Remember this choice after reset and restart.";
  self.apronIcon = [NSImageView new];
  self.phoneIcon = [NSImageView new];
  self.apronIcon.image = [NSImage imageWithSystemSymbolName:@"tshirt"
                                   accessibilityDescription:@"Apron connection"];
  self.phoneIcon.image = [NSImage imageWithSystemSymbolName:@"iphone"
                                   accessibilityDescription:@"iPhone connection"];
  for (NSImageView *icon in @[ self.apronIcon, self.phoneIcon ]) {
    icon.translatesAutoresizingMaskIntoConstraints = NO;
    icon.imageScaling = NSImageScaleProportionallyUpOrDown;
    [icon.widthAnchor constraintEqualToConstant:24].active = YES;
    [icon.heightAnchor constraintEqualToConstant:24].active = YES;
  }
  NSStackView *phone =
      [NSStackView stackViewWithViews:@[ self.phoneIcon, self.controlLabel, self.phoneSwitch ]];
  phone.spacing = 8;
  phone.alignment = NSLayoutAttributeCenterY;
  NSStackView *connections = [NSStackView stackViewWithViews:@[ self.apronIcon, phone ]];
  connections.spacing = 24;
  connections.alignment = NSLayoutAttributeCenterY;
  self.runButton = [NSButton buttonWithTitle:@"Start" target:target action:@selector(toggleLive:)];
  self.resetButton = [NSButton buttonWithTitle:@"Reset" target:target action:@selector(resetLive:)];
  self.resetButton.toolTip = @"After putting the apron on again or moving the sensors, start a new "
                             @"wearing and recalibrate.";
  self.calibrateButton = [NSButton buttonWithTitle:@"Calibrate"
                                            target:target
                                            action:@selector(calibrateFromLive:)];
  self.calibrateButton.toolTip = @"Calibrate left, right and both shoulders for this wearing.";
  NSButton *collection = [NSButton buttonWithTitle:@"Data collection"
                                            target:target
                                            action:@selector(showCollection:)];
  self.collectionButton = collection;
  collection.toolTip = @"Pause Live and return to data collection.";
  collection.title = @"";
  collection.image = [NSImage imageWithSystemSymbolName:@"chart.bar.doc.horizontal"
                               accessibilityDescription:@"Data collection"];
  collection.imagePosition = NSImageOnly;
  collection.bordered = NO;
  collection.translatesAutoresizingMaskIntoConstraints = NO;
  [window.contentView addSubview:collection];
  [NSLayoutConstraint activateConstraints:@[
    [collection.widthAnchor constraintEqualToConstant:30],
    [collection.heightAnchor constraintEqualToConstant:28],
    [collection.trailingAnchor constraintEqualToAnchor:window.contentView.trailingAnchor
                                              constant:-20],
    [collection.topAnchor constraintEqualToAnchor:window.contentView.topAnchor constant:12]
  ]];
  NSStackView *buttons =
      [NSStackView stackViewWithViews:@[ self.runButton, self.calibrateButton, self.resetButton ]];
  buttons.spacing = 12;
  buttons.alignment = NSLayoutAttributeCenterY;
  self.languagePicker =
      [NSSegmentedControl segmentedControlWithLabels:@[ @"中文", @"EN" ]
                                        trackingMode:NSSegmentSwitchTrackingSelectOne
                                              target:target
                                              action:@selector(liveLanguageChanged:)];
  self.languagePicker.controlSize = NSControlSizeSmall;
  self.languagePicker.font = [NSFont systemFontOfSize:11];
  self.languagePicker.translatesAutoresizingMaskIntoConstraints = NO;
  [window.contentView addSubview:self.languagePicker];
  [NSLayoutConstraint activateConstraints:@[
    [self.languagePicker.leadingAnchor constraintEqualToAnchor:window.contentView.leadingAnchor
                                                      constant:20],
    [self.languagePicker.bottomAnchor constraintEqualToAnchor:window.contentView.bottomAnchor
                                                     constant:-16]
  ]];
  NSStackView *root = [NSStackView
      stackViewWithViews:@[ self.headline, self.hint, self.shoulders, connections, buttons ]];
  root.orientation = NSUserInterfaceLayoutOrientationVertical;
  root.alignment = NSLayoutAttributeCenterX;
  root.spacing = 12;
  root.translatesAutoresizingMaskIntoConstraints = NO;
  [window.contentView addSubview:root];
  [NSLayoutConstraint activateConstraints:@[
    [root.leadingAnchor constraintEqualToAnchor:window.contentView.leadingAnchor constant:28],
    [root.trailingAnchor constraintEqualToAnchor:window.contentView.trailingAnchor constant:-28],
    [root.topAnchor constraintEqualToAnchor:window.contentView.topAnchor constant:56],
    [root.bottomAnchor constraintEqualToAnchor:window.contentView.bottomAnchor constant:-54],
    [self.shoulders.widthAnchor constraintEqualToAnchor:root.widthAnchor],
    [self.shoulders.heightAnchor constraintGreaterThanOrEqualToConstant:170],
    [self.headline.widthAnchor constraintEqualToAnchor:root.widthAnchor],
    [self.headline.heightAnchor constraintEqualToConstant:42],
    [self.hint.widthAnchor constraintEqualToAnchor:root.widthAnchor],
    [self.hint.heightAnchor constraintEqualToConstant:36],
    [buttons.heightAnchor constraintEqualToConstant:32]
  ]];
  [window center];
  return self;
}
- (void)windowWillClose:(NSNotification *)notification {
  [NSApp sendAction:@selector(showCollection:) to:self.actionTarget from:self];
}
@end

static NSString *const GesturePhoneRequestedKey = @"GesturePhoneControlRequested";

static NSString *CSVQuote(NSString *text) {
  return [NSString stringWithFormat:@"\"%@\"", [text stringByReplacingOccurrencesOfString:@"\""
                                                                               withString:@"\"\""]];
}
static BOOL StreamTimely(double now, double receivedAt, double sampledAt) {
  return receivedAt > 0 && sampledAt > 0 && now - receivedAt < 0.5 && now - sampledAt < 0.5;
}

@interface Receiver
    : NSObject <NSApplicationDelegate>
@property NSWindow *window;
@property NSString *recordingLabel;
@property NSString *logDirectory, *csvPath;
@property NSTimer *timer;
@property GuideProtocol *guide;
@property NSTextField *instructionLabel, *guideProgress, *guideNote;
@property NSButton *startButton, *stopButton, *calibrationButton;
@property NSPopUpButton *repeatPicker;
@property NSMutableArray<NSDictionary *> *guideSegments;
@property NSString *guideSessionID, *guideEventsPath;
@property LiveRecognition *live;
@property NSTask *calibrationTask;
@property NSMutableArray<NSTask *> *plotTasks;
@property NSSegmentedControl *collectionLanguage;
@property NSButton *wearingResetButton;
@property NSButton *generateChartButton, *collectionFolder;
@property NSTextField *collectionConnection;
@property ShoulderView *collectionShoulders;
@property NSString *lastCompletedCSV, *lastCompletedEvents;
@property NSString *calibrationOutputPath, *calibrationLogPath, *calibrationMessage;
@property double calibrationStartedAt;

@property NSButton *liveButton;
@property NSDictionary *liveState;
@property NSDictionary *phoneState;
@property GesturePhoneGate *gestureGate;
@property NSString *gestureCommand;
@property NSUserDefaults *phonePreferences;
@property LiveWindowController *liveWindowController;
@end

@implementation Receiver {
  FILE *_csv;
  uint64_t _counts[2], _missing[2];
  uint16_t _previousSequence[2];
  BOOL _seen[2], _subscribed;
  double _lastCSVFlush;
  double _lastPacketMono[2], _healthySince, _clockOffset, _sessionClockOffset, _wallOffset;
  double _lastSampleMono[2];
  id _streamActivity;
  FILE *_guideEvents;
  BOOL _terminating;
  int _serialFD;
  NSString *_serialPath;
  NSMutableData *_serialBuffer;
  double _nextSerialTry;
  NSUInteger _portIndex, _sensorMask;
  double _probeDeadline;
  struct termios _savedOptions;
  uint32_t _lastUSBMillis;
  BOOL _usbReceived;
  BOOL _startLiveWhenReady;
  double _phoneReceivedAt, _lastPhoneRequest;
  BOOL _gestureArmPending, _gestureRequestPending, _gestureControlRequested;
  double _gestureRequestAt;
  NSInteger _gesturePhoneGeneration;
}
- (void)event:(NSString *)message {
  NSString *line = [NSString stringWithFormat:@"%@ %@\n", NSDate.date, message];
  NSFileHandle *handle =
      [NSFileHandle fileHandleForWritingAtPath:[self.logDirectory
                                                   stringByAppendingPathComponent:@"receiver.log"]];
  [handle seekToEndOfFile];
  [handle writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
  [handle closeFile];
}
- (NSTextField *)text:(NSString *)text size:(CGFloat)size {
  NSTextField *label = [NSTextField wrappingLabelWithString:text];
  label.font = [NSFont systemFontOfSize:size];
  label.translatesAutoresizingMaskIntoConstraints = NO;
  return label;
}
- (NSStackView *)stack:(NSArray<NSView *> *)views vertical:(BOOL)vertical {
  NSStackView *stack = [NSStackView stackViewWithViews:views];
  stack.orientation = vertical ? NSUserInterfaceLayoutOrientationVertical
                               : NSUserInterfaceLayoutOrientationHorizontal;
  stack.alignment = vertical ? NSLayoutAttributeLeading : NSLayoutAttributeCenterY;
  stack.distribution = NSStackViewDistributionFill;
  stack.spacing = 10;
  stack.translatesAutoresizingMaskIntoConstraints = NO;
  return stack;
}
- (void)buildWindow {
  self.window = [[NSWindow alloc]
      initWithContentRect:NSMakeRect(0, 0, 1080, 830)
                styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                          NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                  backing:NSBackingStoreBuffered
                    defer:NO];
  self.window.contentMinSize = NSMakeSize(960, 720);
  self.window.title = @"StitchSense USB — 动作采集";
  self.startButton = [NSButton buttonWithTitle:@"开始" target:self action:@selector(startGuide:)];
  self.startButton.bezelStyle = NSBezelStyleRounded;
  self.startButton.enabled = NO;
  self.calibrationButton = [NSButton buttonWithTitle:@"佩戴校准"
                                              target:self
                                              action:@selector(startGuide:)];
  self.calibrationButton.enabled = NO;
  self.calibrationButton.toolTip =
      @"约 32 秒：静止，然后左肩、右肩、双肩各 3 次。单独保存校准记录。";
  self.stopButton = [NSButton buttonWithTitle:@"停止" target:self action:@selector(stopGuide:)];
  self.stopButton.enabled = NO;
  self.repeatPicker = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
  [self.repeatPicker addItemsWithTitles:@[ @"每个动作 1 次", @"每个动作 3 次", @"每个动作 5 次" ]];
  NSInteger savedRepeats = [NSUserDefaults.standardUserDefaults integerForKey:@"GuideRepeats"];
  [self.repeatPicker selectItemAtIndex:savedRepeats == 1 ? 0 : savedRepeats == 5 ? 2 : 1];
  self.repeatPicker.target = self;
  self.repeatPicker.action = @selector(repeatsChanged:);
  [self repeatsChanged:nil];
  self.guideProgress = [self text:@"" size:13];
  self.liveButton = [NSButton buttonWithTitle:@"Open Live"
                                       target:self
                                       action:@selector(showLiveWindow:)];
  self.liveButton.enabled = NO;
  self.liveButton.toolTip = @"Open the separate Live gesture window.";
  self.instructionLabel = [self text:@"等待传感器…" size:32];
  self.instructionLabel.font = [NSFont systemFontOfSize:32 weight:NSFontWeightSemibold];
  self.guideNote = [self text:@"左右以你自己为准。" size:12];
  [self buildSimpleCollection];
  NSRect visible = NSScreen.mainScreen.visibleFrame;
  if (self.window.frame.size.height > visible.size.height) {
    NSRect frame = self.window.frame;
    frame.size.height = visible.size.height;
    [self.window setFrame:frame display:NO];
  }
  [self.window center];
  [self.window makeKeyAndOrderFront:nil];
  [NSApp activateIgnoringOtherApps:YES];
}
- (BOOL)collectionEnglish {
  return self.collectionLanguage.selectedSegment == 1;
}
- (NSString *)collectionText:(NSString *)zh english:(NSString *)en {
  return [self collectionEnglish] ? en : zh;
}
- (void)collectionLanguageChanged:(id)sender {
  [NSUserDefaults.standardUserDefaults setBool:[self collectionEnglish]
                                        forKey:@"CollectionEnglish"];
  [self refreshCollectionAt:NSProcessInfo.processInfo.systemUptime];
}
- (void)buildSimpleCollection {
  self.window.contentMinSize = NSMakeSize(640, 650);
  [self.window setContentSize:NSMakeSize(680, 710)];
  self.window.contentView = [[LiveCanvasView alloc] initWithFrame:self.window.contentView.bounds];
  self.collectionLanguage =
      [NSSegmentedControl segmentedControlWithLabels:@[ @"中文", @"EN" ]
                                        trackingMode:NSSegmentSwitchTrackingSelectOne
                                              target:self
                                              action:@selector(collectionLanguageChanged:)];
  self.collectionLanguage.controlSize = NSControlSizeSmall;
  self.collectionLanguage.font = [NSFont systemFontOfSize:11];
  self.collectionLanguage.selectedSegment =
      [NSUserDefaults.standardUserDefaults boolForKey:@"CollectionEnglish"] ? 1 : 0;
  self.collectionLanguage.target = self;
  self.collectionLanguage.action = @selector(collectionLanguageChanged:);
  self.collectionShoulders = [ShoulderView new];
  self.collectionShoulders.translatesAutoresizingMaskIntoConstraints = NO;
  self.collectionConnection = [self text:@"" size:12];
  self.collectionConnection.textColor = NSColor.secondaryLabelColor;
  self.generateChartButton = [NSButton buttonWithTitle:@"生成图表"
                                                target:self
                                                action:@selector(generateSessionPlot)];
  self.collectionFolder = [NSButton buttonWithTitle:@"记录文件夹"
                                             target:self
                                             action:@selector(openLogs:)];
  self.lastCompletedCSV = [NSUserDefaults.standardUserDefaults stringForKey:@"LastCompletedCSV"];
  self.lastCompletedEvents =
      [NSUserDefaults.standardUserDefaults stringForKey:@"LastCompletedEvents"];
  NSStackView *buttons = [self stack:@[ self.startButton, self.stopButton, self.repeatPicker ]
                            vertical:NO];
  self.wearingResetButton = [NSButton buttonWithTitle:@"重新穿戴"
                                               target:self
                                               action:@selector(resetLive:)];
  self.collectionFolder.image = [NSImage imageWithSystemSymbolName:@"folder"
                                          accessibilityDescription:@"Recordings"];
  self.liveButton.image = [NSImage imageWithSystemSymbolName:@"waveform.path"
                                    accessibilityDescription:@"Live"];
  for (NSButton *button in @[ self.collectionFolder, self.liveButton ]) {
    button.title = @"";
    button.imagePosition = NSImageOnly;
    button.bordered = NO;
    button.controlSize = NSControlSizeSmall;
    [button.widthAnchor constraintEqualToConstant:30].active = YES;
    [button.heightAnchor constraintEqualToConstant:28].active = YES;
  }
  NSStackView *topTools = [self stack:@[ self.collectionFolder, self.liveButton ] vertical:NO];
  [self.window.contentView addSubview:topTools];
  self.collectionLanguage.translatesAutoresizingMaskIntoConstraints = NO;
  [self.window.contentView addSubview:self.collectionLanguage];
  [NSLayoutConstraint activateConstraints:@[
    [topTools.trailingAnchor constraintEqualToAnchor:self.window.contentView.trailingAnchor
                                            constant:-20],
    [topTools.topAnchor constraintEqualToAnchor:self.window.contentView.topAnchor constant:12],
    [self.collectionLanguage.leadingAnchor
        constraintEqualToAnchor:self.window.contentView.leadingAnchor
                       constant:20],
    [self.collectionLanguage.bottomAnchor
        constraintEqualToAnchor:self.window.contentView.bottomAnchor
                       constant:-16]
  ]];
  NSStackView *extra =
      [self stack:@[ self.generateChartButton, self.calibrationButton, self.wearingResetButton ]
          vertical:NO];
  NSStackView *root = [self stack:@[
    self.instructionLabel, self.guideNote, self.collectionShoulders, self.guideProgress,
    self.collectionConnection, buttons, extra
  ]
                         vertical:YES];
  root.alignment = NSLayoutAttributeCenterX;
  root.spacing = 16;
  for (NSTextField *label in
       @[ self.instructionLabel, self.guideNote, self.guideProgress, self.collectionConnection ])
    label.alignment = NSTextAlignmentCenter;
  self.instructionLabel.font = [NSFont systemFontOfSize:32 weight:NSFontWeightSemibold];
  self.guideNote.textColor = NSColor.secondaryLabelColor;
  [self.window.contentView addSubview:root];
  [NSLayoutConstraint activateConstraints:@[
    [root.leadingAnchor constraintEqualToAnchor:self.window.contentView.leadingAnchor constant:28],
    [root.trailingAnchor constraintEqualToAnchor:self.window.contentView.trailingAnchor
                                        constant:-28],
    [root.topAnchor constraintEqualToAnchor:self.window.contentView.topAnchor constant:56],
    [root.bottomAnchor constraintEqualToAnchor:self.window.contentView.bottomAnchor constant:-56],
    [self.collectionShoulders.widthAnchor constraintEqualToAnchor:root.widthAnchor],
    [self.collectionShoulders.heightAnchor constraintGreaterThanOrEqualToConstant:200],
    [self.instructionLabel.widthAnchor constraintEqualToAnchor:root.widthAnchor],
    [self.instructionLabel.heightAnchor constraintEqualToConstant:50],
    [self.guideNote.widthAnchor constraintEqualToAnchor:root.widthAnchor],
    [self.guideNote.heightAnchor constraintEqualToConstant:32]
  ]];
  [self refreshCollectionAt:NSProcessInfo.processInfo.systemUptime];
}
- (void)refreshCollectionAt:(double)now {
  if (!self.collectionLanguage)
    return;
  BOOL en = [self collectionEnglish], running = [self.guide.state isEqual:@"running"];
  self.window.title = en ? @"StitchSense · Data Collection" : @"StitchSense · 数据采集";
  self.startButton.title = en ? @"Start" : @"开始";
  self.stopButton.title = en ? @"Stop" : @"停止";
  self.calibrationButton.toolTip =
      (en ? @"Rest for five seconds, then left, right and both shoulders three times each."
                : @"静止五秒，然后左肩、右肩、双肩各三次。");
  self.calibrationButton.title = en ? @"Calibrate" : @"佩戴校准";
  self.wearingResetButton.title = en ? @"New wearing" : @"重新穿戴";
  self.wearingResetButton.enabled = !running && !self.calibrationTask;
  self.liveButton.title = @"";
  self.collectionFolder.title = @"";
  self.liveButton.imagePosition = NSImageOnly;
  self.collectionFolder.imagePosition = NSImageOnly;
  self.liveButton.toolTip = en ? @"Live" : @"实时识别";
  self.collectionFolder.toolTip = en ? @"Recordings" : @"记录文件夹";
  [self.collectionFolder setAccessibilityLabel:self.collectionFolder.toolTip];
  [self.liveButton setAccessibilityLabel:self.liveButton.toolTip];
  self.generateChartButton.title = self.plotTasks.count ? (en ? @"Generating…" : @"生成中…")
                                                        : (en ? @"Generate charts" : @"生成图表");
  self.generateChartButton.toolTip = en ? @"Generate charts for the last completed collection."
                                        : @"为最近完整录制的一轮生成图表。";
  self.generateChartButton.enabled =
      !running && !self.plotTasks.count && self.lastCompletedCSV.length &&
      [NSFileManager.defaultManager fileExistsAtPath:self.lastCompletedCSV] &&
      [NSFileManager.defaultManager fileExistsAtPath:self.lastCompletedEvents];
  self.collectionLanguage.enabled = !running && !self.calibrationTask;
  self.repeatPicker.enabled = !running && !self.calibrationTask && !self.live.enabled;
  NSArray *counts = @[ @1, @3, @5 ];
  for (NSInteger i = 0; i < 3; i++)
    [self.repeatPicker itemAtIndex:i].title =
        [NSString stringWithFormat:en ? @"%@ per gesture" : @"每个动作 %@ 次", counts[i]];
  self.collectionConnection.stringValue =
      [self streamsFreshAt:now] ? (en ? @"Both sensors connected" : @"两块传感器已连接") : @"";
  self.instructionLabel.textColor = NSColor.labelColor;
  self.collectionShoulders.chinese = !en;
  self.collectionShoulders.gesture = @"";
  if (running) {
    NSDictionary *step = self.guide.currentStep;
    NSString *phase = step[@"phase"];
    self.guideProgress.stringValue =
        [NSString stringWithFormat:en ? @"%.0f s" : @"%.0f 秒", ceil([self.guide remainingAt:now])];
    self.guideNote.stringValue = @"";
    if ([phase isEqual:@"action"]) {
      self.instructionLabel.textColor = NSColor.systemPurpleColor;
      self.instructionLabel.stringValue =
          [NSString stringWithFormat:@"%@ %@/%@", GestureName(step[@"gesture"], en), step[@"trial"],
                                     step[@"repeats"]];
      self.collectionShoulders.gesture = step[@"gesture"];
    } else if ([phase isEqual:@"rest"]) {
      self.instructionLabel.stringValue = en ? @"Relax" : @"放松";
      NSInteger next = self.guide.index + 1;
      if (next < (NSInteger)self.guide.steps.count) {
        NSDictionary *n = self.guide.steps[next];
        self.guideNote.stringValue =
            [NSString stringWithFormat:en ? @"Next: %@ %@/%@" : @"下一个：%@ %@/%@",
                                       GestureName(n[@"gesture"], en), n[@"trial"], n[@"repeats"]];
      }
    } else
      self.instructionLabel.stringValue = en ? @"Stand still" : @"站好，放松";
  } else if ([self.guide.state isEqual:@"completed"]) {
    BOOL calibration = [self.guide.mode isEqual:@"wearing_calibration"];
    self.instructionLabel.stringValue =
        calibration
            ? (self.calibrationTask                  ? (en ? @"Checking…" : @"检查中…")
               : self.live.wearingProfilePath.length ? (en ? @"Calibration ready" : @"校准完成")
                                                     : (en ? @"Incomplete" : @"未完成"))
            : (en ? @"Saved" : @"已保存");
    self.guideProgress.stringValue = [NSString stringWithFormat:@"%ld/%ld", (long)self.guide.gestureCount,
                                                     (long)self.guide.gestureCount];
    self.guideNote.stringValue = calibration ? @""
                                             : (en ? @"Generate charts when you want to review."
                                                   : @"需要查看时，点击生成图表。");
  } else if ([self.guide.state isEqual:@"stopped"]) {
    self.instructionLabel.stringValue = [self.guide.stopReason isEqual:@"signal_lost"]
                                            ? (en ? @"Sensor disconnected" : @"传感器连接中断")
                                            : (en ? @"Stopped" : @"已停止");
    self.guideNote.stringValue = en ? @"Partial recording saved." : @"已保存未完成的记录。";
    self.guideProgress.stringValue = en ? @"Incomplete" : @"本轮未完成";
  } else {
    self.instructionLabel.stringValue = self.startButton.enabled
                                            ? (en ? @"Ready" : @"准备就绪")
                                            : (en ? @"Waiting for sensors" : @"等待传感器");
    self.guideNote.stringValue = en ? @"Left and right are your own." : @"左右以你自己为准。";
    self.guideProgress.stringValue = @"";
  }
  if (!running && !self.calibrationTask && !self.live.wearingProfilePath.length &&
      [self.guide.state isEqual:@"idle"]) {
    self.guideNote.stringValue = @"";
    if ([self streamsFreshAt:now])
      self.instructionLabel.stringValue = en ? @"Calibrate first" : @"请先校准";
  }
  [self.collectionShoulders setNeedsDisplay:YES];
}
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
  NSString *root = NSBundle.mainBundle.bundlePath.stringByDeletingLastPathComponent
                       .stringByDeletingLastPathComponent;
  self.logDirectory = [root stringByAppendingPathComponent:@"logs"];
  [NSFileManager.defaultManager createDirectoryAtPath:self.logDirectory
                          withIntermediateDirectories:YES
                                           attributes:nil
                                                error:nil];
  NSString *eventPath = [self.logDirectory stringByAppendingPathComponent:@"receiver.log"];
  if (![NSFileManager.defaultManager fileExistsAtPath:eventPath])
    [NSFileManager.defaultManager createFileAtPath:eventPath contents:nil attributes:nil];
  self.guide = [GuideProtocol new];
  self.guideSegments = [NSMutableArray array];
  self.guideSessionID = @"";
  _clockOffset = DBL_MAX;
  self.live = [LiveRecognition new];
  self.liveState = @{};
  self.gestureGate = [GesturePhoneGate new];
  self.phonePreferences = NSUserDefaults.standardUserDefaults;
  self.live.wearingProfilePath = nil;
  [self restoreGesturePhonePreference];
  _startLiveWhenReady = _gestureControlRequested;
  _serialFD = -1;
  _serialBuffer = [NSMutableData data];
  [self buildWindow];
  NSMenu *menu = [[NSMenu alloc] init];
  NSMenuItem *appItem = [[NSMenuItem alloc] init];
  [menu addItem:appItem];
  NSMenu *appMenu = [[NSMenu alloc] init];
  [appMenu addItemWithTitle:@"退出" action:@selector(terminate:) keyEquivalent:@"q"];
  appItem.submenu = appMenu;
  NSApp.mainMenu = menu;
  self.timer = [NSTimer timerWithTimeInterval:0.1
                                       target:self
                                     selector:@selector(refresh:)
                                     userInfo:nil
                                      repeats:YES];
  [NSRunLoop.mainRunLoop addTimer:self.timer forMode:NSRunLoopCommonModes];
  [self event:@"STARTED"];
  if ([self.phonePreferences boolForKey:@"ShowLiveWindow"])
    [self showLiveWindow:nil];
}
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
  _terminating = YES;
  return NSTerminateNow;
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
  return YES;
}
- (void)applicationWillTerminate:(NSNotification *)notification {
  _terminating = YES;
  [self stopGesturePhone:@"程序关闭"];
  [self.live stop];
  if (self.calibrationTask.running)
    [self.calibrationTask terminate];
  if ([self.guide.state isEqual:@"running"]) {
    [self.guide stopWithReason:@"app_closed"];
    [self finishGuideAt:NSProcessInfo.processInfo.systemUptime];
  }
  [self releasePort];
  if (_csv) {
    fclose(_csv);
    _csv = NULL;
  }
  if (_streamActivity) {
    [NSProcessInfo.processInfo endActivity:_streamActivity];
    _streamActivity = nil;
  }
  [self event:@"STOPPED"];
}
- (void)openLogs:(id)sender {
  [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:self.logDirectory]];
}
- (BOOL)requestPhoneCommand:(NSString *)command source:(NSString *)source {
  double now = NSProcessInfo.processInfo.systemUptime;
  if (!_subscribed || !PhoneReady(self.phoneState, now, _phoneReceivedAt, _serialFD) ||
      (_lastPhoneRequest > 0 && now - _lastPhoneRequest < 1.5))
    return NO;
  if (!PhoneSupportsCommand(self.phoneState, command))
    return NO;
  NSData *request =
      [[command stringByAppendingString:@"\n"] dataUsingEncoding:NSASCIIStringEncoding];

  ssize_t count = write(_serialFD, request.bytes, request.length);
  _lastPhoneRequest = now;
  if (count != (ssize_t)request.length) {

    [self closeUSB:@"phone command write incomplete"];
    return NO;
  }
  [self event:[NSString
                  stringWithFormat:
                      @"PHONE_COMMAND command=%@ source=%@ requested; phone action not confirmed",
                      command, source]];
  return YES;
}
- (void)restoreGesturePhonePreference {
  _gestureControlRequested =
      [self.phonePreferences boolForKey:GesturePhoneRequestedKey];
}
- (void)stopGesturePhone:(NSString *)reason {
  // Suspend dispatch, but only the user's switch changes the saved choice.
  if (self.gestureGate.enabled || _gestureArmPending || _gestureRequestPending)
    [self event:[NSString stringWithFormat:@"%@ %@",
                                           _gestureControlRequested ? @"GESTURE_CONTROL_PAUSED"
                                                                    : @"GESTURE_CONTROL_OFF",
                                           reason]];
  [self.gestureGate stop:reason];
  _gestureArmPending = NO;
  _gestureRequestPending = NO;
  self.gestureCommand = nil;
}
- (void)toggleGesturePhone:(id)sender {
  _gestureControlRequested = !_gestureControlRequested;
  [self.phonePreferences setBool:_gestureControlRequested forKey:GesturePhoneRequestedKey];
  [self stopGesturePhone:_gestureControlRequested ? @"已保留开启状态，等待识别和连接就绪"
                                                  : @"手势控制已关闭"];
  [self event:_gestureControlRequested ? @"GESTURE_CONTROL_SELECTED on"
                                       : @"GESTURE_CONTROL_SELECTED off"];
  if (_gestureControlRequested && !self.live.enabled && ![self.guide.state isEqual:@"running"]) {
    _startLiveWhenReady = YES;
    if ([self streamsFreshAt:NSProcessInfo.processInfo.systemUptime])
      [self toggleLive:nil];
  }
}
- (void)updateGesturePhone {
  double mono = NSProcessInfo.processInfo.systemUptime, now = NSDate.date.timeIntervalSince1970;
  BOOL fresh = [self streamsFreshAt:mono];
  BOOL active = self.gestureGate.enabled || _gestureArmPending;
  if (active && (!_gestureControlRequested || !fresh || !self.live.enabled ||
                 [self.guide.state isEqual:@"running"] ||
                 !PhoneLinkReady(self.phoneState, mono, _phoneReceivedAt, _serialFD) ||
                 [self.phoneState[@"generation"] integerValue] != _gesturePhoneGeneration)) {
    [self stopGesturePhone:@"等待连接和识别恢复，开关保持开启"];
  }
  if (_gestureControlRequested && !self.gestureGate.enabled && !_gestureArmPending && fresh &&
      self.live.enabled && ![self.guide.state isEqual:@"running"] &&
      [self.phoneState[@"firmware"] integerValue] >= 3 &&
      PhoneReady(self.phoneState, mono, _phoneReceivedAt, _serialFD) &&
      ![self.liveState[@"state"] isEqual:@"error"]) {
    _gestureArmPending = YES;
    _gesturePhoneGeneration = [self.phoneState[@"generation"] integerValue];
    [self event:@"GESTURE_CONTROL_RESUMING; waiting for resting baseline"];
  }
  if (_gestureArmPending) {
    if ([self.liveState[@"state"] isEqual:@"error"]) {
      [self stopGesturePhone:@"等待识别恢复，开关保持开启"];
    } else if ([self.gestureGate arm:self.liveState now:now]) {
      _gestureArmPending = NO;
      [self event:[NSString
                      stringWithFormat:@"GESTURE_CONTROL_ON token=%@ after_index=%ld",
                                       self.gestureGate.token, (long)self.gestureGate.seen]];
    }
  }
  if (self.gestureGate.enabled) {
    if (_gestureRequestPending && now - _gestureRequestAt > 2) {
      [self stopGesturePhone:@"未收到板子回复，等待恢复；此指令不会重发"];
    } else {
      NSString *command = [self.gestureGate commandFor:self.liveState now:now sensorsFresh:fresh];
      if (!self.gestureGate.enabled) {
        [self stopGesturePhone:self.gestureGate.reason];
      } else if (command) {
        if ([command isEqual:@"answer"] && !PhoneSupportsCommand(self.phoneState, command)) {
          [self event:@"PHONE_COMMAND answer=skipped; no current verified incoming call; no "
                      @"deferred action"];
        } else if (_gestureRequestPending ||
                   ![self requestPhoneCommand:command
                                       source:LiveLastResult(self.liveState)[@"prediction"]]) {
          [self stopGesturePhone:@"此动作未发送，就绪后自动恢复"];
        } else {
          self.gestureCommand = command;
          _gestureRequestPending = YES;
          _gestureRequestAt = now;
        }
      }
    }
  }
}
- (void)newRecording {
  if ([self.guide.state isEqual:@"running"] || self.live.enabled)
    return;
  if (_csv) {
    fclose(_csv);
    _csv = NULL;
  }
  NSString *name =
      [NSString stringWithFormat:@"motion-%.0f.csv", NSDate.date.timeIntervalSince1970 * 1000];
  self.csvPath = [self.logDirectory stringByAppendingPathComponent:name];
  _csv = fopen(self.csvPath.fileSystemRepresentation, "w");
  if (!_csv) {
    [self event:@"FILE_ERROR"];
    return;
  }
  fprintf(_csv, "host_unix_ms,device_ms,address,sequence,label,ax_g,ay_g,az_g,gx_dps,gy_dps,gz_dps,"
                "missing_before,session_id,prompt_phase,prompt_gesture,trial,prompt_index,"
                "estimated_sample_host_ms,label_source\n");
  fflush(_csv);
  memset(_counts, 0, sizeof(_counts));
  memset(_missing, 0, sizeof(_missing));
  memset(_seen, 0, sizeof(_seen));
  [self.guideSegments removeAllObjects];
  self.guideSessionID = @"";
  self.recordingLabel = @"unlabeled";
  [self event:[@"RECORDING " stringByAppendingString:self.csvPath]];
}
- (BOOL)streamsFreshAt:(double)now {
  return _subscribed && StreamTimely(now, _lastPacketMono[0], _lastSampleMono[0]) &&
         StreamTimely(now, _lastPacketMono[1], _lastSampleMono[1]);
}
- (void)writeGuideEvent:(NSDictionary *)entry {
  if (!_guideEvents)
    return;
  NSData *data = [NSJSONSerialization dataWithJSONObject:entry
                                                 options:NSJSONWritingSortedKeys
                                                   error:nil];
  if (data) {
    fwrite(data.bytes, 1, data.length, _guideEvents);
    fputc('\n', _guideEvents);
    fflush(_guideEvents);
  }
}
- (void)addGuideSegment:(NSDictionary *)segment at:(double)now {
  NSMutableDictionary *entry = [segment mutableCopy];
  entry[@"host_monotonic_s"] = @(now);
  entry[@"host_unix_ms"] = @((now + _wallOffset) * 1000);
  entry[@"estimated_device_ms"] = @((now - _sessionClockOffset) * 1000);
  entry[@"session_id"] = self.guideSessionID;
  entry[@"label_source"] = @"prompt_estimate";
  [self.guideSegments addObject:entry];
  [self writeGuideEvent:entry];
}
- (void)beginGuideStepAt:(double)now {
  NSMutableDictionary *entry = [self.guide.currentStep mutableCopy];
  entry[@"event"] = @"prompt";
  entry[@"prompt_index"] = @(self.guide.index);
  [self addGuideSegment:entry at:now];
}
- (void)repeatsChanged:(id)sender {
  NSInteger repeats = self.repeatPicker.indexOfSelectedItem == 0   ? 1
                      : self.repeatPicker.indexOfSelectedItem == 1 ? 3
                                                                   : 5;
  [NSUserDefaults.standardUserDefaults setInteger:repeats forKey:@"GuideRepeats"];
}
- (void)startGuide:(id)sender {
  BOOL calibration = sender == self.calibrationButton;
  if (!calibration && !self.live.wearingProfilePath.length) {
    self.instructionLabel.stringValue = [self collectionText:@"请先完成本次穿戴校准"
                                                     english:@"Calibrate for this wearing first."];
    return;
  }
  double now = NSProcessInfo.processInfo.systemUptime;
  if (self.calibrationTask || self.live.enabled || [self.guide.state isEqual:@"running"] ||
      ![self streamsFreshAt:now] || !_healthySince || now - _healthySince < 2 ||
      _clockOffset == DBL_MAX)
    return;
  [self newRecording];
  if (!_csv)
    return;
  self.guideEventsPath =
      [self.csvPath.stringByDeletingPathExtension stringByAppendingString:@".events.jsonl"];
  _guideEvents = fopen(self.guideEventsPath.fileSystemRepresentation, "w");
  if (!_guideEvents) {
    self.instructionLabel.stringValue = @"无法保存动作提示记录，请检查记录文件夹。";
    return;
  }
  self.guideSessionID = NSUUID.UUID.UUIDString;
  _sessionClockOffset = _clockOffset;
  _wallOffset = NSDate.date.timeIntervalSince1970 - now;
  NSInteger repeats = self.repeatPicker.indexOfSelectedItem == 0   ? 1
                      : self.repeatPicker.indexOfSelectedItem == 1 ? 3
                                                                   : 5;
  if (calibration) {
    self.calibrationMessage = nil;
    self.live.wearingProfilePath = nil;
    repeats = 3;
    [self.guide startCalibrationAt:now];
  } else
    [self.guide startAt:now repeats:repeats];
  [self writeGuideEvent:@{
    @"event" : @"session_start",
    @"session_id" : self.guideSessionID,
    @"csv" : self.csvPath,
    @"calibration_kind" : @"motion",
    @"repeats" : @(repeats),
    @"display_language" : self.collectionLanguage.selectedSegment == 1 ? @"en" : @"zh",
    @"mode" : self.guide.mode,
    @"timing_profile" : calibration ? @"wearing-calibration-v2-no-prepare"
                                : @"quick-v2-no-prepare",
    @"planned_duration_s" : @(self.guide.plannedDuration),
    @"clock_offset_s" : @(_sessionClockOffset),
    @"host_unix_ms" : @((now + _wallOffset) * 1000),
    @"annotation" :
        @"Requested motion only; actual participant motion is not verified. Device-to-host "
        @"alignment is an estimate based on minimum observed receive delay.",
    @"steps" : self.guide.steps
  }];
  [self beginGuideStepAt:now];
  self.repeatPicker.enabled = NO;
  self.startButton.enabled = NO;
  self.calibrationButton.enabled = NO;
  self.stopButton.enabled = YES;
  [self event:[@"GUIDE_STARTED " stringByAppendingString:self.guideSessionID]];
}
- (void)stopGuide:(id)sender {
  [self.guide stopWithReason:@"manual_stop"];
  [self finishGuideAt:NSProcessInfo.processInfo.systemUptime];
}
- (void)finishGuideAt:(double)now {
  if (!_guideEvents)
    return;
  [self addGuideSegment:@{
    @"event" : @"session_end",
    @"phase" : self.guide.state,
    @"gesture" : @"none",
    @"name" : @"结束",
    @"trial" : @0,
    @"prompt_index" : @(self.guide.index),
    @"reason" : self.guide.stopReason,
    @"counts" : @[ @(_counts[0]), @(_counts[1]) ],
    @"missing" : @[ @(_missing[0]), @(_missing[1]) ]
  }
                     at:now];
  fclose(_guideEvents);
  _guideEvents = NULL;
  if (_csv)
    fflush(_csv);
  self.recordingLabel = @"unlabeled";
  self.repeatPicker.enabled = YES;
  self.stopButton.enabled = NO;
  [self event:[NSString stringWithFormat:@"GUIDE_%@ %@", self.guide.state, self.guide.stopReason]];
  if ([self.guide.state isEqual:@"completed"] &&
      ![self.guide.mode isEqual:@"wearing_calibration"]) {
    self.lastCompletedCSV = [self.csvPath copy];
    self.lastCompletedEvents = [self.guideEventsPath copy];
    [NSUserDefaults.standardUserDefaults setObject:self.lastCompletedCSV
                                            forKey:@"LastCompletedCSV"];
    [NSUserDefaults.standardUserDefaults setObject:self.lastCompletedEvents
                                            forKey:@"LastCompletedEvents"];
  }
  if ([self.guide.mode isEqual:@"wearing_calibration"]) {
    if ([self.guide.state isEqual:@"completed"] && !_terminating)
      [self buildWearingCalibration];
    else
      self.calibrationMessage = @"Calibration stopped. Press Calibrate to retry.";
  }
}
- (void)generateSessionPlot {
  // Capture this completed session before another recording can change paths.
  if (!self.lastCompletedCSV.length || self.plotTasks.count ||
      [self.guide.state isEqual:@"running"])
    return;
  NSString *csv = [self.lastCompletedCSV copy], *events = [self.lastCompletedEvents copy];
  NSString *report = [csv.stringByDeletingPathExtension stringByAppendingString:@".charts.html"];
  NSString *log = [csv.stringByDeletingPathExtension stringByAppendingString:@".charts.log"];
  [NSFileManager.defaultManager createFileAtPath:log contents:nil attributes:nil];
  NSFileHandle *output = [NSFileHandle fileHandleForWritingAtPath:log];
  if (!output) {
    [self event:@"CHART_FAILED Unable to create chart log."];
    return;
  }
  NSTask *task = [NSTask new];
  task.executableURL = [NSURL fileURLWithPath:ReceiverPython(self.logDirectory)];
  task.arguments = @[
    [self.logDirectory.stringByDeletingLastPathComponent
        stringByAppendingPathComponent:@"session.py"], @"plot",
    @"--csv", csv, @"--events", events, @"--output", report
  ];
  task.standardOutput = output;
  task.standardError = output;
  __weak Receiver *weakSelf = self;
  task.terminationHandler = ^(NSTask *finished) {
    dispatch_async(dispatch_get_main_queue(), ^{
      Receiver *receiver = weakSelf;
      if (!receiver)
        return;
      [receiver.plotTasks removeObject:finished];
      if (finished.terminationStatus == 0 &&
          [NSFileManager.defaultManager fileExistsAtPath:report]) {
        [receiver event:[@"CHART_SAVED " stringByAppendingString:report]];
        if (!receiver->_terminating)
          [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:report]];
      } else {
        [receiver event:[@"CHART_FAILED See " stringByAppendingString:log]];
        if (!receiver->_terminating) {
          NSAlert *alert = [NSAlert new];
          alert.messageText = @"Recording saved; chart could not be generated.";
          alert.informativeText = [@"Details: " stringByAppendingString:log];
          [alert beginSheetModalForWindow:receiver.window completionHandler:nil];
        }
      }
    });
  };
  if (!self.plotTasks)
    self.plotTasks = [NSMutableArray array];
  [self.plotTasks addObject:task];
  NSError *error = nil;
  if (![task launchAndReturnError:&error]) {
    [self.plotTasks removeObject:task];
    [self event:[@"CHART_FAILED " stringByAppendingString:error.localizedDescription]];
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"Recording saved; chart could not start.";
    alert.informativeText = error.localizedDescription;
    [alert beginSheetModalForWindow:self.window completionHandler:nil];
  } else
    [self event:@"CHART_GENERATING"];
  [output closeFile];
}
- (void)calibrateFromLive:(id)sender {
  if (self.calibrationTask)
    return;
  if ([self.guide.state isEqual:@"running"]) {
    [self stopGuide:nil];
    return;
  }
  if (!self.calibrationButton.enabled && !self.live.enabled)
    return;
  _startLiveWhenReady = NO;
  if (self.live.enabled)
    [self toggleLive:nil];
  [self startGuide:self.calibrationButton];
}
- (void)buildWearingCalibration {
  self.calibrationMessage = @"Checking calibration…";
  NSString *receiver = self.logDirectory.stringByDeletingLastPathComponent;
  self.calibrationOutputPath =
      [self.guideEventsPath.stringByDeletingPathExtension stringByAppendingString:@".wearing.json"];
  self.calibrationLogPath = [self.calibrationOutputPath stringByAppendingString:@".log"];
  [NSFileManager.defaultManager createFileAtPath:self.calibrationLogPath
                                        contents:nil
                                      attributes:nil];
  NSFileHandle *output = [NSFileHandle fileHandleForWritingAtPath:self.calibrationLogPath];
  NSTask *task = [NSTask new];
  task.executableURL = [NSURL fileURLWithPath:ReceiverPython(self.logDirectory)];
  task.arguments = @[
    [receiver stringByAppendingPathComponent:@"session.py"], @"calibrate", @"--csv", self.csvPath,
    @"--events", self.guideEventsPath, @"--output", self.calibrationOutputPath
  ];
  task.standardOutput = output;
  task.standardError = output;
  NSError *error = nil;
  if ([task launchAndReturnError:&error]) {
    self.calibrationTask = task;
    self.calibrationStartedAt = NSProcessInfo.processInfo.systemUptime;
  } else {
    self.calibrationMessage = @"Calibration could not start. Press Calibrate to retry.";
    [self event:error.localizedDescription];
  }
  [output closeFile];
}
- (void)pollWearingCalibration {
  if (!self.calibrationTask)
    return;
  if (self.calibrationTask.running) {
    if (NSProcessInfo.processInfo.systemUptime - self.calibrationStartedAt > 15) {
      [self.calibrationTask terminate];
      self.calibrationTask = nil;
      self.calibrationMessage = @"Calibration timed out. Press Calibrate to retry.";
    }
    return;
  }
  NSData *data = [NSData dataWithContentsOfFile:self.calibrationOutputPath];
  id profile = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
  BOOL passed =
      self.calibrationTask.terminationStatus == 0 && [profile isKindOfClass:NSDictionary.class] &&
      [profile[@"quality"] isEqual:@"passed"] && [profile[@"id"] isEqual:self.guideSessionID];
  self.calibrationTask = nil;
  if (passed) {
    self.live.wearingProfilePath = self.calibrationOutputPath;
    self.calibrationMessage = @"Calibration applied. Press Start to test.";
    [self
        event:[@"WEARING_CALIBRATION_APPLIED " stringByAppendingString:self.calibrationOutputPath]];
  } else {
    self.live.wearingProfilePath = nil;
    NSString *detail = [NSString stringWithContentsOfFile:self.calibrationLogPath
                                                 encoding:NSUTF8StringEncoding
                                                    error:nil];
    self.calibrationMessage =
        [detail hasPrefix:@"Calibration not accepted:"]
            ? [detail
                  stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]
            : @"Calibration failed. Press Calibrate to retry.";
    [self event:self.calibrationMessage];
  }
}
- (NSDictionary *)annotationAt:(double)sampleMono {
  for (NSDictionary *segment in self.guideSegments.reverseObjectEnumerator)
    if ([segment[@"host_monotonic_s"] doubleValue] <= sampleMono)
      return segment;
  return nil;
}
- (void)updateGuideAt:(double)now {
  [self pollWearingCalibration];
  BOOL fresh = [self streamsFreshAt:now];
  if (!fresh)
    _healthySince = 0;
  else if (!_healthySince)
    _healthySince = now;
  if ([self.guide tickAt:now healthy:fresh]) {
    if ([self.guide.state isEqual:@"running"])
      [self beginGuideStepAt:now];
    else
      [self finishGuideAt:now];
  }
  BOOL running = [self.guide.state isEqual:@"running"];
  self.startButton.enabled = !self.calibrationTask && !self.live.enabled && !running && fresh &&
                             _healthySince > 0 && now - _healthySince >= 2;
  self.calibrationButton.enabled = self.startButton.enabled;
  self.startButton.enabled = self.startButton.enabled && self.live.wearingProfilePath.length;
  self.liveButton.enabled = YES;
  [self refreshCollectionAt:now];
}
- (void)toggleLive:(id)sender {
  [self stopGesturePhone:_gestureControlRequested ? @"识别已暂停，手机控制设置已保留" : @""];
  self.liveState = @{};
  _startLiveWhenReady = NO;
  if (self.live.enabled) {
    [self.live stop];
    self.repeatPicker.enabled = YES;
    [self event:@"LIVE_STOPPED"];
    return;
  }
  double now = NSProcessInfo.processInfo.systemUptime;
  if (self.calibrationTask || [self.guide.state isEqual:@"running"] ||
      ![self streamsFreshAt:now])
    return;
  if (!self.live.wearingProfilePath.length) {
    self.calibrationMessage = @"Calibration required";
    [self updateLiveWindow];
    return;
  }
  [self newRecording];
  if (!_csv)
    return;
  self.calibrationMessage = nil;
  self.recordingLabel = @"live_unlabeled";
  fflush(_csv);
  if (![self.live startCSV:self.csvPath logDirectory:self.logDirectory]) {
    self.instructionLabel.stringValue = self.live.errorText;
    [self event:self.live.errorText];
    return;
  }
  self.repeatPicker.enabled = NO;
  self.startButton.enabled = NO;
  self.calibrationButton.enabled = NO;
  [self event:[@"LIVE_STARTED " stringByAppendingString:self.csvPath]];
}
- (void)resetLive:(id)sender {
  if (self.calibrationTask || [self.guide.state isEqual:@"running"])
    return;
  _startLiveWhenReady = NO;
  if (self.live.enabled)
    [self toggleLive:nil];
  [self stopGesturePhone:@"Calibration required for new wearing"];
  self.live.wearingProfilePath = nil;
  self.liveState = @{};
  self.calibrationMessage = @"Calibration required";
  self.guide = [GuideProtocol new];
  [self refreshCollectionAt:NSProcessInfo.processInfo.systemUptime];
  [self event:@"NEW_WEARING_CALIBRATION_REQUIRED"];
  [self updateLiveWindow];
}
- (void)liveLanguageChanged:(NSSegmentedControl *)sender {
  self.collectionLanguage.selectedSegment = sender.selectedSegment;
  [self collectionLanguageChanged:sender];
  [self updateLiveWindow];
}
- (void)updateLive {
  self.liveState = [self.live snapshot];
}
- (void)showLiveWindow:(id)sender {
  if ([self.guide.state isEqual:@"running"])
    return;
  if (!self.liveWindowController)
    self.liveWindowController = [[LiveWindowController alloc] initWithTarget:self];
  [self.phonePreferences setBool:YES forKey:@"ShowLiveWindow"];
  [self.liveWindowController.window setFrame:self.window.frame display:NO];
  [self.window orderOut:nil];
  [self.liveWindowController showWindow:nil];
  [self.liveWindowController.window makeKeyAndOrderFront:nil];
  if (!self.live.enabled && ![self.guide.state isEqual:@"running"]) {
    _startLiveWhenReady = YES;
    if ([self streamsFreshAt:NSProcessInfo.processInfo.systemUptime])
      [self toggleLive:nil];
  }
  [self updateLiveWindow];
}
- (void)showCollection:(id)sender {
  if (_terminating)
    return;
  _startLiveWhenReady = NO;
  if (self.live.enabled)
    [self toggleLive:nil];
  [self.phonePreferences setBool:NO forKey:@"ShowLiveWindow"];
  [self.window setFrame:self.liveWindowController.window.frame display:NO];
  [self.liveWindowController.window orderOut:nil];
  [self.window makeKeyAndOrderFront:nil];
}
- (void)updateLiveWindow {
  LiveWindowController *panel = self.liveWindowController;
  if (!panel)
    return;
  BOOL en = [self collectionEnglish];
  panel.window.title = en ? @"StitchSense · Live" : @"StitchSense · 实时识别";
  double mono = NSProcessInfo.processInfo.systemUptime;
  BOOL sensors = [self streamsFreshAt:mono];
  BOOL phone = PhoneLinkReady(self.phoneState, mono, _phoneReceivedAt, _serialFD);
  BOOL guided = [self.guide.state isEqual:@"running"];
  panel.runButton.enabled =
      !self.calibrationTask &&
      (self.live.enabled || (sensors && !guided && self.live.wearingProfilePath.length));
  panel.calibrateButton.enabled =
      !self.calibrationTask &&
      (guided || (sensors && _healthySince > 0 && mono - _healthySince >= 2));
  panel.collectionButton.enabled = !guided && !self.calibrationTask;
  panel.phoneSwitch.enabled = !guided && !self.calibrationTask;
  panel.resetButton.enabled = !guided && !self.calibrationTask;
  panel.phoneSwitch.state =
      _gestureControlRequested ? NSControlStateValueOn : NSControlStateValueOff;
  BOOL waiting = _gestureControlRequested && !self.gestureGate.enabled;
  panel.controlLabel.stringValue = waiting ? (en ? @"Phone control · waiting" : @"手机控制 · 等待中")
                                           : (en ? @"Phone control" : @"手机控制");
  NSString *phase = self.liveState[@"state"];
  NSString *gesture = nil;
  if (guided && [self.guide.mode isEqual:@"wearing_calibration"]) {
    NSDictionary *step = self.guide.currentStep;
    BOOL action = [step[@"phase"] isEqual:@"action"];
    gesture = action ? step[@"gesture"] : nil;
    panel.headline.stringValue =
        action ? [NSString stringWithFormat:@"%@ %ld/3", GestureName(gesture, en),
                                            (long)[step[@"trial"] integerValue]]
               : (en ? @"Relax" : @"放松");
    panel.hint.stringValue = action ? (en ? @"Raise, then lower." : @"耸起，然后放下。") : (en ? @"Stand still." : @"保持静止。");
  } else if (guided) {
    panel.headline.stringValue = (en ? @"Collection in progress" : @"正在采集数据");
    panel.hint.stringValue = (en ? @"Finish the recording before starting Live." : @"完成采集后再开启实时识别。");
  } else if (self.calibrationTask) {
    panel.headline.stringValue = (en ? @"Checking calibration…" : @"正在检查校准…");
    panel.hint.stringValue = (en ? @"Keep your straps in place." : @"保持肩带位置不变。");
  } else if (self.calibrationMessage.length && !self.live.enabled) {
    panel.headline.stringValue =
        self.live.wearingProfilePath.length
            ? (en ? @"Calibration ready" : @"校准完成")
            : ([self.calibrationMessage isEqual:@"Calibration required"]
                   ? (en ? @"Calibration required" : @"请先校准") : (en ? @"Incomplete" : @"未完成"));
    panel.hint.stringValue = self.live.wearingProfilePath.length ? (en ? @"Press Start to test." : @"点击开始。") : @"";
  } else if (!sensors) {
    panel.headline.stringValue = (en ? @"Waiting for sensors" : @"等待传感器");
    panel.hint.stringValue = @"";
  } else if (!self.live.wearingProfilePath.length) {
    panel.headline.stringValue = (en ? @"Calibration required" : @"请先校准");
    panel.hint.stringValue = @"";
  } else if (!self.live.enabled) {
    panel.headline.stringValue = (en ? @"Paused" : @"已暂停");
    panel.hint.stringValue = (en ? @"Press Start when you are ready." : @"准备好后点击开始。");
  } else if ([phase isEqual:@"ready"]) {
    panel.headline.stringValue = (en ? @"Ready" : @"就绪");
    panel.hint.stringValue = (en ? @"Make a gesture." : @"请做动作。");
  } else if ([phase isEqual:@"collecting"]) {
    panel.headline.stringValue = (en ? @"Reading gesture…" : @"识别中…");
    panel.hint.stringValue = (en ? @"Hold gestures for about two seconds." : @"保持动作约两秒。");
  } else if ([phase isEqual:@"release"]) {
    gesture = LiveLastResult(self.liveState)[@"prediction"];
    panel.headline.stringValue = GestureName(gesture, en);
    panel.hint.stringValue = (en ? @"Relax your shoulders." : @"放松肩膀。");
  } else if ([phase isEqual:@"error"]) {
    panel.headline.stringValue = (en ? @"Recognition interrupted" : @"识别已中断");
    panel.hint.stringValue = (en ? @"Press Reset to restart." : @"点击重新穿戴并校准。");
  } else {
    panel.headline.stringValue = (en ? @"Stand still" : @"保持静止");
    panel.hint.stringValue = (en ? @"Relax your shoulders for two seconds." : @"放松肩膀，静止两秒。");
  }
  panel.languagePicker.selectedSegment = en ? 1 : 0;
  panel.languagePicker.enabled = !guided && !self.calibrationTask;
  panel.runButton.title = self.live.enabled ? (en ? @"Pause" : @"暂停") : (en ? @"Start" : @"开始");
  panel.resetButton.title = en ? @"New wearing" : @"重新穿戴";
  panel.calibrateButton.title = guided ? (en ? @"Cancel" : @"取消") : (en ? @"Calibrate" : @"校准");
  panel.calibrateButton.toolTip = self.calibrationButton.toolTip;
  panel.collectionButton.title = @"";
  panel.collectionButton.imagePosition = NSImageOnly;
  panel.collectionButton.toolTip = en ? @"Data collection" : @"数据采集";
  [panel.collectionButton setAccessibilityLabel:panel.collectionButton.toolTip];
  panel.apronIcon.alphaValue = sensors ? 1.0 : 0.25;
  panel.phoneIcon.alphaValue = phone ? 1.0 : 0.25;
  panel.apronIcon.contentTintColor =
      sensors ? NSColor.systemTealColor : NSColor.secondaryLabelColor;
  panel.phoneIcon.contentTintColor = phone ? NSColor.systemTealColor : NSColor.secondaryLabelColor;
  panel.apronIcon.toolTip = en ? (sensors ? @"Apron connected" : @"Apron disconnected")
                               : (sensors ? @"围裙已连接" : @"围裙未连接");
  panel.phoneIcon.toolTip = en ? (phone ? @"iPhone ready" : @"iPhone not ready")
                               : (phone ? @"iPhone 已就绪" : @"iPhone 未就绪");
  [panel.apronIcon setAccessibilityLabel:panel.apronIcon.toolTip];
  [panel.phoneIcon setAccessibilityLabel:panel.phoneIcon.toolTip];
  panel.shoulders.chinese = !en;
  if (![panel.shoulders.gesture isEqual:gesture]) {
    panel.shoulders.gesture = gesture;
    panel.shoulders.needsDisplay = YES;
  }
  [panel.shoulders setAccessibilityLabel:gesture ? GestureName(gesture, en)
                                                 : (en ? @"Shoulders, viewed from behind" : @"肩部背面")];
}
- (void)beginInputStream {
  if (self.live.enabled && _gestureControlRequested)
    _startLiveWhenReady = YES;
  self.liveState = @{};
  [self stopGesturePhone:@""];
  [self.live stop];
  self.repeatPicker.enabled = YES;
  _subscribed = NO;
  memset(_seen, 0, sizeof(_seen));
  memset(_lastPacketMono, 0, sizeof(_lastPacketMono));
  _clockOffset = DBL_MAX;
  _healthySince = 0;
  memset(_lastSampleMono, 0, sizeof(_lastSampleMono));
  if (!_streamActivity)
    _streamActivity =
        [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiated
                                                     reason:@"Recording live apron sensor data"];
  [self newRecording];
}
- (void)closeUSB:(NSString *)reason {
  if (self.live.enabled && _gestureControlRequested)
    _startLiveWhenReady = YES;
  self.liveState = @{};
  [self stopGesturePhone:@"USB 已断开，等待自动恢复"];
  self.phoneState = @{};
  _phoneReceivedAt = 0;
  [self.live stop];
  self.repeatPicker.enabled = YES;
  if ([self.guide.state isEqual:@"running"]) {
    [self.guide stopWithReason:@"signal_lost"];
    [self finishGuideAt:NSProcessInfo.processInfo.systemUptime];
  }
  [self releasePort];
  _healthySince = 0;
  if (_csv) {
    fclose(_csv);
    _csv = NULL;
  }
  if (_streamActivity) {
    [NSProcessInfo.processInfo endActivity:_streamActivity];
    _streamActivity = nil;
  }
  _nextSerialTry = NSProcessInfo.processInfo.systemUptime + 2;
  [self event:[@"USB_DISCONNECTED " stringByAppendingString:reason]];
}
- (void)releasePort {
  if (_serialFD >= 0) {
    tcsetattr(_serialFD, TCSANOW, &_savedOptions);
    close(_serialFD);
    _serialFD = -1;
  }
  _subscribed = NO;
  [_serialBuffer setLength:0];
}
- (void)pollUSB {
  double now = NSProcessInfo.processInfo.systemUptime;
  if (_serialFD >= 0 && !_subscribed && now >= _probeDeadline)
    [self releasePort];
  if (_serialFD < 0) {
    if (now < _nextSerialTry)
      return;
    NSArray *ports = USBPorts();
    _nextSerialTry = now + 1;
    if (!ports.count)
      return;
    _serialPath = ports[_portIndex++ % ports.count];
    int fd = open(_serialPath.fileSystemRepresentation, O_RDWR | O_NOCTTY | O_NONBLOCK);
    if (fd < 0)
      return;
    struct termios options;
    if (ioctl(fd, TIOCEXCL) < 0 || tcgetattr(fd, &options) < 0) {
      close(fd);
      return;
    }
    _savedOptions = options;
    cfmakeraw(&options);
    cfsetispeed(&options, B115200);
    cfsetospeed(&options, B115200);
    options.c_cflag |= CLOCAL | CREAD;
    options.c_cflag &= ~(CSIZE | PARENB | CSTOPB | CRTSCTS);
    options.c_cflag |= CS8;
    options.c_cc[VMIN] = 0;
    options.c_cc[VTIME] = 0;
    if (tcsetattr(fd, TCSANOW, &options) < 0) {
      close(fd);
      return;
    }
    tcflush(fd, TCIFLUSH);
    _serialFD = fd;
    _probeDeadline = now + 5;
    _sensorMask = 0;
    _usbReceived = NO;
    [_serialBuffer setLength:0];
    self.phoneState = @{};
    _phoneReceivedAt = 0;
  }
  if (access(_serialPath.fileSystemRepresentation, F_OK) < 0) {
    [self closeUSB:@"device removed"];
    return;
  }
  uint8_t bytes[4096];

  for (int chunk = 0; chunk < 16; ++chunk) {
    ssize_t count = read(_serialFD, bytes, sizeof(bytes));
    if (count < 0) {
      if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)
        [self closeUSB:[NSString stringWithUTF8String:strerror(errno)]];
      break;
    }
    if (!count)
      break;
    [_serialBuffer appendBytes:bytes length:(NSUInteger)count];
    for (NSString *line in USBExtractLines(_serialBuffer)) {
      if ([line hasPrefix:@"# PHONE "]) {
        NSDictionary *state = ParsePhoneStatus(line);
        if (!state || [state[@"firmware"] integerValue] < 3)
          continue;
        if (!_subscribed) {
          if (_sensorMask != 3)
            continue;
          [self beginInputStream];
          _subscribed = YES;
          [self event:[@"USB_CONNECTED " stringByAppendingString:_serialPath]];
        }
        self.phoneState = state;
        _phoneReceivedAt = now;
        continue;
      }
      if (!_subscribed) {
        Sample probe;
        if (DecodeUSBLine(line, &probe))
          _sensorMask |= probe.address == 0x68 ? 1 : 2;
        continue;
      }
      if ([line hasPrefix:@"# PHONE_COMMAND "]) {
        [self event:line];
        if (_gestureRequestPending &&
            [line hasPrefix:[NSString
                                stringWithFormat:@"# PHONE_COMMAND %@=", self.gestureCommand]]) {
          _gestureRequestPending = NO;
          BOOL queued = [line hasPrefix:[NSString stringWithFormat:@"# PHONE_COMMAND %@=queued;",
                                                                    self.gestureCommand]];
          BOOL expiredCall = [self.gestureCommand isEqual:@"answer"] &&
                             [line hasPrefix:@"# PHONE_COMMAND answer=unavailable;"];
          if (!queued && !expiredCall)
            [self stopGesturePhone:@"此指令被拒绝，就绪后自动恢复"];
          self.gestureCommand = nil;
        }
        continue;
      }
      if ([line hasPrefix:@"# PHONE_EVENT disconnected"] ||
          [line hasPrefix:@"# PHONE_EVENT connected"]) {
        self.phoneState = @{};
        _phoneReceivedAt = 0;
        [self stopGesturePhone:@"蓝牙重新连接中，开关保持开启"];
      }
      if ([line hasPrefix:@"#"]) {
        [self event:line];
        continue;
      }
      Sample sample;
      if (!DecodeUSBLine(line, &sample)) {
        continue;
      }
      if (_usbReceived && sample.ms < _lastUSBMillis) {
        self.phoneState = @{};
        _phoneReceivedAt = 0;
        if ([self.guide.state isEqual:@"running"]) {
          [self.guide stopWithReason:@"signal_lost"];
          [self finishGuideAt:now];
        }
        [self event:@"USB_DEVICE_CLOCK_RESTART"];
        [self beginInputStream];
        _subscribed = YES;
      }
      _usbReceived = YES;
      _lastUSBMillis = sample.ms;
      [self receiveSample:sample];
    }
  }
}
- (void)receiveSample:(Sample)sample {
  int index = sample.address == 0x68 ? 0 : 1;
  uint16_t delta = (uint16_t)(sample.sequence - _previousSequence[index]);
  uint16_t missed = _seen[index] && delta > 1 ? delta - 1 : 0;
  if (_seen[index] && delta == 0)
    return;
  _seen[index] = YES;
  _previousSequence[index] = sample.sequence;
  _missing[index] += missed;
  ++_counts[index];
  double receivedAt = NSDate.date.timeIntervalSince1970;
  double receivedMono = NSProcessInfo.processInfo.systemUptime;
  _lastPacketMono[index] = receivedMono;
  _clockOffset = fmin(_clockOffset, receivedMono - sample.ms / 1000.0);
  _lastSampleMono[index] = sample.ms / 1000.0 + _clockOffset;
  if (missed && [self.guide.state isEqual:@"running"]) {
    [self event:[NSString stringWithFormat:@"GUIDE_PACKET_GAP address=0x%02X missing=%u",
                                           sample.address, missed]];
    [self.guide stopWithReason:@"signal_lost"];
    [self finishGuideAt:receivedMono];
  }
  if (_csv) {
    BOOL guided = self.guideSegments.count > 0;
    double estimatedMono = sample.ms / 1000.0 + (guided ? _sessionClockOffset : _clockOffset);
    NSDictionary *annotation = guided ? [self annotationAt:estimatedMono] : nil;
    NSString *phase = annotation ? annotation[@"phase"] : guided ? @"pre_start" : @"manual";
    NSString *gesture = annotation ? annotation[@"gesture"] : @"none";
    NSString *label =
        guided ? ([phase isEqual:@"action"] ? gesture : phase) : self.recordingLabel;
    fprintf(_csv,
            "%.0f,%u,0x%02X,%u,%s,%.5f,%.5f,%.5f,%.4f,%.4f,%.4f,%u,%s,%s,%s,%ld,%ld,%.0f,%s\n",
            receivedAt * 1000, sample.ms, sample.address, sample.sequence,
            CSVQuote(label).UTF8String, sample.axes[0], sample.axes[1], sample.axes[2],
            sample.axes[3], sample.axes[4], sample.axes[5], missed, self.guideSessionID.UTF8String,
            phase.UTF8String, gesture.UTF8String, (long)[annotation[@"trial"] integerValue],
            annotation ? (long)[annotation[@"prompt_index"] integerValue] : -1L,
            (estimatedMono + (guided ? _wallOffset : receivedAt - receivedMono)) * 1000,
            guided ? "prompt_estimate" : "manual");
  }
}
- (void)refresh:(NSTimer *)timer {
  [self pollUSB];
  double mono = NSProcessInfo.processInfo.systemUptime;
  [self updateGuideAt:mono];
  if (_startLiveWhenReady && !self.live.enabled && self.startButton.enabled) {
    _startLiveWhenReady = NO;
    [self toggleLive:nil];
  }
  if (_csv && (self.live.enabled || mono - _lastCSVFlush >= 1)) {
    fflush(_csv);
    _lastCSVFlush = mono;
  }
  [self updateLive];
  [self updateGesturePhone];
  [self updateLiveWindow];

}
@end

static int SelfTest(void) {
  if (![GestureCommands()[@"left_shrug"] isEqual:@"left"] ||
      ![GestureCommands()[@"right_shrug"] isEqual:@"right"] ||
      ![PhoneCommandTitle(@"left") isEqual:@"后退"] ||
      ![PhoneCommandTitle(@"right") isEqual:@"快进"])
    return 40;
  NSDictionary *phone = ParsePhoneStatus(
      @"# PHONE connected=1 encrypted=1 subscribed=1 suspended=0 protocol=1 ready=1 generation=3");
  if (!phone || !PhoneReady(phone, 100, 99, 4) || PhoneReady(phone, 103, 99, 4) ||
      PhoneReady(phone, 100, 99, -1))
    return 32;
  if (ParsePhoneStatus(@"# PHONE connected=1 ready=1") ||
      ParsePhoneStatus(@"# PHONE connected=2 encrypted=1 subscribed=1 suspended=0 protocol=1 "
                       @"ready=1 generation=3"))
    return 33;
  NSMutableDictionary *suspended = [phone mutableCopy];
  suspended[@"suspended"] = @1;
  if (PhoneReady(suspended, 100, 99, 4))
    return 34;
  puts("Phone control: incomplete, stale, suspended and disconnected status blocked PASS");
  NSData *waitingJSON =
      [@"{\"state\":\"warming\",\"last_result\":null}" dataUsingEncoding:NSUTF8StringEncoding];
  NSDictionary *waiting = [NSJSONSerialization JSONObjectWithData:waitingJSON options:0 error:nil];
  if (LiveLastResult(waiting) || LiveLastResult(@{}) ||
      ![LiveLastResult(
          @{@"last_result" : @{@"name" : @"双肩"}})[@"name"] isEqual:@"双肩"])
    return 31;
  puts("Live UI: JSON null before the first result cannot interrupt the refresh timer PASS");
  Sample usbSample;
  NSString *usbFixture = @"D,4294967295,0x69,65535,8192,-8192,0,6550,-6550,32767";
  if (!DecodeUSBLine(usbFixture, &usbSample) || usbSample.address != 0x69 ||
      usbSample.ms != UINT32_MAX || usbSample.sequence != 65535 || usbSample.axes[0] != 1 ||
      usbSample.axes[1] != -1 || usbSample.axes[3] != 100 || usbSample.axes[4] != -100)
    return 18;
  for (NSString *bad in @[
         @"D,1,0x70,0,0,0,0,0,0,0", @"D,1,0x68,0,0,0,0,0,0,32768", @"D,-1,0x68,0,0,0,0,0,0,0",
         @"D,1,0x68,65536,0,0,0,0,0,0", @"D,1,0x68,0,0,0,0,0,0,", @"D,1,0x68,0,0,0,0,0,0,NaN",
         @"D,1,0x68,0,0,0,0,0,0,1junk", @"D,1"
       ]) {
    if (DecodeUSBLine(bad, &usbSample))
      return 19;
  }
  NSMutableData *serial = [NSMutableData data];
  NSData *serialFixture = [[usbFixture stringByAppendingString:@"\r\n# READY,0x69\n"]
      dataUsingEncoding:NSUTF8StringEncoding];
  NSMutableArray *serialLines = [NSMutableArray array];
  for (NSUInteger i = 0; i < serialFixture.length; ++i) {
    [serial appendBytes:((const uint8_t *)serialFixture.bytes) + i length:1];
    [serialLines addObjectsFromArray:USBExtractLines(serial)];
  }
  if (serialLines.count != 2 || ![serialLines[0] isEqual:usbFixture] || serial.length)
    return 20;
  puts("USB decoder: ranges, invalid numbers, signed axes, fragmented lines and CRLF PASS");
  if (!StreamTimely(100, 99.9, 99.8) || StreamTimely(100, 99.99, 90) || StreamTimely(100, 99, 99) ||
      StreamTimely(100, 0, 0))
    return 17;
  puts("Stream freshness: freshly delivered old samples cannot enable recording PASS");
  if ((uint16_t)((uint16_t)0 - (uint16_t)65535) != 1)
    return 4;
  GuideProtocol *guide = [GuideProtocol new];
  if (![guide.state isEqual:@"idle"] || guide.currentStep)
    return 5;
  [guide startAt:100 repeats:3];
  NSCountedSet *actions = [NSCountedSet new];
  for (NSDictionary *step in guide.steps)
    if ([step[@"phase"] isEqual:@"action"])
      [actions addObject:step[@"gesture"]];
  if (actions.count != 6 || guide.steps.count != 37)
    return 6;
  for (NSString *gesture in actions)
    if ([actions countForObject:gesture] != 3)
      return 7;
  double t = 100;
  while ([guide.state isEqual:@"running"] && t < 300) {
    t += 0.25;
    [guide tickAt:t healthy:YES];
  }
  if (![guide.state isEqual:@"completed"] || fabs(t - 166) > 0.01)
    return 8;
  for (NSNumber *repeatCount in @[ @1, @3, @5 ]) {
    [guide startAt:0 repeats:repeatCount.integerValue];
    double total = 0;
    for (NSDictionary *step in guide.steps)
      total += [step[@"duration"] doubleValue];
    if (total != GuideDurationSeconds(repeatCount.integerValue))
      return 21;
    for (NSDictionary *step in guide.steps) {
      if ([step[@"phase"] isEqual:@"prepare"] || [step[@"instruction"] containsString:@"准备"])
        return 29;
      double expected = [step[@"phase"] isEqual:@"baseline"] ? 3
                        : [step[@"phase"] isEqual:@"action"]
                            ? ([step[@"gesture"] hasSuffix:@"_hold"] ? 3 : 2)
                            : 1;
      if ([step[@"duration"] doubleValue] != expected)
        return 22;
    }
  }
  if (![guide.steps[2][@"instruction"] isEqual:@"放松 · 下一个：双肩 2/5"] ||
      ![guide.steps[10][@"instruction"] isEqual:@"放松 · 下一个：双肩保持 1/5"])
    return 30;
  puts("Quick guide: no preparation phase, next-action previews, 1-second rests; 24/66/108-second "
       "totals PASS");
  [guide startCalibrationAt:100];
  if (![guide.mode isEqual:@"wearing_calibration"] || guide.steps.count != 19 ||
      guide.gestureCount != 3 || guide.plannedDuration != 32 ||
      [guide.steps[0][@"duration"] doubleValue] != 5)
    return 23;
  NSArray *calibrationGestures = @[ @"left_shrug", @"right_shrug", @"both_shrug" ];
  NSArray *calibrationNames = @[ @"左肩", @"右肩", @"双肩" ];
  for (NSInteger group = 0; group < 3; ++group)
    for (NSInteger trial = 1; trial <= 3; ++trial) {
      NSInteger index = 1 + (group * 3 + trial - 1) * 2;
      NSDictionary *step = guide.steps[index];
      NSString *instruction =
          [NSString stringWithFormat:@"%@ %ld/3", calibrationNames[group], (long)trial];
      if (![step[@"gesture"] isEqual:calibrationGestures[group]] ||
          ![step[@"instruction"] isEqual:instruction] || [step[@"trial"] integerValue] != trial ||
          ![step[@"phase"] isEqual:@"action"] || [step[@"command"] length] ||
          [step[@"duration"] doubleValue] != 2)
        return 24;
    }
  if (![guide.steps[6][@"instruction"] isEqual:@"放松 · 下一个：右肩 1/3"] ||
      ![guide.steps[12][@"instruction"] isEqual:@"放松 · 下一个：双肩 1/3"])
    return 25;
  t = 100;
  while ([guide.state isEqual:@"running"] && t < 200) {
    t += .25;
    [guide tickAt:t healthy:YES];
  }
  if (![guide.state isEqual:@"completed"] || t != 132)
    return 26;
  [guide startCalibrationAt:0];
  [guide tickAt:.2 healthy:NO];
  if (![guide.stopReason isEqual:@"signal_lost"])
    return 27;
  [guide startAt:0 repeats:5];
  if (![guide.mode isEqual:@"guided_gestures"] || guide.gestureCount != 6 ||
      guide.plannedDuration != 108)
    return 28;
  puts("Wearing calibration: separate mode, three sides x three trials, short previews, 32 "
       "seconds, signal loss and normal-mode reset PASS");
  [guide startAt:0 repeats:1];
  [guide tickAt:0.2 healthy:NO];
  if (![guide.state isEqual:@"stopped"] || ![guide.stopReason isEqual:@"signal_lost"])
    return 9;
  [guide startAt:0 repeats:1];
  [guide tickAt:2 healthy:YES];
  if (![guide.stopReason isEqual:@"timer_interrupted"] || guide.index != 0)
    return 10;
  [guide startAt:0 repeats:1];
  [guide stopWithReason:@"manual_stop"];
  [guide tickAt:1 healthy:YES];
  if (![guide.state isEqual:@"stopped"] || guide.index != 0)
    return 11;
  Receiver *receiver = [Receiver new];
  receiver.guideSegments = [@[
    @{@"host_monotonic_s" : @100,
      @"phase" : @"prepare"},
    @{@"host_monotonic_s" : @103,
      @"phase" : @"action"},
    @{@"host_monotonic_s" : @106,
      @"phase" : @"rest"}
  ] mutableCopy];
  if ([receiver annotationAt:99] ||
      ![[receiver annotationAt:102.99][@"phase"] isEqual:@"prepare"] ||
      ![[receiver annotationAt:103][@"phase"] isEqual:@"action"] ||
      ![[receiver annotationAt:106][@"phase"] isEqual:@"rest"])
    return 12;
  puts("Guided protocol: six gestures x three trials, timed completion, signal loss, timer stall, "
       "manual stop and delayed-sample boundaries PASS");
  return 0;
}
int main(int argc, const char *argv[]) {
  @autoreleasepool {
    if (argc > 1 && strcmp(argv[1], "--self-test") == 0)
      return SelfTest();
    NSApplication *app = NSApplication.sharedApplication;
    app.activationPolicy = NSApplicationActivationPolicyRegular;
    Receiver *receiver = [Receiver new];
    app.delegate = receiver;
    [app run];
  }
  return 0;
}
