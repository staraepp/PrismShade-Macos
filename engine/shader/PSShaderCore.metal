constant float3 luma_weights = float3(0.2126, 0.7152, 0.0722);

static inline float luminance(float3 color) {
   return dot(color, luma_weights);
}

static inline float3 decode_to_linear(float3 sampled, float sqrt_encoded) {
   if (sqrt_encoded > 0.5) {
      return sampled * sampled;
   }

   return pow(max(sampled, 0.0), 2.2);
}

static inline float3 sample_linear(texture2d<float> source, sampler s, float2 uv, float sqrt_encoded) {
   float3 sampled = source.sample(s, uv).rgb;
   return decode_to_linear(sampled, sqrt_encoded);
}

// Roblox uses reversed-Z: 1 at the near plane, 0 at the far plane. Measured from
// /tmp/prismshade_depth.txt, where the sky reads exactly 0 and near geometry
// reads the larger values.
static inline float linearize_depth(float d, float near_plane, float far_plane) {
   return (near_plane * far_plane) / (near_plane + d * (far_plane - near_plane));
}

constexpr sampler g_linear_sampler(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
constexpr sampler g_depth_sampler(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
constexpr sampler g_point_sampler(mag_filter::nearest, min_filter::nearest, address::clamp_to_edge);
constexpr sampler g_trilinear_sampler(mag_filter::linear, min_filter::linear, mip_filter::linear, address::clamp_to_edge);
constexpr sampler g_point_mip_sampler(mag_filter::nearest, min_filter::nearest, mip_filter::nearest, address::clamp_to_edge);

constant float2 g_ssr_resolve_offsets[8] = {
   float2(-1.0, -1.0), float2(0.0, -1.0), float2(1.0, -1.0),
   float2(-1.0,  0.0),                    float2(1.0,  0.0),
   float2(-1.0,  1.0), float2(0.0,  1.0), float2(1.0,  1.0)
};


// ReShade-style tables are authored against an sRGB backbuffer, and sRGB is not
// a pure 2.2 power: the linear segment near black is where the difference shows.
