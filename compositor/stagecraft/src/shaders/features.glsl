// Какие возможности draw использует пайплайн (`record::FEATURE_*`).
// Общий заголовок для draw_varyings.glsl, compose.frag (SINGLE_DRAW) и window_glass.frag.
layout(constant_id = 0) const uint kFeatures = 0xffffffffu;
const uint kFeatureWindow = 1u;
const uint kFeatureClips = 2u;
const uint kFeatureStrip = 4u;
const uint kFeatureLook = 8u;

bool hasFeature(uint feature) {
  return (kFeatures & feature) != 0u;
}
