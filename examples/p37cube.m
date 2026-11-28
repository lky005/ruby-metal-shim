// P3.7-M0 acceptance app: the vkcube3d scene written against the standard
// Objective-C Metal API, rendered by the P37 Metal.framework replacement on
// top of the PanVK ICD, then presented through the SweetSurface bridge.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "sweetfb_bridge.h"

#define W SWFB_W
#define H SWFB_H
#define TEX 64
#define FRAMES 300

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

int
main(int argc, char **argv)
{
   setvbuf(stdout, NULL, _IONBF, 0);
   int frames = argc > 2 ? atoi(argv[2]) : FRAMES;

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

      MTLTextureDescriptor *ctd = [MTLTextureDescriptor
         texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                      width:W
                                     height:H
                                   mipmapped:NO];
      ctd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
      id<MTLTexture> color_tex = [dev newTextureWithDescriptor:ctd];
      MTLTextureDescriptor *dtd = [MTLTextureDescriptor
         texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                      width:W
                                     height:H
                                   mipmapped:NO];
      dtd.usage = MTLTextureUsageRenderTarget;
      id<MTLTexture> depth_tex = [dev newTextureWithDescriptor:dtd];
      if (!tex || !color_tex || !depth_tex) {
         printf("FAIL create textures\n");
         swfb_close(&fb);
         return 1;
      }

      NSString *libPath = getenv("P37_LIB")
                                ? [NSString stringWithUTF8String:getenv("P37_LIB")]
                                : @"./cube3d_p7sp.bin";
      NSData *libData = [NSData dataWithContentsOfFile:libPath];
      if (!libData) {
         printf("FAIL load cube3d_p7sp.bin\n");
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

      MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
      pd.vertexFunction = texV;
      pd.fragmentFunction = texF;
      pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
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
      rp.colorAttachments[0].texture = color_tex;
      rp.colorAttachments[0].loadAction = MTLLoadActionClear;
      rp.colorAttachments[0].storeAction = MTLStoreActionStore;
      const char *clr = getenv("P37_CLEAR");
      rp.colorAttachments[0].clearColor = clr
         ? MTLClearColorMake(1, 0, 1, 1)   /* magenta probe */
         : MTLClearColorMake(0, 0, 1, 1);
      rp.depthAttachment.texture = depth_tex;
      rp.depthAttachment.loadAction = MTLLoadActionClear;
      rp.depthAttachment.storeAction = MTLStoreActionDontCare;
      rp.depthAttachment.clearDepth = 1.0;

      float identity[16] = {1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1};
      float cube_m[16];
      uint8_t *copy = malloc((size_t)W * H * 4);
      if (!copy) {
         printf("FAIL malloc\n");
         swfb_close(&fb);
         return 1;
      }

      double t_start = now_sec();
      double t_render = 0, t_repack = 0, t_present = 0;
      uint32_t last_swap = 0;
      int checked = 0, failures = 0;

      for (int frame = 0; frame < frames; frame++) {
         double t0 = now_sec();
         float ay = getenv("P37_NOROT") ? 0.0f : (float)frame * (6.28318530718f / 240.0f);
         float ax = getenv("P37_NOROT") ? 0.0f : 0.35f + 0.15f * sinf((float)frame * 0.05f);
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

         [cb commit];
         [cb waitUntilCompleted];
         double t1 = now_sec();

         [color_tex getBytes:copy
                 bytesPerRow:W * 4
                  fromRegion:MTLRegionMake2D(0, 0, W, H)
                 mipmapLevel:0];

         if (!checked) {
            checked = 1;
            const uint8_t *px_red =
               copy + ((size_t)(H / 2) * W + (uint32_t)(W * 0.1125)) * 4;
            const uint8_t *px_bg =
               copy + ((size_t)(H * 5 / 100) * W + (uint32_t)(W * 0.95)) * 4;
            const uint8_t *px_top = copy + ((size_t)(H * 6 / 100) * W + W / 2) * 4;
            const uint8_t *px_blend =
               copy + ((size_t)(H * 85 / 100) * W + W / 2) * 4;
            const uint8_t *px_cube = copy + ((size_t)(H / 2) * W + W / 2) * 4;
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
            int ok_depth = px_red[0] > 200 && px_red[1] < 60 && px_red[2] < 60;
            int ok_tex = n_black > 100 && n_white > 100;
            int ok_blend = px_blend[1] > 100 && px_blend[1] < 220 &&
                           px_blend[1] > px_blend[0] + 40;
            int ok_cube = px_cube[0] > 200 && px_cube[1] < 60 && px_cube[2] > 200;
            printf("f0px red=%u,%u,%u bg=%u,%u,%u top=%u,%u,%u "
                   "blend=%u,%u,%u cube=%u,%u,%u\n",
                   px_red[0], px_red[1], px_red[2], px_bg[0], px_bg[1], px_bg[2],
                   px_top[0], px_top[1], px_top[2], px_blend[0], px_blend[1],
                   px_blend[2], px_cube[0], px_cube[1], px_cube[2]);
            printf("CHK depth=%s tex=%s blend=%s cube=%s black=%u white=%u\n",
                   ok_depth ? "OK" : "BAD", ok_tex ? "OK" : "BAD",
                   ok_blend ? "OK" : "BAD", ok_cube ? "OK" : "BAD", n_black, n_white);
            if (!ok_depth || !ok_tex || !ok_blend || !ok_cube)
               failures++;
         }
         if (frame == 0 && getenv("P37_DUMP")) {
            const char *dp = getenv("P37_DUMP");
            FILE *df = fopen(dp, "wb");
            if (df) {
               fprintf(df, "P6%c%d %d%c255%c", 10, W, H, 10, 10);
               for (size_t i = 0; i < (size_t)W * H; i++)
                  fwrite(copy + i * 4, 1, 3, df);
               fclose(df);
               printf("dumped %s%c", dp, 10);
            }
         }
         double t2 = now_sec();

         /* repack RGBA -> BGRA into the surface, alpha forced opaque */
         const uint8_t *src = copy;
         for (uint32_t y = 0; y < H; y++) {
            const uint8_t *srow = src + (size_t)y * W * 4;
            uint8_t *drow = fb.base + (size_t)y * fb.bpr;
            for (uint32_t x = 0; x < W; x++) {
               const uint8_t *sp = srow + x * 4;
               uint8_t *dp = drow + x * 4;
               dp[0] = sp[2];
               dp[1] = sp[1];
               dp[2] = sp[0];
               dp[3] = 255;
            }
         }

         if (swfb_present(&fb, &last_swap)) {
            printf("frame %d: present failed\n", frame);
            failures++;
            break;
         }
         double t3 = now_sec();
         t_render += t1 - t0;
         t_repack += t2 - t1;
         t_present += t3 - t2;

         if ((frame + 1) % 100 == 0) {
            double el = now_sec() - t_start;
            printf("frame %d/%d  %.1f fps\n", frame + 1, frames, (frame + 1) / el);
         }
      }

      double total = now_sec() - t_start;
      if (failures) {
         printf("RESULT: FAILED\n");
         free(copy);
         swfb_close(&fb);
         return 1;
      }
      printf("\n=== %dx%d  %d frames ===\n", W, H, frames);
      printf("total     %.2f s\n", total);
      printf("avg fps   %.2f\n", frames / total);
      printf("render    %.2f ms/frame\n", t_render * 1000.0 / frames);
      printf("repack    %.2f ms/frame\n", t_repack * 1000.0 / frames);
      printf("present   %.2f ms/frame\n", t_present * 1000.0 / frames);
      printf("last swap %u\n", last_swap);
      printf("PASS p37cube %d frames\n", frames);
      free(copy);
   }
   swfb_close(&fb);
   return 0;
}