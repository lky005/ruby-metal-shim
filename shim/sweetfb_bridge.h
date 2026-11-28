// Shared SweetSurface + IOMobileFramebuffer bridge for P3.4 userland tests.
// No kernel/Mesa changes: creates a BGRA surface, maps it, and presents
// through AppleCLCD SwapEnd with the panel's logical offset (22,18).
#ifndef SWFB_BRIDGE_H
#define SWFB_BRIDGE_H

#include <CoreFoundation/CoreFoundation.h>
#include <IOSurface/IOSurfaceRef.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOReturn.h>
#include <mach/mach.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#ifndef SWFB_W
#define SWFB_W 1080
#endif
#ifndef SWFB_H
#define SWFB_H 2400
#endif
#ifndef SWFB_STRIDE
#define SWFB_STRIDE 4352u
#endif
#ifndef SWFB_FMT
#define SWFB_FMT 0x42475241u
#endif
#ifndef SWFB_OFF_X
#define SWFB_OFF_X 22
#endif
#ifndef SWFB_OFF_Y
#define SWFB_OFF_Y 18
#endif
#define SWFB_REC_SIZE 0x46c

typedef struct {
	IOSurfaceRef surface;
	uint32_t id;
	uint32_t width, height;
	int32_t off_x, off_y;
	size_t bpr;
	uint8_t *base;
	io_connect_t fb;
	int locked;
} swfb_t;

static inline void
swfb_put32(uint8_t *p, uint32_t off, uint32_t v)
{
	memcpy(p + off, &v, 4);
}

static inline CFNumberRef
swfb_num32(int32_t v)
{
	return CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &v);
}

static inline CFNumberRef
swfb_num64(int64_t v)
{
	return CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &v);
}

static inline int
swfb_open(swfb_t *s, uint32_t width, uint32_t height, uint32_t stride,
    uint32_t fmt, int32_t off_x, int32_t off_y)
{
	CFMutableDictionaryRef props;
	CFNumberRef n;
	int32_t vw, vh, vbpr, vbpe;
	int64_t alloc;
	kern_return_t kr;
	io_service_t svc;
	uint64_t size[2] = { 0, 0 };
	uint32_t count = 2;

	memset(s, 0, sizeof(*s));
	props = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
	    &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
	if (props == NULL) {
		fprintf(stderr, "BRIDGE: no property dict\n");
		return -1;
	}
	vw = (int32_t)width;
	vh = (int32_t)height;
	vbpr = (int32_t)stride;
	vbpe = 4;
	alloc = (int64_t)stride * height;

#define SETNUM(key, expr) do { \
	n = (expr); \
	if (n == NULL) goto fail; \
	CFDictionarySetValue(props, (key), n); \
	CFRelease(n); \
} while (0)
	SETNUM(kIOSurfaceWidth, swfb_num32(vw));
	SETNUM(kIOSurfaceHeight, swfb_num32(vh));
	SETNUM(kIOSurfaceBytesPerRow, swfb_num32(vbpr));
	SETNUM(kIOSurfaceBytesPerElement, swfb_num32(vbpe));
	SETNUM(kIOSurfacePixelFormat, swfb_num32((int32_t)fmt));
	SETNUM(kIOSurfaceAllocSize, swfb_num64(alloc));
#undef SETNUM

	s->surface = IOSurfaceCreate(props);
	CFRelease(props);
	if (s->surface == NULL) {
		fprintf(stderr, "BRIDGE: IOSurfaceCreate failed\n");
		return -1;
	}
	s->id = IOSurfaceGetID(s->surface);
	s->width = width;
	s->height = height;
	s->off_x = off_x;
	s->off_y = off_y;
	s->bpr = IOSurfaceGetBytesPerRow(s->surface);
	kr = IOSurfaceLock(s->surface, 0, NULL);
	if (kr != kIOReturnSuccess) {
		fprintf(stderr, "BRIDGE: IOSurfaceLock 0x%x\n", kr);
		goto fail_surface;
	}
	s->locked = 1;
	s->base = (uint8_t *)IOSurfaceGetBaseAddress(s->surface);
	if (s->base == NULL) {
		fprintf(stderr, "BRIDGE: IOSurfaceGetBaseAddress NULL\n");
		goto fail_surface;
	}

	svc = IOServiceGetMatchingService(kIOMainPortDefault,
	    IOServiceMatching("AppleCLCD"));
	if (svc == 0) {
		svc = IOServiceGetMatchingService(kIOMainPortDefault,
		    IOServiceMatching("IOMobileFramebuffer"));
	}
	if (svc == 0) {
		fprintf(stderr, "BRIDGE: no AppleCLCD service\n");
		goto fail_surface;
	}
	kr = IOServiceOpen(svc, mach_task_self(), 0, &s->fb);
	IOObjectRelease(svc);
	if (kr != kIOReturnSuccess) {
		fprintf(stderr, "BRIDGE: IOServiceOpen 0x%x\n", kr);
		goto fail_surface;
	}
	kr = IOConnectCallScalarMethod(s->fb, 8, NULL, 0, size, &count);
	printf("BRIDGE: surface id=%u %ux%u bpr=%zu fmt=0x%x off=%d,%d base=%p\n",
	    s->id, s->width, s->height, s->bpr, fmt, s->off_x, s->off_y,
	    (void *)s->base);
	printf("BRIDGE: panel GetDisplaySize -> %llu x %llu (kr=0x%x cnt=%u)\n",
	    (unsigned long long)size[0], (unsigned long long)size[1], kr, count);
	return 0;

fail_surface:
	if (s->locked) {
		IOSurfaceUnlock(s->surface, 0, NULL);
		s->locked = 0;
	}
	CFRelease(s->surface);
	s->surface = NULL;
	return -1;
fail:
	CFRelease(props);
	fprintf(stderr, "BRIDGE: property allocation failed\n");
	return -1;
}

/* Present an arbitrary IOSurface id through the same AppleCLCD connection
 * (used for CAMetalLayer drawables created by frameworks). */
static inline int
swfb_present_surface(swfb_t *s, uint32_t surface_id, uint32_t *swap_id)
{
	uint8_t rec[SWFB_REC_SIZE];
	uint64_t id = 0;
	uint32_t count = 1;
	kern_return_t kr;

	kr = IOConnectCallScalarMethod(s->fb, 4, NULL, 0, &id, &count);
	if (kr != kIOReturnSuccess || count != 1) {
		fprintf(stderr, "BRIDGE: SwapBegin kr=0x%x count=%u\n", kr, count);
		return -1;
	}
	memset(rec, 0, sizeof(rec));
	swfb_put32(rec, 0x50, (uint32_t)id);
	swfb_put32(rec, 0x54, surface_id);
	swfb_put32(rec, 0x64, 0);
	swfb_put32(rec, 0x68, 0);
	swfb_put32(rec, 0x6c, s->width);
	swfb_put32(rec, 0x70, s->height);
	swfb_put32(rec, 0xc4, (uint32_t)s->off_x);
	swfb_put32(rec, 0xc8, (uint32_t)s->off_y);
	swfb_put32(rec, 0xcc, s->width);
	swfb_put32(rec, 0xd0, s->height);
	swfb_put32(rec, 0x104, 1u << 0);
	kr = IOConnectCallStructMethod(s->fb, 5, rec, sizeof(rec), NULL, NULL);
	if (kr != kIOReturnSuccess) {
		fprintf(stderr, "BRIDGE: SwapEnd kr=0x%x\n", kr);
		return -1;
	}
	if (swap_id != NULL) {
		*swap_id = (uint32_t)id;
	}
	return 0;
}

static inline int
swfb_present(swfb_t *s, uint32_t *swap_id)
{
	return swfb_present_surface(s, s->id, swap_id);
}

static inline void
swfb_close(swfb_t *s)
{
	if (s->fb != 0) {
		IOServiceClose(s->fb);
		s->fb = 0;
	}
	if (s->surface != NULL) {
		if (s->locked) {
			IOSurfaceUnlock(s->surface, 0, NULL);
			s->locked = 0;
		}
		CFRelease(s->surface);
		s->surface = NULL;
	}
	s->base = NULL;
}

#endif
