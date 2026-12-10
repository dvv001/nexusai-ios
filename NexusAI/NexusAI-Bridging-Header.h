// NexusAI-Bridging-Header.h
// Swift sees only our own ObjC glue interface. Engine headers
// (ish/kernel/*.h etc.) are deliberately NOT imported here: ISHSandbox
// talks to ISHKernelBridge, and ISHKernelBridge.m is the single file that
// includes engine internals. Keeps Swift compile times and namespace
// pollution (current, lock, die, ...) out of the rest of the app.

#import "ISHKernelBridge.h"
#import "ISHGoBridge.h"
#import "ISHFFmpegBridge.h"
