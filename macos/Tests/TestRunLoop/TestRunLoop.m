#include <CoreFoundation/CoreFoundation.h>
#include <float.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// SwiftPM's async main can return success when AppKit stops its run loop,
// even between tests, before Swift Testing reports the run. Schedule one
// inner loop at test bundle load, outside a main-queue job. Keep the normal
// executor, tests, defers and framework process exit. Only the bounded
// monitor opts in, so a stalled framework still fails on its deadline.
__attribute__((constructor))
static void installTestLoop(void) {
    const char *enabled = getenv("MULTPLX_SWIFTPM_TEST_LOOP");
    if (!enabled || strcmp(enabled, "1") != 0) return;

    CFRunLoopRef main = CFRunLoopGetMain();
    CFRunLoopPerformBlock(main, kCFRunLoopDefaultMode, ^{
        fputs("SwiftPM test loop armed\n", stderr);
        // Block while idle. Resume only after a stop, never on an empty
        // loop (finished), timeout, or by invoking another test.
        while (CFRunLoopRunInMode(kCFRunLoopDefaultMode, DBL_MAX, false) == kCFRunLoopRunStopped) {}
    });
    CFRunLoopWakeUp(main);
}
