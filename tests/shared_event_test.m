// Tests the shim's emulated MTLSharedEvent (the Sonoma fallback) outside Chrome.
//
//   make test
//
// Runs with the shim injected and LEGACYMETAL_EMULATE_SHARED_EVENT=1, which makes
// newSharedEvent return the emulated event even where the real call works. The
// binary passes --type=gpu-process to itself so the shim activates.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>

static int failures;
#define CHECK(cond, ...)                           \
  do {                                             \
    if (cond) {                                    \
      printf("  ok   ");                           \
    } else {                                       \
      printf("  FAIL ");                           \
      failures++;                                  \
    }                                              \
    printf(__VA_ARGS__);                           \
    printf("\n");                                  \
  } while (0)

static BOOL waitValue(id<MTLSharedEvent> ev, uint64_t v, double seconds) {
  NSDate *end = [NSDate dateWithTimeIntervalSinceNow:seconds];
  while (ev.signaledValue < v && [end timeIntervalSinceNow] > 0) usleep(1000);
  return ev.signaledValue >= v;
}

static BOOL completesWithin(id<MTLCommandBuffer> cb, double seconds) {
  dispatch_semaphore_t done = dispatch_semaphore_create(0);
  [cb addCompletedHandler:^(id<MTLCommandBuffer> b) {
    dispatch_semaphore_signal(done);
  }];
  [cb commit];
  return dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC))) == 0;
}

static void testDevice(id<MTLDevice> dev) {
  printf("%s\n", dev.name.UTF8String);
  id<MTLSharedEvent> ev = [dev newSharedEvent];
  BOOL emulated = [NSStringFromClass([(id)ev class]) isEqualToString:@"LegacySharedEvent"];
  CHECK(emulated, "newSharedEvent returns the emulated event (%s)", class_getName([(id)ev class]));
  if (!emulated) return;
  CHECK(ev.device == dev, "device property");

  id<MTLCommandQueue> q1 = [dev newCommandQueue], q2 = [dev newCommandQueue];

  // GPU signal reaches the CPU.
  id<MTLCommandBuffer> cb = [q1 commandBuffer];
  [cb encodeSignalEvent:ev value:1];
  [cb commit];
  CHECK(waitValue(ev, 1, 2), "GPU signal -> signaledValue == 1 (got %llu)", ev.signaledValue);

  // Listener fires once the value is reached.
  MTLSharedEventListener *listener =
      [[MTLSharedEventListener alloc] initWithDispatchQueue:dispatch_queue_create("l", NULL)];
  dispatch_semaphore_t fired = dispatch_semaphore_create(0);
  __block uint64_t firedValue = 0;
  [ev notifyListener:listener
             atValue:2
               block:^(id<MTLSharedEvent> e, uint64_t v) {
                 firedValue = v;
                 dispatch_semaphore_signal(fired);
               }];
  cb = [q1 commandBuffer];
  [cb encodeSignalEvent:ev value:2];
  [cb commit];
  BOOL ok = dispatch_semaphore_wait(fired, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0;
  CHECK(ok && firedValue == 2, "listener at 2 fired (value %llu)", firedValue);

  // Listener registered for a value already reached fires right away.
  [ev notifyListener:listener
             atValue:1
               block:^(id<MTLSharedEvent> e, uint64_t v) {
                 dispatch_semaphore_signal(fired);
               }];
  ok = dispatch_semaphore_wait(fired, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0;
  CHECK(ok, "listener for a reached value fires immediately");

  // Cross-queue ordering: q2 waits for a signal q1 commits later.
  const NSUInteger n = 1 << 20;
  id<MTLBuffer> src = [dev newBufferWithLength:n options:MTLResourceStorageModeShared];
  id<MTLBuffer> dst = [dev newBufferWithLength:n options:MTLResourceStorageModeShared];
  memset(src.contents, 0, n);
  memset(dst.contents, 0, n);
  id<MTLCommandBuffer> producer = [q1 commandBuffer];
  id<MTLBlitCommandEncoder> blit = [producer blitCommandEncoder];
  [blit fillBuffer:src range:NSMakeRange(0, n) value:0xAA];
  [blit endEncoding];
  [producer encodeSignalEvent:ev value:3];
  id<MTLCommandBuffer> consumer = [q2 commandBuffer];
  [consumer encodeWaitForEvent:ev value:3];
  blit = [consumer blitCommandEncoder];
  [blit copyFromBuffer:src sourceOffset:0 toBuffer:dst destinationOffset:0 size:n];
  [blit endEncoding];
  [consumer commit];
  usleep(100 * 1000);
  [producer commit];
  [consumer waitUntilCompleted];
  const uint8_t *d = dst.contents;
  CHECK(d[0] == 0xAA && d[n - 1] == 0xAA, "cross-queue GPU wait orders the copy after the fill (%#x)", d[0]);

  // CPU signal, then a GPU wait for it: must not hang.
  ev.signaledValue = 10;
  CHECK(ev.signaledValue == 10, "CPU setSignaledValue");
  cb = [q1 commandBuffer];
  [cb encodeWaitForEvent:ev value:10];
  CHECK(completesWithin(cb, 2), "GPU wait on a CPU-signaled value completes");

  // GPU wait on a value nobody has signaled yet: skipped instead of hanging.
  cb = [q1 commandBuffer];
  [cb encodeWaitForEvent:ev value:20];
  CHECK(completesWithin(cb, 2), "GPU wait on an unsignaled value does not hang");

  // waitUntilSignaledValue (macOS 14 API) with timeout, and after a signal.
  SEL waitSel = NSSelectorFromString(@"waitUntilSignaledValue:timeoutMS:");
  BOOL (*waitFn)(id, SEL, uint64_t, uint64_t) = (void *)[(id)ev methodForSelector:waitSel];
  CHECK(!waitFn(ev, waitSel, 30, 50), "waitUntilSignaledValue times out");
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_global_queue(0, 0), ^{
    ev.signaledValue = 30;
  });
  CHECK(waitFn(ev, waitSel, 30, 2000), "waitUntilSignaledValue returns once signaled");

  // Real events still go through the original path.
  id<MTLEvent> plain = [dev newEvent];
  cb = [q1 commandBuffer];
  [cb encodeSignalEvent:plain value:1];
  id<MTLCommandBuffer> cb2 = [q1 commandBuffer];
  [cb2 encodeWaitForEvent:plain value:1];
  [cb commit];
  CHECK(completesWithin(cb2, 2), "plain MTLEvent unaffected");
}

int main(int argc, char **argv) {
  @autoreleasepool {
    for (id<MTLDevice> dev in MTLCopyAllDevices()) testDevice(dev);
    printf(failures ? "%d FAILED\n" : "all passed\n", failures);
  }
  return failures != 0;
}
