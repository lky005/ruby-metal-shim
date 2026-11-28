// P3.7-M2a Metal.framework replacement: minimal Metal API on top of the PanVK
// Vulkan ICD (p37_vk.c). M2a adds standard multi-attachment render passes,
// IOSurface-backed textures (copy path), CAMetalDrawable present plumbing and
// a self-contained drawable/layer fallback that presents via the app bridge.
//
// Capability statement stays at the approved standard envelope (Apple5/Apple6,
// no Apple7/Metal3). Private TBDR extensions (tile shaders, imageblocks,
// programmable blending) are explicitly not advertised.
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurfaceRef.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <dispatch/dispatch.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "p37_vk.h"
#include "p37_ext.h"

// ---------------------------------------------------------------- container
typedef struct {
   const uint8_t *spv;
   uint32_t size;
   uint32_t stage;
   char entry[64];
} p7_func;

typedef struct {
   char name[64];
   char variant[32];
   p7_func fn;
   int layout_style; /* 0 = P7SP legacy combined, 1 = P7S2 CA split */
   uint32_t bufmask;
} p7_entry;

static p7_entry *g_entries;
static int g_entry_count;

static int
p7sp_parse(const void *data, NSUInteger len, NSError **err)
{
   uint32_t magic;
   if (len < 8) goto bad;
   uint8_t *copy = malloc(len);
   if (copy == NULL) goto bad;
   memcpy(copy, data, len);
   data = copy;
   const uint8_t *p = data;
   memcpy(&magic, p, 4);
   int layout_style;
   int variant_mode = 0;
   uint32_t bufmask = 0;
   if (magic == 0x50533750) { // 'P7SP' legacy combined sampler layout
      layout_style = 0;
   } else if (magic == 0x32533750) { // 'P7S2' CA split descriptor layout
      layout_style = 1;
      if (len < 12) goto bad;
      memcpy(&bufmask, p + 8, 4);
   } else if (magic == 0x34533750) { // 'P7S4' P7S2 + per-entry variant key
      layout_style = 1;
      variant_mode = 1;
      if (len < 12) goto bad;
      memcpy(&bufmask, p + 8, 4);
   } else {
      goto bad;
   }
   uint32_t count;
   memcpy(&count, p + 4, 4);
   p += (layout_style == 1) ? 12 : 8;
   g_entries = calloc(count, sizeof(p7_entry));
   g_entry_count = (int)count;
   for (uint32_t i = 0; i < count; i++) {
      if (p + 8 > data + len) goto bad;
      if (variant_mode) {
         uint32_t key_len;
         if (p + 4 > data + len) goto bad;
         memcpy(&key_len, p, 4);
         p += 4;
         if (key_len >= sizeof(g_entries[i].variant) || p + key_len > data + len)
            goto bad;
         memcpy(g_entries[i].variant, p, key_len);
         g_entries[i].variant[key_len] = 0;
         p += key_len;
      }
      uint32_t name_len;
      memcpy(&name_len, p, 4);
      p += 4;
      if (name_len >= sizeof(g_entries[i].name) || p + name_len + 8 > data + len)
         goto bad;
      memcpy(g_entries[i].name, p, name_len);
      p += name_len;
      g_entries[i].name[name_len] = 0;
      uint32_t entry_len;
      memcpy(&entry_len, p, 4);
      p += 4;
      if (entry_len >= sizeof(g_entries[i].fn.entry) || p + entry_len + 8 > data + len)
         goto bad;
      memcpy(g_entries[i].fn.entry, p, entry_len);
      p += entry_len;
      g_entries[i].fn.entry[entry_len] = 0;
      uint32_t stage, size;
      memcpy(&stage, p, 4);
      p += 4;
      memcpy(&size, p, 4);
      p += 4;
      if (p + size > data + len) goto bad;
      g_entries[i].fn.spv = p;
      g_entries[i].fn.size = size;
      g_entries[i].fn.stage = stage;
      g_entries[i].layout_style = layout_style;
      g_entries[i].bufmask = bufmask;
      p += size;
   }
   return 0;
bad:
   if (err)
      *err = [NSError errorWithDomain:@"P37Metal" code:1
                             userInfo:@{NSLocalizedDescriptionKey : @"bad P7SP container"}];
   return -1;
}

static int
p37_mtl_fmt(MTLPixelFormat pf)
{
   switch (pf) {
   case MTLPixelFormatRGBA8Unorm:
   case MTLPixelFormatRGBA8Unorm_sRGB:
      return P37_FMT_RGBA8;
   case MTLPixelFormatBGRA8Unorm:
   case MTLPixelFormatBGRA8Unorm_sRGB:
      return P37_FMT_BGRA8;
   case MTLPixelFormatDepth32Float:
      return P37_FMT_D32;
   case MTLPixelFormatR8Unorm:
      return P37_FMT_R8;
   case MTLPixelFormatA8Unorm:
      /* M5a: stored as R8; shader alpha reads are not remapped. */
      return P37_FMT_R8;
   default:
      return -1;
   }
}

static uint32_t
p37_mtl_bpp(MTLPixelFormat pf)
{
   switch (pf) {
   case MTLPixelFormatR8Unorm:
   case MTLPixelFormatA8Unorm:
      return 1;
   case MTLPixelFormatRGBA8Unorm:
   case MTLPixelFormatRGBA8Unorm_sRGB:
   case MTLPixelFormatBGRA8Unorm:
   case MTLPixelFormatBGRA8Unorm_sRGB:
      return 4;
   default:
      return 0;
   }
}

// ---------------------------------------------------------------- gap logging
// Look a missing selector up in the private/public Metal protocol metadata.
// The five SPI protocols are deliberately first: their methods often return
// structs, and falling back to "v@:" would corrupt the caller's return slot.
static const char *p37_spi_protocol_names[] = {
   "MTLDeviceSPI", "MTLCommandBufferSPI", "MTLCommandQueueSPI",
   "MTLTextureSPI", "MTLRenderCommandEncoderSPI",
   "MTLPipelineLibrary",
   "MTLDevice", "MTLCommandBuffer", "MTLCommandQueue", "MTLTexture",
   "MTLRenderCommandEncoder", NULL
};

static NSMethodSignature *
p37_signature_from_protocol(Protocol *proto, SEL sel)
{
   unsigned int i, count = 0;
   struct objc_method_description *list;
   NSMethodSignature *sig;
   Protocol *__unsafe_unretained *children;
   unsigned int nchildren = 0;

   if (proto == NULL)
      return nil;
   for (int required = 0; required <= 1; required++) {
      list = protocol_copyMethodDescriptionList(proto, required ? YES : NO,
          YES, &count);
      for (i = 0; i < count; i++) {
         if (list[i].name != NULL && sel_isEqual(list[i].name, sel) &&
             list[i].types != NULL) {
            sig = [NSMethodSignature signatureWithObjCTypes:list[i].types];
            free(list);
            return sig;
         }
      }
      free(list);
   }
   children = protocol_copyProtocolList(proto, &nchildren);
   for (i = 0; i < nchildren; i++) {
      sig = p37_signature_from_protocol(children[i], sel);
      if (sig != nil) {
         free(children);
         return sig;
      }
   }
   free(children);
   return nil;
}

static NSMethodSignature *
p37_spi_signature_for_selector(SEL sel)
{
   for (int i = 0; p37_spi_protocol_names[i] != NULL; i++) {
      Protocol *proto = objc_getProtocol(p37_spi_protocol_names[i]);
      NSMethodSignature *sig = p37_signature_from_protocol(proto, sel);
      if (sig != nil)
         return sig;
   }
   return nil;
}

static char p37_missing_keys[1024][160];
static unsigned int p37_missing_count;

static void
p37_log_missing(id self, SEL sel)
{
   char key[160];
   snprintf(key, sizeof(key), "%s:%s", class_getName([self class]),
       sel_getName(sel));
   for (unsigned int i = 0; i < p37_missing_count; i++) {
      if (strcmp(p37_missing_keys[i], key) == 0)
         return;
   }
   if (p37_missing_count < sizeof(p37_missing_keys) / sizeof(p37_missing_keys[0])) {
      snprintf(p37_missing_keys[p37_missing_count],
          sizeof(p37_missing_keys[0]), "%s", key);
      p37_missing_count++;
   }
   fprintf(stderr, "RubyMetal[%s]: missing selector=%s\n",
       class_getName([self class]), sel_getName(sel));
}

// ---------------------------------------------------------------- QC probe hooks
@interface NSObject (P37CVSpy)
- (id)newIndexedConstantArray;
- (id)newNamedConstantArray;
@end

typedef kern_return_t (*p37_mvr_fn)(mach_port_t, uint64_t, uint64_t, uint64_t,
                                    uint64_t *);

static kern_return_t
p37_remote_read(const void *addr, void *dst, NSUInteger len, uint64_t *got)
{
   static p37_mvr_fn mvr;
   if (mvr == NULL) {
      mvr = (p37_mvr_fn)dlsym(RTLD_DEFAULT, "mach_vm_read_overwrite");
      if (mvr == NULL)
         mvr = (p37_mvr_fn)dlsym(RTLD_DEFAULT, "vm_read_overwrite");
      fprintf(stderr, "RubyMetal[P37CV]: remote-read fn=%p\n", (void *)mvr);
   }
   if (mvr != NULL)
      return mvr(mach_task_self(), (uint64_t)(uintptr_t)addr, (uint64_t)len,
                 (uint64_t)(uintptr_t)dst, got);
   if ((uintptr_t)addr > 0x100000000ull && ((uintptr_t)addr & 7) == 0) {
      memcpy(dst, addr, len);
      if (got != NULL)
         *got = len;
      return KERN_SUCCESS;
   }
   return KERN_FAILURE;
}

static void
p37_hexdump_remote(const void *addr, NSUInteger len)
{
   if (addr == NULL)
      return;
   if (len > 128)
      len = 128;
   uint8_t buf[128];
   uint64_t got = 0;
   kern_return_t kr = p37_remote_read(addr, buf, len, &got);
   fprintf(stderr,
       "RubyMetal[P37CV]: storage=%p read kr=0x%x got=%lu\n", addr,
       (unsigned)kr, (unsigned long)got);
   if (kr != KERN_SUCCESS || got == 0)
      return;
   for (NSUInteger off = 0; off < got; off += 16) {
      fprintf(stderr, "RubyMetal[P37CV]: %04lx:", (unsigned long)off);
      for (NSUInteger i = 0; i < 16; i++) {
         if (off + i < got)
            fprintf(stderr, " %02x", buf[off + i]);
         else
            fprintf(stderr, "   ");
      }
      fprintf(stderr, "  |");
      for (NSUInteger i = 0; i < 16 && off + i < got; i++) {
         uint8_t c = buf[off + i];
         fputc(c >= 32 && c < 127 ? (int)c : '.', stderr);
      }
      fprintf(stderr, "|\n");
   }
}

static void
p37_dump_named_constant(id e)
{
   NSString *name = nil;
   NSUInteger dtype = 0;
   const void *data = NULL;
   for (Class c = object_getClass(e); c != Nil; c = class_getSuperclass(c)) {
      Ivar iv;
      if ((iv = class_getInstanceVariable(c, "_name")) != NULL) {
         id v = object_getIvar(e, iv);
         if ([v isKindOfClass:[NSString class]])
            name = v;
      }
      if ((iv = class_getInstanceVariable(c, "_dataType")) != NULL)
         dtype = *(NSUInteger *)((uint8_t *)(__bridge void *)e +
                                 ivar_getOffset(iv));
      if ((iv = class_getInstanceVariable(c, "_data")) != NULL)
         data = *(const void **)((uint8_t *)(__bridge void *)e +
                                 ivar_getOffset(iv));
   }
   uint8_t b[16];
   memset(b, 0, sizeof(b));
   uint64_t got = 0;
   if (data != NULL)
      p37_remote_read(data, b, sizeof(b), &got);
   long long ival = -1;
   if (dtype == 53 || dtype == 49)
      ival = b[0];
   else if (dtype >= 45 && dtype <= 48)
      ival = (signed char)b[0];
   fprintf(stderr,
       "RubyMetal[P37CV]: CONST name=%s dtype=%lu val=%lld raw=%02x%02x%02x%02x%02x%02x%02x%02x\n",
       name ? [name UTF8String] : "(nil)", (unsigned long)dtype, ival,
       b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7]);
}

static void
p37_dump_ivars_only(id obj, const char *tag)
{
   for (Class c = object_getClass(obj); c != Nil; c = class_getSuperclass(c)) {
      unsigned int n = 0;
      Ivar *ivars = class_copyIvarList(c, &n);
      for (unsigned int i = 0; i < n; i++) {
         const char *tn = ivar_getTypeEncoding(ivars[i]);
         const char *nm = ivar_getName(ivars[i]);
         uint8_t *base = (uint8_t *)(__bridge void *)obj + ivar_getOffset(ivars[i]);
         fprintf(stderr, "RubyMetal[P37CV]: %s ivar %s.%s type=%s", tag,
             class_getName(c), nm ?: "?", tn ?: "?");
         if (tn != NULL && tn[0] == '@') {
            id v = object_getIvar(obj, ivars[i]);
            fprintf(stderr, " obj=%s", v ? [[v description] UTF8String] : "(nil)");
         } else {
            fprintf(stderr, " raw=");
            for (int k = 0; k < 16; k++)
               fprintf(stderr, "%02x", base[k]);
         }
         fprintf(stderr, "\n");
      }
      free(ivars);
   }
}

static void
p37_dump_cv_array(id arr, const char *tag)
{
   if (arr == nil) {
      fprintf(stderr, "RubyMetal[P37CV]: %s=(nil)\n", tag);
      return;
   }
   if (![arr isKindOfClass:[NSArray class]]) {
      fprintf(stderr, "RubyMetal[P37CV]: %s class=%s desc=%s\n", tag,
          class_getName(object_getClass(arr)), [[arr description] UTF8String]);
      return;
   }
   NSArray *a = (NSArray *)arr;
   fprintf(stderr, "RubyMetal[P37CV]: %s count=%lu\n", tag,
       (unsigned long)a.count);
   for (NSUInteger i = 0; i < a.count; i++) {
      id e = [a objectAtIndex:i];
      if (strcmp(class_getName(object_getClass(e)), "MTLNamedConstantValue") == 0) {
         p37_dump_named_constant(e);
         continue;
      }
      fprintf(stderr, "RubyMetal[P37CV]: %s[%lu] class=%s desc=%s\n", tag,
          (unsigned long)i, class_getName(object_getClass(e)),
          [[e description] UTF8String]);
      p37_dump_ivars_only(e, tag);
   }
}

static void
p37_dump_cv_methods(Class cls)
{
   unsigned int n = 0;
   Method *methods = class_copyMethodList(cls, &n);
   for (unsigned int i = 0; i < n; i++)
      fprintf(stderr, "RubyMetal[P37CV]: method %s -%s %s\n",
          class_getName(cls), sel_getName(method_getName(methods[i])),
          method_getTypeEncoding(methods[i]) ?: "?");
   free(methods);
}

static void
p37_dump_constant_values(id cv)
{
   if (cv == nil)
      return;
   fprintf(stderr, "RubyMetal[P37CV]: dump %p class=%s\n", (__bridge void *)cv,
       class_getName(object_getClass(cv)));
   for (Class c = object_getClass(cv); c != Nil; c = class_getSuperclass(c)) {
      p37_dump_cv_methods(c);
      unsigned int n = 0;
      Ivar *ivars = class_copyIvarList(c, &n);
      for (unsigned int i = 0; i < n; i++) {
         const char *tn = ivar_getTypeEncoding(ivars[i]);
         const char *nm = ivar_getName(ivars[i]);
         uint8_t *base = (uint8_t *)(__bridge void *)cv + ivar_getOffset(ivars[i]);
         fprintf(stderr, "RubyMetal[P37CV]: %s.%s type=%s", class_getName(c),
             nm ?: "?", tn ?: "?");
         if (tn != NULL && tn[0] == '@') {
            id v = object_getIvar(cv, ivars[i]);
            fprintf(stderr, " obj=%s", v ? [[v description] UTF8String] : "(nil)");
         } else {
            fprintf(stderr, " raw=");
            for (int k = 0; k < 16; k++)
               fprintf(stderr, "%02x", base[k]);
         }
         fprintf(stderr, "\n");
         if (nm != NULL && strcmp(nm, "_constantStorage") == 0 &&
             tn != NULL && tn[0] == '^') {
            const void *storage = *(const void **)base;
            fprintf(stderr, "RubyMetal[P37CV]: _constantStorage=%p\n", storage);
            p37_hexdump_remote(storage, 128);
         }
      }
      free(ivars);
   }
   fprintf(stderr, "RubyMetal[P37CV]: description=%s\n",
       [[cv description] UTF8String]);
   if ([cv respondsToSelector:@selector(newIndexedConstantArray)])
      p37_dump_cv_array([(NSObject *)cv newIndexedConstantArray],
          "indexedConstantArray");
   if ([cv respondsToSelector:@selector(newNamedConstantArray)])
      p37_dump_cv_array([(NSObject *)cv newNamedConstantArray],
          "namedConstantArray");
}
static unsigned long long
p37_fnv1a(const char *s)
{
   unsigned long long h = 1469598103934665603ull;
   for (const unsigned char *p = (const unsigned char *)s; p != NULL && *p; p++) {
      h ^= *p;
      h *= 1099511628211ull;
   }
   return h;
}

static NSString *
p37_cv_variant_key(id cv)
{
   if (cv == nil || ![cv respondsToSelector:@selector(newNamedConstantArray)])
      return @"";
   NSArray *arr = [(NSObject *)cv newNamedConstantArray];
   if (![arr isKindOfClass:[NSArray class]])
      return @"";
   NSMutableArray *parts = [NSMutableArray array];
   for (id e in arr) {
      NSString *name = nil;
      NSUInteger dtype = 0;
      const void *data = NULL;
      for (Class c = object_getClass(e); c != Nil; c = class_getSuperclass(c)) {
         Ivar iv;
         if ((iv = class_getInstanceVariable(c, "_name")) != NULL) {
            id v = object_getIvar(e, iv);
            if ([v isKindOfClass:[NSString class]])
               name = v;
         }
         if ((iv = class_getInstanceVariable(c, "_dataType")) != NULL)
            dtype = *(NSUInteger *)((uint8_t *)(__bridge void *)e +
                                    ivar_getOffset(iv));
         if ((iv = class_getInstanceVariable(c, "_data")) != NULL)
            data = *(const void **)((uint8_t *)(__bridge void *)e +
                                    ivar_getOffset(iv));
      }
      uint8_t b[16];
      memset(b, 0, sizeof(b));
      uint64_t got = 0;
      if (data != NULL)
         p37_remote_read(data, b, sizeof(b), &got);
      char v[64];
      if (dtype == 51)
         snprintf(v, sizeof(v), "%u,%u,%u", b[0], b[1], b[2]);
      else if (dtype == 52)
         snprintf(v, sizeof(v), "%u,%u,%u,%u", b[0], b[1], b[2], b[3]);
      else if (dtype == 49 || dtype == 53)
         snprintf(v, sizeof(v), "%u", b[0]);
      else if (dtype >= 45 && dtype <= 48)
         snprintf(v, sizeof(v), "%d", (int)(signed char)b[0]);
      else
         snprintf(v, sizeof(v), "%u,%u,%u,%u,%u,%u,%u,%u", b[0], b[1], b[2],
             b[3], b[4], b[5], b[6], b[7]);
      [parts addObject:[NSString stringWithFormat:@"%@=%s", name ?: @"", v]];
   }
   NSArray *sorted = [parts sortedArrayUsingSelector:@selector(compare:)];
   NSString *joined = [sorted componentsJoinedByString:@";"];
   return [NSString stringWithFormat:@"%016llx", p37_fnv1a(joined.UTF8String)];
}

// Append every requested function name to $P37_QC_FUNCS so the host can build
// the exact metallib subset needed by QuartzCore.
static void
p37_qc_function_request(const char *name)
{
   const char *path = getenv("P37_QC_FUNCS");
   if (path == NULL || path[0] == '\0')
      return;
   FILE *f = fopen(path, "a");
   if (f == NULL)
      return;
   fprintf(f, "%s\n", name != NULL ? name : "(null)");
   fclose(f);
}

// MTLFunctionConstantValues has no enumeration API, so log the setter calls
// instead; cv=%p ties them to the subsequent newFunctionWithName: request.
static void
p37_cv_dump(MTLDataType type, NSUInteger index, const void *value)
{
   fprintf(stderr, " type=%d index=%lu", (int)type, (unsigned long)index);
   if (value == NULL) {
      fprintf(stderr, " value=(null)");
      return;
   }
   switch (type) {
   case MTLDataTypeFloat:
      fprintf(stderr, " f32=%g", *(const float *)value);
      break;
   case MTLDataTypeFloat2:
   case MTLDataTypeFloat3:
   case MTLDataTypeFloat4: {
      const float *f = value;
      int n = (int)type - (int)MTLDataTypeFloat + 1;
      fprintf(stderr, " f32=");
      for (int i = 0; i < n; i++)
         fprintf(stderr, "%s%g", i ? "," : "", f[i]);
      break;
   }
   case MTLDataTypeInt:
      fprintf(stderr, " i32=%d", *(const int *)value);
      break;
   case MTLDataTypeUInt:
      fprintf(stderr, " u32=%u", *(const unsigned *)value);
      break;
   case MTLDataTypeBool:
      fprintf(stderr, " bool=%d", *(const unsigned char *)value != 0);
      break;
   default: {
      const unsigned char *b = value;
      fprintf(stderr, " raw=");
      for (int i = 0; i < 8; i++)
         fprintf(stderr, "%02x", b[i]);
      break;
   }
   }
}

typedef void (*p37_set_cv_fn)(id, SEL, const void *, MTLDataType, NSUInteger);
typedef void (*p37_set_cvs_fn)(id, SEL, const void *, MTLDataType, NSRange);
static p37_set_cv_fn p37_set_cv_orig;
static p37_set_cvs_fn p37_set_cvs_orig;

static void
p37_set_cv_replacement(id self, SEL _cmd, const void *value, MTLDataType type,
    NSUInteger index)
{
   fprintf(stderr, "RubyMetal[MTLFunctionConstantValues %p]: setConstantValue",
       (__bridge void *)self);
   p37_cv_dump(type, index, value);
   fprintf(stderr, "\n");
   if (p37_set_cv_orig != NULL)
      p37_set_cv_orig(self, _cmd, value, type, index);
}

static void
p37_set_cvs_replacement(id self, SEL _cmd, const void *values, MTLDataType type,
    NSRange range)
{
   const unsigned char *b = values;
   fprintf(stderr,
       "RubyMetal[MTLFunctionConstantValues %p]: setConstantValues type=%d"
       " range=%lu+%lu raw=%02x%02x%02x%02x\n",
       (__bridge void *)self, (int)type, (unsigned long)range.location,
       (unsigned long)range.length, values ? b[0] : 0, values ? b[1] : 0,
       values ? b[2] : 0, values ? b[3] : 0);
   if (p37_set_cvs_orig != NULL)
      p37_set_cvs_orig(self, _cmd, values, type, range);
}

static void
p37_install_cv_logging(void)
{
   static dispatch_once_t once;
   dispatch_once(&once, ^{
      Class cls = objc_getClass("MTLFunctionConstantValues");
      if (cls == Nil) {
         fprintf(stderr, "RubyMetal: MTLFunctionConstantValues class missing\n");
         return;
      }
      Method m = class_getInstanceMethod(cls, @selector(setConstantValue:type:atIndex:));
      Method mr = class_getInstanceMethod(cls, @selector(setConstantValues:type:withRange:));
      if (m != NULL) {
         p37_set_cv_orig = (p37_set_cv_fn)method_getImplementation(m);
         method_setImplementation(m, (IMP)p37_set_cv_replacement);
      }
      if (mr != NULL) {
         p37_set_cvs_orig = (p37_set_cvs_fn)method_getImplementation(mr);
         method_setImplementation(mr, (IMP)p37_set_cvs_replacement);
      }
      fprintf(stderr,
          "RubyMetal: MTLFunctionConstantValues logging class=%p set=%s range=%s\n",
          (__bridge void *)cls, m != NULL ? "yes" : "no",
          mr != NULL ? "yes" : "no");
   });
}

@interface P37LogObject : NSObject
@end

@implementation P37LogObject
- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel
{
   NSMethodSignature *sig = [super methodSignatureForSelector:sel];
   if (sig == nil)
      sig = p37_spi_signature_for_selector(sel);
   /* Probe mode: unknown private setters must stay observable instead of
    * raising through doesNotRecognizeSelector. Known SPI protocols above
    * still provide their real return encodings. */
   if (sig == nil)
      sig = [NSMethodSignature signatureWithObjCTypes:"v@:"];
   return sig;
}
- (void)forwardInvocation:(NSInvocation *)inv
{
   SEL sel = [inv selector];
   NSUInteger len = [[inv methodSignature] methodReturnLength];

   p37_log_missing(self, sel);
   if (len != 0) {
      void *zero = calloc(1, len);
      if (zero != NULL) {
         [inv setReturnValue:zero];
         free(zero);
      }
   }
}
- (void)doesNotRecognizeSelector:(SEL)sel
{
   fprintf(stderr, "RubyMetal[%s]: doesNotRecognize selector=%s\n",
       class_getName([self class]), sel_getName(sel));
   [super doesNotRecognizeSelector:sel];
}
@end

// ---------------------------------------------------------------- objects
@interface P37Texture : P37LogObject <MTLTexture>
@property(nonatomic) p37_tex *tex;
@property(nonatomic) NSUInteger width, height, depth, mipmapLevelCount, sampleCount,
   arrayLength;
@property(nonatomic) MTLTextureType textureType;
@property(nonatomic) MTLPixelFormat pixelFormat;
@property(nonatomic) MTLTextureUsage usage;
@property(nonatomic) MTLStorageMode storageMode;
@property(nonatomic) MTLResourceOptions resourceOptions;
@property(nonatomic) MTLCPUCacheMode cpuCacheMode;
@property(nonatomic) MTLHazardTrackingMode hazardTrackingMode;
@property(nonatomic) BOOL framebufferOnly;
@property(nonatomic) BOOL allowGPUOptimizedContents;
@property(nonatomic, strong) id<MTLDevice> device;
@property(nonatomic, copy, nullable) NSString *label;
@property(nonatomic) IOSurfaceRef surface;
@property(nonatomic) size_t surfaceBpr;
@property(nonatomic) BOOL zerocopy; /* GPU writes the IOSurface BO directly */
@end

@implementation P37Texture
- (void)dealloc
{
   if (_surface)
      CFRelease(_surface);
}
- (IOSurfaceRef)iosurface { return _surface; }
- (id<MTLTexture>)newTextureViewWithPixelFormat:(MTLPixelFormat)pixelFormat
{
   BOOL self_bgra = (_pixelFormat == MTLPixelFormatBGRA8Unorm ||
                      _pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB);
   BOOL view_bgra = (pixelFormat == MTLPixelFormatBGRA8Unorm ||
                     pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB);

   if (pixelFormat == _pixelFormat || (self_bgra && view_bgra)) {
      fprintf(stderr, "RubyMetal[P37Texture]: texture view alias self=%p surf=%u %s -> %s\n",
          (__bridge void *)self,
          _surface ? (unsigned)IOSurfaceGetID(_surface) : 0,
          self_bgra ? "BGRA" : "format", view_bgra ? "BGRA" : "format");
      return self;
   }
   fprintf(stderr, "RubyMetal[P37Texture]: unsupported texture view format=%d\n",
       (int)pixelFormat);
   return nil;
}
- (NSUInteger)allocatedSize
{
   return _surfaceBpr ? (NSUInteger)(_surfaceBpr * _height)
                      : (NSUInteger)(_width * _height * 4);
}
- (NSUInteger)protectionOptions { return 0; }
- (void)replaceRegion:(MTLRegion)region
          mipmapLevel:(NSUInteger)level
            withBytes:(const void *)pixelBytes
          bytesPerRow:(NSUInteger)bytesPerRow
{
   (void)region;
   (void)level;
   uint32_t bpp = p37_mtl_bpp(_pixelFormat);
   NSUInteger min_row = _width * bpp;
   fprintf(stderr,
       "RubyMetal[P37Texture]: replaceRegion %lux%lu fmt=%d bpr=%lu min=%lu\n",
       (unsigned long)_width, (unsigned long)_height, (int)_pixelFormat,
       (unsigned long)bytesPerRow, (unsigned long)min_row);
   if (bpp == 0 || bytesPerRow < min_row) {
      fprintf(stderr, "RubyMetal[P37Texture]: replaceRegion rejected\n");
      return;
   }
   const char *td = getenv("P37_QC_TEXTDUMP");
   if (td != NULL && td[0] != '\0' && bpp == 4) {
      size_t n = (size_t)bytesPerRow * _height;
      FILE *f = fopen(td, "wb");
      if (f != NULL) {
         fwrite(pixelBytes, 1, n, f);
         fclose(f);
      }
      size_t a0 = 0, amid = 0, a1 = 0;
      for (NSUInteger y = 0; y < _height; y++) {
         const uint8_t *row = (const uint8_t *)pixelBytes + y * bytesPerRow;
         for (NSUInteger x = 0; x < _width; x++) {
            uint8_t a = row[x * 4 + 3];
            if (a < 16)
               a0++;
            else if (a > 240)
               a1++;
            else
               amid++;
         }
      }
      const uint8_t *p00 = (const uint8_t *)pixelBytes;
      const uint8_t *pc = (const uint8_t *)pixelBytes +
                          (size_t)(_height / 2) * bytesPerRow + (_width / 2) * 4;
      fprintf(stderr,
          "RubyMetal[P37Texture]: textdump %s %lux%lu bpr=%lu bytes=%lu"
          " a0=%lu amid=%lu a1=%lu p00=%02x%02x%02x%02x pc=%02x%02x%02x%02x\n",
          td, (unsigned long)_width, (unsigned long)_height,
          (unsigned long)bytesPerRow, (unsigned long)n, (unsigned long)a0,
          (unsigned long)amid, (unsigned long)a1, p00[0], p00[1], p00[2], p00[3],
          pc[0], pc[1], pc[2], pc[3]);
   }
   if (_tex)
      p37_tex_upload(_tex, pixelBytes, (uint32_t)bytesPerRow);
}
/* M5a: QC uploads CATextLayer glyph bitmaps through the slice variant. */
- (void)replaceRegion:(MTLRegion)region
          mipmapLevel:(NSUInteger)level
                slice:(NSUInteger)slice
            withBytes:(const void *)pixelBytes
          bytesPerRow:(NSUInteger)bytesPerRow
        bytesPerImage:(NSUInteger)bytesPerImage
{
   (void)slice;
   (void)bytesPerImage;
   fprintf(stderr, "RubyMetal[P37Texture]: replaceRegion slice=%lu\n",
       (unsigned long)slice);
   [self replaceRegion:region
           mipmapLevel:level
             withBytes:pixelBytes
           bytesPerRow:bytesPerRow];
}
- (void)getBytes:(void *)pixelBytes
     bytesPerRow:(NSUInteger)bytesPerRow
      fromRegion:(MTLRegion)region
     mipmapLevel:(NSUInteger)level
{
   (void)region;
   (void)level;
   if (_tex)
      p37_tex_readback(_tex, pixelBytes, (uint32_t)bytesPerRow);
}
@end

@interface P37Buffer : P37LogObject <MTLBuffer>
@property(nonatomic) p37_buf *buf;
@property(nonatomic) NSUInteger length;
@property(nonatomic, strong) id<MTLDevice> device;
@property(nonatomic) MTLResourceOptions resourceOptions;
@property(nonatomic) MTLStorageMode storageMode;
@property(nonatomic, copy, nullable) NSString *label;
@end

@implementation P37Buffer
- (void *)contents { return _buf ? p37_buf_contents(_buf) : NULL; }
@end

@interface P37Function : P37LogObject <MTLFunction>
@property(nonatomic) p7_func fn;
@property(nonatomic, copy) NSString *name;
@property(nonatomic, copy) NSString *entry;
@property(nonatomic) MTLFunctionType functionType;
@property(nonatomic) int layout_style;
@property(nonatomic) uint32_t bufmask;
@property(nonatomic, strong) id<MTLDevice> device;
@property(nonatomic) BOOL placeholder;
@property(nonatomic, copy, nullable) NSString *variantKey;
@end

@implementation P37Function
@end

@interface P37Library : P37LogObject <MTLLibrary>
@property(nonatomic, strong) NSMutableDictionary<NSString *, P37Function *> *map;
@property(nonatomic, strong) NSMutableDictionary<NSString *, P37Function *> *vmap;
@property(nonatomic) int layout_style;
@property(nonatomic) uint32_t bufmask;
@property(nonatomic, strong) id<MTLDevice> device;
@property(nonatomic, copy, nullable) NSString *label;
@property(nonatomic) BOOL placeholder;
@property(nonatomic, copy, nullable) NSString *sourcePath;
@end

@interface P37PipelineLibrary : P37LogObject
@end

@implementation P37PipelineLibrary
@end

@implementation P37Library
- (P37Function *)placeholderFunctionNamed:(NSString *)name
{
   P37Function *f = [P37Function new];
   NSString *lower = name.lowercaseString;
   f.name = name;
   f.entry = name;
   f.device = self.device;
   f.placeholder = YES;
   f.functionType = [lower containsString:@"vert"] ? MTLFunctionTypeVertex
                    : ([lower containsString:@"frag"] ? MTLFunctionTypeFragment
                    : (([lower containsString:@"kernel"] ||
                        [lower containsString:@"compute"])
                       ? MTLFunctionTypeKernel : MTLFunctionTypeVertex));
   fprintf(stderr, "RubyMetal[P37Library]: requested function=%s type=%d placeholder\n",
       name.UTF8String, (int)f.functionType);
   p37_qc_function_request(name.UTF8String);
   return f;
}
- (P37Function *)lookupFunctionNamed:(NSString *)name variant:(NSString *)key
{
   P37Function *f = nil;
   if (getenv("P37_FORCE_MISS") != NULL) {
      fprintf(stderr, "RubyMetal[P37Library]: forced miss name=%s key=%s\n",
          name.UTF8String ?: "(null)", key.UTF8String ?: "");
      return nil;
   }
   if (key.length > 0 && _vmap != nil) {
      f = _vmap[[NSString stringWithFormat:@"%@|%@", name, key]];
      if (f != nil)
         fprintf(stderr, "RubyMetal[P37Library]: variant name=%s key=%s hit\n",
             name.UTF8String, key.UTF8String);
   }
   if (f == nil)
      f = _map[name];
   if (f != nil)
      return f;
   NSString *alias = nil;
   NSRange r = [name rangeOfString:@"_lpf"];
   if (r.location != NSNotFound)
      alias = [name stringByReplacingCharactersInRange:r withString:@"_lph"];
   else {
      r = [name rangeOfString:@"_lph"];
      if (r.location != NSNotFound)
         alias = [name stringByReplacingCharactersInRange:r withString:@"_lpf"];
   }
   if (alias != nil) {
      if (key.length > 0 && _vmap != nil)
         f = _vmap[[NSString stringWithFormat:@"%@|%@", alias, key]];
      if (f == nil)
         f = _map[alias];
      if (f != nil)
         fprintf(stderr, "RubyMetal[P37Library]: alias %s -> %s\n",
             name.UTF8String, alias.UTF8String);
   }
   return f;
}
- (id<MTLFunction>)functionForRequestName:(NSString *)name variant:(NSString *)key
{
   P37Function *f = [self lookupFunctionNamed:name variant:key];
   if (f != nil)
      return f;
   fprintf(stderr,
       "RubyMetal[P37Library]: function miss=%s fp=%s%s (placeholder fallback)\n",
       name.UTF8String ?: "(null)", key.length ? key.UTF8String : "-",
       getenv("P37_FORCE_MISS") != NULL ? " forced" : "");
   return [self placeholderFunctionNamed:name];
}
- (id<MTLFunction>)newFunctionWithName:(NSString *)name
{
   if (_placeholder)
      return [self placeholderFunctionNamed:name];
   return [self functionForRequestName:name variant:@""];
}
- (id<MTLFunction>)newFunctionWithName:(NSString *)name
                       constantValues:(MTLFunctionConstantValues *)values
                                error:(NSError **)error
{
   (void)error;
   NSString *key = p37_cv_variant_key(values);
   fprintf(stderr,
       "RubyMetal[P37Library]: newFunctionWithName:constantValues:error: %s cv=%p key=%s\n",
       name.UTF8String ?: "(null)", (__bridge void *)values, key.UTF8String);
   if (getenv("P37_QC_CVDUMP") != NULL)
      p37_dump_constant_values(values);
   return [self functionForRequestName:name variant:key];
}
- (id<MTLFunction>)newFunctionWithDescriptor:(MTLFunctionDescriptor *)d
                                       error:(NSError **)error
{
   if (d == nil) {
      if (error)
         *error = [NSError errorWithDomain:@"P37Metal" code:9
                                  userInfo:@{NSLocalizedDescriptionKey :
                                                 @"nil function descriptor"}];
      return nil;
   }
   NSString *key = p37_cv_variant_key(d.constantValues);
   fprintf(stderr,
       "RubyMetal[P37Library]: newFunctionWithDescriptor name=%s cv=%p key=%s\n",
       d.name.UTF8String ?: "(null)", (__bridge void *)d.constantValues,
       key.UTF8String);
   if (getenv("P37_QC_CVDUMP") != NULL)
      p37_dump_constant_values(d.constantValues);
   if (d.name == nil) {
      if (error)
         *error = [NSError errorWithDomain:@"P37Metal" code:9
                                  userInfo:@{NSLocalizedDescriptionKey :
                                                 @"function descriptor without name"}];
      return nil;
   }
   if (_placeholder)
      return [self placeholderFunctionNamed:d.name];
   return [self functionForRequestName:d.name variant:key];
}
- (NSArray<NSString *> *)functionNames
{
   return _placeholder ? @[] : _map.allKeys;
}
@end

@interface P37SamplerState : P37LogObject <MTLSamplerState>
@property(nonatomic) p37_samp *samp;
@property(nonatomic, strong) id<MTLDevice> device;
@end

@implementation P37SamplerState
@end

@interface P37DepthStencilState : P37LogObject <MTLDepthStencilState>
@property(nonatomic) int depth_write;
@property(nonatomic, strong) id<MTLDevice> device;
@end

@implementation P37DepthStencilState
@end

@interface P37RenderPipelineState : P37LogObject <MTLRenderPipelineState>
@property(nonatomic) p37_pipe *pipe_w_on;
@property(nonatomic) p37_pipe *pipe_w_off;
@property(nonatomic) int blend_enable;
@property(nonatomic) uint32_t write_mask;
@property(nonatomic, copy) NSString *vs_name;
@property(nonatomic, copy) NSString *fs_name;
@property(nonatomic, copy) NSString *vs_key;
@property(nonatomic, copy) NSString *fs_key;
@property(nonatomic, strong) id<MTLDevice> device;
@property(nonatomic) BOOL placeholder;
@end

@implementation P37RenderPipelineState
@end

@interface P37RenderCommandEncoder : P37LogObject <MTLRenderCommandEncoder>
@property(nonatomic) void *enc;
@property(nonatomic, strong) P37RenderPipelineState *pipe_state;
@property(nonatomic) int depth_write;
@end

@implementation P37RenderCommandEncoder {
   __strong P37Texture *_texs[8];
   __strong P37Buffer *_vbuf0;
   __strong P37Buffer *_vbuf1;
   __strong P37Buffer *_vbuf2;
   __strong P37Buffer *_vbuf3;
   __strong P37Buffer *_vbuf3_copy;
   uint32_t _vbuf3_off;
   uint32_t _vbuf2_off;
   __strong P37Buffer *_fbytes;
   __strong P37Buffer *_fbytes2;
   uint32_t _fbuf2_src_off;
   int _lodbias_copy;
   __strong P37Buffer *_fbuf2_src;
   p37_samp *_samps[8];
   __strong P37Buffer *_fbufs[8];
   uint32_t _fbuf_offs[8];
   uint32_t _fbuf_sizes[8];
}

- (instancetype)init
{
   self = [super init];
   if (self) {
      const char *lc = getenv("P37_LODBIAS_COPY");
      _depth_write = 1;
      _lodbias_copy = !(lc != NULL && lc[0] == '0');
   }
   return self;
}
- (void)setRenderPipelineState:(id<MTLRenderPipelineState>)s
{
   _pipe_state = (P37RenderPipelineState *)s;
   fprintf(stderr,
       "RubyMetal[P37RenderCommandEncoder]: setPipeline vs=%s fs=%s blend=%d"
       " wmask=0x%x fkey=%s%s\n",
       _pipe_state.vs_name.UTF8String ?: "-", _pipe_state.fs_name.UTF8String ?: "-",
       _pipe_state.blend_enable, _pipe_state.write_mask,
       _pipe_state.fs_key.UTF8String ?: "-",
       _pipe_state.placeholder ? " placeholder" : "");
   if (_pipe_state.placeholder) {
      fprintf(stderr, "RubyMetal[P37RenderCommandEncoder]: placeholder pipeline bound\n");
      return;
   }
   p37_enc_set_pipe(_enc, _pipe_state.pipe_w_on);
}
- (void)copyTexMatFrom:(P37Buffer *)buf offset:(NSUInteger)offset
{
   _vbuf3_off = (uint32_t)offset;
   if (buf == nil || buf.buf == NULL)
      return;
   if (_vbuf3_copy == nil) {
      id<MTLDevice> dev = _pipe_state.device;
      if (dev != nil)
         _vbuf3_copy = (P37Buffer *)[dev newBufferWithLength:64
                                                    options:MTLResourceStorageModeShared];
   }
   if (_vbuf3_copy == nil || _vbuf3_copy.buf == NULL)
      return;
   uint32_t n = 16;
   if (offset + n > buf.length)
      return;
   const uint8_t *src = (const uint8_t *)p37_buf_contents(buf.buf) + offset;
   uint8_t *dst = (uint8_t *)p37_buf_contents(_vbuf3_copy.buf);
   memcpy(dst, src, n);
   const float *f = (const float *)src;
   fprintf(stderr,
       "RubyMetal[P37RenderCommandEncoder]: texmat=%.3f %.3f %.3f %.3f off=%lu\n",
       f[0], f[1], f[2], f[3], (unsigned long)offset);
   _fbufs[0] = _vbuf3_copy;
   _fbuf_offs[0] = 0;
   _fbuf_sizes[0] = 16;
}
/* M5a: lod_bias arrives as a raw offset (544) into the QC ring, which is not
 * 64B-aligned for the UBO descriptor. Rebind it through a small owned copy. */
- (void)copyLodBias
{
   if (!_lodbias_copy || _fbuf2_src == nil || _fbuf2_src.buf == NULL)
      return;
   if (_fbytes2 == nil) {
      id<MTLDevice> dev = _pipe_state.device;
      if (dev != nil)
         _fbytes2 = (P37Buffer *)[dev newBufferWithLength:64
                                                  options:MTLResourceStorageModeShared];
   }
   if (_fbytes2 == nil || _fbytes2.buf == NULL)
      return;
   uint8_t *dst = (uint8_t *)p37_buf_contents(_fbytes2.buf);
   const uint32_t n = 64;
   if ((uint64_t)_fbuf2_src_off + n > _fbuf2_src.length) {
      memset(dst, 0, n);
      fprintf(stderr,
          "RubyMetal[P37RenderCommandEncoder]: lodbias off=%lu len=%lu oob -> zero\n",
          (unsigned long)_fbuf2_src_off, (unsigned long)_fbuf2_src.length);
      return;
   }
   const uint8_t *src =
       (const uint8_t *)p37_buf_contents(_fbuf2_src.buf) + _fbuf2_src_off;
   memcpy(dst, src, n);
   const float *f = (const float *)src;
   fprintf(stderr,
       "RubyMetal[P37RenderCommandEncoder]: lodbias copy off=%lu %.3f %.3f %.3f %.3f\n",
       (unsigned long)_fbuf2_src_off, f[0], f[1], f[2], f[3]);
}
- (void)copyMVPFrom:(P37Buffer *)buf offset:(NSUInteger)offset
{
   _vbuf2_off = (uint32_t)offset;
   if (buf == nil || buf.buf == NULL)
      return;
   if (offset + 64 > buf.length) {
      fprintf(stderr,
          "RubyMetal[P37RenderCommandEncoder]: mvp offset=%lu len=%lu too small\n",
          (unsigned long)offset, (unsigned long)buf.length);
      return;
   }
   const uint8_t *p = (const uint8_t *)p37_buf_contents(buf.buf) + offset;
   const float *mf = (const float *)p;
   int all_zero = 1;
   for (int i = 0; i < 16; i++)
      if (mf[i] != 0.0f)
         all_zero = 0;
   fprintf(stderr,
       "RubyMetal[P37RenderCommandEncoder]: mvp=%.3f %.3f %.3f %.3f / %.3f %.3f %.3f %.3f\n",
       mf[0], mf[1], mf[2], mf[3], mf[4], mf[5], mf[6], mf[7]);
   fprintf(stderr,
       "RubyMetal[P37RenderCommandEncoder]: mvp+8=%.3f %.3f %.3f %.3f / %.3f %.3f %.3f %.3f%s\n",
       mf[8], mf[9], mf[10], mf[11], mf[12], mf[13], mf[14], mf[15],
       all_zero ? " (zero->identity)" : "");
   if (all_zero) {
      static const float identity[16] = {1, 0, 0, 0, 0, 1, 0, 0,
                                         0, 0, 1, 0, 0, 0, 0, 1};
      p37_enc_set_ubo(_enc, identity, 64);
   } else {
      p37_enc_set_ubo(_enc, p, 64);
   }
}
- (void)setVertexBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index
{
   P37Buffer *b = (P37Buffer *)buffer;
   fprintf(stderr,
       "RubyMetal[P37RenderCommandEncoder]: vbuf idx=%lu off=%lu len=%lu\n",
       (unsigned long)index, (unsigned long)offset,
       (unsigned long)(b ? b.length : 0));
   if (index == 0) {
      _vbuf0 = b;
      p37_enc_set_vbuf_offset(_enc, b.buf, (uint32_t)offset);
   } else if (index == 1) {
      _vbuf1 = b;
      p37_enc_set_vbuf_at(_enc, b.buf, (uint32_t)offset, 1);
      if (b.buf != NULL && offset + 40 <= b.length) {
         const uint8_t *base = (const uint8_t *)p37_buf_contents(b.buf) + offset;
         const float *pos = (const float *)base;
         const uint16_t *col = (const uint16_t *)(base + 32);
         fprintf(stderr,
             "RubyMetal[P37RenderCommandEncoder]: v0 pos=%.3f,%.3f,%.3f,%.3f"
             " tex=%.3f,%.3f colH=%04x,%04x,%04x,%04x\n",
             pos[0], pos[1], pos[2], pos[3], pos[4], pos[5],
             col[0], col[1], col[2], col[3]);
      }
   } else if (index == 2) {
      _vbuf2 = b;
      [self copyMVPFrom:b offset:offset];
   } else if (index == 3) {
      _vbuf3 = b;
      [self copyTexMatFrom:b offset:offset];
   } else {
      fprintf(stderr, "RubyMetal[P37RenderCommandEncoder]: vertex buffer idx=%lu ignored\n",
          (unsigned long)index);
      if (b.buf != NULL && offset + 32 <= b.length) {
         const float *f = (const float *)((const uint8_t *)p37_buf_contents(b.buf) + offset);
         fprintf(stderr,
             "RubyMetal[P37RenderCommandEncoder]: idx%lu data=%.3f %.3f %.3f %.3f /"
             " %.3f %.3f %.3f %.3f\n", (unsigned long)index,
             f[0], f[1], f[2], f[3], f[4], f[5], f[6], f[7]);
      }
   }
}
- (void)setVertexBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index
{
   fprintf(stderr,
       "RubyMetal[P37RenderCommandEncoder]: vboff idx=%lu off=%lu\n",
       (unsigned long)index, (unsigned long)offset);
   if (index == 0) {
      if (_vbuf0 != nil)
         p37_enc_set_vbuf_offset(_enc, _vbuf0.buf, (uint32_t)offset);
   } else if (index == 1) {
      if (_vbuf1 != nil)
         p37_enc_set_vbuf_at(_enc, _vbuf1.buf, (uint32_t)offset, 1);
   } else if (index == 2) {
      [self copyMVPFrom:_vbuf2 offset:offset];
   } else if (index == 3) {
      [self copyTexMatFrom:_vbuf3 offset:offset];
   } else {
      fprintf(stderr,
          "RubyMetal[P37RenderCommandEncoder]: vertex buffer offset idx=%lu ignored\n",
          (unsigned long)index);
   }
}
- (void)setViewport:(MTLViewport)viewport
{
   fprintf(stderr,
       "RubyMetal[P37RenderCommandEncoder]: viewport=%.0f,%.0f %.0fx%.0f (static)\n",
       viewport.originX, viewport.originY, viewport.width, viewport.height);
}
- (void)setScissorRect:(MTLScissorRect)rect
{
   fprintf(stderr, "RubyMetal[P37RenderCommandEncoder]: scissor=%lu,%lu %lux%lu\n",
       (unsigned long)rect.x, (unsigned long)rect.y,
       (unsigned long)rect.width, (unsigned long)rect.height);
}
- (void)setLabel:(NSString *)label
{
   (void)label;
}
- (void)setVertexBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index
{
   fprintf(stderr,
       "RubyMetal[P37RenderCommandEncoder]: vbytes idx=%lu len=%lu\n",
       (unsigned long)index, (unsigned long)length);
   if (index == 1 || index == 2)
      p37_enc_set_ubo(_enc, bytes, (uint32_t)length);
}
- (void)setFragmentTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index
{
   P37Texture *t = (P37Texture *)texture;
   fprintf(stderr,
       "RubyMetal[P37RenderCommandEncoder]: tex idx=%lu ptr=%p %lux%lu fmt=%d surf=%u\n",
       (unsigned long)index, (__bridge void *)texture,
       (unsigned long)(t ? t.width : 0), (unsigned long)(t ? t.height : 0),
       t ? (int)t.pixelFormat : -1,
       (t != nil && t.surface != NULL) ? (unsigned)IOSurfaceGetID(t.surface) : 0);
   if (index < 8)
      _texs[index] = t;
}
- (void)setFragmentSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)index
{
   fprintf(stderr, "RubyMetal[P37RenderCommandEncoder]: samp idx=%lu ptr=%p\n",
       (unsigned long)index, (__bridge void *)sampler);
   if (index < 8)
      _samps[index] = ((P37SamplerState *)sampler).samp;
}
- (void)setFragmentBuffer:(id<MTLBuffer>)buffer
                   offset:(NSUInteger)offset
                  atIndex:(NSUInteger)index
{
   fprintf(stderr,
       "RubyMetal[P37RenderCommandEncoder]: fbuf idx=%lu off=%lu len=%lu\n",
       (unsigned long)index, (unsigned long)offset,
       (unsigned long)(buffer ? ((P37Buffer *)buffer).length : 0));
   if (index < 8) {
      _fbufs[index] = (P37Buffer *)buffer;
      _fbuf_offs[index] = (uint32_t)offset;
      _fbuf_sizes[index] = buffer ? (uint32_t)((P37Buffer *)buffer).length : 0;
      if (index == 2 && _lodbias_copy) {
         _fbuf2_src = (P37Buffer *)buffer;
         _fbuf2_src_off = (uint32_t)offset;
         [self copyLodBias];
         if (_fbytes2 != nil && _fbytes2.buf != NULL) {
            _fbufs[2] = _fbytes2;
            _fbuf_offs[2] = 0;
            _fbuf_sizes[2] = 64;
            fprintf(stderr,
                "RubyMetal[P37RenderCommandEncoder]: lodbias rebind off=0 size=64\n");
         }
      }
   }
}
- (void)setFragmentBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index
{
   if (index < 8) {
      _fbuf_offs[index] = (uint32_t)offset;
      if (index == 2 && _lodbias_copy && _fbytes2 != nil) {
         _fbuf2_src_off = (uint32_t)offset;
         [self copyLodBias];
         _fbuf_offs[2] = 0;
      }
   }
}
- (void)setFragmentBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index
{
   fprintf(stderr, "RubyMetal[P37RenderCommandEncoder]: fbytes idx=%lu len=%lu\n",
       (unsigned long)index, (unsigned long)length);
   if (index == 0 && bytes != NULL && length > 0) {
      uint32_t n = (uint32_t)(length > 176 ? 176 : length);
      if (_fbytes == nil) {
         id<MTLDevice> dev = _pipe_state.device;
         if (dev != nil)
            _fbytes = (P37Buffer *)[dev newBufferWithLength:256
                                                    options:MTLResourceStorageModeShared];
      }
      if (_fbytes != nil && _fbytes.buf != NULL) {
         memcpy(p37_buf_contents(_fbytes.buf), bytes, n);
         _fbufs[0] = _fbytes;
         _fbuf_offs[0] = 0;
         _fbuf_sizes[0] = n;
      }
   }
}
- (void)setDepthStencilState:(id<MTLDepthStencilState>)state
{
   _depth_write = ((P37DepthStencilState *)state).depth_write;
}

/* Bind the variant matching the encoder's current depth-write state, and
 * (re)bind the texture with the current sampler in either call order. */
- (void)refreshMVP
{
   if (_vbuf2 != nil)
      [self copyMVPFrom:_vbuf2 offset:_vbuf2_off];
}
- (void)bindVariant
{
   p37_pipe *p;
   [self copyLodBias];
   if (_pipe_state.placeholder) {
      fprintf(stderr, "RubyMetal[P37RenderCommandEncoder]: placeholder bind skip\n");
      return;
   }
   p = _depth_write ? _pipe_state.pipe_w_on : _pipe_state.pipe_w_off;
   if (p)
      p37_enc_set_pipe(_enc, p);
   for (int i = 0; i < 8; i++)
      p37_enc_set_tex(_enc, _texs[i] ? _texs[i].tex : NULL, _samps[i], i);
   for (int i = 0; i < 8; i++)
      p37_enc_set_fbuf(_enc, _fbufs[i] ? _fbufs[i].buf : NULL, _fbuf_offs[i],
                       _fbuf_sizes[i], i);
}
- (void)drawPrimitives:(MTLPrimitiveType)type
           vertexStart:(NSUInteger)start
           vertexCount:(NSUInteger)count
{
   (void)type;
   [self refreshMVP];
   [self bindVariant];
   if (_pipe_state.placeholder) {
      fprintf(stderr, "RubyMetal[P37RenderCommandEncoder]: placeholder drawPrimitives skip\n");
      return;
   }
   p37_enc_draw(_enc, (uint32_t)count, (uint32_t)start);
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)type
                   indexCount:(NSUInteger)indexCount
                    indexType:(MTLIndexType)indexType
                  indexBuffer:(id<MTLBuffer>)indexBuffer
            indexBufferOffset:(NSUInteger)indexBufferOffset
{
   (void)type;
   [self refreshMVP];
   [self bindVariant];
   if (_pipe_state.placeholder) {
      fprintf(stderr, "RubyMetal[P37RenderCommandEncoder]: placeholder drawIndexed skip\n");
      return;
   }
   fprintf(stderr,
       "RubyMetal[P37RenderCommandEncoder]: drawIndexed type=%d idxType=%d count=%lu\n",
       (int)type, (int)indexType, (unsigned long)indexCount);
   if (_vbuf2 != nil && _vbuf2.buf != NULL) {
      const float *mf = (const float *)p37_buf_contents(_vbuf2.buf);
      fprintf(stderr,
          "RubyMetal[P37RenderCommandEncoder]: draw mvp@240=%.3f %.3f %.3f %.3f / %.3f %.3f %.3f %.3f\n",
          mf[60], mf[61], mf[62], mf[63], mf[64], mf[65], mf[66], mf[67]);
   }
   if (_fbufs[1] != nil && _fbufs[1].buf != NULL) {
      const float *uf = (const float *)((const uint8_t *)p37_buf_contents(_fbufs[1].buf) +
                                        _fbuf_offs[1]);
      fprintf(stderr,
          "RubyMetal[P37RenderCommandEncoder]: draw uni=%.3f %.3f %.3f %.3f / %.3f %.3f %.3f %.3f\n",
          uf[0], uf[1], uf[2], uf[3], uf[4], uf[5], uf[6], uf[7]);
   }
   p37_enc_draw_indexed(_enc, ((P37Buffer *)indexBuffer).buf, (uint32_t)indexCount,
                        (uint32_t)indexBufferOffset,
                        indexType == MTLIndexTypeUInt32 ? 1 : 0);
}
- (void)endEncoding
{
   fprintf(stderr, "RubyMetal[P37RenderCommandEncoder]: endEncoding\n");
   p37_enc_end(_enc);
   _enc = NULL;
}
@end

// ---------------------------------------------------------------- drawables
static IOSurfaceRef
p37_make_surface(uint32_t w, uint32_t h, uint32_t bpr, uint32_t fmt)
{
   NSDictionary *props = @{
      (__bridge NSString *)kIOSurfaceWidth : @(w),
      (__bridge NSString *)kIOSurfaceHeight : @(h),
      (__bridge NSString *)kIOSurfaceBytesPerRow : @(bpr),
      (__bridge NSString *)kIOSurfaceBytesPerElement : @(4),
      (__bridge NSString *)kIOSurfacePixelFormat : @(fmt),
      (__bridge NSString *)kIOSurfaceAllocSize : @((uint64_t)bpr * h),
   };
   return IOSurfaceCreate((__bridge CFDictionaryRef)props);
}

@interface P37Drawable : NSObject
@property(nonatomic, strong) P37Texture *texture;
@property(nonatomic, weak) id layer;
@property(nonatomic) NSUInteger drawableID;
@property(nonatomic) CFTimeInterval presentedTime;
@end

@implementation P37Drawable
- (void)present
{
   _presentedTime = [[NSProcessInfo processInfo] systemUptime];
}
- (void)presentAtTime:(CFTimeInterval)presentationTime { _presentedTime = presentationTime; }
- (void)presentAfterMinimumDuration:(CFTimeInterval)duration
{
   (void)duration;
   _presentedTime = [[NSProcessInfo processInfo] systemUptime];
}
- (void)addPresentedHandler:(void (^)(id<MTLDrawable>))block
{
   if (block)
      block((id<MTLDrawable>)self);
}
@end

@interface P37MetalLayer : NSObject
@property(nonatomic, strong) id<MTLDevice> device;
@property(nonatomic) MTLPixelFormat pixelFormat;
@property(nonatomic) BOOL framebufferOnly;
@property(nonatomic) CGSize drawableSize;
@property(nonatomic) NSUInteger maximumDrawableCount;
@property(nonatomic) BOOL allowsNextDrawableTimeout;
@end

@implementation P37MetalLayer {
   IOSurfaceRef _surfaces[3];
   P37Texture *_textures[3];
   NSUInteger _next;
   NSUInteger _issued;
}

- (instancetype)init
{
   self = [super init];
   if (self) {
      _pixelFormat = MTLPixelFormatBGRA8Unorm;
      _maximumDrawableCount = 2;
      _allowsNextDrawableTimeout = YES;
   }
   return self;
}

- (void)dealloc
{
   for (int i = 0; i < 3; i++) {
      if (_surfaces[i])
         CFRelease(_surfaces[i]);
   }
}

- (id)nextDrawable
{
   if (!_device || _drawableSize.width <= 0 || _drawableSize.height <= 0)
      return nil;
   uint32_t w = (uint32_t)_drawableSize.width;
   uint32_t h = (uint32_t)_drawableSize.height;
   NSUInteger count = _maximumDrawableCount;
   if (count < 2)
      count = 2;
   if (count > 3)
      count = 3;
   NSUInteger idx = _next++ % count;
   if (!_surfaces[idx]) {
      uint32_t bpr = (w * 4 + 63) & ~63u;
      _surfaces[idx] = p37_make_surface(w, h, bpr, 0x42475241u /* 'ARGB' LE = BGRA */);
      if (!_surfaces[idx])
         return nil;
      MTLTextureDescriptor *td = [MTLTextureDescriptor
         texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                      width:w
                                     height:h
                                   mipmapped:NO];
      td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
      _textures[idx] = (P37Texture *)[_device newTextureWithDescriptor:td
                                                             iosurface:_surfaces[idx]
                                                                 plane:0];
      if (!_textures[idx])
         return nil;
      _textures[idx].framebufferOnly = YES;
   }
   P37Drawable *d = [P37Drawable new];
   d.texture = _textures[idx];
   d.layer = self;
   d.drawableID = _issued++;
   return d;
}
@end

id
P37CreateFallbackLayer(id device)
{
   P37MetalLayer *l = [P37MetalLayer new];
   l.device = device;
   return l;
}

IOSurfaceRef
P37DrawableIOSurface(id drawable)
{
   if (!drawable)
      return NULL;
   if ([drawable respondsToSelector:@selector(texture)]) {
      id t = [drawable texture];
      if ([t isKindOfClass:[P37Texture class]])
         return [(P37Texture *)t surface];
   }
   if ([drawable isKindOfClass:[P37Texture class]])
      return [(P37Texture *)drawable surface];
   return NULL;
}

void
P37TextureSetFeedback(id texture)
{
   if ([texture isKindOfClass:[P37Texture class]]) {
      P37Texture *t = (P37Texture *)texture;
      if (t.tex)
         p37_tex_set_feedback(t.tex);
   }
}

int
P37FeedbackLoopSupported(void)
{
   return p37_feedback_supported();
}

// ---------------------------------------------------------------- private symbols
// backboardd (Metal 306) references these two private entry points; the
// system Metal exports them, so the replacement framework must too or dyld
// aborts with "Symbol not found" at launch. Both are treated as no-ops.
BOOL MTLMakeShaderCacheWritableByAllUsers(void) { return YES; }
void MTLSetShaderCachePath(NSString *path) { (void)path; }

// QuartzCore references these private pixel-format helpers. Signatures are
// private; return opaque values so callers fall back instead of crashing.
const char *MTLPixelFormatGetName(MTLPixelFormat fmt) { (void)fmt; return "p37"; }
void *MTLPixelFormatGetInfoForDevice(id<MTLDevice> dev, MTLPixelFormat fmt)
{
   (void)dev; (void)fmt;
   return NULL;
}
void *MTLGetTextureLevelInfoForDeviceWithOptions(id<MTLDevice> dev,
                                                 NSUInteger level,
                                                 NSUInteger options)
{
   (void)dev; (void)level; (void)options;
   return NULL;
}

// Which implementation wins the class-name race: system Metal (dyld cache)
// or this shim. Printed to stderr (captured by the overlay plists).
__attribute__((constructor)) static void
p37_class_report(void)
{
   const char *names[] = {
      "MTLTextureDescriptor", "MTLRenderPipelineDescriptor",
      "MTLVertexDescriptor", "MTLFunctionConstantValues",
      "MTLHeapDescriptor", "MTLCaptureManager", NULL
   };
   for (int i = 0; names[i]; i++) {
      Class c = objc_getClass(names[i]);
      fprintf(stderr, "P37: class %s -> %s\n", names[i],
              c ? class_getImageName(c) : "(absent)");
   }
}

// ---------------------------------------------------------------- command buffer
static void
p37_copy_texture_to_surface(P37Texture *t)
{
   if (!t || !t.tex || !t.surface)
      return;
   if (t.zerocopy) {
      /* The GPU already copied into the IOSurface BO in the main command
       * buffer; only invalidate the CPU cache before the panel reads it. */
      p37_present_sync(t.tex);
      return;
   }
   uint32_t w = (uint32_t)t.width;
   uint32_t h = (uint32_t)t.height;
   if (!w || !h)
      return;
   size_t rb = (size_t)w * 4;
   uint64_t bytes = (uint64_t)rb * h;
   static uint8_t *buf;
   static uint64_t cap;
   if (cap < bytes) {
      free(buf);
      buf = malloc((size_t)bytes);
      cap = buf ? bytes : 0;
   }
   if (!buf)
      return;
   p37_tex_readback(t.tex, buf, (uint32_t)rb);
   if (IOSurfaceLock(t.surface, 0, NULL) != 0)
      return;
   uint8_t *base = (uint8_t *)IOSurfaceGetBaseAddress(t.surface);
   size_t sbpr = IOSurfaceGetBytesPerRow(t.surface);
   size_t sw = (size_t)IOSurfaceGetWidth(t.surface) * 4;
   size_t row = rb < sw ? rb : sw;
   size_t rows = IOSurfaceGetHeight(t.surface) < h ? IOSurfaceGetHeight(t.surface) : h;
   if (base && sbpr >= row) {
      for (size_t y = 0; y < rows; y++)
         memcpy(base + y * sbpr, buf + y * rb, row);
   }
   IOSurfaceUnlock(t.surface, 0, NULL);
}

@interface P37BlitCommandEncoder : P37LogObject <MTLBlitCommandEncoder>
@end

@implementation P37BlitCommandEncoder
- (void)endEncoding
{
}
@end

@interface P37CommandBuffer : P37LogObject <MTLCommandBuffer>
@property(nonatomic) int committed;
@property(nonatomic, strong) NSMutableArray *drawables;
@property(nonatomic, copy, nullable) NSString *label;
@property(nonatomic) MTLCommandBufferStatus status;
@property(nonatomic, copy, nullable) void (^completionHandler)(id<MTLCommandBuffer>);
@end

@implementation P37CommandBuffer
- (instancetype)init
{
   self = [super init];
   if (self) {
      _drawables = [NSMutableArray array];
      _status = MTLCommandBufferStatusNotEnqueued;
   }
   return self;
}
- (id<MTLBlitCommandEncoder>)blitCommandEncoder
{
   fprintf(stderr, "RubyMetal[P37CommandBuffer]: blitCommandEncoder (basic no-op)\n");
   return [P37BlitCommandEncoder new];
}
- (id<MTLRenderCommandEncoder>)renderCommandEncoderWithDescriptor:
   (MTLRenderPassDescriptor *)desc
{
   MTLRenderPassColorAttachmentDescriptorArray *arr = desc.colorAttachments;
   p37_tex *ctex[4];
   float clears[16];
   int loads[4], stores[4];
   int n = 0;
   memset(clears, 0, sizeof(clears));
   for (int i = 0; i < 4; i++) {
      MTLRenderPassColorAttachmentDescriptor *ca = arr[i];
      if (!ca.texture)
         break;
      P37Texture *ct = (P37Texture *)ca.texture;
      if (!ct.tex)
         break;
      ctex[n] = ct.tex;
      loads[n] = ca.loadAction == MTLLoadActionClear
                    ? P37_LOAD_CLEAR
                    : (ca.loadAction == MTLLoadActionLoad ? P37_LOAD_LOAD
                                                          : P37_LOAD_DONT_CARE);
      stores[n] = ca.storeAction == MTLStoreActionStore ? P37_STORE_STORE
                                                        : P37_STORE_DONT_CARE;
      clears[n * 4 + 0] = (float)ca.clearColor.red;
      clears[n * 4 + 1] = (float)ca.clearColor.green;
      clears[n * 4 + 2] = (float)ca.clearColor.blue;
      clears[n * 4 + 3] = (float)ca.clearColor.alpha;
      fprintf(stderr,
          "RubyMetal[P37CommandBuffer]: attach%d tex=%p %lux%lu load=%d store=%d"
          " clear=%.2f,%.2f,%.2f,%.2f\n",
          n, (__bridge void *)ct, (unsigned long)ct.width,
          (unsigned long)ct.height, (int)ca.loadAction, (int)ca.storeAction,
          clears[n * 4], clears[n * 4 + 1], clears[n * 4 + 2],
          clears[n * 4 + 3]);
      n++;
   }
   if (!n) {
      if (getenv("P37_DEBUG"))
         fprintf(stderr, "P37: render pass without colour attachments\n");
      return nil;
   }
   MTLRenderPassDepthAttachmentDescriptor *da = desc.depthAttachment;
   P37Texture *dt = (P37Texture *)da.texture;
   int dload = da.loadAction == MTLLoadActionClear
                  ? P37_LOAD_CLEAR
                  : (da.loadAction == MTLLoadActionLoad ? P37_LOAD_LOAD
                                                        : P37_LOAD_DONT_CARE);
   P37RenderCommandEncoder *e = [P37RenderCommandEncoder new];
   e.enc = p37_enc_begin(ctex, n, dt.tex, clears, (float)da.clearDepth, loads, dload,
                         stores);
   if (!e.enc)
      return nil;
   return e;
}
- (void)presentDrawable:(id<MTLDrawable>)drawable
{
   if (drawable)
      [_drawables addObject:drawable];
}
- (void)presentDrawable:(id<MTLDrawable>)drawable atTime:(CFTimeInterval)time
{
   (void)time;
   [self presentDrawable:drawable];
}
- (void)presentDrawable:(id<MTLDrawable>)drawable afterMinimumDuration:(CFTimeInterval)d
{
   (void)d;
   [self presentDrawable:drawable];
}
- (void)commit
{
   _status = MTLCommandBufferStatusCommitted;
   int r = p37_cb_commit(NULL);
   _committed = 1;
   _status = r ? MTLCommandBufferStatusError : MTLCommandBufferStatusCompleted;
   BOOL present = getenv("P37_CA_PRESENT") != NULL;
   for (id d in _drawables) {
      id tex = [d respondsToSelector:@selector(texture)] ? [d texture] : nil;
      if ([tex isKindOfClass:[P37Texture class]])
         p37_copy_texture_to_surface((P37Texture *)tex);
      if (present && [d respondsToSelector:@selector(present)])
         [d present];
   }
   [_drawables removeAllObjects];
   if (_completionHandler != nil)
      _completionHandler(self);
}
- (void)addCompletedHandler:(void (^)(id<MTLCommandBuffer>))block
{
   if (block != nil)
      _completionHandler = [block copy];
}
- (void)commitAndWaitUntilSubmitted { [self commit]; }
- (void)waitUntilCompleted { }
- (void)waitUntilScheduled { }
- (void)enqueue { }
- (NSError *)error { return nil; }
@end

@interface P37CommandQueue : P37LogObject <MTLCommandQueue>
@property(nonatomic, copy, nullable) NSString *label;
@property(nonatomic, strong) id<MTLDevice> device;
@end

@implementation P37CommandQueue
- (id<MTLCommandBuffer>)commandBuffer
{
   return [P37CommandBuffer new];
}
- (id<MTLCommandBuffer>)commandBufferWithUnretainedReferences
{
   return [P37CommandBuffer new];
}
/* CoreAnimation private queue wiring; no-op is enough for the isolated probe. */
- (void)setSubmissionQueue:(id)queue { (void)queue; }
- (void)setCompletionQueue:(id)queue { (void)queue; }
@end

// Minimal shared event / fence so frameworks that probe for them do not crash.
@interface P37SharedEvent : P37LogObject <MTLSharedEvent>
@property(nonatomic) uint64_t signaledValue;
@property(nonatomic, strong) id<MTLDevice> device;
@property(nonatomic, copy, nullable) NSString *label;
@end

@implementation P37SharedEvent
- (void)signalValue:(uint64_t)value { _signaledValue = value; }
- (BOOL)waitUntilSignaledValue:(uint64_t)value timeoutMS:(uint64_t)ms
{
   (void)ms;
   return _signaledValue >= value;
}
@end

@interface P37Fence : P37LogObject <MTLFence>
@property(nonatomic, strong) id<MTLDevice> device;
@property(nonatomic, copy, nullable) NSString *label;
@end

@implementation P37Fence
@end

// ---------------------------------------------------------------- device
static int
p37_vk_vertex_format(MTLVertexFormat fmt)
{
   switch (fmt) {
   case MTLVertexFormatFloat: return P37_VFMT_F32;
   case MTLVertexFormatFloat2: return P37_VFMT_F32_2;
   case MTLVertexFormatFloat3: return P37_VFMT_F32_3;
   case MTLVertexFormatFloat4: return P37_VFMT_F32_4;
   case MTLVertexFormatHalf2: return P37_VFMT_F16_2;
   case MTLVertexFormatHalf3: return P37_VFMT_F16_3;
   case MTLVertexFormatHalf4: return P37_VFMT_F16_4;
   case MTLVertexFormatUChar4Normalized: return P37_VFMT_U8_4N;
   case MTLVertexFormatUChar4: return P37_VFMT_U8_4;
   default: return 0;
   }
}

static void
p37_apply_vertex_layout(MTLVertexDescriptor *vd)
{
   p37_vin_attr attrs[8];
   p37_vin_binding binds[4];
   int na = 0, nb = 0;
   if (vd == nil) {
      p37_pipe_set_vertex_layout(NULL, 0, NULL, 0);
      fprintf(stderr, "RubyMetal[P37VertexLayout]: none\n");
      return;
   }
   for (int i = 0; i < 4 && nb < 4; i++) {
      MTLVertexBufferLayoutDescriptor *l = vd.layouts[i];
      if (l == nil || l.stride == 0)
         continue;
      binds[nb].binding = (uint32_t)i;
      binds[nb].stride = (uint32_t)l.stride;
      binds[nb].step_rate =
          l.stepFunction == MTLVertexStepFunctionPerInstance ? 1 : 0;
      fprintf(stderr,
          "RubyMetal[P37VertexLayout]: bind=%lu stride=%lu step=%d\n",
          (unsigned long)i, (unsigned long)l.stride,
          l.stepFunction == MTLVertexStepFunctionPerInstance ? 1 : 0);
      nb++;
   }
   for (int i = 0; i < 31 && na < 8; i++) {
      MTLVertexAttributeDescriptor *a = vd.attributes[i];
      if (a == nil || a.format == MTLVertexFormatInvalid || a.bufferIndex >= 4)
         continue;
      int fmt = p37_vk_vertex_format(a.format);
      if (fmt == 0) {
         fprintf(stderr, "RubyMetal[P37VertexLayout]: unhandled format=%d loc=%d\n",
             (int)a.format, i);
         continue;
      }
      attrs[na].location = (uint32_t)i;
      attrs[na].binding = (uint32_t)a.bufferIndex;
      attrs[na].format = (uint32_t)fmt;
      attrs[na].offset = (uint32_t)a.offset;
      fprintf(stderr,
          "RubyMetal[P37VertexLayout]: loc=%d bind=%lu fmt=%d off=%lu\n",
          i, (unsigned long)a.bufferIndex, fmt, (unsigned long)a.offset);
      na++;
   }
   p37_pipe_set_vertex_layout(attrs, na, binds, nb);
}

@interface P37Device : P37LogObject <MTLDevice>
@property(nonatomic) p37_samp *nearest;
@property(nonatomic) p37_samp *repeat;
@property(nonatomic, copy, nullable) NSString *label;
@end

@implementation P37Device
- (id)init
{
   self = [super init];
   if (self) {
      char err[256];
      const char *icd = getenv("P37_ICD");
      if (!icd || !icd[0]) {
         fprintf(stderr, "RubyMetal: P37_ICD must point at a Vulkan ICD dylib\n");
         return nil;
      }
      if (p37_init(icd, err, sizeof(err))) {
         fprintf(stderr, "P37: Vulkan init failed: %s\n", err);
         return nil;
      }
      _nearest = p37_samp_new_nearest(0);
      _repeat = p37_samp_new_nearest(1);
      printf("P37: Metal-on-Vulkan M2a device ready (Apple5/Apple6 standard profile, "
             "TBDR private extensions off)\n");
   }
   return self;
}

- (NSString *)name { return @"P37 Metal-on-Vulkan (M2a)"; }
- (BOOL)hasUnifiedMemory { return YES; }
- (uint64_t)recommendedMaxWorkingSetSize { return 4ull << 30; }
- (uint64_t)currentAllocatedSize { return 0; }
- (BOOL)isLowPower { return YES; }
- (BOOL)isHeadless { return NO; }
- (BOOL)isRemovable { return NO; }
- (BOOL)supportsFamily:(MTLGPUFamily)family
{
   return family == MTLGPUFamilyApple5 || family == MTLGPUFamilyApple6 ||
          family == MTLGPUFamilyCommon1 || family == MTLGPUFamilyCommon2 ||
          family == MTLGPUFamilyCommon3;
}
- (BOOL)supportsFeatureSet:(MTLFeatureSet)set
{
   return set <= MTLFeatureSet_iOS_GPUFamily5_v1;
}
// ``Paravirtualized'' capability statement: no private Apple-GPU / TBDR
// extensions are advertised even though the generic feature sets above are.
- (BOOL)isAppleGPU { return NO; }
- (BOOL)supportsAppleGPUFamily:(NSUInteger)family
{
   (void)family;
   return NO;
}
- (BOOL)supportsTileShaders { return NO; }
- (BOOL)supportsImageblocks { return NO; }
- (BOOL)supportsProgrammableBlending { return NO; }
- (BOOL)supportsTextureSampleCount:(NSUInteger)count { return count <= 1; }

- (id<MTLCommandQueue>)newCommandQueue
{
   P37CommandQueue *q = [P37CommandQueue new];
   q.device = self;
   return q;
}
- (id<MTLCommandQueue>)newCommandQueueWithMaxCommandBufferCount:(NSUInteger)n
{
   (void)n;
   return [self newCommandQueue];
}

- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length
                            options:(MTLResourceOptions)options
{
   (void)options;
   P37Buffer *b = [P37Buffer new];
   b.buf = p37_buf_new(length);
   b.length = length;
   b.device = self;
   b.resourceOptions = options;
   return b;
}

- (id<MTLBuffer>)newBufferWithBytes:(const void *)pointer
                            length:(NSUInteger)length
                           options:(MTLResourceOptions)options
{
   P37Buffer *b = (P37Buffer *)[self newBufferWithLength:length options:options];
   if (b.buf)
      memcpy(p37_buf_contents(b.buf), pointer, length);
   return b;
}

- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d
{
   int fmt = p37_mtl_fmt(d.pixelFormat);
   fprintf(stderr,
       "RubyMetal[P37Device]: new tex %lux%lu fmt=%d bpp=%u usage=0x%lx\n",
       (unsigned long)d.width, (unsigned long)d.height, (int)d.pixelFormat,
       p37_mtl_bpp(d.pixelFormat), (unsigned long)d.usage);
   if (fmt < 0 || d.width == 0 || d.height == 0) {
      if (fmt < 0)
         fprintf(stderr, "RubyMetal[P37Device]: unsupported tex fmt=%d\n",
             (int)d.pixelFormat);
      return nil;
   }
   P37Texture *t = [P37Texture new];
   t.width = d.width;
   t.height = d.height;
   t.depth = 1;
   t.mipmapLevelCount = 1;
   t.sampleCount = 1;
   t.arrayLength = 1;
   t.textureType = MTLTextureType2D;
   t.pixelFormat = d.pixelFormat;
   t.usage = d.usage;
   t.storageMode = d.storageMode;
   t.resourceOptions = MTLResourceStorageModeShared;
   t.device = self;
   if (fmt == P37_FMT_D32) {
      t.tex = p37_tex_new_depth((uint32_t)d.width, (uint32_t)d.height);
   } else if (d.usage & MTLTextureUsageRenderTarget) {
      t.tex = p37_tex_new_color((uint32_t)d.width, (uint32_t)d.height, fmt,
                                (d.usage & MTLTextureUsageShaderRead) ? 1 : 0);
   } else {
      t.tex = p37_tex_new_sampled_fmt((uint32_t)d.width, (uint32_t)d.height, fmt);
   }
   if (d.storageMode == MTLStorageModeMemoryless && t.tex)
      p37_tex_set_memoryless(t.tex);
   return t.tex ? t : nil;
}

- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d
                                 iosurface:(IOSurfaceRef)iosurface
                                     plane:(NSUInteger)plane
{
   if (!iosurface || plane != 0)
      return nil;
   int fmt = p37_mtl_fmt(d.pixelFormat);
   if (fmt < 0 || fmt == P37_FMT_D32)
      return nil;
   P37Texture *t = (P37Texture *)[self newTextureWithDescriptor:d];
   if (!t)
      return nil;
   t.surface = (IOSurfaceRef)CFRetain(iosurface);
   t.surfaceBpr = IOSurfaceGetBytesPerRow(iosurface);
   fprintf(stderr,
       "RubyMetal[P37Device]: iosurface tex surf=%u %lux%lu fmt=%d usage=0x%lx bpr=%lu\n",
       (unsigned)IOSurfaceGetID(iosurface), (unsigned long)d.width,
       (unsigned long)d.height, (int)d.pixelFormat, (unsigned long)d.usage,
       (unsigned long)t.surfaceBpr);
   /* M2b-3d2: let the GPU copy the colour target straight into the surface
    * memory; p37_copy_texture_to_surface then skips the CPU repack. */
   if (t.tex && p37_tex_bind_surface(t.tex, (uint32_t)IOSurfaceGetID(iosurface),
                                     (uint64_t)IOSurfaceGetAllocSize(iosurface),
                                     (uint32_t)t.surfaceBpr) == 0)
      t.zerocopy = YES;
   if (t.tex != NULL && (d.usage & MTLTextureUsageShaderRead) &&
       !(d.usage & MTLTextureUsageRenderTarget)) {
      uint32_t bpp = p37_mtl_bpp(d.pixelFormat);
      if (bpp == 0 || t.surfaceBpr < d.width * bpp) {
         fprintf(stderr,
             "RubyMetal[P37Device]: iosurface upload rejected fmt=%d bpr=%lu"
             " w=%lu bpp=%u\n",
             (int)d.pixelFormat, (unsigned long)t.surfaceBpr,
             (unsigned long)d.width, bpp);
      } else {
         IOSurfaceLock(iosurface, kIOSurfaceLockReadOnly, NULL);
         p37_tex_upload(t.tex, IOSurfaceGetBaseAddress(iosurface),
                        (uint32_t)t.surfaceBpr);
         IOSurfaceUnlock(iosurface, kIOSurfaceLockReadOnly, NULL);
         fprintf(stderr,
             "RubyMetal[P37Device]: iosurface tex upload surf=%u bpr=%lu\n",
             (unsigned)IOSurfaceGetID(iosurface), (unsigned long)t.surfaceBpr);
      }
   }
   return t;
}

- (id<MTLLibrary>)newLibraryWithData:(dispatch_data_t)data error:(NSError **)error
{
   const void *buf = NULL;
   size_t size = 0;
   dispatch_data_t map = dispatch_data_create_map(data, &buf, &size);
   (void)map;
   if (p7sp_parse(buf, size, error))
      return nil;
   P37Library *lib = [P37Library new];
   lib.device = self;
   lib.map = [NSMutableDictionary dictionary];
   lib.vmap = [NSMutableDictionary dictionary];
   lib.layout_style = g_entries[0].layout_style;
   lib.bufmask = g_entries[0].bufmask;
   for (int i = 0; i < g_entry_count; i++) {
      P37Function *f = [P37Function new];
      f.fn = g_entries[i].fn;
      f.name = [NSString stringWithUTF8String:g_entries[i].name];
      f.entry = [NSString stringWithUTF8String:g_entries[i].fn.entry];
      f.functionType = g_entries[i].fn.stage == 0 ? MTLFunctionTypeVertex
                                                  : MTLFunctionTypeFragment;
      f.layout_style = g_entries[i].layout_style;
      f.bufmask = g_entries[i].bufmask;
      f.device = self;
      if (g_entries[i].variant[0] != 0) {
         f.variantKey = [NSString stringWithUTF8String:g_entries[i].variant];
         lib.vmap[[NSString stringWithFormat:@"%@|%@", f.name, f.variantKey]] = f;
      }
      if (lib.map[f.name] == nil)
         lib.map[f.name] = f;
   }
   return lib;
}

- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:
                                       (MTLRenderPipelineDescriptor *)d
                                                            error:(NSError **)error
{
   p37_apply_vertex_layout(d.vertexDescriptor);
   P37Function *vs = (P37Function *)d.vertexFunction;
   P37Function *fs = (P37Function *)d.fragmentFunction;
   if (!vs || !fs) {
      if (error)
         *error = [NSError errorWithDomain:@"P37Metal" code:2
                                  userInfo:@{NSLocalizedDescriptionKey : @"missing functions"}];
      return nil;
   }
   if (vs.placeholder || fs.placeholder) {
      P37RenderPipelineState *ps = [P37RenderPipelineState new];
      ps.placeholder = YES;
      ps.vs_name = vs.name;
      ps.fs_name = fs.name;
      ps.device = self;
      fprintf(stderr, "RubyMetal[P37Device]: placeholder pipeline vs=%s fs=%s\n",
          vs.name.UTF8String ?: "(null)", fs.name.UTF8String ?: "(null)");
      return ps;
   }
   int cfmts[4];
   int ncolors = 0;
   for (int i = 0; i < 4; i++) {
      MTLPixelFormat pf = d.colorAttachments[i].pixelFormat;
      if (pf == MTLPixelFormatInvalid)
         break;
      int f = p37_mtl_fmt(pf);
      if (f < 0) {
         if (error)
            *error = [NSError errorWithDomain:@"P37Metal" code:4
                                     userInfo:@{NSLocalizedDescriptionKey :
                                                   @"unsupported colour format"}];
         return nil;
      }
      cfmts[ncolors++] = f;
   }
   if (ncolors < 1)
      ncolors = 1, cfmts[0] = P37_FMT_RGBA8;
   int dfmt = -1;
   if (d.depthAttachmentPixelFormat != MTLPixelFormatInvalid) {
      int f = p37_mtl_fmt(d.depthAttachmentPixelFormat);
      if (f != P37_FMT_D32) {
         if (error)
            *error = [NSError errorWithDomain:@"P37Metal" code:5
                                     userInfo:@{NSLocalizedDescriptionKey :
                                                   @"unsupported depth format"}];
         return nil;
      }
      dfmt = f;
   }
   int blend = d.colorAttachments[0].blendingEnabled ? 1 : 0;
   MTLRenderPipelineColorAttachmentDescriptor *ca = d.colorAttachments[0];
   fprintf(stderr,
       "RubyMetal[P37Device]: real pipeline vs=%s fs=%s colors=%d blend=%d"
       " srcRGB=%lu dstRGB=%lu opRGB=%lu srcA=%lu dstA=%lu opA=%lu mask=0x%x\n",
       vs.name.UTF8String ?: "(null)", fs.name.UTF8String ?: "(null)", ncolors,
       blend, (unsigned long)ca.sourceRGBBlendFactor,
       (unsigned long)ca.destinationRGBBlendFactor,
       (unsigned long)ca.rgbBlendOperation,
       (unsigned long)ca.sourceAlphaBlendFactor,
       (unsigned long)ca.destinationAlphaBlendFactor,
       (unsigned long)ca.alphaBlendOperation, (unsigned)ca.writeMask);
   P37RenderPipelineState *ps = [P37RenderPipelineState new];
   ps.blend_enable = blend;
   ps.write_mask = (uint32_t)ca.writeMask;
   ps.vs_name = vs.name;
   ps.fs_name = fs.name;
   ps.vs_key = vs.variantKey;
   ps.fs_key = fs.variantKey;
   ps.device = self;
   /* Two variants so the encoder's MTLDepthStencilState can pick write on/off
    * at draw time (Vulkan depth state is static pipeline state). */
   /* M5c: carry the full blend descriptor; P37_BLEND_PASSTHRU=0 keeps the
    * legacy hardcoded factors for A/B. */
   p37_blend pb;
   memset(&pb, 0, sizeof(pb));
   pb.enable = blend;
   const char *bpenv = getenv("P37_BLEND_PASSTHRU");
   if (bpenv != NULL && bpenv[0] == '0') {
      pb.src_color = 4;
      pb.dst_color = 5;
      pb.color_op = 0;
      pb.src_alpha = 1;
      pb.dst_alpha = 0;
      pb.alpha_op = 0;
      pb.write_mask = 0xf;
      fprintf(stderr, "RubyMetal[P37Device]: blend passthru disabled (legacy)\n");
   } else {
      pb.src_color = (int)ca.sourceRGBBlendFactor;
      pb.dst_color = (int)ca.destinationRGBBlendFactor;
      pb.color_op = (int)ca.rgbBlendOperation;
      pb.src_alpha = (int)ca.sourceAlphaBlendFactor;
      pb.dst_alpha = (int)ca.destinationAlphaBlendFactor;
      pb.alpha_op = (int)ca.alphaBlendOperation;
      pb.write_mask = (uint32_t)ca.writeMask;
   }
   const char *vs_name = vs.entry.UTF8String ?: "main";
   const char *fs_name = fs.entry.UTF8String ?: "main";
   ps.pipe_w_on = p37_pipe_new(vs.fn.spv, vs.fn.size, fs.fn.spv, fs.fn.size, vs_name,
                               fs_name, cfmts, ncolors, dfmt, &pb, 1,
                               vs.layout_style, vs.bufmask);
   ps.pipe_w_off = p37_pipe_new(vs.fn.spv, vs.fn.size, fs.fn.spv, fs.fn.size, vs_name,
                                fs_name, cfmts, ncolors, dfmt, &pb, 0,
                                vs.layout_style, vs.bufmask);
   if (!ps.pipe_w_on || !ps.pipe_w_off) {
      if (error)
         *error = [NSError errorWithDomain:@"P37Metal" code:3
                                  userInfo:@{NSLocalizedDescriptionKey : @"pipeline create failed"}];
      return nil;
   }
   return ps;
}

- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:
    (MTLRenderPipelineDescriptor *)d
    options:(MTLPipelineOption)options
    reflection:(MTLRenderPipelineReflection **)reflection
    error:(NSError **)error
{
   (void)options;
   if (reflection != NULL)
      *reflection = nil;
   return [self newRenderPipelineStateWithDescriptor:d error:error];
}

- (id<MTLSamplerState>)newSamplerStateWithDescriptor:(MTLSamplerDescriptor *)d
{
   P37SamplerState *s = [P37SamplerState new];
   s.device = self;
   s.samp = (d.sAddressMode == MTLSamplerAddressModeRepeat ||
             d.tAddressMode == MTLSamplerAddressModeRepeat)
               ? _repeat
               : _nearest;
   return s;
}

- (id<MTLDepthStencilState>)newDepthStencilStateWithDescriptor:
                                          (MTLDepthStencilDescriptor *)d
{
   P37DepthStencilState *s = [P37DepthStencilState new];
   s.device = self;
   s.depth_write = d.depthWriteEnabled ? 1 : 0;
   return s;
}

- (BOOL)supportsMemorylessRenderTargets { return NO; }
- (NSUInteger)minConstantBufferAlignmentBytes { return 16; }
- (NSString *)vendorName { return @"Ruby"; }
- (NSUInteger)maxFragmentTextures { return 31; }
- (NSUInteger)maxFragmentSamplers { return 16; }
- (NSUInteger)maxTextureWidth2D { return 16384; }
- (NSUInteger)maxTextureHeight2D { return 16384; }
- (NSUInteger)maxColorAttachments { return 8; }
- (NSUInteger)iosurfaceReadOnlyTextureAlignmentBytes { return 16; }
- (BOOL)supportsYCBCRFormats12 { return NO; }
- (BOOL)supportsNativeHardwareFP16 { return NO; }
- (BOOL)supportsSIMDGroup { return NO; }
- (id)newPipelineLibraryWithFilePath:(NSString *)path error:(NSError **)error
{
   fprintf(stderr,
       "RubyMetal[P37Device]: newPipelineLibraryWithFilePath=%s -> nil"
       " (force function lookup)\n",
       path.UTF8String ?: "(null)");
   if (error != NULL)
      *error = [NSError errorWithDomain:@"MTLPipelineLibraryErrorDomain" code:1
                               userInfo:@{NSLocalizedDescriptionKey :
                                              @"pipeline library disabled to force metallib functions"}];
   return nil;
}
- (id<MTLLibrary>)newLibraryWithURL:(NSURL *)url error:(NSError **)error
{
   NSString *path = url.path;
   fprintf(stderr, "RubyMetal[P37Device]: newLibraryWithURL=%s\n",
       path.UTF8String ?: "(null)");
   if ([path isEqualToString:@"/System/Library/Frameworks/QuartzCore.framework/default.metallib"] ||
       [path hasSuffix:@"/QuartzCore.framework/default.metallib"]) {
      const char *libpath = getenv("P37_QC_LIB");
      if (libpath != NULL && libpath[0] != '\0') {
         NSData *data = [NSData dataWithContentsOfFile:
             [NSString stringWithUTF8String:libpath]];
         if (data != nil) {
            dispatch_data_t dd = dispatch_data_create(data.bytes, data.length, NULL,
                DISPATCH_DATA_DESTRUCTOR_DEFAULT);
            NSError *lerr = nil;
            P37Library *real = (P37Library *)[self newLibraryWithData:dd error:&lerr];
            if (real != nil) {
               fprintf(stderr,
                   "RubyMetal[P37Device]: QC library=%s entries=%lu\n", libpath,
                   (unsigned long)real.map.count);
               return real;
            }
         }
         fprintf(stderr, "RubyMetal[P37Device]: QC library load failed path=%s\n",
             libpath);
      }
      P37Library *lib = [P37Library new];
      lib.device = self;
      lib.map = [NSMutableDictionary dictionary];
      lib.vmap = [NSMutableDictionary dictionary];
      lib.placeholder = YES;
      lib.sourcePath = path;
      fprintf(stderr, "RubyMetal[P37Device]: QuartzCore default.metallib placeholder library\n");
      return lib;
   }
   NSData *data = [NSData dataWithContentsOfURL:url];
   if (data == nil) {
      if (error)
         *error = [NSError errorWithDomain:@"P37Metal" code:7
                                  userInfo:@{NSLocalizedDescriptionKey : @"library URL unreadable"}];
      return nil;
   }
   dispatch_data_t dd = dispatch_data_create(data.bytes, data.length, NULL,
       DISPATCH_DATA_DESTRUCTOR_DEFAULT);
   return [self newLibraryWithData:dd error:error];
}
- (id<MTLSharedEvent>)newSharedEvent
{
   P37SharedEvent *e = [P37SharedEvent new];
   e.device = self;
   return e;
}
- (id<MTLSharedEvent>)newSharedEventWithHandle:(MTLSharedEventHandle *)handle
{
   (void)handle;
   return [self newSharedEvent];
}
- (id<MTLFence>)newFence
{
   P37Fence *f = [P37Fence new];
   f.device = self;
   return f;
}
@end

#if !defined(P37_INJECT) && !defined(P37_PLUGIN)
// ---------------------------------------------------------------- descriptors
@implementation MTLRenderPassColorAttachmentDescriptorArray {
@public
   NSArray *_items;
}
- (instancetype)init
{
   self = [super init];
   if (self) {
      NSMutableArray *a = [NSMutableArray array];
      for (int i = 0; i < 4; i++)
         [a addObject:[MTLRenderPassColorAttachmentDescriptor new]];
      _items = a;
   }
   return self;
}
- (MTLRenderPassColorAttachmentDescriptor *)objectAtIndexedSubscript:(NSUInteger)i
{
   return _items[i];
}
- (NSUInteger)count { return _items.count; }
@end

@implementation MTLRenderPassDescriptor
- (instancetype)init
{
   self = [super init];
   if (self) {
      _colorAttachments = [MTLRenderPassColorAttachmentDescriptorArray new];
      _depthAttachment = [MTLRenderPassDepthAttachmentDescriptor new];
   }
   return self;
}
@end

@implementation MTLRenderPipelineColorAttachmentDescriptorArray {
@public
   NSArray *_items;
}
- (instancetype)init
{
   self = [super init];
   if (self) {
      NSMutableArray *a = [NSMutableArray array];
      for (int i = 0; i < 4; i++)
         [a addObject:[MTLRenderPipelineColorAttachmentDescriptor new]];
      _items = a;
   }
   return self;
}
- (MTLRenderPipelineColorAttachmentDescriptor *)objectAtIndexedSubscript:(NSUInteger)i
{
   return _items[i];
}
- (NSUInteger)count { return _items.count; }
@end

@implementation MTLRenderPipelineDescriptor
- (instancetype)init
{
   self = [super init];
   if (self) {
      _colorAttachments = [MTLRenderPipelineColorAttachmentDescriptorArray new];
   }
   return self;
}
@end

@implementation MTLTextureDescriptor
+ (MTLTextureDescriptor *)texture2DDescriptorWithPixelFormat:(MTLPixelFormat)format
                                                       width:(NSUInteger)width
                                                      height:(NSUInteger)height
                                                    mipmapped:(BOOL)mipmapped
{
   MTLTextureDescriptor *d = [MTLTextureDescriptor new];
   d.textureType = MTLTextureType2D;
   d.pixelFormat = format;
   d.width = width;
   d.height = height;
   d.mipmapLevelCount = mipmapped ? 1 : 1;
   d.usage = MTLTextureUsageShaderRead;
   d.storageMode = MTLStorageModeShared;
   return d;
}
@end

// Empty implementations: properties auto-synthesise from the SDK headers.
@implementation MTLSamplerDescriptor
@end
@implementation MTLDepthStencilDescriptor
@end
@implementation MTLRenderPassAttachmentDescriptor
@end
@implementation MTLRenderPassColorAttachmentDescriptor
@end
@implementation MTLRenderPassDepthAttachmentDescriptor
@end
@implementation MTLRenderPipelineColorAttachmentDescriptor
@end

// U1: descriptor/capture classes that system frameworks (QuartzCore, UIKit)
// reference. Empty implementations auto-synthesise the SDK properties; array
// properties default to nil (messages to nil are safe). Data set on them is
// only consumed by our own pipeline code, which reads protocol getters, so
// whichever implementation wins the class-name race remains duck-compatible.
@implementation MTLCaptureDescriptor
@end
@implementation MTLCaptureManager
+ (instancetype)sharedCaptureManager
{
   static MTLCaptureManager *m;
   if (!m)
      m = [MTLCaptureManager new];
   return m;
}
@end
@implementation MTLFunctionConstantValues
@end
@implementation MTLFunctionDescriptor
@end
@implementation MTLHeapDescriptor
@end
@implementation MTLTileRenderPipelineDescriptor
@end
@implementation MTLVertexDescriptor
+ (instancetype)vertexDescriptor
{
   return [MTLVertexDescriptor new];
}
@end

// ---------------------------------------------------------------- entry
id<MTLDevice> MTLCreateSystemDefaultDevice(void)
{
   static P37Device *dev;
   if (!dev)
      dev = [P37Device new];
   return dev;
}

NSArray<id<MTLDevice>> *MTLCopyAllDevices(void)
{
   id<MTLDevice> d = MTLCreateSystemDefaultDevice();
   return d ? @[ d ] : @[];
}
#endif /* !P37_INJECT && !P37_PLUGIN */

#ifdef P37_PLUGIN
// ---------------------------------------------------------------- Metal bundle
// Minimal MetalPluginClassName target: Metal instantiates this class and sends
// -initWithAcceleratorPort:.  The actual device remains P37Device; every method
// it does not implement is logged here instead of silently returning nil.
@interface _MTLDevice : NSObject
@end

@interface RubyMetalDevice : _MTLDevice {
   P37Device *_inner;
}
- (instancetype)initWithAcceleratorPort:(unsigned)port;
@end

@implementation RubyMetalDevice
+ (void)load
{
   Protocol *spi = objc_getProtocol("MTLDeviceSPI");
   fprintf(stderr, "RubyMetal: +load class=%s MTLDeviceSPI=%s\n",
       class_getName(self), spi ? "present" : "missing");
   if (spi != NULL && !class_conformsToProtocol(self, spi)) {
      fprintf(stderr, "RubyMetal: class_addProtocol(MTLDeviceSPI) -> %d\n",
          class_addProtocol(self, spi));
   }
   p37_install_cv_logging();
}

- (instancetype)initWithAcceleratorPort:(unsigned)port
{
   fprintf(stderr, "RubyMetal: initWithAcceleratorPort port=0x%x\n",
       (unsigned)port);
   self = [super init];
   if (self == nil)
      return nil;
   _inner = [P37Device new];
   if (_inner == nil) {
      fprintf(stderr, "RubyMetal: P37Device init failed\n");
      return nil;
   }
   fprintf(stderr, "RubyMetal: P37Device ready\n");
   p37_install_cv_logging();
   return self;
}

- (NSUInteger)featureProfile { return 1; }
- (uint64_t)maxBufferLength { return 256ULL << 20; }
- (BOOL)supportsVertexAmplificationCount:(NSUInteger)count { return count <= 1; }

- (NSString *)name { return [_inner name]; }
- (BOOL)hasUnifiedMemory { return [_inner hasUnifiedMemory]; }
- (uint64_t)recommendedMaxWorkingSetSize { return [_inner recommendedMaxWorkingSetSize]; }
- (uint64_t)currentAllocatedSize { return [_inner currentAllocatedSize]; }
- (BOOL)supportsFamily:(MTLGPUFamily)family { return [_inner supportsFamily:family]; }
- (BOOL)supportsFeatureSet:(MTLFeatureSet)set { return [_inner supportsFeatureSet:set]; }
- (id<MTLCommandQueue>)newCommandQueue { return [_inner newCommandQueue]; }
- (id<MTLCommandQueue>)newCommandQueueWithMaxCommandBufferCount:(NSUInteger)n
{
   return [_inner newCommandQueueWithMaxCommandBufferCount:n];
}
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length
                            options:(MTLResourceOptions)options
{
   return [_inner newBufferWithLength:length options:options];
}
- (id<MTLBuffer>)newBufferWithBytes:(const void *)pointer
                            length:(NSUInteger)length
                           options:(MTLResourceOptions)options
{
   return [_inner newBufferWithBytes:pointer length:length options:options];
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)desc
{
   return [_inner newTextureWithDescriptor:desc];
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)desc
                                 iosurface:(IOSurfaceRef)iosurface
                                     plane:(NSUInteger)plane
{
   fprintf(stderr, "RubyMetal: newTextureWithDescriptor:iosurface:plane: -> P37\n");
   return [_inner newTextureWithDescriptor:desc
                                 iosurface:iosurface
                                     plane:plane];
}
- (id<MTLLibrary>)newLibraryWithData:(dispatch_data_t)data error:(NSError **)error
{
   fprintf(stderr, "RubyMetal: newLibraryWithData -> P37\n");
   return [_inner newLibraryWithData:data error:error];
}
- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:
    (MTLRenderPipelineDescriptor *)desc error:(NSError **)error
{
   fprintf(stderr, "RubyMetal: newRenderPipelineStateWithDescriptor:error: -> P37\n");
   return [_inner newRenderPipelineStateWithDescriptor:desc error:error];
}
- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:
    (MTLRenderPipelineDescriptor *)desc
{
   return [_inner newRenderPipelineStateWithDescriptor:desc error:NULL];
}
- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:
    (MTLRenderPipelineDescriptor *)desc
    options:(MTLPipelineOption)options
    reflection:(MTLRenderPipelineReflection **)reflection
    error:(NSError **)error
{
   fprintf(stderr, "RubyMetal: newRenderPipelineStateWithDescriptor:options:reflection:error: -> P37\n");
   if (reflection != NULL)
      *reflection = nil;
   return [_inner newRenderPipelineStateWithDescriptor:desc
                                               options:options
                                            reflection:reflection
                                                 error:error];
}
- (id<MTLSamplerState>)newSamplerStateWithDescriptor:(MTLSamplerDescriptor *)desc
{
   return [_inner newSamplerStateWithDescriptor:desc];
}
- (id<MTLDepthStencilState>)newDepthStencilStateWithDescriptor:(MTLDepthStencilDescriptor *)desc
{
   return [_inner newDepthStencilStateWithDescriptor:desc];
}
- (id<MTLSharedEvent>)newSharedEvent { return [_inner newSharedEvent]; }
- (id<MTLSharedEvent>)newSharedEventWithHandle:(MTLSharedEventHandle *)handle
{
   return [_inner newSharedEventWithHandle:handle];
}
- (id<MTLFence>)newFence { return [_inner newFence]; }

- (BOOL)respondsToSelector:(SEL)sel
{
   return [super respondsToSelector:sel] || [_inner respondsToSelector:sel];
}

- (id)forwardingTargetForSelector:(SEL)sel
{
   if ([_inner respondsToSelector:sel])
      return _inner;
   return [super forwardingTargetForSelector:sel];
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel
{
   NSMethodSignature *sig = [super methodSignatureForSelector:sel];
   if (sig == nil)
      sig = [_inner methodSignatureForSelector:sel];
   if (sig == nil)
      sig = p37_spi_signature_for_selector(sel);
   if (sig == nil)
      sig = [NSMethodSignature signatureWithObjCTypes:"v@:"];
   return sig;
}

- (void)forwardInvocation:(NSInvocation *)inv
{
   SEL sel = [inv selector];
   NSUInteger len = [[inv methodSignature] methodReturnLength];

   if ([_inner respondsToSelector:sel]) {
      [inv invokeWithTarget:_inner];
      return;
   }
   p37_log_missing(self, sel);
   if (len != 0) {
      void *zero = calloc(1, len);
      if (zero != NULL) {
         [inv setReturnValue:zero];
         free(zero);
      }
   }
}
@end

__attribute__((constructor)) static void
ruby_metal_ctor(void)
{
   fprintf(stderr, "RubyMetal: bundle constructor\n");
}
#endif /* P37_PLUGIN */

#ifdef P37_INJECT
// ---------------------------------------------------------------- injection
// The system Metal stays in place (its MTL*Descriptor classes are kept, so
// there is no class-name race). QuartzCore inside dyld_shared_cache calls
// Metal through cache-internal binds that __interpose cannot see, so the two
// device factory entry points are redirected with an in-process ARM64 jump:
// the callers' already-resolved address points at the system Metal code,
// whose private (COW) copy in this process is patched here.
#import <mach/mach.h>
#include <libkern/OSCacheControl.h>
#include <dlfcn.h>
#include <unistd.h>

static id<MTLDevice> p37_inject_create(void);
static NSArray<id<MTLDevice>> *p37_inject_copy_all(void);

static void
p37_patch_entry(void *target, void *replacement)
{
	long page = sysconf(_SC_PAGESIZE);
	vm_address_t start = (vm_address_t)target & ~(vm_address_t)(page - 1);
	vm_size_t len = (vm_size_t)(page * 2);
	kern_return_t kr = vm_protect(mach_task_self(), start, len, FALSE,
	    VM_PROT_READ | VM_PROT_WRITE | VM_PROT_EXECUTE | VM_PROT_COPY);
	fprintf(stderr, "P37 inject: patch %p -> %p vm_protect=0x%x\n",
	    target, replacement, kr);
	if (kr != KERN_SUCCESS)
		return;
	uint32_t *p = (uint32_t *)target;
	p[0] = 0x58000050u; /* ldr x16, #8 */
	p[1] = 0xD61F0200u; /* br x16 */
	uint64_t imm = (uint64_t)(uintptr_t)replacement;
	memcpy(&p[2], &imm, sizeof(imm));
	sys_icache_invalidate(target, 16);
	/* Restore RX on the patched pages. */
	(void)vm_protect(mach_task_self(), start, len, FALSE,
	    VM_PROT_READ | VM_PROT_EXECUTE);
}

static id<MTLDevice>
p37_inject_create(void)
{
	static P37Device *dev;
	if (!dev) {
		fprintf(stderr, "P37 inject: MTLCreateSystemDefaultDevice -> P37Device\n");
		dev = [P37Device new];
		if (!dev) {
			fprintf(stderr, "P37 inject: P37Device init failed\n");
			return nil;
		}
	}
	return dev;
}

static NSArray<id<MTLDevice>> *
p37_inject_copy_all(void)
{
	id<MTLDevice> d = p37_inject_create();
	return d ? @[ d ] : @[];
}

// Observation hooks (Dobby inline hook with trampolines): record the
// MobileGestalt keys and IOKit service names QuartzCore consults while
// deciding whether Metal is usable. First 200 keys are logged verbatim.
#include "dobby.h"

static bool (*p37_orig_mg_bool)(CFStringRef);
static void *(*p37_orig_ios_matching)(const char *);
static int p37_mg_count;

static bool
p37_mg_bool(CFStringRef key)
{
	char buf[160] = "";
	if (key != NULL)
		(void)CFStringGetCString(key, buf, sizeof(buf),
		    kCFStringEncodingUTF8);
	p37_mg_count++;
	if (p37_mg_count <= 200 || strcasestr(buf, "metal") ||
	    strcasestr(buf, "gpu") || strcasestr(buf, "capab") ||
	    strcasestr(buf, "accel"))
		fprintf(stderr, "P37 inject: MG[%d](\"%s\")\n", p37_mg_count, buf);
	return p37_orig_mg_bool ? p37_orig_mg_bool(key) : false;
}

static void *
p37_ios_matching(const char *name)
{
	if (name != NULL)
		fprintf(stderr, "P37 inject: IOServiceMatching(\"%s\")\n", name);
	return p37_orig_ios_matching ? p37_orig_ios_matching(name) : NULL;
}

// Deeper probes: MGCopyAnswer covers typed hardware keys; the two
// IOServiceGetMatching* entries see the actual GPU/display node lookups;
// IOMobileFramebufferOpen reports whether the re-signed backboardd can open
// the panel (rc 0xe00002c1 etc.).
static CFTypeRef (*p37_orig_mg_copy)(CFStringRef);
static mach_port_t (*p37_orig_ios_get_1)(mach_port_t, CFDictionaryRef);
static int (*p37_orig_ios_get_n)(mach_port_t, CFDictionaryRef, void *);
static int (*p37_orig_iomfb_open)(mach_port_t, mach_port_t, uint32_t, void *);
static int p37_mgcopy_count;
static int p37_iomfb_count;

static void
p37_log_dict(const char *tag, CFDictionaryRef d)
{
	CFStringRef s = d ? CFCopyDescription(d) : NULL;
	char buf[400] = "";
	if (s != NULL) {
		(void)CFStringGetCString(s, buf, sizeof(buf),
		    kCFStringEncodingUTF8);
		CFRelease(s);
	}
	fprintf(stderr, "P37 inject: %s%s\n", tag, buf);
}

static CFTypeRef
p37_mg_copy(CFStringRef key)
{
	char buf[160] = "";
	if (key != NULL)
		(void)CFStringGetCString(key, buf, sizeof(buf),
		    kCFStringEncodingUTF8);
	p37_mgcopy_count++;
	if (p37_mgcopy_count <= 200 || strcasestr(buf, "metal") ||
	    strcasestr(buf, "gpu") || strcasestr(buf, "capab") ||
	    strcasestr(buf, "accel") || strcasestr(buf, "agx") ||
	    strcasestr(buf, "display") || strcasestr(buf, "framebuf"))
		fprintf(stderr, "P37 inject: MGCopyAnswer[%d](\"%s\")\n",
		    p37_mgcopy_count, buf);
	return p37_orig_mg_copy ? p37_orig_mg_copy(key) : NULL;
}

static mach_port_t
p37_ios_get_1(mach_port_t port, CFDictionaryRef matching)
{
	p37_log_dict("GetMatchingService ", matching);
	return p37_orig_ios_get_1 ? p37_orig_ios_get_1(port, matching) : 0;
}

static int
p37_ios_get_n(mach_port_t port, CFDictionaryRef matching, void *iter)
{
	p37_log_dict("GetMatchingServices ", matching);
	return p37_orig_ios_get_n ? p37_orig_ios_get_n(port, matching, iter) : -1;
}

static int
p37_iomfb_open(mach_port_t service, mach_port_t task, uint32_t type,
    void *conn)
{
	int rc = p37_orig_iomfb_open ?
	    p37_orig_iomfb_open(service, task, type, conn) : -1;
	p37_iomfb_count++;
	if (p37_iomfb_count <= 20 || rc != 0)
		fprintf(stderr,
		    "P37 inject: IOMobileFramebufferOpen[%d] svc=0x%x type=%u rc=0x%x\n",
		    p37_iomfb_count, service, type, rc);
	return rc;
}

// Dobby allocates trampolines in anonymous RW pages; iOS leaves them
// non-executable (SIGBUS on first relay). This kernel/AMFI allows raising
// max-protection-X regions to RWX (verified with wxprobe), so do that for
// the pools right after the hooks are installed.
static int
p37_anon_rwx(void)
{
	vm_address_t addr = 0;
	int fixed = 0, failed = 0;
	for (;;) {
		vm_size_t size = 0;
		vm_region_basic_info_data_64_t info;
		mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
		mach_port_t obj = MACH_PORT_NULL;
		kern_return_t kr = vm_region_64(mach_task_self(), &addr, &size,
		    VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &count,
		    &obj);
		if (obj != MACH_PORT_NULL)
			mach_port_deallocate(mach_task_self(), obj);
		if (kr != KERN_SUCCESS)
			break;
		if (info.protection == (VM_PROT_READ | VM_PROT_WRITE) &&
		    (info.max_protection & VM_PROT_EXECUTE)) {
			kern_return_t r = vm_protect(mach_task_self(), addr,
			    size, FALSE,
			    VM_PROT_READ | VM_PROT_WRITE | VM_PROT_EXECUTE |
			    VM_PROT_COPY);
			if (r == KERN_SUCCESS) {
				fixed++;
			} else {
				failed++;
				fprintf(stderr,
				    "P37 inject: rwx fail %p+0x%lx kr=0x%x prot=%d max=%d\n",
				    (void *)addr, (unsigned long)size, r,
				    info.protection, info.max_protection);
			}
		}
		addr += size;
	}
	fprintf(stderr, "P37 inject: anon rwx fixed=%d failed=%d\n", fixed,
	    failed);
	return fixed;
}

__attribute__((constructor)) static void
p37_inject_init(void)
{
	void *mg = dlopen("/usr/lib/libMobileGestalt.dylib", RTLD_NOW);
	void *mgf = mg ? dlsym(mg, "MGGetBoolAnswer") : NULL;
	void *mgc = mg ? dlsym(mg, "MGCopyAnswer") : NULL;
	void *ism = dlsym(RTLD_DEFAULT, "IOServiceMatching");
	void *iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit",
	    RTLD_NOW);
	void *fg1 = iokit ? dlsym(iokit, "IOServiceGetMatchingService") : NULL;
	void *fg2 = iokit ? dlsym(iokit, "IOServiceGetMatchingServices") : NULL;
	void *iomfb = dlopen(
	    "/System/Library/PrivateFrameworks/IOMobileFramebuffer.framework/IOMobileFramebuffer",
	    RTLD_NOW);
	void *fopen = iomfb ? dlsym(iomfb, "IOMobileFramebufferOpen") : NULL;
	int r1 = -1, r2 = -1, r3 = -1, r4 = -1, r5 = -1, r6 = -1;
	if (mgf != NULL)
		r1 = DobbyHook(mgf, (void *)p37_mg_bool,
		    (void **)&p37_orig_mg_bool);
	if (ism != NULL)
		r2 = DobbyHook(ism, (void *)p37_ios_matching,
		    (void **)&p37_orig_ios_matching);
	if (mgc != NULL)
		r3 = DobbyHook(mgc, (void *)p37_mg_copy,
		    (void **)&p37_orig_mg_copy);
	if (fg1 != NULL)
		r4 = DobbyHook(fg1, (void *)p37_ios_get_1,
		    (void **)&p37_orig_ios_get_1);
	if (fg2 != NULL)
		r5 = DobbyHook(fg2, (void *)p37_ios_get_n,
		    (void **)&p37_orig_ios_get_n);
	if (fopen != NULL)
		r6 = DobbyHook(fopen, (void *)p37_iomfb_open,
		    (void **)&p37_orig_iomfb_open);
	int fixed = p37_anon_rwx();
	fprintf(stderr,
	    "P37 inject: hooks mgbool=%d%s iosmatch=%d%s mgcopy=%d%s getsvc=%d%s getsvcs=%d%s iomfb=%d%s fixed=%d\n",
	    r1, mgf ? "" : "(absent)", r2, ism ? "" : "(absent)", r3,
	    mgc ? "" : "(absent)", r4, fg1 ? "" : "(absent)", r5,
	    fg2 ? "" : "(absent)", r6, fopen ? "" : "(absent)", fixed);
	void *m = dlopen("/System/Library/Frameworks/Metal.framework/Metal",
	    RTLD_NOW);
	void *f1 = m ? dlsym(m, "MTLCreateSystemDefaultDevice") : NULL;
	void *f2 = m ? dlsym(m, "MTLCopyAllDevices") : NULL;
	fprintf(stderr, "P37 inject: metal=%p create=%p copy=%p\n", m, f1, f2);
	if (f1)
		p37_patch_entry(f1, (void *)p37_inject_create);
	if (f2)
		p37_patch_entry(f2, (void *)p37_inject_copy_all);
}
#endif /* P37_INJECT */