#include <metal_stdlib>
using namespace metal;

#ifndef NR_HIDDEN
#define NR_HIDDEN 64
#endif

constant uint kNeuralInputs = 16;
constant uint kNeuralHidden = NR_HIDDEN;
constant uint kNeuralFirstBias = kNeuralInputs * kNeuralHidden;
constant uint kNeuralSecondWeight = kNeuralFirstBias + kNeuralHidden;
constant uint kNeuralSecondBias = kNeuralSecondWeight + kNeuralHidden * kNeuralHidden;
constant uint kNeuralOutputWeight = kNeuralSecondBias + kNeuralHidden;
constant uint kNeuralOutputBias = kNeuralOutputWeight + kNeuralHidden * 3;

// Must stay field-for-field identical with PSNeuralUniforms in PSNeuralEffect.mm.
struct PSNeuralUniforms {
   float cameraToWorld[12];
   float previousWorldToView[12];
   float projection[4];
   float previousProjection[4];
   float material[4];
   float temporal[4];
   uint sizes[4];
   uint flags[4];
};

constant float3 kNeuralPositionMin = float3(-2.0, 0.0, -2.0);
constant float3 kNeuralPositionMax = float3(2.0, 0.35, 2.0);
constant float kNeuralPositionScale = 6.0;
constant float3 kNeuralLightPosition = float3(-3.0, 6.0, 3.0);
constant float kNeuralRoughnessMin = 0.08;
constant float kNeuralRoughnessMax = 0.6;
constant float kNeuralMetallicMax = 0.9;

static inline float3 neural_view_position(float2 uv, float z, float2 projection) {
   float2 ndc = uv * 2.0 - 1.0;
   ndc.y = -ndc.y;
   return float3(ndc * projection * z, z);
}

static inline float3 neural_world_position(float3 view, constant float *cameraToWorld) {
   return float3(dot(float3(cameraToWorld[0], cameraToWorld[1], cameraToWorld[2]), view) + cameraToWorld[3],
                  dot(float3(cameraToWorld[4], cameraToWorld[5], cameraToWorld[6]), view) + cameraToWorld[7],
                  dot(float3(cameraToWorld[8], cameraToWorld[9], cameraToWorld[10]), view) + cameraToWorld[11]);
}

static inline float3 neural_world_direction(float3 view, constant float *cameraToWorld) {
   return normalize(float3(dot(float3(cameraToWorld[0], cameraToWorld[1], cameraToWorld[2]), view),
                     dot(float3(cameraToWorld[4], cameraToWorld[5], cameraToWorld[6]), view),
                     dot(float3(cameraToWorld[8], cameraToWorld[9], cameraToWorld[10]), view)));
}

static inline float neural_linear_depth(float2 uv, depth2d<float> depth, float nearPlane, float farPlane) {
   float raw = depth.sample(g_point_sampler, uv);
   return linearize_depth(raw, nearPlane, farPlane);
}

static inline float3 neural_reconstruct_normal(float2 uv, float centerZ, float2 texel,
                                    depth2d<float> depth, float2 projection,
                                    float nearPlane, float farPlane) {
   float leftZ = neural_linear_depth(uv - float2(texel.x, 0.0), depth, nearPlane, farPlane);
   float rightZ = neural_linear_depth(uv + float2(texel.x, 0.0), depth, nearPlane, farPlane);
   float upZ = neural_linear_depth(uv - float2(0.0, texel.y), depth, nearPlane, farPlane);
   float downZ = neural_linear_depth(uv + float2(0.0, texel.y), depth, nearPlane, farPlane);
   float3 center = neural_view_position(uv, centerZ, projection);
   float3 left = neural_view_position(uv - float2(texel.x, 0.0), leftZ, projection);
   float3 right = neural_view_position(uv + float2(texel.x, 0.0), rightZ, projection);
   float3 up = neural_view_position(uv - float2(0.0, texel.y), upZ, projection);
   float3 down = neural_view_position(uv + float2(0.0, texel.y), downZ, projection);
   float3 horizontal = abs(leftZ - centerZ) < abs(rightZ - centerZ) ? center - left : right - center;
   float3 vertical = abs(upZ - centerZ) < abs(downZ - centerZ) ? center - up : down - center;
   float maxEdge = max(centerZ * 0.15, 0.3);
   if (min(abs(leftZ - centerZ), abs(rightZ - centerZ)) > maxEdge) {
      horizontal = float3(projection.x * centerZ * texel.x * 2.0, 0.0, 0.0);
   }
   if (min(abs(upZ - centerZ), abs(downZ - centerZ)) > maxEdge) {
      vertical = float3(0.0, projection.y * centerZ * texel.y * 2.0, 0.0);
   }
   float3 normal = cross(horizontal, vertical);
   float lengthSquared = dot(normal, normal);
   return lengthSquared > 1.0e-12 ? normal * rsqrt(lengthSquared) : float3(0.0, 0.0, 1.0);
}

static inline float neural_range_violation(float value, float minimum, float maximum) {
   return max(max(minimum - value, value - maximum), 0.0);
}

kernel void ps_neural_prepare(texture2d<float, access::sample> source [[texture(0)]],
                              depth2d<float> depth [[texture(1)]],
                              texture2d<float, access::sample> visibility [[texture(2)]],
                              texture2d<float, access::write> lowDepth [[texture(3)]],
                              constant PSNeuralUniforms &u [[buffer(0)]],
                              device float *features [[buffer(1)]],
                              device atomic_uint *stats [[buffer(2)]],
                              uint2 pixel [[thread_position_in_grid]]) {
   uint width = u.sizes[0];
   uint height = u.sizes[1];
   if (pixel.x >= width || pixel.y >= height) {
      return;
   }

   uint index = pixel.y * width + pixel.x;
   uint featureBase = index * kNeuralInputs;
   float2 uv = (float2(pixel) + 0.5) / float2(width, height);
   float2 fullSize = float2(u.sizes[2], u.sizes[3]);
   float2 fullTexel = 1.0 / max(fullSize, float2(1.0));
   float2 source_uv = (floor(uv * fullSize) + 0.5) * fullTexel;
   float nearPlane = max(u.projection[2], 1.0e-3);
   float farPlane = max(u.projection[3], nearPlane + 1.0);
   float rawDepth = depth.sample(g_point_sampler, source_uv);
   bool sky = rawDepth <= 0.0;
   lowDepth.write(sky ? 0.0 : linearize_depth(rawDepth, nearPlane, farPlane), pixel);

   for (uint feature = 0; feature < kNeuralInputs; feature++) {
      features[featureBase + feature] = 0.0;
   }

   if (sky) {
      features[featureBase + 15] = NAN;
      atomic_fetch_add_explicit(&stats[2], 1u, memory_order_relaxed);
      return;
   }

   float centerZ = linearize_depth(rawDepth, nearPlane, farPlane);
   float3 viewPosition = neural_view_position(source_uv, centerZ, float2(u.projection[0], u.projection[1]));
   float3 worldPosition = neural_world_position(viewPosition, u.cameraToWorld);
   float3 cameraPosition = float3(u.cameraToWorld[3], u.cameraToWorld[7], u.cameraToWorld[11]);
   float3 viewNormal = neural_reconstruct_normal(source_uv, centerZ, fullTexel, depth,
                                                   float2(u.projection[0], u.projection[1]), nearPlane, farPlane);
   float3 worldNormal = neural_world_direction(viewNormal, u.cameraToWorld);
   float3 viewDirection = normalize(cameraPosition - worldPosition);
   if (dot(worldNormal, viewDirection) < 0.0) {
      worldNormal = -worldNormal;
   }

   float3 sampled = source.sample(g_point_sampler, source_uv).rgb;
   float3 linearColor = u.flags[3] > 0.5 ? sampled * sampled : pow(max(sampled, 0.0), float3(2.2));
   float visibilityValue = u.flags[1] > 0.5 ? visibility.sample(g_point_sampler, source_uv).a : 1.0;
   visibilityValue = clamp(visibilityValue, 0.0, 1.0);
   float3 lightDirection = normalize(kNeuralLightPosition - worldPosition);
   float ndl = max(dot(worldNormal, lightDirection), 0.0);
   float albedoDivisor = max(0.16 + 0.92 * ndl * visibilityValue, 0.05);
   float3 estimatedAlbedo = linearColor / albedoDivisor;
   float3 albedo = clamp(estimatedAlbedo, float3(0.0), float3(1.0));
   float roughness = clamp(u.material[0], kNeuralRoughnessMin, kNeuralRoughnessMax);
   float metallic = clamp(u.material[1], 0.0, kNeuralMetallicMax);
   float3 normalizedPosition = worldPosition / kNeuralPositionScale;
   float3 localPosition = clamp(normalizedPosition, kNeuralPositionMin, kNeuralPositionMax);
   float positionViolation = neural_range_violation(normalizedPosition.x,
                                                       kNeuralPositionMin.x, kNeuralPositionMax.x)
       + neural_range_violation(normalizedPosition.y, kNeuralPositionMin.y, kNeuralPositionMax.y)
       + neural_range_violation(normalizedPosition.z, kNeuralPositionMin.z, kNeuralPositionMax.z);
   float normalViolation = abs(length(worldNormal) - 1.0);
   float viewViolation = abs(length(viewDirection) - 1.0);
   float materialViolation = neural_range_violation(u.material[0], kNeuralRoughnessMin, kNeuralRoughnessMax)
       + neural_range_violation(u.material[1], 0.0, kNeuralMetallicMax);
   float albedoViolation = neural_range_violation(estimatedAlbedo.x, 0.0, 1.0)
       + neural_range_violation(estimatedAlbedo.y, 0.0, 1.0)
       + neural_range_violation(estimatedAlbedo.z, 0.0, 1.0);
   float violation = positionViolation + normalViolation + viewViolation
       + materialViolation + albedoViolation;
   bool rejected = u.material[3] > 0.5 && violation > 0.05;

   if (positionViolation > 0.0) {
      atomic_fetch_add_explicit(&stats[3], 1u, memory_order_relaxed);
   }
   if (albedoViolation > 0.0) {
      atomic_fetch_add_explicit(&stats[4], 1u, memory_order_relaxed);
   }
   if (materialViolation > 0.0) {
      atomic_fetch_add_explicit(&stats[5], 1u, memory_order_relaxed);
   }
   if (normalViolation + viewViolation > 0.0) {
      atomic_fetch_add_explicit(&stats[6], 1u, memory_order_relaxed);
   }

   float values[kNeuralInputs] = {
      localPosition.x, localPosition.y, localPosition.z,
      worldNormal.x, worldNormal.y, worldNormal.z,
      viewDirection.x, viewDirection.y, viewDirection.z,
      albedo.x, albedo.y, albedo.z,
      roughness, metallic, visibilityValue, ndl
   };

   for (uint feature = 0; feature < kNeuralInputs; feature++) {
      features[featureBase + feature] = rejected ? NAN : values[feature];
   }

   if (rejected) {
      atomic_fetch_add_explicit(&stats[1], 1u, memory_order_relaxed);
   } else {
      atomic_fetch_add_explicit(&stats[0], 1u, memory_order_relaxed);
   }
}

kernel void ps_neural_infer(device const float *features [[buffer(0)]],
                     constant half *weights [[buffer(1)]],
                     texture2d<half, access::write> output [[texture(0)]],
                     uint2 pixel [[thread_position_in_grid]]) {
   if (pixel.x >= output.get_width() || pixel.y >= output.get_height()) {
      return;
   }

   uint base = (pixel.y * output.get_width() + pixel.x) * kNeuralInputs;
   bool valid = true;
   for (uint feature = 0; feature < kNeuralInputs; feature++) {
      valid = valid && isfinite(features[base + feature]);
   }
   if (!valid) {
      output.write(half4(0.0, 0.0, 0.0, 0.0), pixel);
      return;
   }

   half first[kNeuralHidden];
   half second[kNeuralHidden];
   for (uint out = 0; out < kNeuralHidden; out++) {
      float sum = float(weights[kNeuralFirstBias + out]);
      for (uint in = 0; in < kNeuralInputs; in += 4) {
         sum += dot(float4(features[base + in], features[base + in + 1],
                              features[base + in + 2], features[base + in + 3]),
                       float4(weights[out * kNeuralInputs + in],
                              weights[out * kNeuralInputs + in + 1],
                              weights[out * kNeuralInputs + in + 2],
                              weights[out * kNeuralInputs + in + 3]));
      }
      first[out] = half(max(sum, 0.0));
   }
   for (uint out = 0; out < kNeuralHidden; out++) {
      float sum = float(weights[kNeuralSecondBias + out]);
      for (uint in = 0; in < kNeuralHidden; in += 4) {
         uint weight = kNeuralSecondWeight + out * kNeuralHidden + in;
         sum += dot(float4(first[in], first[in + 1], first[in + 2], first[in + 3]),
                       float4(weights[weight], weights[weight + 1],
                              weights[weight + 2], weights[weight + 3]));
      }
      second[out] = half(max(sum, 0.0));
   }

   half4 result = half4(0.0, 0.0, 0.0, 1.0);
   for (uint out = 0; out < 3; out++) {
      float sum = float(weights[kNeuralOutputBias + out]);
      for (uint in = 0; in < kNeuralHidden; in += 4) {
         uint weight = kNeuralOutputWeight + out * kNeuralHidden + in;
         sum += dot(float4(second[in], second[in + 1], second[in + 2], second[in + 3]),
                       float4(weights[weight], weights[weight + 1],
                              weights[weight + 2], weights[weight + 3]));
      }
      result[out] = half(sum);
   }
   output.write(result, pixel);
}

kernel void ps_neural_stabilize(texture2d<half, access::read> current [[texture(0)]],
                        texture2d<half, access::sample> history [[texture(1)]],
                        texture2d<float, access::read> depth [[texture(2)]],
                        texture2d<float, access::sample> previousDepth [[texture(3)]],
                        texture2d<half, access::write> output [[texture(4)]],
                        constant PSNeuralUniforms &u [[buffer(0)]],
                        uint2 pixel [[thread_position_in_grid]]) {
   uint width = output.get_width();
   uint height = output.get_height();
   if (pixel.x >= width || pixel.y >= height) {
      return;
   }

   half4 correction = current.read(pixel);
   float z = depth.read(pixel).x;
   if (u.flags[0] == 0 || u.temporal[2] > 0.5 || z <= 0.0 || correction.a <= 0.0) {
      output.write(correction, pixel);
      return;
   }

   float2 uv = (float2(pixel) + 0.5) / float2(width, height);
   float3 viewPosition = neural_view_position(uv, z, float2(u.projection[0], u.projection[1]));
   float3 worldPosition = neural_world_position(viewPosition, u.cameraToWorld);
   float3 previousView = float3(dot(float3(u.previousWorldToView[0], u.previousWorldToView[1],
                                 u.previousWorldToView[2]), worldPosition) + u.previousWorldToView[3],
                                 dot(float3(u.previousWorldToView[4], u.previousWorldToView[5],
                                 u.previousWorldToView[6]), worldPosition) + u.previousWorldToView[7],
                                 dot(float3(u.previousWorldToView[8], u.previousWorldToView[9],
                                 u.previousWorldToView[10]), worldPosition) + u.previousWorldToView[11]);
   if (previousView.z <= 0.0) {
      output.write(correction, pixel);
      return;
   }

   float2 previousNdc = previousView.xy / (float2(u.previousProjection[0], u.previousProjection[1]) * previousView.z);
   float2 previousUv = float2(previousNdc.x * 0.5 + 0.5, 0.5 - previousNdc.y * 0.5);
   if (any(previousUv < 0.0) || any(previousUv >= 1.0) || !all(isfinite(previousUv))) {
      output.write(correction, pixel);
      return;
   }

   constexpr sampler pointSampler(coord::normalized, address::clamp_to_edge, filter::nearest);
   float expectedDepth = previousView.z;
   float oldDepth = previousDepth.sample(pointSampler, previousUv).x;
   if (oldDepth <= 0.0 || abs(oldDepth - expectedDepth) > max(0.05, expectedDepth * 0.012)) {
      output.write(correction, pixel);
      return;
   }

   half4 low = correction;
   half4 high = correction;
   for (int y = -1; y <= 1; y++) {
      for (int x = -1; x <= 1; x++) {
         uint2 neighbor = uint2(clamp(int2(pixel) + int2(x, y), int2(0), int2(width - 1, height - 1)));
         float neighborDepth = depth.read(neighbor).x;
         if (neighborDepth > 0.0 && abs(neighborDepth - z) <= max(0.04, z * 0.01)) {
            half4 value = current.read(neighbor);
            low = min(low, value);
            high = max(high, value);
         }
      }
   }

   half4 previous = clamp(history.sample(pointSampler, previousUv), low, high);
   float historyWeight = u.temporal[1] > 0.5 ? min(u.temporal[0], 0.04) : u.temporal[0];
   output.write(mix(correction, previous, half(clamp(historyWeight, 0.0, 0.95))), pixel);
}
