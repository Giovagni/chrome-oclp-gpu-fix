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

  @autoreleasepool {
    backfillCompileOptions();
    for (id<MTLDevice> device in MTLCopyAllDevices()) {
      hookShaderCompilation(object_getClass(device));
      Method m = class_getInstanceMethod(object_getClass(device), @selector(supportsFamily:));
      if (!m || method_getImplementation(m) == (IMP)shim_supportsFamily) continue;
      IMP previous = method_setImplementation(m, (IMP)shim_supportsFamily);
      if (!gOriginalSupportsFamily) gOriginalSupportsFamily = previous;
    }
  }
}
