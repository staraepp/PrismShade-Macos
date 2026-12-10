fragment float4 prismshade_ao_prepare(VertexOut in [[stage_in]],
                                   texture2d<float> source [[texture(0)]],
                                   depth2d<float> depth_tex [[texture(1)]],
                                   constant PSParams &p [[buffer(0)]]) {
   float near_plane = max(p.depthNear, 1e-3);
   float far_plane = max(p.depthFar, near_plane + 1.0);

   // Nearest-surface depth, not a filtered average. At quarter scale a linear
   // fetch averages ~16 full-res depths and manufactures phantom surfaces
   // across every silhouette. Reversed-Z: sky reads 0.0 and near geometry
   // reads larger values, so nearest-camera is the MAX raw depth, which
   // linearizes to the MIN view z.
   float4 raw_quad = depth_tex.gather(g_depth_sampler, in.uv);
   float raw = max(max(raw_quad.x, raw_quad.y), max(raw_quad.z, raw_quad.w));
   float linear_z = linearize_depth(raw, near_plane, far_plane);

   float3 color = sample_linear(source, g_linear_sampler, in.uv, p.sqrtEncoded);

   return float4(color, linear_z);
}

// SSR needs a conservative source footprint and coherent color/depth. The AO
// prepare selects depth independently from center color, which is acceptable
// for a soft gather but makes moving silhouettes poison reflection hits. This
// pass selects both values from the same nearest-camera source texel.
//
// Depth additionally lands in its own R16Float attachment: the march touches
// depth dozens of times per pixel and color exactly once at the hit, so the
// hot fetches ride a 2-byte texel instead of the 8-byte pack.
struct SSRPrepareOut {
   float4 pack [[color(0)]];
   float depth [[color(1)]];
};

struct SSRPrepareArgs {
   float2 outputSize;
   float2 padding;
};

fragment SSRPrepareOut prismshade_ssr_prepare(VertexOut in [[stage_in]],
                                           texture2d<float> source [[texture(0)]],
                                           depth2d<float> depth_tex [[texture(1)]],
                                           constant PSParams &p [[buffer(0)]],
                                           constant SSRPrepareArgs &args [[buffer(1)]]) {
   uint2 source_size = uint2(source.get_width(), source.get_height());
   uint2 output_size = max(uint2(args.outputSize), uint2(1));
   uint2 output_pixel = uint2(in.position.xy);

   float2 source_per_output = float2(source_size) / float2(output_size);
   float2 source_min_f = float2(output_pixel) * source_per_output;
   float2 source_max_f = float2(output_pixel + 1) * source_per_output;
   uint2 source_min = uint2(floor(source_min_f));
   uint2 source_max = uint2(ceil(source_max_f));

   source_min = min(source_min, source_size - 1);
   source_max = min(max(source_max, source_min + 1), source_size);

   float best_raw = -1.0;
   uint2 best_pixel = source_min;

   for (uint y = source_min.y; y < source_max.y; y++) {
      for (uint x = source_min.x; x < source_max.x; x++) {
         uint2 source_pixel = uint2(x, y);
         float raw_depth = depth_tex.read(source_pixel);
         bool is_nearer = raw_depth > best_raw;

         if (is_nearer) {
            best_raw = raw_depth;
            best_pixel = source_pixel;
         }
      }
   }

   float3 best_color = decode_to_linear(source.read(best_pixel).rgb, p.sqrtEncoded);

   float near_plane = max(p.depthNear, 1e-3);
   float far_plane = max(p.depthFar, near_plane + 1.0);
   float linear_z = linearize_depth(max(best_raw, 0.0), near_plane, far_plane);

   SSRPrepareOut output;
   output.pack = float4(best_color, linear_z);
   output.depth = linear_z;
   return output;
}

// GI variant of the AO prepare: identical nearest-camera depth selection and
// color, with depth additionally landing in an R16Float attachment. The
// gather's dozens of depth taps then ride 2-byte texels while the pack keeps
// its mip chain for color alone. Depth is always fetched at lod 0 (a
// mip-averaged depth across a silhouette describes no surface that exists),
// so the depth attachment needs no mips at all.
fragment SSRPrepareOut prismshade_gi_prepare(VertexOut in [[stage_in]],
                                          texture2d<float> source [[texture(0)]],
                                          depth2d<float> depth_tex [[texture(1)]],
                                          constant PSParams &p [[buffer(0)]]) {
   float near_plane = max(p.depthNear, 1e-3);
   float far_plane = max(p.depthFar, near_plane + 1.0);

   float4 raw_quad = depth_tex.gather(g_depth_sampler, in.uv);
   float raw = max(max(raw_quad.x, raw_quad.y), max(raw_quad.z, raw_quad.w));
   float linear_z = linearize_depth(raw, near_plane, far_plane);

   float3 color = sample_linear(source, g_linear_sampler, in.uv, p.sqrtEncoded);

   SSRPrepareOut output;
   output.pack = float4(color, linear_z);
   output.depth = linear_z;
   return output;
}

// Each Hi-Z texel carries the nearest linear depth in its 2x2 parent region.
// The trace can safely take large steps in front of this conservative surface
// and descend when it approaches geometry. The chain is depth-only: the march
// never samples color above mip 0, so the pyramid reduces the R16Float depth
// attachment rather than dragging the full pack through every level.
fragment float prismshade_ssr_hiz_downsample(VertexOut in [[stage_in]],
                                          texture2d<float> parent [[texture(0)]]) {
   uint2 parent_size = uint2(parent.get_width(), parent.get_height());
   uint2 output_size = max(parent_size / 2, uint2(1));
   uint2 output_pixel = uint2(in.position.xy);
   float2 parent_per_output = float2(parent_size) / float2(output_size);
   uint2 source_min = uint2(floor(float2(output_pixel) * parent_per_output));
   uint2 source_max = uint2(ceil(float2(output_pixel + 1) * parent_per_output));
   source_max = min(max(source_max, source_min + 1), parent_size);

   float nearest = parent.read(source_min).r;

   for (uint y = source_min.y; y < source_max.y; y++) {
      for (uint x = source_min.x; x < source_max.x; x++) {
         uint2 tap_pixel = uint2(x, y);
         nearest = min(nearest, parent.read(tap_pixel).r);
      }
   }

   return nearest;
}
