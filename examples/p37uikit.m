// P3.7-M2a acceptance smoke: a real UIKit window plus a CAMetalLayer whose
// content is drawn with the standard ObjC Metal API through the P37 shim on
// top of PanVK, then presented through SweetSurface/AppleCLCD at 540x1200.
//
// Modes (P37_MODE):
//   self  (default) : shim fallback layer/drawable (IOSurface-backed, 2 slots)
//   ca              : system QuartzCore CAMetalLayer nextDrawable/present probe
//   plain           : no layer, render to a plain texture (M0 regression path)
// P37_UIKIT=1 forces the UIWindow/UIView construction probe.
// P37_MRT=1     adds a second colour attachment (standard MRT pass probe).
// P37_SWEET=0   skips panel present (Metal-level isolation).
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/CAMetalLayer.h>
#import <Metal/Metal.h>
#include <math.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "sweetfb_bridge.h"
#include "p37_ext.h"

#define W SWFB_W
#define H SWFB_H
#define TEX 64

@protocol P37Layer <NSObject>
@property(nonatomic, strong) id device;
@property(nonatomic) MTLPixelFormat pixelFormat;
@property(nonatomic) BOOL framebufferOnly;
@property(nonatomic) CGSize drawableSize;
@property(nonatomic) NSUInteger maximumDrawableCount;
@property(nonatomic) BOOL allowsNextDrawableTimeout;
- (id)nextDrawable;
@end

static void
on_alarm(int sig)
{
   (void)sig;
   const char m[] = "TIMEOUT p37uikit\n";
   write(1, m, sizeof(m) - 1);
   _exit(3);
}

static double
now_sec(void)
{
   struct timespec ts;
   clock_gettime(CLOCK_MONOTONIC, &ts);
   return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

static void
emit(float *v, float x, float y, float z, float u, float w, const float c[4])
{
   v[0] = x; v[1] = y; v[2] = z;
   v[3] = u; v[4] = w;
   v[5] = c[0]; v[6] = c[1]; v[7] = c[2]; v[8] = c[3];
}

static void
rgb_of(const uint8_t *p, int bgra, unsigned *r, unsigned *g, unsigned *b)
{
   if (bgra) {
      *b = p[0];
      *g = p[1];
      *r = p[2];
   } else {
      *r = p[0];
      *g = p[1];
      *b = p[2];
   }
}

int
main(int argc, char **argv)
{
   setvbuf(stdout, NULL, _IONBF, 0);
   signal(SIGALRM, on_alarm);
   int alarm_s = getenv("P37_ALARM") ? atoi(getenv("P37_ALARM")) : 90;
   alarm(alarm_s);
   int frames = argc > 2 ? atoi(argv[2]) : 60;
   const char *mode = getenv("P37_MODE");
   if (!mode)
      mode = "self";
   int want_uikit = strcmp(mode, "ca") == 0 || getenv("P37_UIKIT") != NULL;
   int want_mrt = getenv("P37_MRT") != NULL;
   int do_sweet = getenv("P37_SWEET") == NULL;
   int bgra = strcmp(mode, "plain") != 0;

   printf("p37uikit: mode=%s mrt=%d frames=%d size=%dx%d\n", mode, want_mrt, frames, W, H);

   swfb_t fb;
   if (swfb_open(&fb, W, H, SWFB_STRIDE, SWFB_FMT, SWFB_OFF_X, SWFB_OFF_Y)) {
      printf("FAIL display bridge\n");
      return 1;
   }

   @autoreleasepool {
      id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
      if (!dev) {
         printf("FAIL MTLCreateSystemDefaultDevice\n");
         swfb_close(&fb);
         return 1;
      }
      printf("device: %s\n", [dev.name UTF8String]);
      printf("apple5=%d apple6=%d apple7=%d\n",
             [dev supportsFamily:MTLGPUFamilyApple5],
             [dev supportsFamily:MTLGPUFamilyApple6],
             [dev supportsFamily:MTLGPUFamilyApple7]);

      id<MTLCommandQueue> queue = [dev newCommandQueue];

      static const float white[4] = {1, 1, 1, 1};
      static const float redc[4] = {1, 0, 0, 1};
      static const float bluec[4] = {0, 0, 1, 1};
      static const float green_half[4] = {0, 1, 0, 0.5f};
      static const float face_cols[6][4] = {
         {1, 0, 1, 1}, {0, 1, 1, 1}, {1, 0, 0, 1},
         {0, 1, 0, 1}, {1, 1, 0, 1}, {0, 0, 1, 1}};
      float verts[40 * 9];
      float *v = verts;
      emit(v, -1, -1, 0.9f, 0, 0, white); v += 9;
      emit(v, 1, -1, 0.9f, 8, 0, white); v += 9;
      emit(v, 1, 1, 0.9f, 8, 8, white); v += 9;
      emit(v, -1, 1, 0.9f, 0, 8, white); v += 9;
      emit(v, -0.95f, -0.12f, 0.2f, 0, 0, redc); v += 9;
      emit(v, -0.60f, -0.12f, 0.2f, 0, 0, redc); v += 9;
      emit(v, -0.60f, 0.12f, 0.2f, 0, 0, redc); v += 9;
      emit(v, -0.95f, 0.12f, 0.2f, 0, 0, redc); v += 9;
      emit(v, -0.95f, -0.12f, 0.5f, 0, 0, bluec); v += 9;
      emit(v, -0.60f, -0.12f, 0.5f, 0, 0, bluec); v += 9;
      emit(v, -0.60f, 0.12f, 0.5f, 0, 0, bluec); v += 9;
      emit(v, -0.95f, 0.12f, 0.5f, 0, 0, bluec); v += 9;
#define FACE(x0, y0, z0, x1, y1, z1, x2, y2, z2, x3, y3, z3, c)                \
   do {                                                                       \
      emit(v, x0, y0, z0, 0, 0, face_cols[c]); v += 9;                        \
      emit(v, x1, y1, z1, 0, 0, face_cols[c]); v += 9;                        \
      emit(v, x2, y2, z2, 0, 0, face_cols[c]); v += 9;                        \
      emit(v, x3, y3, z3, 0, 0, face_cols[c]); v += 9;                        \
   } while (0)
      FACE(-0.14f, -0.14f, -0.14f, 0.14f, -0.14f, -0.14f,
           0.14f, 0.14f, -0.14f, -0.14f, 0.14f, -0.14f, 0);
      FACE(0.14f, -0.14f, 0.14f, -0.14f, -0.14f, 0.14f,
           -0.14f, 0.14f, 0.14f, 0.14f, 0.14f, 0.14f, 1);
      FACE(-0.14f, -0.14f, 0.14f, -0.14f, -0.14f, -0.14f,
           -0.14f, 0.14f, -0.14f, -0.14f, 0.14f, 0.14f, 2);
      FACE(0.14f, -0.14f, -0.14f, 0.14f, -0.14f, 0.14f,
           0.14f, 0.14f, 0.14f, 0.14f, 0.14f, -0.14f, 3);
      FACE(-0.14f, 0.14f, -0.14f, 0.14f, 0.14f, -0.14f,
           0.14f, 0.14f, 0.14f, -0.14f, 0.14f, 0.14f, 4);
      FACE(-0.14f, -0.14f, 0.14f, 0.14f, -0.14f, 0.14f,
           0.14f, -0.14f, -0.14f, -0.14f, -0.14f, -0.14f, 5);
#undef FACE
      emit(v, -1, 0.2f, 0.05f, 0, 0, green_half); v += 9;
      emit(v, 1, 0.2f, 0.05f, 0, 0, green_half); v += 9;
      emit(v, 1, 1, 0.05f, 0, 0, green_half); v += 9;
      emit(v, -1, 1, 0.05f, 0, 0, green_half); v += 9;

      uint16_t idx[60];
      static const uint16_t qpat[6] = {0, 1, 2, 0, 2, 3};
      static const uint16_t vbase[4] = {0, 4, 8, 36};
      static const uint16_t ibase[4] = {0, 6, 12, 54};
      for (int k = 0; k < 4; k++)
         for (int j = 0; j < 6; j++)
            idx[ibase[k] + j] = (uint16_t)(vbase[k] + qpat[j]);
      for (int f = 0; f < 6; f++) {
         uint16_t b = (uint16_t)(12 + f * 4);
         idx[18 + f * 6 + 0] = b;
         idx[18 + f * 6 + 1] = b + 1;
         idx[18 + f * 6 + 2] = b + 2;
         idx[18 + f * 6 + 3] = b;
         idx[18 + f * 6 + 4] = b + 2;
         idx[18 + f * 6 + 5] = b + 3;
      }

      id<MTLBuffer> vbuf = [dev newBufferWithBytes:verts
                                            length:sizeof(verts)
                                           options:MTLResourceStorageModeShared];
      id<MTLBuffer> ibuf = [dev newBufferWithBytes:idx
                                            length:sizeof(idx)
                                           options:MTLResourceStorageModeShared];

      MTLTextureDescriptor *td = [MTLTextureDescriptor
         texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                      width:TEX
                                     height:TEX
                                   mipmapped:NO];
      id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
      uint8_t checker[TEX * TEX * 4];
      for (int y = 0; y < TEX; y++) {
         for (int x = 0; x < TEX; x++) {
            uint8_t on = ((x / 8 + y / 8) & 1) ? 255 : 0;
            uint8_t *q = checker + (y * TEX + x) * 4;
            q[0] = q[1] = q[2] = on;
            q[3] = 255;
         }
      }
      [tex replaceRegion:MTLRegionMake2D(0, 0, TEX, TEX)
             mipmapLevel:0
               withBytes:checker
             bytesPerRow:TEX * 4];

      MTLTextureDescriptor *dtd = [MTLTextureDescriptor
         texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                      width:W
                                     height:H
                                   mipmapped:NO];
      dtd.usage = MTLTextureUsageRenderTarget;
      id<MTLTexture> depth_tex = [dev newTextureWithDescriptor:dtd];
      if (!tex || !depth_tex) {
         printf("FAIL create textures\n");
         swfb_close(&fb);
         return 1;
      }

      MTLTextureDescriptor *mrt2d = [MTLTextureDescriptor
         texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                      width:W
                                     height:H
                                   mipmapped:NO];
      mrt2d.usage = MTLTextureUsageRenderTarget;
      id<MTLTexture> mrt2 = want_mrt ? [dev newTextureWithDescriptor:mrt2d] : nil;

      MTLTextureDescriptor *plaind = [MTLTextureDescriptor
         texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                      width:W
                                     height:H
                                   mipmapped:NO];
      plaind.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
      id<MTLTexture> plain_tex = (!bgra) ? [dev newTextureWithDescriptor:plaind] : nil;

      id<P37Layer> layer = nil;
      if (bgra) {
         if (strcmp(mode, "ca") == 0) {
            if (getenv("P37_UIKIT_WINDOW") != NULL) @try {
               printf("uikit: stage window alloc\n");
               UIWindow *win = [[UIWindow alloc] initWithFrame:CGRectMake(0, 0, W, H)];
               printf("uikit: stage viewcontroller\n");
               UIViewController *vc = [UIViewController new];
               vc.view.backgroundColor = [UIColor blackColor];
               vc.view.frame = CGRectMake(0, 0, W, H);
               win.rootViewController = vc;
               printf("uikit: stage makeKeyAndVisible\n");
               [win makeKeyAndVisible];
               printf("uikit: stage metal layer alloc\n");
               CAMetalLayer *l = [CAMetalLayer layer];
               l.device = dev;
               l.pixelFormat = MTLPixelFormatBGRA8Unorm;
               l.framebufferOnly = YES;
               l.drawableSize = CGSizeMake(W, H);
               l.maximumDrawableCount = 2;
               l.allowsNextDrawableTimeout = YES;
               l.frame = CGRectMake(0, 0, W, H);
               printf("uikit: stage addSublayer\n");
               [vc.view.layer addSublayer:l];
               layer = (id<P37Layer>)l;
               printf("uikit: window ok win=%p vc=%p layer=%p\n", win, vc, l);
            } @catch (NSException *ex) {
               printf("uikit: window/layer failed: %s: %s\n",
                      ex.name.UTF8String ?: "?", ex.reason.UTF8String ?: "?");
            }
            if (!layer) {
               @try {
                  CAMetalLayer *l = [CAMetalLayer layer];
                  l.device = dev;
                  l.pixelFormat = MTLPixelFormatBGRA8Unorm;
                  l.framebufferOnly = YES;
                  l.drawableSize = CGSizeMake(W, H);
                  l.maximumDrawableCount = 2;
                  layer = (id<P37Layer>)l;
                  printf("uikit: standalone CAMetalLayer %p\n", l);
               } @catch (NSException *ex) {
                  printf("ca: standalone layer failed: %s\n", ex.reason.UTF8String ?: "?");
               }
            }
         } else {
            layer = (id<P37Layer>)P37CreateFallbackLayer(dev);
            layer.device = dev;
            layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
            layer.framebufferOnly = YES;
            layer.drawableSize = CGSizeMake(W, H);
            layer.maximumDrawableCount = 2;
            layer.allowsNextDrawableTimeout = YES;
            printf("layer: shim fallback %p\n", layer);
            if (want_uikit) {
               @try {
                  printf("uikit: view probe stage alloc\n");
                  UIView *view = [[UIView alloc] initWithFrame:CGRectMake(0, 0, W, H)];
                  view.backgroundColor = [UIColor blackColor];
                  UIView *sub = [[UIView alloc] initWithFrame:CGRectMake(10, 10, 100, 100)];
                  [view addSubview:sub];
                  printf("uikit: view probe ok view=%p subviews=%lu layer=%p\n",
                         view, (unsigned long)view.subviews.count, view.layer);
               } @catch (NSException *ex) {
                  printf("uikit: view probe failed: %s\n", ex.reason.UTF8String ?: "?");
               }
            }
         }
         if (!layer) {
            printf("FAIL no layer\n");
            swfb_close(&fb);
            return 1;
         }
      }

      NSString *libPath = getenv("P37_LIB")
                               ? [NSString stringWithUTF8String:getenv("P37_LIB")]
                               : @"./cube3d_p7sp.bin";
      NSData *libData = [NSData dataWithContentsOfFile:libPath];
      if (!libData) {
         printf("FAIL load %s\n", libPath.UTF8String);
         swfb_close(&fb);
         return 1;
      }
      dispatch_data_t dd = dispatch_data_create(libData.bytes, libData.length, NULL,
                                                DISPATCH_DATA_DESTRUCTOR_DEFAULT);
      NSError *err = nil;
      id<MTLLibrary> lib = [dev newLibraryWithData:dd error:&err];
      if (!lib) {
         printf("FAIL library: %s\n", err.localizedDescription.UTF8String);
         swfb_close(&fb);
         return 1;
      }
      id<MTLFunction> texV = [lib newFunctionWithName:@"tex_vs"];
      id<MTLFunction> texF = [lib newFunctionWithName:@"tex_fs"];
      id<MTLFunction> solV = [lib newFunctionWithName:@"solid_vs"];
      id<MTLFunction> solF = [lib newFunctionWithName:@"solid_fs"];
      if (!texV || !texF || !solV || !solF) {
         printf("FAIL resolve functions\n");
         swfb_close(&fb);
         return 1;
      }

      MTLPixelFormat color_fmt = bgra ? MTLPixelFormatBGRA8Unorm : MTLPixelFormatRGBA8Unorm;
      MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
      pd.vertexFunction = texV;
      pd.fragmentFunction = texF;
      pd.colorAttachments[0].pixelFormat = color_fmt;
      if (want_mrt)
         pd.colorAttachments[1].pixelFormat = MTLPixelFormatBGRA8Unorm;
      pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
      id<MTLRenderPipelineState> pTex = [dev newRenderPipelineStateWithDescriptor:pd
                                                                            error:&err];
      pd.vertexFunction = solV;
      pd.fragmentFunction = solF;
      id<MTLRenderPipelineState> pSolid = [dev newRenderPipelineStateWithDescriptor:pd
                                                                              error:&err];
      pd.colorAttachments[0].blendingEnabled = YES;
      pd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
      pd.colorAttachments[0].destinationRGBBlendFactor =
         MTLBlendFactorOneMinusSourceAlpha;
      id<MTLRenderPipelineState> pBlend = [dev newRenderPipelineStateWithDescriptor:pd
                                                                              error:&err];
      if (!pTex || !pSolid || !pBlend) {
         printf("FAIL pipelines: %s\n", err.localizedDescription.UTF8String);
         swfb_close(&fb);
         return 1;
      }
      printf("pipelines ok (fmt=%s mrt=%d)\n", bgra ? "BGRA8" : "RGBA8", want_mrt);

      MTLSamplerDescriptor *sdesc = [MTLSamplerDescriptor new];
      sdesc.minFilter = MTLSamplerMinMagFilterNearest;
      sdesc.magFilter = MTLSamplerMinMagFilterNearest;
      sdesc.sAddressMode = MTLSamplerAddressModeRepeat;
      sdesc.tAddressMode = MTLSamplerAddressModeRepeat;
      id<MTLSamplerState> samp = [dev newSamplerStateWithDescriptor:sdesc];

      MTLDepthStencilDescriptor *dsd = [MTLDepthStencilDescriptor new];
      dsd.depthCompareFunction = MTLCompareFunctionLessEqual;
      dsd.depthWriteEnabled = YES;
      id<MTLDepthStencilState> ds_opaque = [dev newDepthStencilStateWithDescriptor:dsd];
      dsd.depthWriteEnabled = NO;
      id<MTLDepthStencilState> ds_blend = [dev newDepthStencilStateWithDescriptor:dsd];

      MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor new];
      rp.colorAttachments[0].loadAction = MTLLoadActionClear;
      rp.colorAttachments[0].storeAction = MTLStoreActionStore;
      rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 1, 1);
      if (want_mrt) {
         rp.colorAttachments[1].texture = mrt2;
         rp.colorAttachments[1].loadAction = MTLLoadActionClear;
         rp.colorAttachments[1].storeAction = MTLStoreActionStore;
         rp.colorAttachments[1].clearColor = MTLClearColorMake(0, 1, 0, 1);
      }
      rp.depthAttachment.texture = depth_tex;
      rp.depthAttachment.loadAction = MTLLoadActionClear;
      rp.depthAttachment.storeAction = MTLStoreActionDontCare;
      rp.depthAttachment.clearDepth = 1.0;

      float identity[16] = {1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1};
      float cube_m[16];
      uint8_t *copy = malloc((size_t)W * H * 4);
      uint8_t *copy2 = want_mrt ? malloc((size_t)W * H * 4) : NULL;
      if (!copy || (want_mrt && !copy2)) {
         printf("FAIL malloc\n");
         swfb_close(&fb);
         return 1;
      }

      alarm(alarm_s);
      double t_start = now_sec();
      double t_render = 0, t_repack = 0, t_present = 0;
      uint32_t last_swap = 0;
      int checked = 0, failures = 0, drawn = 0;
      IOSurfaceRef last_surf = NULL;

      for (int frame = 0; frame < frames; frame++) {
         double t0 = now_sec();
         id drawable = nil;
         id<MTLTexture> target = plain_tex;
         if (layer) {
            drawable = [layer nextDrawable];
            if (!drawable) {
               printf("FAIL nextDrawable at frame %d (mode=%s)\n", frame, mode);
               failures++;
               break;
            }
            target = [drawable respondsToSelector:@selector(texture)]
                         ? [drawable texture]
                         : nil;
            if (!target) {
               printf("FAIL drawable without texture at frame %d\n", frame);
               failures++;
               break;
            }
            if (!checked)
               printf("drawable: %s tex=%s %lux%lu fmt=%u\n",
                      object_getClassName(drawable), object_getClassName(target),
                      (unsigned long)[target width], (unsigned long)[target height],
                      (unsigned)[target pixelFormat]);
         }
         rp.colorAttachments[0].texture = target;

         float ay = getenv("P37_NOROT")
                        ? 0.0f
                        : (float)frame * (6.28318530718f / 240.0f);
         float ax = getenv("P37_NOROT") ? 0.0f
                                        : 0.35f + 0.15f * sinf((float)frame * 0.05f);
         float cy = cosf(ay), sy = sinf(ay), cx = cosf(ax), sx = sinf(ax);
         const float kAspect = (float)H / (float)W;
         cube_m[0] = cy * kAspect; cube_m[1] = 0; cube_m[2] = -sy * kAspect;
         cube_m[3] = 0;
         cube_m[4] = sy * sx * kAspect; cube_m[5] = cx; cube_m[6] = cy * sx;
         cube_m[7] = 0;
         cube_m[8] = sy * cx * kAspect; cube_m[9] = -sx; cube_m[10] = cy * cx;
         cube_m[11] = 0;
         cube_m[12] = 0; cube_m[13] = 0; cube_m[14] = 0.52f; cube_m[15] = 1;

         id<MTLCommandBuffer> cb = [queue commandBuffer];
         id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
         if (!e) {
            printf("FAIL encoder at frame %d\n", frame);
            failures++;
            break;
         }
         [e setRenderPipelineState:pTex];
         [e setVertexBuffer:vbuf offset:0 atIndex:0];
         [e setVertexBytes:identity length:64 atIndex:1];
         [e setFragmentTexture:tex atIndex:0];
         [e setFragmentSamplerState:samp atIndex:0];
         [e drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                       indexCount:6
                        indexType:MTLIndexTypeUInt16
                      indexBuffer:ibuf
                indexBufferOffset:0];

         [e setRenderPipelineState:pSolid];
         [e setDepthStencilState:ds_opaque];
         [e setVertexBytes:identity length:64 atIndex:1];
         [e drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                       indexCount:6
                        indexType:MTLIndexTypeUInt16
                      indexBuffer:ibuf
                indexBufferOffset:12];
         [e drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                       indexCount:6
                        indexType:MTLIndexTypeUInt16
                      indexBuffer:ibuf
                indexBufferOffset:24];
         [e setVertexBytes:cube_m length:64 atIndex:1];
         [e drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                       indexCount:36
                        indexType:MTLIndexTypeUInt16
                      indexBuffer:ibuf
                indexBufferOffset:36];

         [e setRenderPipelineState:pBlend];
         [e setDepthStencilState:ds_blend];
         [e setVertexBytes:identity length:64 atIndex:1];
         [e drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                       indexCount:6
                        indexType:MTLIndexTypeUInt16
                      indexBuffer:ibuf
                indexBufferOffset:108];
         [e endEncoding];

         if (drawable)
            [cb presentDrawable:drawable];
         [cb commit];
         [cb waitUntilCompleted];
         double t1 = now_sec();

         [target getBytes:copy
               bytesPerRow:W * 4
                fromRegion:MTLRegionMake2D(0, 0, W, H)
               mipmapLevel:0];

         if (want_mrt && copy2 && !checked) {
            [mrt2 getBytes:copy2
                bytesPerRow:W * 4
                 fromRegion:MTLRegionMake2D(0, 0, W, H)
                mipmapLevel:0];
         }

         if (!checked) {
            checked = 1;
            const uint8_t *p_red =
               copy + ((size_t)(H / 2) * W + (uint32_t)(W * 0.1125)) * 4;
            const uint8_t *p_top = copy + ((size_t)(H * 6 / 100) * W + W / 2) * 4;
            const uint8_t *p_blend =
               copy + ((size_t)(H * 85 / 100) * W + W / 2) * 4;
            const uint8_t *p_cube =
               copy + ((size_t)(H / 2) * W + W / 2) * 4;
            const uint8_t *p_bg =
               copy + ((size_t)(H * 5 / 100) * W + (uint32_t)(W * 0.95)) * 4;
            unsigned rr, rg, rb, tr, tg, tb, br, bg, bb, cr, cg, cb2, gr, gg, gb;
            rgb_of(p_red, bgra, &rr, &rg, &rb);
            rgb_of(p_top, bgra, &tr, &tg, &tb);
            rgb_of(p_blend, bgra, &br, &bg, &bb);
            rgb_of(p_cube, bgra, &cr, &cg, &cb2);
            rgb_of(p_bg, bgra, &gr, &gg, &gb);
            uint32_t n_black = 0, n_white = 0;
            for (uint32_t yy = 0; yy < H; yy += 16) {
               for (uint32_t xx = 0; xx < W; xx += 16) {
                  const uint8_t *q = copy + ((size_t)yy * W + xx) * 4;
                  if (q[0] == 0 && q[1] == 0 && q[2] == 0)
                     n_black++;
                  else if (q[0] == 255 && q[1] == 255 && q[2] == 255)
                     n_white++;
               }
            }
            int ok_depth = rr > 200 && rg < 60 && rb < 60;
            int ok_tex = n_black > 100 && n_white > 100;
            int ok_blend = bg > 100 && bg < 220 && bg > br + 40;
            int ok_cube = cr > 200 && cg < 60 && cb2 > 200;
            int ok_mrt = 1;
            if (want_mrt && copy2) {
               unsigned mr = 0, mg = 0, mb = 0;
               const uint8_t *q = copy2 + ((size_t)(H / 2) * W + W / 2) * 4;
               rgb_of(q, 1, &mr, &mg, &mb);
               ok_mrt = mg > 200 && mr < 60 && mb < 60;
               printf("mrt2 center=%u,%u,%u\n", mr, mg, mb);
            }
            printf("f0px red=%u,%u,%u bg=%u,%u,%u top=%u,%u,%u blend=%u,%u,%u "
                   "cube=%u,%u,%u\n",
                   rr, rg, rb, gr, gg, gb, tr, tg, tb, br, bg, bb, cr, cg, cb2);
            printf("CHK depth=%s tex=%s blend=%s cube=%s mrt=%s black=%u white=%u\n",
                   ok_depth ? "OK" : "BAD", ok_tex ? "OK" : "BAD",
                   ok_blend ? "OK" : "BAD", ok_cube ? "OK" : "BAD",
                   ok_mrt ? "OK" : "BAD", n_black, n_white);
            if (!ok_depth || !ok_tex || !ok_blend || !ok_cube || !ok_mrt)
               failures++;
            if (p_cube[3] != 255)
               printf("note: cube alpha=%u\n", p_cube[3]);
         }
         if (frame == 0 && getenv("P37_DUMP")) {
            const char *dp = getenv("P37_DUMP");
            FILE *df = fopen(dp, "wb");
            if (df) {
               fprintf(df, "P6%c%d %d%c255%c", 10, W, H, 10, 10);
               for (size_t i = 0; i < (size_t)W * H; i++) {
                  uint8_t rgb[3];
                  if (bgra) {
                     rgb[0] = copy[i * 4 + 2];
                     rgb[1] = copy[i * 4 + 1];
                     rgb[2] = copy[i * 4 + 0];
                  } else {
                     rgb[0] = copy[i * 4 + 0];
                     rgb[1] = copy[i * 4 + 1];
                     rgb[2] = copy[i * 4 + 2];
                  }
                  fwrite(rgb, 1, 3, df);
               }
               fclose(df);
               printf("dumped %s%c", dp, 10);
            }
         }
         double t2 = now_sec();

         if (do_sweet) {
            IOSurfaceRef surf = drawable ? P37DrawableIOSurface(drawable) : NULL;
            int pr = -1;
            if (surf) {
               last_surf = surf;
               pr = swfb_present_surface(&fb, IOSurfaceGetID(surf), &last_swap);
            } else {
               /* No IOSurface: repack into the bridge's own surface. */
               for (uint32_t y = 0; y < H; y++) {
                  const uint8_t *srow = copy + (size_t)y * W * 4;
                  uint8_t *drow = fb.base + (size_t)y * fb.bpr;
                  for (uint32_t x = 0; x < W; x++) {
                     const uint8_t *sp = srow + x * 4;
                     uint8_t *dp2 = drow + x * 4;
                     if (bgra) {
                        dp2[0] = sp[0];
                        dp2[1] = sp[1];
                        dp2[2] = sp[2];
                     } else {
                        dp2[0] = sp[2];
                        dp2[1] = sp[1];
                        dp2[2] = sp[0];
                     }
                     dp2[3] = 255;
                  }
               }
               pr = swfb_present(&fb, &last_swap);
            }
            if (pr) {
               printf("frame %d: present failed\n", frame);
               failures++;
               break;
            }
         }
         double t3 = now_sec();
         t_render += t1 - t0;
         t_repack += t2 - t1;
         t_present += t3 - t2;
         drawn++;
         if ((frame + 1) % 60 == 0)
            printf("frame %d/%d  %.1f fps\n", frame + 1, frames,
                   (frame + 1) / (now_sec() - t_start));
      }
      alarm(0);

      double total = now_sec() - t_start;
      printf("\n=== %dx%d  %d frames (mode=%s) ===\n", W, H, drawn, mode);
      if (drawn > 0) {
         printf("total     %.2f s\n", total);
         printf("avg fps   %.2f\n", drawn / total);
         printf("render    %.2f ms/frame\n", t_render * 1000.0 / drawn);
         printf("repack    %.2f ms/frame\n", t_repack * 1000.0 / drawn);
         printf("present   %.2f ms/frame\n", t_present * 1000.0 / drawn);
      }
      printf("last swap %u\n", last_swap);
      if (last_surf)
         printf("last surface id %u\n", IOSurfaceGetID(last_surf));
      if (failures || drawn != frames) {
         printf("RESULT: FAILED (failures=%d drawn=%d)\n", failures, drawn);
         free(copy);
         free(copy2);
         swfb_close(&fb);
         return 1;
      }
      printf("PASS p37uikit %d frames\n", drawn);
      free(copy);
      free(copy2);
   }
   swfb_close(&fb);
   return 0;
}