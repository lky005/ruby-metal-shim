// P3.7-M1c acceptance app #2: native .metallib gaussian blur.
// Renders a full-screen quad sampling a 64x64 black|white split texture through
// a 3x3 gaussian blur fragment shader compiled by Apple's own metal compiler
// and translated AIR -> SPIR-V. Asserts the blur actually softened the edge.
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
#define FRAMES 60

static double
now_sec(void)
{
   struct timespec ts;
   clock_gettime(CLOCK_MONOTONIC, &ts);
   return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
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
         printf("FAIL device\n");
         swfb_close(&fb);
         return 1;
      }
      id<MTLCommandQueue> queue = [dev newCommandQueue];

      /* full-screen quad, uv 0..1 (single texture, no repeat needed) */
      static const float verts[4 * 9] = {
         -1, -1, 0.9f, 0, 1, 1, 1, 1, 1,
          1, -1, 0.9f, 1, 1, 1, 1, 1, 1,
          1,  1, 0.9f, 1, 0, 1, 1, 1, 1,
         -1,  1, 0.9f, 0, 0, 1, 1, 1, 1,
      };
      static const uint16_t idx[6] = {0, 1, 2, 0, 2, 3};
      id<MTLBuffer> vbuf = [dev newBufferWithBytes:verts length:sizeof(verts)
                                           options:MTLResourceStorageModeShared];
      id<MTLBuffer> ibuf = [dev newBufferWithBytes:idx length:sizeof(idx)
                                           options:MTLResourceStorageModeShared];

      /* input texture: left half black, right half white */
      MTLTextureDescriptor *td = [MTLTextureDescriptor
         texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                      width:TEX height:TEX mipmapped:NO];
      id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
      uint8_t src[TEX * TEX * 4];
      for (int y = 0; y < TEX; y++) {
         for (int x = 0; x < TEX; x++) {
            uint8_t v = (x < TEX / 2) ? 0 : 255;
            uint8_t *q = src + (y * TEX + x) * 4;
            q[0] = q[1] = q[2] = v;
            q[3] = 255;
         }
      }
      [tex replaceRegion:MTLRegionMake2D(0, 0, TEX, TEX) mipmapLevel:0
               withBytes:src bytesPerRow:TEX * 4];

      MTLTextureDescriptor *ctd = [MTLTextureDescriptor
         texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                      width:W height:H mipmapped:NO];
      ctd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
      id<MTLTexture> color_tex = [dev newTextureWithDescriptor:ctd];
      MTLTextureDescriptor *dtd = [MTLTextureDescriptor
         texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                      width:W height:H mipmapped:NO];
      dtd.usage = MTLTextureUsageRenderTarget;
      id<MTLTexture> depth_tex = [dev newTextureWithDescriptor:dtd];
      if (!tex || !color_tex || !depth_tex) {
         printf("FAIL textures\n");
         swfb_close(&fb);
         return 1;
      }

      NSString *libPath = getenv("P37_LIB")
                            ? [NSString stringWithUTF8String:getenv("P37_LIB")]
                            : @"./blur_p7sp.bin";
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
      id<MTLFunction> vs = [lib newFunctionWithName:@"blur_vs"];
      id<MTLFunction> fs = [lib newFunctionWithName:@"blur_fs"];
      if (!lib || !vs || !fs) {
         printf("FAIL library/functions\n");
         swfb_close(&fb);
         return 1;
      }

      MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
      pd.vertexFunction = vs;
      pd.fragmentFunction = fs;
      pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
      pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
      id<MTLRenderPipelineState> pipe = [dev newRenderPipelineStateWithDescriptor:pd
                                                                            error:&err];
      if (!pipe) {
         printf("FAIL pipeline: %s\n", err.localizedDescription.UTF8String);
         swfb_close(&fb);
         return 1;
      }

      MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
      sd.minFilter = MTLSamplerMinMagFilterNearest;
      sd.magFilter = MTLSamplerMinMagFilterNearest;
      sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
      sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
      id<MTLSamplerState> samp = [dev newSamplerStateWithDescriptor:sd];

      MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor new];
      rp.colorAttachments[0].texture = color_tex;
      rp.colorAttachments[0].loadAction = MTLLoadActionClear;
      rp.colorAttachments[0].storeAction = MTLStoreActionStore;
      rp.colorAttachments[0].clearColor = MTLClearColorMake(1, 0, 1, 1);
      rp.depthAttachment.texture = depth_tex;
      rp.depthAttachment.loadAction = MTLLoadActionClear;
      rp.depthAttachment.storeAction = MTLStoreActionDontCare;
      rp.depthAttachment.clearDepth = 1.0;

      static const float identity[16] = {1, 0, 0, 0, 0, 1, 0, 0,
                                         0, 0, 1, 0, 0, 0, 0, 1};
      uint8_t *copy = malloc((size_t)W * H * 4);
      double t_start = now_sec();
      int checked = 0, failures = 0;
      uint32_t last_swap = 0;

      for (int frame = 0; frame < frames; frame++) {
         id<MTLCommandBuffer> cb = [queue commandBuffer];
         id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
         [e setRenderPipelineState:pipe];
         [e setVertexBuffer:vbuf offset:0 atIndex:0];
         [e setVertexBytes:identity length:64 atIndex:1];
         [e setFragmentTexture:tex atIndex:0];
         [e setFragmentSamplerState:samp atIndex:0];
         [e drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:6
                        indexType:MTLIndexTypeUInt16 indexBuffer:ibuf
                  indexBufferOffset:0];
         [e endEncoding];
         [cb commit];
         [cb waitUntilCompleted];

         [color_tex getBytes:copy bytesPerRow:W * 4
                  fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];

         if (!checked || frame == 0) {
            checked = 1;
            const uint8_t *mid = copy + ((size_t)(H / 2) * W + W / 2) * 4;
            const uint8_t *lft = copy + ((size_t)(H / 2) * W + (uint32_t)(W * 0.1)) * 4;
            const uint8_t *rgt = copy + ((size_t)(H / 2) * W + (uint32_t)(W * 0.9)) * 4;
            int ok_mid = mid[0] > 60 && mid[0] < 190 && mid[1] > 60 && mid[1] < 190;
            int ok_lft = lft[0] < 40 && lft[1] < 40;
            int ok_rgt = rgt[0] > 200 && rgt[1] > 200;
            printf("blur mid=%u,%u,%u left=%u,%u,%u right=%u,%u,%u\n",
                   mid[0], mid[1], mid[2], lft[0], lft[1], lft[2],
                   rgt[0], rgt[1], rgt[2]);
            printf("CHK edge=%s black=%s white=%s\n",
                   ok_mid ? "OK" : "BAD", ok_lft ? "OK" : "BAD",
                   ok_rgt ? "OK" : "BAD");
            if (!ok_mid || !ok_lft || !ok_rgt)
               failures++;
            if (getenv("P37_ASSERT") && !strcmp(getenv("P37_ASSERT"), "loop")) {
               const uint8_t *pre = copy + ((size_t)(H / 2) * W + (uint32_t)(W * 0.45)) * 4;
               const uint8_t *post = copy + ((size_t)(H / 2) * W + (uint32_t)(W * 0.55)) * 4;
               int ok_pre = pre[0] < 20;
               int ok_post = post[0] > 40 && post[0] < 250;
               printf("loop pre=%u,%u,%u post=%u,%u,%u%c",
                      pre[0], pre[1], pre[2], post[0], post[1], post[2], 10);
               printf("CHK loop-pre=%s loop-post=%s%c",
                      ok_pre ? "OK" : "BAD", ok_post ? "OK" : "BAD", 10);
               if (!ok_pre || !ok_post)
                  failures++;
            }
            if (getenv("P37_DUMP")) {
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
         }

         const uint8_t *s8 = copy;
         for (uint32_t y = 0; y < H; y++) {
            const uint8_t *srow = s8 + (size_t)y * W * 4;
            uint8_t *drow = fb.base + (size_t)y * fb.bpr;
            for (uint32_t x = 0; x < W; x++) {
               const uint8_t *sp = srow + x * 4;
               uint8_t *dp2 = drow + x * 4;
               dp2[0] = sp[2];
               dp2[1] = sp[1];
               dp2[2] = sp[0];
               dp2[3] = 255;
            }
         }
         if (swfb_present(&fb, &last_swap)) {
            printf("present failed\n");
            failures++;
            break;
         }
      }

      double total = now_sec() - t_start;
      if (failures) {
         printf("RESULT: FAILED\n");
         free(copy);
         swfb_close(&fb);
         return 1;
      }
      printf("=== blur %dx%d %d frames ===\n", W, H, frames);
      printf("avg fps %.2f\n", frames / total);
      printf("last swap %u\n", last_swap);
      printf("PASS p37blur %d frames\n", frames);
      free(copy);
   }
   swfb_close(&fb);
   return 0;
}