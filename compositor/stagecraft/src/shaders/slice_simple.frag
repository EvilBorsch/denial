#version 450
#ifdef BINDLESS
#extension GL_GOOGLE_include_directive : require
#extension GL_EXT_nonuniform_qualifier : require
#endif
precision highp float;
precision highp int;
// Fast-path slice/texture shader: zero storage buffer traffic in the fragment
// stage. Single-instance reads push constants; -DBATCH reads flat varyings.
// -DEDGES (with -DBATCH) is for images whose edges lie between pixels.

#ifdef BINDLESS
#include "bindless_sample.glsl"
#else
layout(set = 1, binding = 0) uniform sampler2D surface_texture;
#endif

layout(location = 0) in vec2 v_uv;
#ifdef BATCH
layout(location = 1) flat in vec4 v_limits;
#ifdef EDGES
layout(location = 2) flat in float v_opacity;
layout(location = 4) in vec2 v_scene;
layout(location = 5) flat in vec4 v_quad;
#else
layout(location = 2) flat in mediump float v_opacity;
#endif
#ifdef BINDLESS
layout(location = 3) flat in uint v_tex_slot;
#endif
#else
layout(push_constant) uniform SliceSimplePass {
  vec4 limits;
  float opacity;
} pass;
#endif
layout(location = 0) out mediump vec4 frag_color;

void main() {
#ifdef BATCH
  const vec4 limits = v_limits;
#ifdef EDGES
  // An edge pixel is covered in part, as direct_tex.frag counts it.
  const vec2 covered =
      max(vec2(0.0), min(v_scene + 0.5, v_quad.zw) - max(v_scene - 0.5, v_quad.xy));
  const mediump float opacity = v_opacity * covered.x * covered.y;
#else
  const mediump float opacity = v_opacity;
#endif
#else
  const vec4 limits = pass.limits;
  const mediump float opacity = pass.opacity;
#endif
#ifdef BINDLESS
  const mediump vec4 texel = sampleBindless(v_tex_slot, clamp(v_uv, limits.xy, limits.zw));
#else
  const mediump vec4 texel =
      textureLod(surface_texture, clamp(v_uv, limits.xy, limits.zw), 0.0);
#endif
  frag_color = texel * opacity;
}
