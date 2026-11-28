/* P3.7-M2a shim extensions visible to the smoke app (not part of Metal). */
#ifndef P37_EXT_H
#define P37_EXT_H

#include <IOSurface/IOSurfaceRef.h>

#ifdef __OBJC__
/* Fallback layer/drawable implemented inside the shim, used when the system
 * CAMetalLayer cannot allocate drawables in a non-SpringBoard process. The
 * object exposes device/pixelFormat/framebufferOnly/drawableSize/
 * maximumDrawableCount/allowsNextDrawableTimeout/nextDrawable. */
id P37CreateFallbackLayer(id device);

/* Mark a texture as a framebuffer-fetch source: it may be sampled while it is
 * also bound as the render target (attachment feedback loop). */
void P37TextureSetFeedback(id texture);

/* Whether the underlying Vulkan device exposes the attachment feedback loop
 * needed for framebuffer fetch. */
int P37FeedbackLoopSupported(void);
#endif

/* IOSurface backing an MTLDrawable/MTLTexture created through the shim. */
IOSurfaceRef P37DrawableIOSurface(id drawable);

#endif