// SPDX-License-Identifier: GPL-3.0-or-later

// A probe, not a pass/fail test: what the guest sees of the lossless '&20h' surface a
// wallpaper snapshot is drawn into (Settings > Wallpaper > Add, issue #2131), and of the
// linear '2C0h' the kernel serves in its place. For each format it prints how the surface is
// reported, whether a CPU write reads back, and what a Metal clear through a texture over the
// surface leaves in its memory, for every 4-byte pixel format a texture could take.
//   wallpapersurf       prints what each step gave, then "done"
#import <CoreVideo/CVPixelBuffer.h>
#import <Foundation/Foundation.h>
#import <IOSurface/IOSurfaceRef.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <string.h>

enum { kWidth = 768, kHeight = 1472 };

static const char* fourcc(uint32_t f) {
  static char text[4][8];
  static int n;
  char* s = text[n++ & 3];
  for (int i = 0; i < 4; ++i) {
    uint8_t c = (uint8_t)(f >> (24 - 8 * i));
    s[i] = c >= 0x20 && c < 0x7f ? (char)c : '?';
  }
  s[4] = 0;
  return s;
}

static void describe(const char* what, IOSurfaceRef s) {
  if (!s) {
    printf("  %s: no surface\n", what);
    return;
  }
  printf("  %s: format '%s' %zux%zu, bytes/row %zu, bytes/element %zu, planes %zu, alloc %zu\n", what,
         fourcc(IOSurfaceGetPixelFormat(s)), IOSurfaceGetWidth(s), IOSurfaceGetHeight(s),
         IOSurfaceGetBytesPerRow(s), IOSurfaceGetBytesPerElement(s), IOSurfaceGetPlaneCount(s),
         IOSurfaceGetAllocSize(s));
}

// A word per pixel, different at every pixel of the first and last rows.
static uint32_t pattern(int x, int y) { return 0x80000000u | (uint32_t)((x * 5 + y * 3) & 0x7fffff) | 0x1u; }

static void cpuRoundTrip(IOSurfaceRef s) {
  const size_t row = IOSurfaceGetBytesPerRow(s);
  if (!row || row < kWidth * 4) {
    printf("  cpu write: skipped, a row of %zu bytes is short of %d\n", row, kWidth * 4);
    return;
  }
  IOSurfaceLock(s, 0, NULL);
  uint8_t* base = IOSurfaceGetBaseAddress(s);
  for (int y = 0; y < kHeight; ++y)
    for (int x = 0; x < kWidth; ++x) ((uint32_t*)(base + (size_t)y * row))[x] = pattern(x, y);
  IOSurfaceUnlock(s, 0, NULL);
  IOSurfaceLock(s, kIOSurfaceLockReadOnly, NULL);
  base = IOSurfaceGetBaseAddress(s);
  int wrong = 0;
  for (int y = 0; y < kHeight; ++y)
    for (int x = 0; x < kWidth; ++x) wrong += ((uint32_t*)(base + (size_t)y * row))[x] != pattern(x, y);
  IOSurfaceUnlock(s, kIOSurfaceLockReadOnly, NULL);
  printf("  cpu write, read back: %d of %d words wrong\n", wrong, kWidth * kHeight);
}

static void clearThrough(id<MTLDevice> device, id<MTLCommandQueue> queue, IOSurfaceRef s, MTLPixelFormat f,
                         const char* name) {
  MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f
                                                                                width:kWidth
                                                                               height:kHeight
                                                                            mipmapped:NO];
  td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
  td.storageMode = MTLStorageModeShared;
  id<MTLTexture> texture = [device newTextureWithDescriptor:td iosurface:s plane:0];
  if (!texture) {
    printf("  metal %-12s: no texture over the surface\n", name);
    return;
  }
  IOSurfaceLock(s, 0, NULL);  // the surface starts from a known fill
  memset(IOSurfaceGetBaseAddress(s), 0x11, IOSurfaceGetAllocSize(s));
  IOSurfaceUnlock(s, 0, NULL);
  MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
  rp.colorAttachments[0].texture = texture;
  rp.colorAttachments[0].loadAction = MTLLoadActionClear;
  rp.colorAttachments[0].storeAction = MTLStoreActionStore;
  rp.colorAttachments[0].clearColor = MTLClearColorMake(1.0, 0.0, 0.0, 1.0);  // red, opaque
  id<MTLCommandBuffer> cb = [queue commandBuffer];
  id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
  [re endEncoding];
  [cb commit];
  [cb waitUntilCompleted];
  if (cb.status != MTLCommandBufferStatusCompleted) {
    printf("  metal %-12s: texture made, the command buffer ended with status %lu: %s\n", name,
           (unsigned long)cb.status, cb.error.localizedDescription.UTF8String);
    return;
  }
  IOSurfaceLock(s, kIOSurfaceLockReadOnly, NULL);
  const uint8_t* base = IOSurfaceGetBaseAddress(s);
  const size_t row = IOSurfaceGetBytesPerRow(s);
  const uint8_t *top = base, *bottom = base + (size_t)(kHeight - 1) * row;
  printf("  metal %-12s: red clear left first row %02x %02x %02x %02x %02x %02x %02x %02x, last row "
         "%02x %02x %02x %02x\n",
         name, top[0], top[1], top[2], top[3], top[4], top[5], top[6], top[7], bottom[0], bottom[1],
         bottom[2], bottom[3]);
  IOSurfaceUnlock(s, kIOSurfaceLockReadOnly, NULL);
}

int main(void) {
  @autoreleasepool {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    if (!device) {
      printf("wallpapersurf: no Metal device\n");
      return 1;
    }
    id<MTLCommandQueue> queue = [device newCommandQueue];
    struct {
      uint32_t format;
      const char* note;
    } formats[] = {
        {0x26323068, "the lossless format a wallpaper snapshot asks for"},
        {0x32433068, "the linear one the kernel serves for it"},
        {0x42475241, "BGRA, for comparison"},
    };
    struct {
      MTLPixelFormat f;
      const char* name;
    } texformats[] = {
        {MTLPixelFormatBGRA8Unorm, "BGRA8"},
        {MTLPixelFormatRGBA8Unorm, "RGBA8"},
        {MTLPixelFormatBGR10A2Unorm, "BGR10A2"},
        {MTLPixelFormatRGB10A2Unorm, "RGB10A2"},
    };
    for (size_t i = 0; i < sizeof formats / sizeof *formats; ++i) {
      printf("wallpapersurf: '%s' (%s)\n", fourcc(formats[i].format), formats[i].note);
      NSDictionary* props = @{
        (id)kIOSurfaceWidth : @(kWidth),
        (id)kIOSurfaceHeight : @(kHeight),
        (id)kIOSurfacePixelFormat : @(formats[i].format),
      };
      IOSurfaceRef s = IOSurfaceCreate((__bridge CFDictionaryRef)props);
      describe("IOSurfaceCreate", s);
      if (s) {
        cpuRoundTrip(s);
        for (size_t t = 0; t < sizeof texformats / sizeof *texformats; ++t)
          clearThrough(device, queue, s, texformats[t].f, texformats[t].name);
        CFRelease(s);
      }
      // As CoreVideo makes one, the way a snapshot's pixel buffer is made.
      CVPixelBufferRef pb = NULL;
      NSDictionary* attrs = @{(id)kCVPixelBufferIOSurfacePropertiesKey : @{}};
      CVReturn r = CVPixelBufferCreate(kCFAllocatorDefault, kWidth, kHeight, formats[i].format,
                                       (__bridge CFDictionaryRef)attrs, &pb);
      printf("  CVPixelBufferCreate: %d\n", (int)r);
      if (r == kCVReturnSuccess && pb) {
        describe("its IOSurface", CVPixelBufferGetIOSurface(pb));
        CFRelease(pb);
      }
    }
    printf("done\n");
  }
  return 0;
}
