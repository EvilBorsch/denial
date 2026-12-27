#version 450
#extension GL_GOOGLE_include_directive : require
precision highp float;
precision highp int;

// Zero-SSBO-fragment fast path for unclipped direct-draw RGBA images: with
// edges on pixel boundaries, or -DEDGES for edges anywhere between them.
#define TEX_QUAD_VERT
#include "tex_quad.glsl"

layout(location = 0) out vec2 v_uv;
layout(location = 1) flat out vec4 v_limits;
#ifdef EDGES
layout(location = 2) flat out float v_alpha;
layout(location = 4) out vec2 v_scene;
layout(location = 5) flat out vec4 v_quad;
#else
layout(location = 2) flat out mediump float v_alpha;
#endif
#ifdef BINDLESS
layout(location = 3) flat out uint v_tex_slot;
#endif

void main() {
  const uint idx = uint(gl_InstanceIndex);
  const TexQuad q = tex_quads[idx];
  const vec2 p = texQuadCorner(q, v_uv);
  v_limits = q.uv_limits;
  v_alpha = q.color.a;
#ifdef EDGES
  v_scene = p;
  v_quad = q.quad;
#endif
#ifdef BINDLESS
  v_tex_slot = tex_indices[idx];
#endif
  gl_Position = texQuadToNdc(p);
}
