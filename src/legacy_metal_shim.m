// legacy_metal_shim — re-enables Chrome's ANGLE Metal backend on legacy Intel
// GPUs (Haswell/Broadwell, Metal "Mac1" family) running on OCLP-patched macOS.
//
// Injected by gpu_launcher into Chrome's GPU-hosting helpers. It acts only in a
// --type=gpu-process process, and does the following:
//   1. Reports a Skylake-era machine model for the platform expert device, so
//      Chrome's model-based gate allows the Metal backend.
//   2. Answers YES to -[MTLDevice supportsFamily:MTLGPUFamilyMac2], which ANGLE
//      requires before creating its Metal display.
//   3. Backfills MTLCompileOptions selectors (macOS 13-15) missing from OCLP's
//      Monterey-era Metal.framework, which ANGLE calls on macOS 15.
//   4. Rewrites byte-unpacking calls in shader source that the Monterey Metal
//      compiler miscompiles in vertex functions (WebGL drew nothing).
//   5. Drops [[max_total_threads_per_threadgroup(N)]] from compute kernels, which
//      makes the same compiler fail every WebGPU compute pipeline.
//   6. If -[MTLDevice newSharedEvent] returns nil (OCLP 2.5.1 on Sonoma), hands
//      out an emulated shared event instead, so Dawn and ANGLE can start.
// Every other query passes through unchanged.

#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <Metal/Metal.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <crt_externs.h>
#include <string.h>

#ifndef SPOOF_MODEL
#define SPOOF_MODEL "MacBookPro13,1"
#endif

#define DYLD_INTERPOSE(_replacement, _original)                                \
  __attribute__((used)) static struct {                                        \
    const void *replacement;                                                   \
    const void *original;                                                      \
  } _interpose_##_original __attribute__((section("__DATA,__interpose"))) = {  \
      (const void *)(unsigned long)&_replacement,                              \
      (const void *)(unsigned long)&_original};

static int gIsGpuProcess;

static CFTypeRef shim_IORegistryEntryCreateCFProperty(io_registry_entry_t entry, CFStringRef key,
                                                      CFAllocatorRef allocator,
                                                      IOOptionBits options) {
  CFTypeRef value = IORegistryEntryCreateCFProperty(entry, key, allocator, options);
  if (gIsGpuProcess && value && CFGetTypeID(value) == CFDataGetTypeID() &&
      CFEqual(key, CFSTR("model")) && IOObjectConformsTo(entry, "IOPlatformExpertDevice")) {
    CFRelease(value);
    value = CFDataCreate(allocator, (const UInt8 *)SPOOF_MODEL, sizeof(SPOOF_MODEL));
  }
  return value;
}
DYLD_INTERPOSE(shim_IORegistryEntryCreateCFProperty, IORegistryEntryCreateCFProperty)

static IMP gOriginalSupportsFamily;

static BOOL shim_supportsFamily(id self, SEL _cmd, MTLGPUFamily family) {
  if (family == MTLGPUFamilyMac2) return YES;
  return ((BOOL(*)(id, SEL, MTLGPUFamily))gOriginalSupportsFamily)(self, _cmd, family);
}

// ---- Backfill newer MTLCompileOptions API ----
// OCLP replaces Metal.framework with a Monterey-era build (3802), so selectors
// added in macOS 13-15 are missing even though the OS reports 15.x. ANGLE gates
// them on the OS version and calls them anyway -> unrecognized selector abort.

// macOS 15: mathMode (0 safe, 1 relaxed, 2 fast) -> map onto fastMathEnabled.
static void bf_setMathMode(id self, SEL _cmd, NSInteger mode) {
  ((void (*)(id, SEL, BOOL))objc_msgSend)(self, @selector(setFastMathEnabled:), mode == 2);
}
static NSInteger bf_mathMode(id self, SEL _cmd) {
  return ((BOOL(*)(id, SEL))objc_msgSend)(self, @selector(fastMathEnabled)) ? 2 : 0;
}
static void bf_setNoop(id self, SEL _cmd, NSInteger v) {}
static NSInteger bf_getZero(id self, SEL _cmd) { return 0; }

static void addIfMissing(Class c, SEL sel, IMP imp, const char *types) {
  if (!class_respondsToSelector(c, sel)) class_addMethod(c, sel, imp, types);
}

static void backfillCompileOptions(void) {
  Class c = object_getClass([MTLCompileOptions new]);  // MTLCompileOptionsInternal
  if (!c) return;
  addIfMissing(c, sel_registerName("setMathMode:"), (IMP)bf_setMathMode, "v@:q");
  addIfMissing(c, sel_registerName("mathMode"), (IMP)bf_mathMode, "q@:");
  // Newer knobs that only tune compilation; ignoring them is safe.
  const char *setters[] = {"setMathFloatingPointFunctions:", "setOptimizationLevel:",
                           "setMaxTotalThreadsPerThreadgroup:", "setEnableLogging:",
                           "setAllowReferencingUndefinedSymbols:", "setCompileSymbolVisibility:",
                           "setRequiredThreadsPerThreadgroup:"};
  const char *getters[] = {"mathFloatingPointFunctions", "optimizationLevel",
                           "maxTotalThreadsPerThreadgroup", "enableLogging",
                           "allowReferencingUndefinedSymbols", "compileSymbolVisibility"};
  for (size_t i = 0; i < sizeof setters / sizeof *setters; i++)
    addIfMissing(c, sel_registerName(setters[i]), (IMP)bf_setNoop, "v@:q");
  for (size_t i = 0; i < sizeof getters / sizeof *getters; i++)
    addIfMissing(c, sel_registerName(getters[i]), (IMP)bf_getZero, "q@:");
}

// ---- Work around a Haswell/Broadwell Metal compiler bug in ANGLE's shaders ----
// On OCLP's Monterey-era compiler, unpacking bytes (unpack_snorm4x8_to_float,
// as_type<char4>) from a value loaded out of a `constant` buffer in a *vertex*
// function yields garbage. ANGLE does exactly that for every WebGL vertex
// shader: gl_Position.y *= unpack_snorm4x8_to_float(ANGLE_flipXY).w, so y
// collapses to 0, every triangle is degenerate and nothing is drawn (black
// WebGL canvases, e.g. Google Maps satellite view) with no error reported.
// Equivalent shift-based versions compile correctly, so rewrite the source.

static NSString *const kUnpackHelpers =
    @"\n// legacy_metal_shim: shift-based unpack (Haswell compiler workaround)\n"
     "static inline metal::float4 legacy_unpack_snorm4x8_to_float(uint x) {\n"
     "  int s = as_type<int>(x);\n"
     "  metal::int4 b = metal::int4((s << 24) >> 24, (s << 16) >> 24, (s << 8) >> 24, s >> 24);\n"
     "  return metal::max(metal::float4(b) / 127.0f, -1.0f);\n"
     "}\n"
     "static inline metal::float4 legacy_unpack_unorm4x8_to_float(uint x) {\n"
     "  return metal::float4(metal::uint4(x & 0xffu, (x >> 8) & 0xffu, (x >> 16) & 0xffu, x >> 24)) / 255.0f;\n"
     "}\n";

// WebGPU (Dawn) tags every compute kernel with [[max_total_threads_per_threadgroup(N)]].
// The same Monterey-era compiler fails on that attribute when the compute pipeline
// is built ("Compiler encountered an internal error"), so every WebGPU compute
// pipeline failed. It is only an occupancy hint, so drop it.
static NSString *stripMaxThreadsAttribute(NSString *src) {
  if (![src containsString:@"max_total_threads_per_threadgroup"]) return src;
  static NSRegularExpression *re;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    re = [NSRegularExpression regularExpressionWithPattern:@"\\[\\[\\s*max_total_threads_per_threadgroup\\s*\\(\\s*\\d+\\s*\\)\\s*\\]\\]"
                                                   options:0
                                                     error:nil];
  });
  return [re stringByReplacingMatchesInString:src options:0 range:NSMakeRange(0, src.length) withTemplate:@""];
}

static NSString *rewriteShaderSource(NSString *src) {
  src = stripMaxThreadsAttribute(src);
  if (![src containsString:@"unpack_snorm4x8_to_float"] &&
      ![src containsString:@"unpack_unorm4x8_to_float"]) {
    return src;
  }
  NSMutableString *s = [src mutableCopy];
  for (NSString *name in @[ @"unpack_snorm4x8_to_float", @"unpack_unorm4x8_to_float" ]) {
    NSString *repl = [@"legacy_" stringByAppendingString:name];
    [s replaceOccurrencesOfString:[@"metal::" stringByAppendingString:name]
                       withString:repl
                          options:0
                            range:NSMakeRange(0, s.length)];
  }
  // Helpers go right after <metal_stdlib> so they precede every use.
  NSRange inc = [s rangeOfString:@"#include <metal_stdlib>"];
  if (inc.location != NSNotFound) {
    NSRange eol = [s rangeOfString:@"\n" options:0 range:NSMakeRange(NSMaxRange(inc), s.length - NSMaxRange(inc))];
    NSUInteger at = eol.location == NSNotFound ? s.length : NSMaxRange(eol);
    [s insertString:kUnpackHelpers atIndex:at];
  } else {
    [s insertString:[@"#include <metal_stdlib>\n" stringByAppendingString:kUnpackHelpers] atIndex:0];
  }
  return s;
}

static IMP gOrigNewLibrary, gOrigNewLibraryAsync;

static id shim_newLibraryWithSource(id self, SEL _cmd, NSString *src, MTLCompileOptions *opt, NSError **err) {
  return ((id(*)(id, SEL, id, id, NSError **))gOrigNewLibrary)(self, _cmd, rewriteShaderSource(src), opt, err);
}

static void shim_newLibraryWithSourceAsync(id self, SEL _cmd, NSString *src, MTLCompileOptions *opt, id handler) {
  ((void (*)(id, SEL, id, id, id))gOrigNewLibraryAsync)(self, _cmd, rewriteShaderSource(src), opt, handler);
}

static void hookShaderCompilation(Class deviceClass) {
  Method m = class_getInstanceMethod(deviceClass, @selector(newLibraryWithSource:options:error:));
  if (m && method_getImplementation(m) != (IMP)shim_newLibraryWithSource) {
    gOrigNewLibrary = method_setImplementation(m, (IMP)shim_newLibraryWithSource);
  }
  m = class_getInstanceMethod(deviceClass, @selector(newLibraryWithSource:options:completionHandler:));
  if (m && method_getImplementation(m) != (IMP)shim_newLibraryWithSourceAsync) {
    gOrigNewLibraryAsync = method_setImplementation(m, (IMP)shim_newLibraryWithSourceAsync);
  }
}

// ---- Emulated MTLSharedEvent ----
// On OCLP 2.5.1 + Sonoma, -[MTLDevice newSharedEvent] returns nil: the
// Monterey-era Metal.framework builds its shared event on IOSurfaceSharedEvent
// from the system's IOSurface.framework, and Sonoma's refuses to create one.
// Dawn then fails device creation ("Failed to create MTLSharedEvent") and
// Graphite/WebGPU/WebGL all go down with it.
//
// Both only use shared events inside the GPU process, to order work between
// command buffers and to learn on the CPU when the GPU got past a point. So when
// the real call fails we return LegacySharedEvent:
//   - encodeSignalEvent: also signals a plain MTLEvent (GPU-side ordering, works
//     across queues) and adds a completed handler that publishes the value to the
//     CPU (signaledValue, listeners, waits).
//   - encodeWaitForEvent: is skipped if the value is already reached on the CPU,
//     forwarded to the plain MTLEvent if a GPU signal for it has been encoded,
//     and otherwise skipped (it could only be met by a later CPU signal, which a
//     plain MTLEvent can't see; a GPU wait for it would hang forever).
//   - No cross-process handle (newSharedEventHandle returns nil).
// LEGACYMETAL_EMULATE_SHARED_EVENT=1 forces the emulation, for testing on macOS
// versions where the real call works; =2 also skips the plain MTLEvent (the
// CPU-only path taken if newEvent fails too).

@interface LegacySharedEvent : NSObject <MTLSharedEvent>
- (instancetype)initWithDevice:(id<MTLDevice>)device;
@property(nonatomic, readonly) id<MTLEvent> gpuEvent;  // nil if newEvent fails too
@end

static int gForceEmulatedSharedEvent;  // 0 off, 1 emulate, 2 emulate without MTLEvent

@implementation LegacySharedEvent {
  id<MTLDevice> _device;
  NSCondition *_cond;
  uint64_t _value;
  uint64_t _maxEncodedGpuSignal;
  NSMutableArray *_listeners;  // of @[value, queue, block]
  NSString *_label;
}

- (instancetype)initWithDevice:(id<MTLDevice>)device {
  if ((self = [super init])) {
    _device = device;
    _gpuEvent = gForceEmulatedSharedEvent == 2 ? nil : [device newEvent];
    _cond = [NSCondition new];
    _listeners = [NSMutableArray new];
  }
  return self;
}

- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)label { _label = [label copy]; }

- (uint64_t)signaledValue {
  [_cond lock];
  uint64_t v = _value;
  [_cond unlock];
  return v;
}

- (void)setSignaledValue:(uint64_t)value {
  NSMutableArray *fire = [NSMutableArray new];
  [_cond lock];
  _value = value;
  for (NSArray *l in [_listeners copy]) {
    if ([l[0] unsignedLongLongValue] <= value) {
      [fire addObject:l];
      [_listeners removeObject:l];
    }
  }
  [_cond broadcast];
  [_cond unlock];
  for (NSArray *l in fire) {
    MTLSharedEventNotificationBlock block = l[2];
    uint64_t v = value;
    dispatch_async(l[1], ^{
      block(self, v);
    });
  }
}

- (void)notifyListener:(MTLSharedEventListener *)listener
               atValue:(uint64_t)value
                 block:(MTLSharedEventNotificationBlock)block {
  dispatch_queue_t q = listener.dispatchQueue ?: dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0);
  [_cond lock];
  BOOL now = _value >= value;
  uint64_t v = _value;
  if (!now) [_listeners addObject:@[ @(value), q, [block copy] ]];
  [_cond unlock];
  if (now) {
    dispatch_async(q, ^{
      block(self, v);
    });
  }
}

// macOS 14 API; ANGLE and Dawn call it when the OS reports 14+.
- (BOOL)waitUntilSignaledValue:(uint64_t)value timeoutMS:(uint64_t)ms {
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:ms / 1000.0];
  [_cond lock];
  BOOL ok = YES;
  while (_value < value && ok) ok = [_cond waitUntilDate:deadline];
  ok = _value >= value;
  [_cond unlock];
  return ok;
}

- (MTLSharedEventHandle *)newSharedEventHandle {
  return nil;
}

- (BOOL)noteGpuSignalEncoded:(uint64_t)value {
  [_cond lock];
  if (value > _maxEncodedGpuSignal) _maxEncodedGpuSignal = value;
  [_cond unlock];
  return _gpuEvent != nil;
}

// Whether a GPU wait for `value` must be kept (and can be met by the plain event).
- (BOOL)needsGpuWait:(uint64_t)value {
  [_cond lock];
  BOOL need = _gpuEvent && _value < value && _maxEncodedGpuSignal >= value;
  [_cond unlock];
  return need;
}

@end

static IMP gOrigNewSharedEvent;

// newSharedEvent is in the "new" family: callers expect a +1 object, so both this
// IMP and the original must be declared as returning retained.
typedef id (*NewSharedEventFn)(id, SEL) __attribute__((ns_returns_retained));

__attribute__((ns_returns_retained)) static id shim_newSharedEvent(id self, SEL _cmd) {
  id event = gForceEmulatedSharedEvent ? nil : ((NewSharedEventFn)gOrigNewSharedEvent)(self, _cmd);
  if (event) return event;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    NSLog(@"legacy_metal_shim: newSharedEvent %s, using emulated shared events",
          gForceEmulatedSharedEvent ? "emulation forced" : "returned nil");
  });
  return [[LegacySharedEvent alloc] initWithDevice:self];
}

// Original command buffer IMPs, per concrete class (Intel and AMD differ).
typedef struct {
  Class cls;
  IMP signal, wait;
} CommandBufferHooks;
static CommandBufferHooks gCbHooks[8];
static int gCbHookCount;

static const CommandBufferHooks *hooksFor(id obj) {
  for (Class c = object_getClass(obj); c; c = class_getSuperclass(c))
    for (int i = 0; i < gCbHookCount; i++)
      if (gCbHooks[i].cls == c) return &gCbHooks[i];
  return NULL;
}

static void shim_encodeSignalEvent(id self, SEL _cmd, id event, uint64_t value) {
  const CommandBufferHooks *h = hooksFor(self);
  if (![event isKindOfClass:[LegacySharedEvent class]]) {
    ((void (*)(id, SEL, id, uint64_t))h->signal)(self, _cmd, event, value);
    return;
  }
  LegacySharedEvent *ev = event;
  if ([ev noteGpuSignalEncoded:value]) {
    ((void (*)(id, SEL, id, uint64_t))h->signal)(self, _cmd, ev.gpuEvent, value);
  }
  [(id<MTLCommandBuffer>)self addCompletedHandler:^(id<MTLCommandBuffer> cb) {
    [ev setSignaledValue:value];
  }];
}

static void shim_encodeWaitForEvent(id self, SEL _cmd, id event, uint64_t value) {
  const CommandBufferHooks *h = hooksFor(self);
  if (![event isKindOfClass:[LegacySharedEvent class]]) {
    ((void (*)(id, SEL, id, uint64_t))h->wait)(self, _cmd, event, value);
    return;
  }
  LegacySharedEvent *ev = event;
  if ([ev needsGpuWait:value]) {
    ((void (*)(id, SEL, id, uint64_t))h->wait)(self, _cmd, ev.gpuEvent, value);
  }
}

static void hookCommandBufferClass(Class c) {
  if (!c || gCbHookCount == (int)(sizeof gCbHooks / sizeof *gCbHooks)) return;
  for (int i = 0; i < gCbHookCount; i++)
    if (gCbHooks[i].cls == c) return;
  SEL sigSel = @selector(encodeSignalEvent:value:), waitSel = @selector(encodeWaitForEvent:value:);
  Method sig = class_getInstanceMethod(c, sigSel), wait = class_getInstanceMethod(c, waitSel);
  if (!sig || !wait) return;
  CommandBufferHooks h = {c, method_getImplementation(sig), method_getImplementation(wait)};
  gCbHooks[gCbHookCount++] = h;
  // class_replaceMethod adds the override on `c` itself, so a superclass shared
  // with another device's command buffer class is left alone.
  class_replaceMethod(c, sigSel, (IMP)shim_encodeSignalEvent, method_getTypeEncoding(sig));
  class_replaceMethod(c, waitSel, (IMP)shim_encodeWaitForEvent, method_getTypeEncoding(wait));
}

static void hookSharedEvents(id<MTLDevice> device) {
  Class dc = object_getClass(device);
  Method m = class_getInstanceMethod(dc, @selector(newSharedEvent));
  if (m && method_getImplementation(m) != (IMP)shim_newSharedEvent) {
    IMP previous = method_setImplementation(m, (IMP)shim_newSharedEvent);
    if (!gOrigNewSharedEvent) gOrigNewSharedEvent = previous;
  }
  id<MTLCommandQueue> queue = [device newCommandQueue];
  hookCommandBufferClass(object_getClass([queue commandBuffer]));
  hookCommandBufferClass(object_getClass([queue commandBufferWithUnretainedReferences]));
}

__attribute__((constructor)) static void shim_init(void) {
  // Injected by gpu_launcher; don't let it leak into anything this process spawns.
  unsetenv("DYLD_INSERT_LIBRARIES");

  int argc = *_NSGetArgc();
  char **argv = *_NSGetArgv();
  for (int i = 1; i < argc; i++) {
    if (strcmp(argv[i], "--type=gpu-process") == 0) {
      gIsGpuProcess = 1;
      break;
    }
  }
  if (!gIsGpuProcess) return;

  const char *force = getenv("LEGACYMETAL_EMULATE_SHARED_EVENT");
  if (force) gForceEmulatedSharedEvent = strcmp(force, "1") == 0 ? 1 : strcmp(force, "2") == 0 ? 2 : 0;

  @autoreleasepool {
    backfillCompileOptions();
    for (id<MTLDevice> device in MTLCopyAllDevices()) {
      hookShaderCompilation(object_getClass(device));
      hookSharedEvents(device);
      Method m = class_getInstanceMethod(object_getClass(device), @selector(supportsFamily:));
      if (!m || method_getImplementation(m) == (IMP)shim_supportsFamily) continue;
      IMP previous = method_setImplementation(m, (IMP)shim_supportsFamily);
      if (!gOriginalSupportsFamily) gOriginalSupportsFamily = previous;
    }
  }
}
