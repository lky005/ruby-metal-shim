/* P3.7-M2a Vulkan backend behind the Metal shim. */
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <vulkan/vulkan.h>

#include "p37_vk.h"

struct p37_buf {
   VkBuffer buf;
   VkDeviceMemory mem;
   void *map;
   uint64_t size;
   int indexed;
};

struct p37_tex {
   VkImage img;
   VkImageView view;
   VkDeviceMemory mem;
   VkFormat fmt;
   VkImageLayout layout;
   uint32_t w, h;
   int f; /* P37_FMT_* */
   int is_depth;
   int feedback; /* sampled while bound as the same render target */
   int memoryless; /* requested MTLStorageModeMemoryless; downgraded */
   /* M2b-3d2 zero-copy present target (IOSurface BO owned by the kernel). */
   VkBuffer present_buf;
   VkDeviceMemory present_mem;
   uint64_t present_size;
   uint32_t present_bpr;
   uint8_t *present_map;
   uint32_t present_synced_frame;
};

struct p37_pipe {
   VkPipeline pipe;
   int layout_style; /* 0 = legacy combined, 1 = CA split */
   uint32_t bufmask; /* CA: bit i => buffer slot i is STORAGE_BUFFER */
   VkDescriptorSetLayout dsl;
   VkPipelineLayout playout;
};

struct p37_samp {
   VkSampler samp;
};

typedef struct p37_rp {
   VkRenderPass rp;
   int ncolor;
   int cf[4];
   int df;
   int cload[4];
   int cstore[4];
   int dload;
   int fb;
   struct p37_rp *next;
} p37_rp;

typedef struct p37_fbc {
   VkFramebuffer fb;
   p37_rp *rp;
   int ncolor;
   p37_tex *colors[4];
   p37_tex *depth;
   struct p37_fbc *next;
} p37_fbc;

typedef struct p37_enc {
   VkCommandBuffer cb;
   p37_tex *colors[4];
   int ncolors;
   p37_tex *depth;
   p37_pipe *pipe;
   p37_buf *vbuf;
   uint32_t vbuf_off;
   uint32_t ubo_cursor;
   uint32_t ubo_off;
   int ubo_valid;
   p37_tex *texs[8];
   p37_samp *samps[8];
   p37_buf *fbufs[8];
   uint32_t fbuf_off[8];
   uint32_t fbuf_size[8];
   int layout_style;
   uint32_t bufmask;
   VkDescriptorSet set;
   VkDescriptorSetLayout dsl;
   VkPipelineLayout playout;
} p37_enc;

static struct {
   void *lib;
   PFN_vkVoidFunction (*gipa)(VkInstance, const char *);
   VkInstance inst;
   VkPhysicalDevice phys;
   VkDevice dev;
   VkQueue queue;
   VkCommandPool pool;
   p37_rp *rps;
   p37_fbc *fbs;
   VkDescriptorSetLayout dsl; /* legacy: binding 0 UBO + 1..8 combined */
   VkPipelineLayout playout;
   VkDescriptorSetLayout ca_dsl[256];
   VkPipelineLayout ca_playout[256];
   VkDescriptorPool dpool;
   VkBuffer ubo_arena;
   VkDeviceMemory ubo_mem;
   uint8_t *ubo_map;
   uint32_t ubo_size;
   VkCommandBuffer cb;
   int cb_in_use;
   uint32_t frame;
   int fb; /* VK_EXT_attachment_feedback_loop_layout enabled */
   p37_tex *def_tex;
   p37_samp *def_samp;
   p37_buf *zero_ubo;
   p37_buf *zero_ssbo;
   /* M2b-3d2 IOSurface import exports (dlsym'd from the ICD). */
   VkResult (*buf_from_surface)(VkDevice, uint32_t, uint64_t, VkBuffer *,
                                VkDeviceMemory *);
   VkResult (*iosurf_map)(VkDeviceMemory, void **);
   void (*iosurf_sync)(VkDeviceMemory);
   int zerocopy;
} g;

#define P(name, type) ((type)g.gipa(g.inst, name))

static VkFormat
vkfmt(int f)
{
   switch (f) {
   case P37_FMT_RGBA8:
      return VK_FORMAT_R8G8B8A8_UNORM;
   case P37_FMT_BGRA8:
      return VK_FORMAT_B8G8R8A8_UNORM;
   case P37_FMT_D32:
      return VK_FORMAT_D32_SFLOAT;
   case P37_FMT_R8:
      return VK_FORMAT_R8_UNORM;
   }
   return VK_FORMAT_UNDEFINED;
}

/* Bytes per pixel for the CPU upload/readback paths. */
static uint32_t
p37_fmt_bpp(int f)
{
   switch (f) {
   case P37_FMT_R8:
      return 1;
   case P37_FMT_RGBA8:
   case P37_FMT_BGRA8:
      return 4;
   }
   return 0;
}

/* M5c: explicit MTLBlendFactor -> VkBlendFactor mapping. Unmapped values warn
 * and fall back to ONE_MINUS_SRC_ALPHA (never to the silent ZERO default). */
static VkBlendFactor
vk_blend_factor(int f, const char *tag)
{
   switch (f) {
   case 0: return VK_BLEND_FACTOR_ZERO;                        /* Zero */
   case 1: return VK_BLEND_FACTOR_ONE;                         /* One */
   case 2: return VK_BLEND_FACTOR_SRC_COLOR;                   /* SourceColor */
   case 3: return VK_BLEND_FACTOR_ONE_MINUS_SRC_COLOR;         /* OneMinusSourceColor */
   case 4: return VK_BLEND_FACTOR_SRC_ALPHA;                   /* SourceAlpha */
   case 5: return VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA;         /* OneMinusSourceAlpha */
   case 6: return VK_BLEND_FACTOR_DST_COLOR;                   /* DestinationColor */
   case 7: return VK_BLEND_FACTOR_ONE_MINUS_DST_COLOR;         /* OneMinusDestinationColor */
   case 8: return VK_BLEND_FACTOR_DST_ALPHA;                   /* DestinationAlpha */
   case 9: return VK_BLEND_FACTOR_ONE_MINUS_DST_ALPHA;         /* OneMinusDestinationAlpha */
   case 10: return VK_BLEND_FACTOR_SRC_ALPHA_SATURATE;         /* SourceAlphaSaturated */
   case 11: return VK_BLEND_FACTOR_CONSTANT_COLOR;             /* BlendColor */
   case 12: return VK_BLEND_FACTOR_ONE_MINUS_CONSTANT_COLOR;   /* OneMinusBlendColor */
   case 13: return VK_BLEND_FACTOR_CONSTANT_ALPHA;             /* BlendAlpha */
   case 14: return VK_BLEND_FACTOR_ONE_MINUS_CONSTANT_ALPHA;   /* OneMinusBlendAlpha */
   case 15: return VK_BLEND_FACTOR_SRC1_COLOR;                 /* Source1Color */
   case 16: return VK_BLEND_FACTOR_ONE_MINUS_SRC1_COLOR;       /* OneMinusSource1Color */
   case 17: return VK_BLEND_FACTOR_SRC1_ALPHA;                 /* Source1Alpha */
   case 18: return VK_BLEND_FACTOR_ONE_MINUS_SRC1_ALPHA;       /* OneMinusSource1Alpha */
   default:
      printf("P37: blend factor unmapped=%d (%s) -> ONE_MINUS_SRC_ALPHA\n", f,
             tag ? tag : "-");
      return VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA;
   }
}

static VkBlendOp
vk_blend_op(int op, const char *tag)
{
   switch (op) {
   case 0: return VK_BLEND_OP_ADD;               /* Add */
   case 1: return VK_BLEND_OP_SUBTRACT;          /* Subtract */
   case 2: return VK_BLEND_OP_REVERSE_SUBTRACT;  /* ReverseSubtract */
   case 3: return VK_BLEND_OP_MIN;               /* Min */
   case 4: return VK_BLEND_OP_MAX;               /* Max */
   default:
      printf("P37: blend op unmapped=%d (%s) -> ADD\n", op, tag ? tag : "-");
      return VK_BLEND_OP_ADD;
   }
}

static uint32_t
find_mem(uint32_t bits, VkMemoryPropertyFlags want)
{
   VkPhysicalDeviceMemoryProperties mp;
   P("vkGetPhysicalDeviceMemoryProperties",
     PFN_vkGetPhysicalDeviceMemoryProperties)(g.phys, &mp);
   for (uint32_t i = 0; i < mp.memoryTypeCount; i++) {
      if ((bits & (1u << i)) && (mp.memoryTypes[i].propertyFlags & want) == want)
         return i;
   }
   return UINT32_MAX;
}

static int
make_image(uint32_t w, uint32_t h, VkFormat fmt, VkImageUsageFlags usage,
           VkImage *img, VkDeviceMemory *mem)
{
   VkImageCreateInfo ci = {
      .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
      .imageType = VK_IMAGE_TYPE_2D,
      .format = fmt,
      .extent = {w, h, 1},
      .mipLevels = 1,
      .arrayLayers = 1,
      .samples = VK_SAMPLE_COUNT_1_BIT,
      .tiling = VK_IMAGE_TILING_OPTIMAL,
      .usage = usage,
      .sharingMode = VK_SHARING_MODE_EXCLUSIVE,
      .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED,
   };
   if (P("vkCreateImage", PFN_vkCreateImage)(g.dev, &ci, NULL, img))
      return -1;
   VkMemoryRequirements req;
   P("vkGetImageMemoryRequirements", PFN_vkGetImageMemoryRequirements)(g.dev, *img, &req);
   VkMemoryAllocateInfo ai = {.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
                              .allocationSize = req.size,
                              .memoryTypeIndex = find_mem(req.memoryTypeBits, 0)};
   if (P("vkAllocateMemory", PFN_vkAllocateMemory)(g.dev, &ai, NULL, mem))
      return -1;
   return P("vkBindImageMemory", PFN_vkBindImageMemory)(g.dev, *img, *mem, 0) ? -1 : 0;
}

static int
make_view(p37_tex *t)
{
   VkImageViewCreateInfo vi = {
      .sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
      .image = t->img,
      .viewType = VK_IMAGE_VIEW_TYPE_2D,
      .format = t->fmt,
      .subresourceRange = {t->is_depth ? VK_IMAGE_ASPECT_DEPTH_BIT
                                       : VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1}};
   return P("vkCreateImageView", PFN_vkCreateImageView)(g.dev, &vi, NULL, &t->view)
             ? -1
             : 0;
}

static int
has_dev_ext(const char *name)
{
   uint32_t n = 0;
   P("vkEnumerateDeviceExtensionProperties", PFN_vkEnumerateDeviceExtensionProperties)(
      g.phys, NULL, &n, NULL);
   VkExtensionProperties *e = calloc(n ? n : 1, sizeof(*e));
   P("vkEnumerateDeviceExtensionProperties", PFN_vkEnumerateDeviceExtensionProperties)(
      g.phys, NULL, &n, e);
   int found = 0;
   for (uint32_t i = 0; i < n; i++) {
      if (!strcmp(e[i].extensionName, name))
         found = 1;
   }
   free(e);
   return found;
}

/* CA descriptor layout: 1..8 sampled images, 9..16 samplers, 17..24 buffers.
 * bufmask bit i selects STORAGE_BUFFER for slot i (default UNIFORM_BUFFER). */
static VkDescriptorSetLayout
ca_dsl_get(uint32_t mask)
{
   if (g.ca_dsl[mask])
      return g.ca_dsl[mask];
   VkDescriptorSetLayoutBinding b[25];
   memset(b, 0, sizeof(b));
   b[0] = (VkDescriptorSetLayoutBinding){.binding = 0,
      .descriptorType = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER,
      .descriptorCount = 1,
      .stageFlags = VK_SHADER_STAGE_VERTEX_BIT};
   for (int i = 0; i < 8; i++) {
      b[1 + i] = (VkDescriptorSetLayoutBinding){
         .binding = (uint32_t)(1 + i),
         .descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,
         .descriptorCount = 1,
         .stageFlags = VK_SHADER_STAGE_FRAGMENT_BIT};
      b[9 + i] = (VkDescriptorSetLayoutBinding){
         .binding = (uint32_t)(9 + i),
         .descriptorType = VK_DESCRIPTOR_TYPE_SAMPLER,
         .descriptorCount = 1,
         .stageFlags = VK_SHADER_STAGE_FRAGMENT_BIT};
      b[17 + i] = (VkDescriptorSetLayoutBinding){
         .binding = (uint32_t)(17 + i),
         .descriptorType = (mask & (1u << i)) ? VK_DESCRIPTOR_TYPE_STORAGE_BUFFER
                                              : VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER,
         .descriptorCount = 1,
         .stageFlags = VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT};
   }
   VkDescriptorSetLayoutCreateInfo ci = {
      .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
      .bindingCount = 25,
      .pBindings = b};
   if (P("vkCreateDescriptorSetLayout", PFN_vkCreateDescriptorSetLayout)(
          g.dev, &ci, NULL, &g.ca_dsl[mask]))
      return VK_NULL_HANDLE;
   return g.ca_dsl[mask];
}

static VkPipelineLayout
ca_playout_get(uint32_t mask)
{
   if (g.ca_playout[mask])
      return g.ca_playout[mask];
   VkDescriptorSetLayout dsl = ca_dsl_get(mask);
   if (!dsl)
      return VK_NULL_HANDLE;
   VkPipelineLayoutCreateInfo ci = {.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
                                    .setLayoutCount = 1,
                                    .pSetLayouts = &dsl};
   if (P("vkCreatePipelineLayout", PFN_vkCreatePipelineLayout)(g.dev, &ci, NULL,
                                                               &g.ca_playout[mask]))
      return VK_NULL_HANDLE;
   return g.ca_playout[mask];
}

int
p37_init(const char *icd_path, char *err, size_t errlen)
{
   g.lib = dlopen(icd_path, RTLD_NOW | RTLD_LOCAL);
   if (!g.lib) {
      snprintf(err, errlen, "dlopen %s: %s", icd_path, dlerror());
      return -1;
   }
   g.gipa = (PFN_vkVoidFunction(*)(VkInstance, const char *))
      dlsym(g.lib, "vk_icdGetInstanceProcAddr");
   if (!g.gipa) {
      snprintf(err, errlen, "no vk_icdGetInstanceProcAddr");
      return -1;
   }

   VkApplicationInfo app = {.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
                            .apiVersion = VK_API_VERSION_1_1};
   VkInstanceCreateInfo ici = {.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
                               .pApplicationInfo = &app};
   PFN_vkCreateInstance create_instance =
      (PFN_vkCreateInstance)g.gipa(NULL, "vkCreateInstance");
   if (!create_instance || create_instance(&ici, NULL, &g.inst)) {
      snprintf(err, errlen, "vkCreateInstance failed");
      return -1;
   }
   uint32_t n = 1;
   P("vkEnumeratePhysicalDevices", PFN_vkEnumeratePhysicalDevices)(g.inst, &n, &g.phys);
   if (!g.phys) {
      snprintf(err, errlen, "no physical device");
      return -1;
   }
   /* Framebuffer-fetch support: query and enable
    * VK_EXT_attachment_feedback_loop_layout when available. */
   const char *fbext = "VK_EXT_attachment_feedback_loop_layout";
   VkPhysicalDeviceAttachmentFeedbackLoopLayoutFeaturesEXT fbf = {0};
   VkPhysicalDeviceFeatures2 f2 = {0};
   g.fb = 0;
   if (has_dev_ext(fbext)) {
      fbf.sType =
         VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ATTACHMENT_FEEDBACK_LOOP_LAYOUT_FEATURES_EXT;
      f2.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2;
      f2.pNext = &fbf;
      PFN_vkGetPhysicalDeviceFeatures2 g2 =
         (PFN_vkGetPhysicalDeviceFeatures2)g.gipa(g.inst,
                                                  "vkGetPhysicalDeviceFeatures2");
      if (g2)
         g2(g.phys, &f2);
      g.fb = fbf.attachmentFeedbackLoopLayout ? 1 : 0;
   }
   printf("P37: attachment feedback loop %s\n", g.fb ? "enabled" : "unavailable");

   float prio = 1.0f;
   VkDeviceQueueCreateInfo qci = {.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
                                  .queueFamilyIndex = 0,
                                  .queueCount = 1,
                                  .pQueuePriorities = &prio};
   fbf.attachmentFeedbackLoopLayout = VK_TRUE;
   VkDeviceCreateInfo dci = {.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
                             .queueCreateInfoCount = 1,
                             .pQueueCreateInfos = &qci};
   if (g.fb) {
      dci.pNext = &f2;
      dci.enabledExtensionCount = 1;
      dci.ppEnabledExtensionNames = &fbext;
   }
   if (P("vkCreateDevice", PFN_vkCreateDevice)(g.phys, &dci, NULL, &g.dev)) {
      /* Retry without the feedback feature if the driver rejects it. */
      if (g.fb) {
         g.fb = 0;
         dci.pNext = NULL;
         dci.enabledExtensionCount = 0;
         dci.ppEnabledExtensionNames = NULL;
      }
      if (P("vkCreateDevice", PFN_vkCreateDevice)(g.phys, &dci, NULL, &g.dev)) {
         snprintf(err, errlen, "vkCreateDevice failed");
         return -1;
      }
   }
   P("vkGetDeviceQueue", PFN_vkGetDeviceQueue)(g.dev, 0, 0, &g.queue);
   VkCommandPoolCreateInfo cpci = {.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
                                   .queueFamilyIndex = 0,
                                   .flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT};
   P("vkCreateCommandPool", PFN_vkCreateCommandPool)(g.dev, &cpci, NULL, &g.pool);
   VkCommandBufferAllocateInfo cbai = {
      .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
      .commandPool = g.pool,
      .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY,
      .commandBufferCount = 1};
   P("vkAllocateCommandBuffers", PFN_vkAllocateCommandBuffers)(g.dev, &cbai, &g.cb);

   VkDescriptorSetLayoutBinding dslb[9];
   memset(dslb, 0, sizeof(dslb));
   dslb[0] = (VkDescriptorSetLayoutBinding){.binding = 0,
      .descriptorType = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER,
      .descriptorCount = 1,
      .stageFlags = VK_SHADER_STAGE_VERTEX_BIT};
   for (int i = 1; i < 9; i++) {
      dslb[i] = (VkDescriptorSetLayoutBinding){
         .binding = (uint32_t)i,
         .descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
         .descriptorCount = 1,
         .stageFlags = VK_SHADER_STAGE_FRAGMENT_BIT};
   }
   VkDescriptorSetLayoutCreateInfo dslci = {
      .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
      .bindingCount = 9,
      .pBindings = dslb};
   P("vkCreateDescriptorSetLayout", PFN_vkCreateDescriptorSetLayout)(g.dev, &dslci, NULL,
                                                                    &g.dsl);
   VkDescriptorPoolSize dps[5] = {
      {VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, 1024},
      {VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1024},
      {VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, 1024},
      {VK_DESCRIPTOR_TYPE_SAMPLER, 1024},
      {VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, 2048}};
   VkDescriptorPoolCreateInfo dpci = {.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
                                      .maxSets = 512,
                                      .poolSizeCount = 5,
                                      .pPoolSizes = dps};
   P("vkCreateDescriptorPool", PFN_vkCreateDescriptorPool)(g.dev, &dpci, NULL, &g.dpool);
   VkPipelineLayoutCreateInfo plci = {.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
                                      .setLayoutCount = 1,
                                      .pSetLayouts = &g.dsl};
   P("vkCreatePipelineLayout", PFN_vkCreatePipelineLayout)(g.dev, &plci, NULL, &g.playout);

   /* Per-frame UBO arena: 4 KiB, host visible; 256 B slots. */
   g.ubo_size = 4096;
   VkBufferCreateInfo bci = {.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
                             .size = g.ubo_size,
                             .usage = VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT,
                             .sharingMode = VK_SHARING_MODE_EXCLUSIVE};
   P("vkCreateBuffer", PFN_vkCreateBuffer)(g.dev, &bci, NULL, &g.ubo_arena);
   VkMemoryRequirements brq;
   P("vkGetBufferMemoryRequirements", PFN_vkGetBufferMemoryRequirements)(g.dev,
                                                                       g.ubo_arena, &brq);
   VkMemoryAllocateInfo bai = {
      .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
      .allocationSize = brq.size,
      .memoryTypeIndex = find_mem(brq.memoryTypeBits, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT |
                                                        VK_MEMORY_PROPERTY_HOST_COHERENT_BIT)};
   P("vkAllocateMemory", PFN_vkAllocateMemory)(g.dev, &bai, NULL, &g.ubo_mem);
   P("vkBindBufferMemory", PFN_vkBindBufferMemory)(g.dev, g.ubo_arena, g.ubo_mem, 0);
   P("vkMapMemory", PFN_vkMapMemory)(g.dev, g.ubo_mem, 0, g.ubo_size, 0,
                                     (void **)&g.ubo_map);

   /* Default resources for the CA descriptor contract: a 1x1 black texture,
    * a clamp sampler and zero-filled UBO/SSBO used for unbound slots. */
   g.def_samp = p37_samp_new_nearest(0);
   g.def_tex = p37_tex_new_sampled(1, 1);
   if (g.def_tex) {
      uint8_t zero[4] = {0, 0, 0, 0};
      p37_tex_upload(g.def_tex, zero, 4);
   }
   g.zero_ubo = p37_buf_new(256);
   if (g.zero_ubo)
      memset(g.zero_ubo->map, 0, 256);
   g.zero_ssbo = p37_buf_new(4096);
   if (g.zero_ssbo)
      memset(g.zero_ssbo->map, 0, 4096);

   /* M2b-3d2 optional zero-copy entry points exported by the ICD. */
   g.buf_from_surface = (void *)dlsym(g.lib, "panvk_buffer_from_iosurface");
   g.iosurf_map = (void *)dlsym(g.lib, "panvk_iosurface_cpu_map");
   g.iosurf_sync = (void *)dlsym(g.lib, "panvk_iosurface_sync_for_cpu");
   g.zerocopy = !getenv("P37_NO_ZEROCOPY") && g.buf_from_surface && g.iosurf_map &&
                g.iosurf_sync;
   printf("P37: zero-copy %s\n", g.zerocopy ? "enabled" : "disabled");
   return 0;
}

void
p37_shutdown(void)
{
   if (g.dev) {
      P("vkDeviceWaitIdle", PFN_vkDeviceWaitIdle)(g.dev);
      P("vkDestroyDevice", PFN_vkDestroyDevice)(g.dev, NULL);
      g.dev = NULL;
   }
   if (g.inst) {
      P("vkDestroyInstance", PFN_vkDestroyInstance)(g.inst, NULL);
      g.inst = NULL;
   }
}

p37_buf *
p37_buf_new(uint64_t size)
{
   p37_buf *b = calloc(1, sizeof(*b));
   b->size = size;
   VkBufferCreateInfo ci = {.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
                            .size = size,
                            .usage = VK_BUFFER_USAGE_VERTEX_BUFFER_BIT |
                                     VK_BUFFER_USAGE_INDEX_BUFFER_BIT |
                                     VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT |
                                     VK_BUFFER_USAGE_STORAGE_BUFFER_BIT |
                                     VK_BUFFER_USAGE_TRANSFER_SRC_BIT |
                                     VK_BUFFER_USAGE_TRANSFER_DST_BIT,
                            .sharingMode = VK_SHARING_MODE_EXCLUSIVE};
   P("vkCreateBuffer", PFN_vkCreateBuffer)(g.dev, &ci, NULL, &b->buf);
   VkMemoryRequirements rq;
   P("vkGetBufferMemoryRequirements", PFN_vkGetBufferMemoryRequirements)(g.dev, b->buf, &rq);
   VkMemoryAllocateInfo ai = {
      .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
      .allocationSize = rq.size,
      .memoryTypeIndex = find_mem(rq.memoryTypeBits, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT |
                                                        VK_MEMORY_PROPERTY_HOST_COHERENT_BIT)};
   P("vkAllocateMemory", PFN_vkAllocateMemory)(g.dev, &ai, NULL, &b->mem);
   P("vkBindBufferMemory", PFN_vkBindBufferMemory)(g.dev, b->buf, b->mem, 0);
   P("vkMapMemory", PFN_vkMapMemory)(g.dev, b->mem, 0, size, 0, &b->map);
   return b;
}

void *
p37_buf_contents(p37_buf *b)
{
   return b->map;
}

p37_tex *
p37_tex_new_color(uint32_t w, uint32_t h, int fmt, int sampled)
{
   p37_tex *t = calloc(1, sizeof(*t));
   t->w = w;
   t->h = h;
   t->f = fmt;
   t->fmt = vkfmt(fmt);
   VkImageUsageFlags usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT |
                             VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
   if (sampled)
      usage |= VK_IMAGE_USAGE_SAMPLED_BIT;
   if (make_image(w, h, t->fmt, usage, &t->img, &t->mem))
      return NULL;
   make_view(t);
   t->layout = VK_IMAGE_LAYOUT_UNDEFINED;
   return t;
}

p37_tex *
p37_tex_new_depth(uint32_t w, uint32_t h)
{
   p37_tex *t = calloc(1, sizeof(*t));
   t->w = w;
   t->h = h;
   t->f = P37_FMT_D32;
   t->fmt = VK_FORMAT_D32_SFLOAT;
   t->is_depth = 1;
   if (make_image(w, h, t->fmt, VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT, &t->img,
                  &t->mem))
      return NULL;
   make_view(t);
   return t;
}

p37_tex *
p37_tex_new_sampled(uint32_t w, uint32_t h)
{
   return p37_tex_new_sampled_fmt(w, h, P37_FMT_RGBA8);
}

p37_tex *
p37_tex_new_sampled_fmt(uint32_t w, uint32_t h, int fmt)
{
   p37_tex *t = calloc(1, sizeof(*t));
   t->w = w;
   t->h = h;
   t->f = fmt;
   t->fmt = vkfmt(fmt);
   if (t->fmt == VK_FORMAT_UNDEFINED ||
       make_image(w, h, t->fmt, VK_IMAGE_USAGE_TRANSFER_DST_BIT |
                                         VK_IMAGE_USAGE_SAMPLED_BIT,
                  &t->img, &t->mem))
      return NULL;
   make_view(t);
   t->layout = VK_IMAGE_LAYOUT_UNDEFINED;
   return t;
}

void
p37_tex_set_feedback(p37_tex *t)
{
   if (t)
      t->feedback = 1;
}

void
p37_tex_set_memoryless(p37_tex *t)
{
   if (t) {
      t->memoryless = 1;
      printf("P37: memoryless attachment downgraded to normal storage\n");
   }
}

int
p37_feedback_supported(void)
{
   return g.fb;
}

/* ------------------------------------------------------------ render passes */
static int
rp_match(p37_rp *r, const int *cf, int n, int df, const int *cload,
         const int *cstore, int dload, int fb)
{
   if (r->ncolor != n || r->df != df || r->dload != dload || r->fb != fb)
      return 0;
   for (int i = 0; i < n; i++) {
      if (r->cf[i] != cf[i] || r->cload[i] != cload[i] || r->cstore[i] != cstore[i])
         return 0;
   }
   return 1;
}

static p37_rp *
p37_rp_get(const int *cf, int n, int df, const int *cload, const int *cstore,
           int dload, int fb)
{
   for (p37_rp *r = g.rps; r; r = r->next) {
      if (rp_match(r, cf, n, df, cload, cstore, dload, fb))
         return r;
   }
   p37_rp *r = calloc(1, sizeof(*r));
   r->ncolor = n;
   r->df = df;
   r->dload = dload;
   r->fb = fb;
   VkImageLayout catt = fb ? VK_IMAGE_LAYOUT_ATTACHMENT_FEEDBACK_LOOP_OPTIMAL_EXT
                           : VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
   VkAttachmentDescription atts[5];
   VkAttachmentReference cref[4];
   memset(atts, 0, sizeof(atts));
   for (int i = 0; i < n; i++) {
      r->cf[i] = cf[i];
      r->cload[i] = cload[i];
      r->cstore[i] = cstore[i];
      atts[i].format = vkfmt(cf[i]);
      atts[i].samples = VK_SAMPLE_COUNT_1_BIT;
      atts[i].loadOp = cload[i] == P37_LOAD_CLEAR
                          ? VK_ATTACHMENT_LOAD_OP_CLEAR
                          : (cload[i] == P37_LOAD_LOAD ? VK_ATTACHMENT_LOAD_OP_LOAD
                                                       : VK_ATTACHMENT_LOAD_OP_DONT_CARE);
      atts[i].storeOp = cstore[i] == P37_STORE_STORE
                           ? VK_ATTACHMENT_STORE_OP_STORE
                           : VK_ATTACHMENT_STORE_OP_DONT_CARE;
      atts[i].stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
      atts[i].stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;
      /* LOAD keeps the previous colour-attachment layout; CLEAR/DONT_CARE may
       * discard (UNDEFINED). With feedback the attachment stays in the
       * feedback-loop layout for the whole pass and is converted to
       * TRANSFER_SRC after the pass for readback. */
      atts[i].initialLayout = (cload[i] == P37_LOAD_LOAD || fb)
                                  ? catt
                                  : VK_IMAGE_LAYOUT_UNDEFINED;
      atts[i].finalLayout = fb ? catt : VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
      cref[i].attachment = i;
      cref[i].layout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
   }
   VkAttachmentReference dref;
   int attachment_count = n;
   if (df >= 0) {
      atts[n].format = vkfmt(df);
      atts[n].samples = VK_SAMPLE_COUNT_1_BIT;
      atts[n].loadOp = dload == P37_LOAD_CLEAR
                           ? VK_ATTACHMENT_LOAD_OP_CLEAR
                           : (dload == P37_LOAD_LOAD ? VK_ATTACHMENT_LOAD_OP_LOAD
                                                     : VK_ATTACHMENT_LOAD_OP_DONT_CARE);
      atts[n].storeOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;
      atts[n].stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
      atts[n].stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;
      atts[n].initialLayout = dload == P37_LOAD_LOAD
                                  ? VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL
                                  : VK_IMAGE_LAYOUT_UNDEFINED;
      atts[n].finalLayout = VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL;
      dref.attachment = n;
      dref.layout = VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL;
      attachment_count = n + 1;
   }
   VkSubpassDescription sub = {.pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS,
                               .colorAttachmentCount = (uint32_t)n,
                               .pColorAttachments = cref,
                               .pDepthStencilAttachment = df >= 0 ? &dref : NULL};
   VkRenderPassCreateInfo rpci = {.sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO,
                                  .attachmentCount = (uint32_t)attachment_count,
                                  .pAttachments = atts,
                                  .subpassCount = 1,
                                  .pSubpasses = &sub};
   if (P("vkCreateRenderPass", PFN_vkCreateRenderPass)(g.dev, &rpci, NULL, &r->rp)) {
      free(r);
      return NULL;
   }
   r->next = g.rps;
   g.rps = r;
   return r;
}

static VkFramebuffer
p37_fb_get(p37_rp *rp, p37_tex **colors, int ncolors, p37_tex *depth)
{
   for (p37_fbc *f = g.fbs; f; f = f->next) {
      if (f->rp != rp || f->ncolor != ncolors || f->depth != depth)
         continue;
      int same = 1;
      for (int i = 0; i < ncolors; i++) {
         if (f->colors[i] != colors[i]) {
            same = 0;
            break;
         }
      }
      if (same)
         return f->fb;
   }
   VkImageView views[5];
   for (int i = 0; i < ncolors; i++)
      views[i] = colors[i]->view;
   if (depth)
      views[ncolors] = depth->view;
   VkFramebufferCreateInfo fbci = {.sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO,
                                   .renderPass = rp->rp,
                                   .attachmentCount = (uint32_t)(ncolors + (depth ? 1 : 0)),
                                   .pAttachments = views,
                                   .width = colors[0]->w,
                                   .height = colors[0]->h,
                                   .layers = 1};
   VkFramebuffer fb;
   if (P("vkCreateFramebuffer", PFN_vkCreateFramebuffer)(g.dev, &fbci, NULL, &fb))
      return VK_NULL_HANDLE;
   p37_fbc *f = calloc(1, sizeof(*f));
   f->fb = fb;
   f->rp = rp;
   f->ncolor = ncolors;
   f->depth = depth;
   for (int i = 0; i < ncolors; i++)
      f->colors[i] = colors[i];
   f->next = g.fbs;
   g.fbs = f;
   return fb;
}

/* ------------------------------------------------------------ one-shot ops */
static VkCommandBuffer
oneshot_begin(void)
{
   VkCommandBuffer cb;
   VkCommandBufferAllocateInfo ai = {.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
                                     .commandPool = g.pool,
                                     .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY,
                                     .commandBufferCount = 1};
   P("vkAllocateCommandBuffers", PFN_vkAllocateCommandBuffers)(g.dev, &ai, &cb);
   VkCommandBufferBeginInfo bi = {.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
                                  .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT};
   P("vkBeginCommandBuffer", PFN_vkBeginCommandBuffer)(cb, &bi);
   return cb;
}

static void
oneshot_end(VkCommandBuffer cb)
{
   P("vkEndCommandBuffer", PFN_vkEndCommandBuffer)(cb);
   VkSubmitInfo si = {.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
                      .commandBufferCount = 1,
                      .pCommandBuffers = &cb};
   P("vkQueueSubmit", PFN_vkQueueSubmit)(g.queue, 1, &si, NULL);
   P("vkQueueWaitIdle", PFN_vkQueueWaitIdle)(g.queue);
   P("vkFreeCommandBuffers", PFN_vkFreeCommandBuffers)(g.dev, g.pool, 1, &cb);
}

void
p37_tex_upload(p37_tex *t, const void *px, uint32_t row_bytes)
{
   /* M5a: honour the texture's real bytes-per-pixel; a single-channel glyph
    * mask must never be read as if it were 4 B/px. */
   uint32_t bpp = p37_fmt_bpp(t->f);
   if (bpp == 0 || row_bytes < t->w * bpp || row_bytes % bpp != 0) {
      printf("P37: tex upload rejected fmt=%d w=%u bpr=%u bpp=%u\n", t->f, t->w,
             row_bytes, bpp);
      return;
   }
   uint64_t bytes = (uint64_t)row_bytes * t->h;
   p37_buf *stg = p37_buf_new(bytes);
   memcpy(stg->map, px, bytes);
   VkCommandBuffer cb = oneshot_begin();
   VkImageMemoryBarrier b1 = {
      .sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
      .oldLayout = VK_IMAGE_LAYOUT_UNDEFINED,
      .newLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
      .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
      .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
      .image = t->img,
      .subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1},
      .dstAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT};
   P("vkCmdPipelineBarrier", PFN_vkCmdPipelineBarrier)(
      cb, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, NULL,
      0, NULL, 1, &b1);
   VkBufferImageCopy region = {.bufferRowLength = row_bytes / bpp,
                               .imageSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1},
                               .imageExtent = {t->w, t->h, 1}};
   P("vkCmdCopyBufferToImage", PFN_vkCmdCopyBufferToImage)(
      cb, stg->buf, t->img, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &region);
   VkImageMemoryBarrier b2 = b1;
   b2.oldLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
   b2.newLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
   b2.srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
   b2.dstAccessMask = VK_ACCESS_SHADER_READ_BIT;
   P("vkCmdPipelineBarrier", PFN_vkCmdPipelineBarrier)(
      cb, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT, 0, 0,
      NULL, 0, NULL, 1, &b2);
   oneshot_end(cb);
   t->layout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
}

static int g_rb_valid;
static p37_buf *g_rb;
static uint64_t g_rb_size;
static p37_tex *g_rb_tex;

int
p37_tex_bind_surface(p37_tex *t, uint32_t surface_id, uint64_t surface_size,
                     uint32_t surface_bpr)
{
   if (!t || !surface_id || !surface_size)
      return -1;
   if (!g.zerocopy)
      return -1;
   if (t->present_buf)
      return 0;
   VkBuffer buf = VK_NULL_HANDLE;
   VkDeviceMemory mem = VK_NULL_HANDLE;
   if (g.buf_from_surface(g.dev, surface_id, surface_size, &buf, &mem) !=
       VK_SUCCESS) {
      printf("P37: zero-copy import surface=%u size=%llu failed\n", surface_id,
             (unsigned long long)surface_size);
      return -1;
   }
   void *cpu = NULL;
   if (g.iosurf_map(mem, &cpu) != VK_SUCCESS)
      cpu = NULL;
   t->present_buf = buf;
   t->present_mem = mem;
   t->present_size = surface_size;
   t->present_bpr = surface_bpr ? surface_bpr : t->w * 4;
   t->present_map = cpu;
   t->present_synced_frame = ~0u;
   printf("P37: zero-copy surface=%u size=%llu bpr=%u cpu=%p\n", surface_id,
          (unsigned long long)surface_size, t->present_bpr, (void *)cpu);
   return 0;
}

int
p37_tex_has_present(const p37_tex *t)
{
   return t && t->present_buf != VK_NULL_HANDLE;
}

void
p37_present_sync(p37_tex *t)
{
   if (!t || !t->present_mem || !g.iosurf_sync)
      return;
   if (t->present_synced_frame == g.frame)
      return;
   g.iosurf_sync(t->present_mem);
   t->present_synced_frame = g.frame;
}

void
p37_tex_readback(p37_tex *t, void *dst, uint32_t row_bytes)
{
   /* M2b-3d2: the frame was copied straight into the IOSurface BO by the
    * GPU; repack from its CPU mapping instead of the readback buffer. */
   if (t->present_buf && t->present_map) {
      p37_present_sync(t);
      size_t row = row_bytes < t->present_bpr ? row_bytes : t->present_bpr;
      for (uint32_t y = 0; y < t->h; y++)
         memcpy((uint8_t *)dst + (size_t)y * row_bytes,
                t->present_map + (size_t)y * t->present_bpr, row);
      return;
   }
   /* Fast path: this frame's command buffer already copied the colour target
    * into the persistent readback BO (p37_enc_end), so commit+wait means the
    * data is here and only a memcpy remains. Keyed by source texture so MRT
    * targets do not alias each other. */
   uint64_t bytes = (uint64_t)row_bytes * t->h;
   if (g_rb_valid && g_rb && g_rb_tex == t && g_rb_size >= bytes) {
      memcpy(dst, g_rb->map, bytes);
      return;
   }
   if (!g_rb || g_rb_size < bytes) {
      g_rb = p37_buf_new(bytes);
      g_rb_size = bytes;
      if (!g_rb)
         return;
   }
   VkCommandBuffer cb = oneshot_begin();
   VkBufferImageCopy region = {.imageSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1},
                               .imageExtent = {t->w, t->h, 1}};
   P("vkCmdCopyImageToBuffer", PFN_vkCmdCopyImageToBuffer)(
      cb, t->img, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, g_rb->buf, 1, &region);
   oneshot_end(cb);
   memcpy(dst, g_rb->map, bytes);
}

p37_samp *
p37_samp_new_nearest(int repeat)
{
   p37_samp *s = calloc(1, sizeof(*s));
   VkSamplerAddressMode mode = repeat ? VK_SAMPLER_ADDRESS_MODE_REPEAT
                                      : VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
   VkSamplerCreateInfo ci = {
      .sType = VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO,
      .magFilter = VK_FILTER_NEAREST,
      .minFilter = VK_FILTER_NEAREST,
      .mipmapMode = VK_SAMPLER_MIPMAP_MODE_NEAREST,
      .addressModeU = mode,
      .addressModeV = mode,
      .addressModeW = mode};
   P("vkCreateSampler", PFN_vkCreateSampler)(g.dev, &ci, NULL, &s->samp);
   return s;
}

static p37_vin_attr g_vin_attrs[8];
static int g_vin_nattrs;
static p37_vin_binding g_vin_binds[4];
static int g_vin_nbinds;

void
p37_pipe_set_vertex_layout(const p37_vin_attr *attrs, int nattrs,
                           const p37_vin_binding *binds, int nbinds)
{
   g_vin_nattrs = nattrs > 8 ? 8 : (nattrs > 0 ? nattrs : 0);
   g_vin_nbinds = nbinds > 4 ? 4 : (nbinds > 0 ? nbinds : 0);
   if (attrs != NULL && g_vin_nattrs > 0)
      memcpy(g_vin_attrs, attrs, (size_t)g_vin_nattrs * sizeof(*attrs));
   if (binds != NULL && g_vin_nbinds > 0)
      memcpy(g_vin_binds, binds, (size_t)g_vin_nbinds * sizeof(*binds));
   fprintf(stderr, "P37: vertex layout attrs=%d binds=%d\n", g_vin_nattrs,
       g_vin_nbinds);
}

static VkFormat
p37_vfmt(uint32_t fmt)
{
   switch (fmt) {
   case P37_VFMT_F32: return VK_FORMAT_R32_SFLOAT;
   case P37_VFMT_F32_2: return VK_FORMAT_R32G32_SFLOAT;
   case P37_VFMT_F32_3: return VK_FORMAT_R32G32B32_SFLOAT;
   case P37_VFMT_F32_4: return VK_FORMAT_R32G32B32A32_SFLOAT;
   case P37_VFMT_U8_4N: return VK_FORMAT_R8G8B8A8_UNORM;
   case P37_VFMT_U8_4: return VK_FORMAT_R8G8B8A8_UINT;
   case P37_VFMT_F16_2: return VK_FORMAT_R16G16_SFLOAT;
   case P37_VFMT_F16_3: return VK_FORMAT_R16G16B16_SFLOAT;
   case P37_VFMT_F16_4: return VK_FORMAT_R16G16B16A16_SFLOAT;
   default: return VK_FORMAT_UNDEFINED;
   }
}

p37_pipe *
p37_pipe_new(const void *vs_spv, uint32_t vs_len, const void *fs_spv, uint32_t fs_len,
             const char *vs_name, const char *fs_name, const int *color_fmts,
             int ncolors, int depth_fmt, const p37_blend *blend, int depth_write,
             int layout_style, uint32_t bufmask)
{
   if (ncolors < 1 || ncolors > 4)
      return NULL;
   VkDescriptorSetLayout dsl = g.dsl;
   VkPipelineLayout playout = g.playout;
   if (layout_style == 1) {
      dsl = ca_dsl_get(bufmask);
      playout = ca_playout_get(bufmask);
      if (!dsl || !playout)
         return NULL;
   }
   int cload[4] = {P37_LOAD_CLEAR, P37_LOAD_CLEAR, P37_LOAD_CLEAR, P37_LOAD_CLEAR};
   int cstore[4] = {P37_STORE_STORE, P37_STORE_STORE, P37_STORE_STORE, P37_STORE_STORE};
   p37_rp *rp = p37_rp_get(color_fmts, ncolors, depth_fmt, cload, cstore,
                           P37_LOAD_CLEAR, 0);
   if (!rp)
      return NULL;
   p37_pipe *p = calloc(1, sizeof(*p));
   p->layout_style = layout_style;
   p->bufmask = bufmask;
   p->dsl = dsl;
   p->playout = playout;
   VkShaderModuleCreateInfo smci = {.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
                                    .codeSize = vs_len,
                                    .pCode = vs_spv};
   VkShaderModule vs, fs;
   if (P("vkCreateShaderModule", PFN_vkCreateShaderModule)(g.dev, &smci, NULL, &vs))
      return NULL;
   smci.codeSize = fs_len;
   smci.pCode = fs_spv;
   if (P("vkCreateShaderModule", PFN_vkCreateShaderModule)(g.dev, &smci, NULL, &fs))
      return NULL;
   VkPipelineShaderStageCreateInfo st[2] = {
      {.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
       .stage = VK_SHADER_STAGE_VERTEX_BIT,
       .module = vs,
       .pName = vs_name},
      {.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
       .stage = VK_SHADER_STAGE_FRAGMENT_BIT,
       .module = fs,
       .pName = fs_name}};
   VkVertexInputBindingDescription vb = {0, 36, VK_VERTEX_INPUT_RATE_VERTEX};
   VkVertexInputAttributeDescription va[3] = {
      {0, 0, VK_FORMAT_R32G32B32_SFLOAT, 0},
      {1, 0, VK_FORMAT_R32G32_SFLOAT, 12},
      {2, 0, VK_FORMAT_R32G32B32A32_SFLOAT, 20}};
   VkVertexInputBindingDescription vbs[4];
   VkVertexInputAttributeDescription vas[8];
   VkPipelineVertexInputStateCreateInfo vin = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO,
      .vertexBindingDescriptionCount = 1,
      .pVertexBindingDescriptions = &vb,
      .vertexAttributeDescriptionCount = 3,
      .pVertexAttributeDescriptions = va};
   if (layout_style == 1 && g_vin_nbinds > 0) {
      int nb = 0, na = 0;
      for (int i = 0; i < g_vin_nbinds && nb < 4; i++) {
         vbs[nb].binding = g_vin_binds[i].binding;
         vbs[nb].stride = g_vin_binds[i].stride;
         vbs[nb].inputRate = g_vin_binds[i].step_rate
                                 ? VK_VERTEX_INPUT_RATE_INSTANCE
                                 : VK_VERTEX_INPUT_RATE_VERTEX;
         nb++;
      }
      for (int i = 0; i < g_vin_nattrs && na < 8; i++) {
         VkFormat vf = p37_vfmt(g_vin_attrs[i].format);
         if (vf == VK_FORMAT_UNDEFINED)
            continue;
         vas[na].location = g_vin_attrs[i].location;
         vas[na].binding = g_vin_attrs[i].binding;
         vas[na].format = vf;
         vas[na].offset = g_vin_attrs[i].offset;
         na++;
      }
      vin.vertexBindingDescriptionCount = (uint32_t)nb;
      vin.pVertexBindingDescriptions = vbs;
      vin.vertexAttributeDescriptionCount = (uint32_t)na;
      vin.pVertexAttributeDescriptions = vas;
   } else if (layout_style == 1) {
      /* CA vertex shaders read their buffers explicitly (StorageBuffer)
       * when no stage_in layout was provided. */
      vin.vertexBindingDescriptionCount = 0;
      vin.pVertexBindingDescriptions = NULL;
      vin.vertexAttributeDescriptionCount = 0;
      vin.pVertexAttributeDescriptions = NULL;
   }
   VkPipelineInputAssemblyStateCreateInfo ia = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
      .topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST};
   VkPipelineViewportStateCreateInfo vps = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO,
      .viewportCount = 1,
      .scissorCount = 1};
   VkPipelineRasterizationStateCreateInfo rs = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
      .polygonMode = VK_POLYGON_MODE_FILL,
      .cullMode = VK_CULL_MODE_NONE,
      .frontFace = VK_FRONT_FACE_COUNTER_CLOCKWISE,
      .lineWidth = 1.0f};
   VkPipelineMultisampleStateCreateInfo ms = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
      .rasterizationSamples = VK_SAMPLE_COUNT_1_BIT};
   VkPipelineColorBlendAttachmentState cba[4];
   memset(cba, 0, sizeof(cba));
   for (int i = 0; i < ncolors; i++) {
      cba[i].blendEnable = (i == 0 && blend && blend->enable) ? VK_TRUE : VK_FALSE;
      cba[i].srcColorBlendFactor =
          vk_blend_factor(blend ? blend->src_color : 1, "srcColor");
      cba[i].dstColorBlendFactor =
          vk_blend_factor(blend ? blend->dst_color : 5, "dstColor");
      cba[i].colorBlendOp = vk_blend_op(blend ? blend->color_op : 0, "colorOp");
      cba[i].srcAlphaBlendFactor =
          vk_blend_factor(blend ? blend->src_alpha : 1, "srcAlpha");
      cba[i].dstAlphaBlendFactor =
          vk_blend_factor(blend ? blend->dst_alpha : 5, "dstAlpha");
      cba[i].alphaBlendOp = vk_blend_op(blend ? blend->alpha_op : 0, "alphaOp");
      cba[i].colorWriteMask = (blend && blend->write_mask) ? blend->write_mask : 0xf;
   }
   VkPipelineColorBlendStateCreateInfo cbs = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
      .attachmentCount = (uint32_t)ncolors,
      .pAttachments = cba};
   VkPipelineDepthStencilStateCreateInfo dss = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO,
      .depthTestEnable = depth_fmt >= 0 ? VK_TRUE : VK_FALSE,
      .depthWriteEnable = depth_write ? VK_TRUE : VK_FALSE,
      .depthCompareOp = VK_COMPARE_OP_LESS_OR_EQUAL};
   VkDynamicState dyn[2] = {VK_DYNAMIC_STATE_VIEWPORT, VK_DYNAMIC_STATE_SCISSOR};
   VkPipelineDynamicStateCreateInfo ds = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO,
      .dynamicStateCount = 2,
      .pDynamicStates = dyn};
   VkGraphicsPipelineCreateInfo gp = {
      .sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
      .stageCount = 2,
      .pStages = st,
      .pVertexInputState = &vin,
      .pInputAssemblyState = &ia,
      .pViewportState = &vps,
      .pRasterizationState = &rs,
      .pMultisampleState = &ms,
      .pColorBlendState = &cbs,
      .pDepthStencilState = &dss,
      .pDynamicState = &ds,
      .layout = playout,
      .renderPass = rp->rp,
      .subpass = 0};
   if (P("vkCreateGraphicsPipelines", PFN_vkCreateGraphicsPipelines)(g.dev, NULL, 1, &gp,
                                                                     NULL, &p->pipe))
      return NULL;
   return p;
}

void *
p37_enc_begin(p37_tex **colors, int ncolors, p37_tex *depth, const float *clear_colors,
              float depth_clear, const int *load_actions, int depth_load,
              const int *store_actions)
{
   if (g.cb_in_use || ncolors < 1 || ncolors > 4)
      return NULL;
   int cf[4], cload[4], cstore[4];
   for (int i = 0; i < ncolors; i++) {
      cf[i] = colors[i]->f;
      cload[i] = load_actions[i];
      cstore[i] = store_actions[i];
   }
   int df = depth ? depth->f : -1;
   int use_fb = colors[0]->feedback ? 1 : 0;
   p37_rp *rp = p37_rp_get(cf, ncolors, df, cload, cstore, depth_load, use_fb);
   if (!rp)
      return NULL;
   VkFramebuffer fb = p37_fb_get(rp, colors, ncolors, depth);
   if (fb == VK_NULL_HANDLE)
      return NULL;

   p37_enc *e = calloc(1, sizeof(*e));
   e->ncolors = ncolors;
   e->depth = depth;
   for (int i = 0; i < ncolors; i++)
      e->colors[i] = colors[i];

   g.cb_in_use = 1;
   VkCommandBuffer cb = g.cb;
   P("vkResetCommandBuffer", PFN_vkResetCommandBuffer)(cb, 0);
   VkCommandBufferBeginInfo bi = {.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO};
   P("vkBeginCommandBuffer", PFN_vkBeginCommandBuffer)(cb, &bi);

   /* LOAD requires the actual current layout; every prior pass leaves colour
    * as TRANSFER_SRC_OPTIMAL, so transition explicitly. */
   for (int i = 0; i < ncolors; i++) {
      VkImageLayout catt = use_fb ? VK_IMAGE_LAYOUT_ATTACHMENT_FEEDBACK_LOOP_OPTIMAL_EXT
                              : VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
      if ((cload[i] != P37_LOAD_LOAD && !use_fb) ||
          colors[i]->layout == VK_IMAGE_LAYOUT_UNDEFINED ||
          colors[i]->layout == catt)
         continue;
      VkImageMemoryBarrier b = {
         .sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
         .oldLayout = colors[i]->layout,
         .newLayout = catt,
         .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
         .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
         .image = colors[i]->img,
         .subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1},
         .srcAccessMask = VK_ACCESS_MEMORY_WRITE_BIT,
         .dstAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT | VK_ACCESS_SHADER_READ_BIT};
      P("vkCmdPipelineBarrier", PFN_vkCmdPipelineBarrier)(
         cb, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
         VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT |
         VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT, 0, 0, NULL, 0, NULL, 1, &b);
   }

   VkClearValue cvs[5];
   memset(cvs, 0, sizeof(cvs));
   for (int i = 0; i < ncolors; i++) {
      cvs[i].color.float32[0] = clear_colors[i * 4 + 0];
      cvs[i].color.float32[1] = clear_colors[i * 4 + 1];
      cvs[i].color.float32[2] = clear_colors[i * 4 + 2];
      cvs[i].color.float32[3] = clear_colors[i * 4 + 3];
   }
   cvs[ncolors].depthStencil.depth = depth_clear;
   VkRenderPassBeginInfo rpbi = {.sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO,
                                 .renderPass = rp->rp,
                                 .framebuffer = fb,
                                 .renderArea = {{0, 0}, {colors[0]->w, colors[0]->h}},
                                 .clearValueCount = (uint32_t)(ncolors + (depth ? 1 : 0)),
                                 .pClearValues = cvs};
   P("vkCmdBeginRenderPass", PFN_vkCmdBeginRenderPass)(cb, &rpbi,
                                                       VK_SUBPASS_CONTENTS_INLINE);
   VkViewport vp = {0, 0, colors[0]->w, colors[0]->h, 0, 1};
   VkRect2D sc = {{0, 0}, {colors[0]->w, colors[0]->h}};
   P("vkCmdSetViewport", PFN_vkCmdSetViewport)(cb, 0, 1, &vp);
   P("vkCmdSetScissor", PFN_vkCmdSetScissor)(cb, 0, 1, &sc);
   e->cb = cb;
   e->ubo_cursor = 0;
   return e;
}

static VkDescriptorSet
alloc_set(VkDescriptorSetLayout dsl)
{
   VkDescriptorSetAllocateInfo ai = {.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
                                     .descriptorPool = g.dpool,
                                     .descriptorSetCount = 1,
                                     .pSetLayouts = &dsl};
   VkDescriptorSet set = VK_NULL_HANDLE;
   P("vkAllocateDescriptorSets", PFN_vkAllocateDescriptorSets)(g.dev, &ai, &set);
   return set;
}

void
p37_enc_set_pipe(void *enc, p37_pipe *p)
{
   p37_enc *e = enc;
   e->pipe = p;
   e->layout_style = p->layout_style;
   e->bufmask = p->bufmask;
   e->dsl = p->dsl;
   e->playout = p->playout;
   e->set = alloc_set(p->dsl);
   P("vkCmdBindPipeline", PFN_vkCmdBindPipeline)(e->cb,
                                                 VK_PIPELINE_BIND_POINT_GRAPHICS,
                                                 p->pipe);
}

void
p37_enc_set_vbuf(void *enc, p37_buf *b)
{
   p37_enc_set_vbuf_offset(enc, b, 0);
}

void
p37_enc_set_vbuf_offset(void *enc, p37_buf *b, uint32_t offset)
{
   p37_enc_set_vbuf_at(enc, b, offset, 0);
}

void
p37_enc_set_vbuf_at(void *enc, p37_buf *b, uint32_t offset, uint32_t binding)
{
   p37_enc *e = enc;
   if (binding == 0) {
      e->vbuf = b;
      e->vbuf_off = offset;
   }
   VkDeviceSize off = offset;
   P("vkCmdBindVertexBuffers", PFN_vkCmdBindVertexBuffers)(e->cb, binding, 1, &b->buf, &off);
}

void
p37_enc_set_ubo(void *enc, const void *data, uint32_t size)
{
   p37_enc *e = enc;
   if (size > 256)
      size = 256;
   uint32_t off = e->ubo_cursor * 256;
   if (off + 256 > g.ubo_size)
      return;
   memcpy(g.ubo_map + off, data, size);
   if (size < 256)
      memset(g.ubo_map + off + size, 0, 256 - size);
   e->ubo_cursor++;
   e->ubo_off = off;
   e->ubo_valid = 1;
}

void
p37_enc_set_tex(void *enc, p37_tex *t, p37_samp *s, uint32_t index)
{
   p37_enc *e = enc;
   if (index > 7)
      return;
   e->texs[index] = t;
   e->samps[index] = s;
}

void
p37_enc_set_fbuf(void *enc, p37_buf *b, uint32_t offset, uint32_t size,
                 uint32_t slot)
{
   p37_enc *e = enc;
   if (slot > 7)
      return;
   e->fbufs[slot] = b;
   e->fbuf_off[slot] = offset;
   e->fbuf_size[slot] = size;
}

/* Fill every binding of the active layout at draw time. Unbound slots get
 * the 1x1 black texture / default sampler / zero UBO-SSBO so no descriptor
 * is ever left dangling. Feedback targets keep their own layout. */
static void
flush_bindings(p37_enc *e)
{
   if (!e->set)
      return;
   VkWriteDescriptorSet w[26];
   VkDescriptorImageInfo ii[17];
   VkDescriptorBufferInfo bi[9];
   memset(w, 0, sizeof(w));
   int nw = 0;
   if (e->layout_style == 0) {
      for (int i = 0; i < 9; i++) {
         if (i == 0) {
            bi[0] = (VkDescriptorBufferInfo){g.ubo_arena,
                                             e->ubo_valid ? e->ubo_off : 0, 256};
            w[nw] = (VkWriteDescriptorSet){.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
                                           .dstSet = e->set,
                                           .dstBinding = 0,
                                           .descriptorCount = 1,
                                           .descriptorType = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER,
                                           .pBufferInfo = &bi[0]};
            nw++;
         } else {
            int k = i - 1;
            p37_tex *t = e->texs[k] ? e->texs[k] : g.def_tex;
            p37_samp *s = e->samps[k] ? e->samps[k] : g.def_samp;
            ii[k] = (VkDescriptorImageInfo){
               s ? s->samp : VK_NULL_HANDLE, t ? t->view : VK_NULL_HANDLE,
               t && t->feedback ? VK_IMAGE_LAYOUT_ATTACHMENT_FEEDBACK_LOOP_OPTIMAL_EXT
                                : VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL};
            w[nw] = (VkWriteDescriptorSet){.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
                                           .dstSet = e->set,
                                           .dstBinding = (uint32_t)i,
                                           .descriptorCount = 1,
                                           .descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
                                           .pImageInfo = &ii[k]};
            nw++;
         }
      }
   } else {
      /* binding 0: legacy vertex UBO / zero fill */
      bi[0] = (VkDescriptorBufferInfo){g.ubo_arena,
                                       e->ubo_valid ? e->ubo_off : 0, 256};
      if (!e->ubo_valid)
         bi[0].buffer = g.zero_ubo ? g.zero_ubo->buf : g.ubo_arena;
      w[nw] = (VkWriteDescriptorSet){.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
                                     .dstSet = e->set,
                                     .dstBinding = 0,
                                     .descriptorCount = 1,
                                     .descriptorType = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER,
                                     .pBufferInfo = &bi[0]};
      nw++;
      for (int i = 0; i < 8; i++) {
         p37_tex *t = e->texs[i] ? e->texs[i] : g.def_tex;
         ii[i] = (VkDescriptorImageInfo){
            VK_NULL_HANDLE, t ? t->view : VK_NULL_HANDLE,
            t && t->feedback ? VK_IMAGE_LAYOUT_ATTACHMENT_FEEDBACK_LOOP_OPTIMAL_EXT
                             : VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL};
         w[nw] = (VkWriteDescriptorSet){.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
                                        .dstSet = e->set,
                                        .dstBinding = (uint32_t)(1 + i),
                                        .descriptorCount = 1,
                                        .descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,
                                        .pImageInfo = &ii[i]};
         nw++;
      }
      for (int i = 0; i < 8; i++) {
         p37_samp *s = e->samps[i] ? e->samps[i] : g.def_samp;
         ii[8 + i] = (VkDescriptorImageInfo){s ? s->samp : VK_NULL_HANDLE,
                                             VK_NULL_HANDLE,
                                             VK_IMAGE_LAYOUT_UNDEFINED};
         w[nw] = (VkWriteDescriptorSet){.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
                                        .dstSet = e->set,
                                        .dstBinding = (uint32_t)(9 + i),
                                        .descriptorCount = 1,
                                        .descriptorType = VK_DESCRIPTOR_TYPE_SAMPLER,
                                        .pImageInfo = &ii[8 + i]};
         nw++;
      }
      for (int i = 0; i < 8; i++) {
         int storage = (e->bufmask >> i) & 1;
         p37_buf *b = e->fbufs[i];
         if (!b)
            b = storage ? g.zero_ssbo : g.zero_ubo;
         uint64_t off = e->fbufs[i] ? e->fbuf_off[i] : 0;
         uint64_t range = e->fbufs[i] ? (e->fbuf_size[i] ? e->fbuf_size[i] : b->size)
                                      : (storage ? 4096 : 256);
         if (!storage && range > 65536)
            range = 65536;
         if (range > b->size)
            range = b->size;
         if (off >= b->size)
            off = 0;
         if (range > b->size - off)
            range = b->size - off;
         bi[1 + i] = (VkDescriptorBufferInfo){b->buf, off, range};
         w[nw] = (VkWriteDescriptorSet){.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
                                        .dstSet = e->set,
                                        .dstBinding = (uint32_t)(17 + i),
                                        .descriptorCount = 1,
                                        .descriptorType = storage
                                           ? VK_DESCRIPTOR_TYPE_STORAGE_BUFFER
                                           : VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER,
                                        .pBufferInfo = &bi[1 + i]};
         nw++;
      }
   }
   P("vkUpdateDescriptorSets", PFN_vkUpdateDescriptorSets)(g.dev, (uint32_t)nw, w, 0, NULL);
}

void
p37_enc_draw(void *enc, uint32_t verts, uint32_t first)
{
   p37_enc *e = enc;
   flush_bindings(e);
   P("vkCmdBindDescriptorSets", PFN_vkCmdBindDescriptorSets)(
      e->cb, VK_PIPELINE_BIND_POINT_GRAPHICS, e->playout, 0, 1, &e->set, 0, NULL);
   P("vkCmdDraw", PFN_vkCmdDraw)(e->cb, verts, 1, first, 0);
}

void
p37_enc_draw_indexed(void *enc, p37_buf *ib, uint32_t index_count,
                     uint32_t byte_offset, int index_type)
{
   p37_enc *e = enc;
   flush_bindings(e);
   P("vkCmdBindDescriptorSets", PFN_vkCmdBindDescriptorSets)(
      e->cb, VK_PIPELINE_BIND_POINT_GRAPHICS, e->playout, 0, 1, &e->set, 0, NULL);
   P("vkCmdBindIndexBuffer", PFN_vkCmdBindIndexBuffer)(e->cb, ib->buf, byte_offset,
                                                       index_type ? VK_INDEX_TYPE_UINT32
                                                                  : VK_INDEX_TYPE_UINT16);
   P("vkCmdDrawIndexed", PFN_vkCmdDrawIndexed)(e->cb, index_count, 1, 0, 0, 0);
}

void
p37_enc_end(void *enc)
{
   p37_enc *e = enc;
   P("vkCmdEndRenderPass", PFN_vkCmdEndRenderPass)(e->cb);
   /* Feedback-loop targets stay in ATTACHMENT_FEEDBACK_LOOP_OPTIMAL_EXT for
    * the whole pass; convert them to TRANSFER_SRC before readback. */
   for (int i = 0; i < e->ncolors; i++) {
      if (!e->colors[i]->feedback)
         continue;
      VkImageMemoryBarrier b = {
         .sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
         .oldLayout = VK_IMAGE_LAYOUT_ATTACHMENT_FEEDBACK_LOOP_OPTIMAL_EXT,
         .newLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
         .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
         .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
         .image = e->colors[i]->img,
         .subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1},
         .srcAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
         .dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT};
      P("vkCmdPipelineBarrier", PFN_vkCmdPipelineBarrier)(
         e->cb, VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
         VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, NULL, 0, NULL, 1, &b);
   }
   /* Fold the first colour target's present copy into the main command
    * buffer. With a zero-copy surface BO the GPU writes the IOSurface
    * directly (no CPU readback/repack); otherwise use the readback BO. Extra
    * MRT targets use the slow path. */
   p37_tex *t = e->colors[0];
   if (t->present_buf) {
      VkBufferImageCopy region = {
         .bufferRowLength = t->present_bpr / 4,
         .imageSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1},
         .imageExtent = {t->w, t->h, 1}};
      P("vkCmdCopyImageToBuffer", PFN_vkCmdCopyImageToBuffer)(
         e->cb, t->img, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, t->present_buf, 1,
         &region);
      g_rb_valid = 0;
   } else {
      uint64_t bytes = (uint64_t)t->w * t->h * 4;
      if (!g_rb || g_rb_size < bytes) {
         p37_buf *nb = p37_buf_new(bytes);
         if (nb) {
            g_rb = nb;
            g_rb_size = bytes;
            g_rb_valid = 0;
            g_rb_tex = NULL;
         }
      }
      if (g_rb && g_rb_size >= bytes) {
         VkBufferImageCopy region = {
            .imageSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1},
            .imageExtent = {t->w, t->h, 1}};
         P("vkCmdCopyImageToBuffer", PFN_vkCmdCopyImageToBuffer)(
            e->cb, t->img, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, g_rb->buf, 1,
            &region);
         g_rb_valid = 1;
         g_rb_tex = t;
      }
   }
   for (int i = 0; i < e->ncolors; i++)
      e->colors[i]->layout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
   if (e->depth)
      e->depth->layout = VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL;
   P("vkEndCommandBuffer", PFN_vkEndCommandBuffer)(e->cb);
   free(e);
}

int
p37_cb_commit(void *unused)
{
   (void)unused;
   VkSubmitInfo si = {.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
                      .commandBufferCount = 1,
                      .pCommandBuffers = &g.cb};
   int ret = P("vkQueueSubmit", PFN_vkQueueSubmit)(g.queue, 1, &si, NULL) ? -1 : 0;
   if (P("vkQueueWaitIdle", PFN_vkQueueWaitIdle)(g.queue))
      ret = -1;
   /* Safe now: every set from this frame is idle. */
   P("vkResetDescriptorPool", PFN_vkResetDescriptorPool)(g.dev, g.dpool, 0);
   g.cb_in_use = 0;
   g.frame++;
   return ret;
}