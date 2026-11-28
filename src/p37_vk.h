/* P3.7-M2a Vulkan backend for the Metal shim. C only, no ObjC here.
 *
 * M2a delta over M0/M1:
 *  - dynamic render passes (N colour attachments <=4 + optional D32 depth),
 *    cached by attachment formats and load/store ops;
 *  - BGRA8 render targets (CAMetalLayer drawable pixel format);
 *  - readback is keyed by source texture so several targets can be inspected.
 */
#ifndef P37_VK_H
#define P37_VK_H

#include <stdint.h>
#include <stddef.h>

typedef struct p37_buf p37_buf;
typedef struct p37_tex p37_tex;
typedef struct p37_pipe p37_pipe;
typedef struct p37_samp p37_samp;

#define P37_FMT_RGBA8 0
#define P37_FMT_BGRA8 1
#define P37_FMT_D32   2
#define P37_FMT_R8    3

/* Vertex input formats for stage_in shaders under the CA layout. */
#define P37_VFMT_F32   1
#define P37_VFMT_F32_2 2
#define P37_VFMT_F32_3 3
#define P37_VFMT_F32_4 4
#define P37_VFMT_U8_4N 5
#define P37_VFMT_U8_4  6
#define P37_VFMT_F16_2 7
#define P37_VFMT_F16_3 8
#define P37_VFMT_F16_4 9

typedef struct {
   uint32_t location;
   uint32_t binding;
   uint32_t format; /* P37_VFMT_* */
   uint32_t offset;
} p37_vin_attr;

typedef struct {
   uint32_t binding;
   uint32_t stride;
   uint32_t step_rate; /* 0 vertex, 1 instance */
} p37_vin_binding;

/* Metal blend state carried into the Vk pipeline (M5c). Values are the
 * MTLBlendFactor / MTLBlendOperation enum numbers as delivered by QC; the
 * runtime maps them with explicit switches (see p37_vk.c). */
typedef struct {
   int enable;
   int src_color, dst_color, color_op;
   int src_alpha, dst_alpha, alpha_op;
   uint32_t write_mask;
} p37_blend;

#define P37_LOAD_DONT_CARE 0
#define P37_LOAD_LOAD      1
#define P37_LOAD_CLEAR     2

#define P37_STORE_DONT_CARE 0
#define P37_STORE_STORE     1

int p37_init(const char *icd_path, char *err, size_t errlen);
void p37_shutdown(void);

p37_buf *p37_buf_new(uint64_t size);
void *p37_buf_contents(p37_buf *b);

p37_tex *p37_tex_new_color(uint32_t w, uint32_t h, int fmt, int sampled);
p37_tex *p37_tex_new_depth(uint32_t w, uint32_t h);
p37_tex *p37_tex_new_sampled(uint32_t w, uint32_t h);
p37_tex *p37_tex_new_sampled_fmt(uint32_t w, uint32_t h, int fmt);
void p37_tex_set_feedback(p37_tex *t);
void p37_tex_set_memoryless(p37_tex *t);
int p37_feedback_supported(void);
void p37_tex_upload(p37_tex *t, const void *px, uint32_t row_bytes);
void p37_tex_readback(p37_tex *t, void *dst, uint32_t row_bytes);

/* M2b-3d2: bind an IOSurface-backed BO as the present target of a colour
 * texture. Returns 0 on success, -1 when zero-copy is disabled/unavailable.
 * P37_NO_ZEROCOPY=1 forces the old CPU readback path. */
int p37_tex_bind_surface(p37_tex *t, uint32_t surface_id, uint64_t surface_size,
                         uint32_t surface_bpr);
int p37_tex_has_present(const p37_tex *t);
void p37_present_sync(p37_tex *t);

p37_samp *p37_samp_new_nearest(int repeat);

void p37_pipe_set_vertex_layout(const p37_vin_attr *attrs, int nattrs,
                                const p37_vin_binding *binds, int nbinds);

p37_pipe *p37_pipe_new(const void *vs_spv, uint32_t vs_len, const void *fs_spv,
                       uint32_t fs_len, const char *vs_name, const char *fs_name,
                       const int *color_fmts, int ncolors, int depth_fmt,
                       const p37_blend *blend, int depth_write,
                       int layout_style, uint32_t bufmask);

void *p37_enc_begin(p37_tex **colors, int ncolors, p37_tex *depth,
                    const float *clear_colors, float depth_clear,
                    const int *load_actions, int depth_load,
                    const int *store_actions);
void p37_enc_set_pipe(void *enc, p37_pipe *p);
void p37_enc_set_vbuf(void *enc, p37_buf *b);
void p37_enc_set_vbuf_offset(void *enc, p37_buf *b, uint32_t offset);
void p37_enc_set_vbuf_at(void *enc, p37_buf *b, uint32_t offset, uint32_t binding);
void p37_enc_set_ubo(void *enc, const void *data, uint32_t size);
void p37_enc_set_tex(void *enc, p37_tex *t, p37_samp *s, uint32_t index);
void p37_enc_set_fbuf(void *enc, p37_buf *b, uint32_t offset, uint32_t size,
                      uint32_t slot);
void p37_enc_draw(void *enc, uint32_t verts, uint32_t first);
void p37_enc_draw_indexed(void *enc, p37_buf *ib, uint32_t index_count,
                          uint32_t byte_offset, int index_type);
void p37_enc_end(void *enc);

void *p37_cb_new(void);
int p37_cb_commit(void *cb);

#endif