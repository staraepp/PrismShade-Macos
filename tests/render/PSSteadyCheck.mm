#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <chrono>
#include <cmath>
#include <cstdio>
#include <string>
#include <thread>
#include <vector>

#include "PSSteady.h"

// Steady effects on the machine's GPU, on frames made here: a slanted floor on the left and a
// nearer wall on the right, with reversed-Z depth and no far plane, and a darkening like an
// ambient occlusion effect's that only the floor gets. Dithered with an 8x8 Bayer pattern, the
// darkening must come out even, keep its average, keep the surface detail underneath, and not
// leak onto the wall. Dithered over 4x4 like qUINT MXAO, with a thin contact shadow across it, a
// four-pixel run must even out the dither and keep more of the shadow than an eight-pixel one.
// Over time, with the camera still, random noise must drop further; with the
// camera moving, a darkened square must not leave a trail where it was.

namespace {

int g_failures = 0;

constexpr int kWidth = 256;
constexpr int kHeight = 128;
constexpr int kEdge = 128;
constexpr float kNear = 0.1f;
constexpr size_t kPixels = static_cast<size_t>(kWidth * kHeight);

size_t index_of(int x, int y) {
   return static_cast<size_t>(y * kWidth + x);
}

void expect(bool condition, const std::string &message) {
   if (condition) {
      return;
   }

   std::fprintf(stderr, "FAIL: %s\n", message.c_str());
   g_failures++;
}

struct Image {
   std::vector<float> rgb = std::vector<float>(kPixels * 3, 0.0f);

   float *at(int x, int y) {
      return &rgb[index_of(x, y) * 3];
   }
};

int bayer(int x, int y) {
   int value = 0;

   for (int bit = 0; bit < 3; bit++) {
      int xb = (x >> bit) & 1;
      int yb = (y >> bit) & 1;

      value |= ((xb ^ yb) << (2 * (2 - bit) + 1)) | (yb << (2 * (2 - bit)));
   }

   return value;
}

float noise(int x, int y, int frame) {
   uint32_t h = static_cast<uint32_t>(x) * 374761393u + static_cast<uint32_t>(y) * 668265263u
      + static_cast<uint32_t>(frame) * 2147483647u;

   h = (h ^ (h >> 13)) * 1274126177u;

   return static_cast<float>((h ^ (h >> 16)) & 0xffff) / 65535.0f;
}

// The floor's distance grows down the image; the wall is nearer and flat.
float floor_distance(int y) {
   return 6.0f + 0.08f * static_cast<float>(y);
}

float depth_value(int x, int y) {
   return kNear / (x < kEdge ? floor_distance(y) : 3.0f);
}

Image base_image() {
   Image image;

   for (int y = 0; y < kHeight; y++) {
      for (int x = 0; x < kWidth; x++) {
         float detail = 1.0f + 0.15f * static_cast<float>(((x / 2) + (y / 2)) % 2);
         float *pixel = image.at(x, y);

         pixel[0] = (0.45f + 0.15f * std::sin(static_cast<float>(x) * 0.05f)) * detail;
         pixel[1] = 0.4f * detail;
         pixel[2] = 0.3f * detail;
      }
   }

   return image;
}

Image darkened(const Image &base, const std::vector<float> &amount) {
   Image image = base;

   for (size_t index = 0; index < kPixels; index++) {
      for (size_t channel = 0; channel < 3; channel++) {
         image.rgb[index * 3 + channel] *= 1.0f - amount[index];
      }
   }

   return image;
}

struct Gpu {
   id<MTLDevice> device = nil;
   id<MTLCommandQueue> queue = nil;
   id<MTLTexture> scene = nil;
   id<MTLTexture> depth = nil;
   id<MTLBuffer> readback = nil;
};

void upload(Gpu &gpu, const Image &image) {
   std::vector<uint8_t> bytes(kPixels * 4);

   for (size_t index = 0; index < kPixels; index++) {
      for (size_t channel = 0; channel < 3; channel++) {
         float value = std::fmin(std::fmax(image.rgb[index * 3 + channel], 0.0f), 1.0f);

         bytes[index * 4 + channel] = static_cast<uint8_t>(std::lround(value * 255.0f));
      }

      bytes[index * 4 + 3] = 255;
   }

   [gpu.scene replaceRegion:MTLRegionMake2D(0, 0, kWidth, kHeight) mipmapLevel:0 withBytes:bytes.data()
                bytesPerRow:kWidth * 4];
}

void upload_depth(Gpu &gpu, const std::vector<float> &values) {
   [gpu.depth replaceRegion:MTLRegionMake2D(0, 0, kWidth, kHeight) mipmapLevel:0 withBytes:values.data()
                bytesPerRow:kWidth * sizeof(float)];
}

Image download(Gpu &gpu) {
   Image image;
   const uint8_t *bytes = static_cast<const uint8_t *>(gpu.readback.contents);

   for (size_t index = 0; index < kPixels; index++) {
      for (size_t channel = 0; channel < 3; channel++) {
         image.rgb[index * 3 + channel] = static_cast<float>(bytes[index * 4 + channel]) / 255.0f;
      }
   }

   return image;
}

// Runs one frame: `before` is the image before the effect, `after` the image it left.
Image run_frame(Gpu &gpu, PSSteady *steady, const Image &before, const Image &after, const PSFrameCamera &camera,
                PSSteadyVerdict *verdict, uint32_t pattern_pixels = 8) {
   upload(gpu, before);

   id<MTLCommandBuffer> command_buffer = [gpu.queue commandBuffer];
   bool began = ps_steady_begin(steady, command_buffer, gpu.scene, 0, 1);
   [command_buffer commit];
   [command_buffer waitUntilCompleted];

   expect(began, "the image before the effect is kept");
   upload(gpu, after);

   command_buffer = [gpu.queue commandBuffer];
   *verdict = ps_steady_finish(steady, command_buffer, gpu.scene, gpu.depth, camera, 0, pattern_pixels);

   id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];
   [blit copyFromTexture:gpu.scene sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
              sourceSize:MTLSizeMake(kWidth, kHeight, 1) toBuffer:gpu.readback destinationOffset:0
      destinationBytesPerRow:kWidth * 4 destinationBytesPerImage:kWidth * kHeight * 4];
   [blit endEncoding];
   [command_buffer commit];
   [command_buffer waitUntilCompleted];

   return download(gpu);
}

// Root mean square difference over x in [x0, x1) and y in [y0, y1).
double rms(Image &a, Image &b, int x0, int x1, int y0, int y1) {
   double sum = 0.0;
   int count = 0;

   for (int y = y0; y < y1; y++) {
      for (int x = x0; x < x1; x++) {
         for (int channel = 0; channel < 3; channel++) {
            double difference = a.at(x, y)[channel] - b.at(x, y)[channel];

            sum += difference * difference;
            count++;
         }
      }
   }

   return std::sqrt(sum / count);
}

double largest(Image &a, Image &b, int x0, int x1, int y0, int y1) {
   double most = 0.0;

   for (int y = y0; y < y1; y++) {
      for (int x = x0; x < x1; x++) {
         for (int channel = 0; channel < 3; channel++) {
            most = std::fmax(most, std::fabs(a.at(x, y)[channel] - b.at(x, y)[channel]));
         }
      }
   }

   return most;
}

PSFrameCamera camera_at(float x) {
   PSFrameCamera camera = {};
   float rows[12] = {1.0f, 0.0f, 0.0f, -x, 0.0f, 1.0f, 0.0f, 0.0f, 0.0f, 0.0f, 1.0f, 0.0f};

   camera.valid = true;
   std::copy(rows, rows + 12, camera.worldToView);
   camera.projectionX = 1.0f;
   camera.projectionY = 2.0f;
   camera.nearPlane = kNear;
   camera.verticalFovRadians = 2.0f * std::atan(0.5f);
   camera.aspect = 2.0f;

   return camera;
}

void check_spatial(Gpu &gpu, PSSteady *steady) {
   std::vector<float> depth(kPixels);
   std::vector<float> dithered(kPixels, 0.0f);
   std::vector<float> even(kPixels, 0.0f);

   for (int y = 0; y < kHeight; y++) {
      for (int x = 0; x < kWidth; x++) {
         depth[index_of(x, y)] = depth_value(x, y);

         if (x < kEdge) {
            dithered[index_of(x, y)] = 0.3f + 0.4f * (static_cast<float>(bayer(x, y)) / 63.0f - 0.5f);
            even[index_of(x, y)] = 0.3f;
         }
      }
   }

   upload_depth(gpu, depth);
   ps_steady_reset(steady);

   Image base = base_image();
   Image noisy = darkened(base, dithered);
   Image wanted = darkened(base, even);
   PSSteadyVerdict verdict = PSSteadyVerdict::skipped;
   Image steadied = run_frame(gpu, steady, base, noisy, PSFrameCamera(), &verdict);

   double noisy_error = rms(noisy, wanted, 8, kEdge - 8, 8, kHeight - 8);
   double steadied_error = rms(steadied, wanted, 8, kEdge - 8, 8, kHeight - 8);
   double near_edge = largest(steadied, wanted, kEdge - 8, kEdge, 8, kHeight - 8);
   double leaked = largest(steadied, base, kEdge, kEdge + 8, 0, kHeight);

   std::printf("dithered darkening: %.4f from even before, %.4f after; %.4f by the edge; wall changed %.4f\n",
               noisy_error, steadied_error, near_edge, leaked);

   expect(verdict == PSSteadyVerdict::spatial, "without a camera the frame is smoothed in the image only");
   expect(noisy_error > 0.03, "the dithered darkening is visibly uneven");
   expect(steadied_error < noisy_error * 0.15, "smoothing takes out most of the dither");
   expect(near_edge < 0.035, "the floor by the wall keeps its darkening");
   expect(leaked <= 2.5 / 255.0, "none of the floor's darkening reaches the wall");
}

// How much more the columns from x0 to x1 are darkened than the floor from 16 to 48, against `base`.
double extra_darkening(Image &image, Image &base, int x0, int x1) {
   auto darkening = [&image, &base](int from, int to) {
      double sum = 0.0;
      int count = 0;

      for (int y = 8; y < kHeight - 8; y++) {
         for (int x = from; x < to; x++) {
            sum += 1.0 - image.at(x, y)[1] / base.at(x, y)[1];
            count++;
         }
      }

      return sum / count;
   };

   return darkening(x0, x1) - darkening(16, 48);
}

void check_narrow_pattern(Gpu &gpu, PSSteady *steady) {
   constexpr int kLineStart = 80;
   constexpr int kLineEnd = 82;
   std::vector<float> depth(kPixels);
   std::vector<float> jittered(kPixels, 0.0f);
   std::vector<float> even(kPixels, 0.0f);

   for (int y = 0; y < kHeight; y++) {
      for (int x = 0; x < kEdge; x++) {
         bool on_line = x >= kLineStart && x < kLineEnd;
         float line = on_line ? 0.4f : 0.0f;
         float jitter = static_cast<float>(x % 4) / 16.0f + static_cast<float>(y % 4) / 4.0f + 1.0f / 16.0f - 0.5f;

         jittered[index_of(x, y)] = 0.2f + 0.3f * jitter + line;
         even[index_of(x, y)] = 0.2f + line;
      }

      for (int x = 0; x < kWidth; x++) {
         depth[index_of(x, y)] = depth_value(x, y);
      }
   }

   upload_depth(gpu, depth);

   Image base = base_image();
   Image noisy = darkened(base, jittered);
   Image wanted = darkened(base, even);
   PSSteadyVerdict verdict = PSSteadyVerdict::skipped;

   ps_steady_reset(steady);
   Image four = run_frame(gpu, steady, base, noisy, PSFrameCamera(), &verdict, 4);
   ps_steady_reset(steady);
   Image eight = run_frame(gpu, steady, base, noisy, PSFrameCamera(), &verdict, 8);

   double noisy_error = rms(noisy, wanted, 16, 48, 8, kHeight - 8);
   double four_error = rms(four, wanted, 16, 48, 8, kHeight - 8);
   double wanted_line = extra_darkening(wanted, base, kLineStart, kLineEnd);
   double four_line = extra_darkening(four, base, kLineStart, kLineEnd) / wanted_line;
   double eight_line = extra_darkening(eight, base, kLineStart, kLineEnd) / wanted_line;

   std::printf("4x4 jitter: %.4f from even before, %.4f after; contact shadow kept %.2f over four pixels, "
               "%.2f over eight\n",
               noisy_error, four_error, four_line, eight_line);

   expect(noisy_error > 0.02, "the 4x4 jitter is visibly uneven");
   expect(four_error < noisy_error * 0.2, "a four-pixel run takes out most of the 4x4 jitter");
   expect(four_line > 0.4, "a four-pixel run keeps much of a two-pixel contact shadow");
   expect(four_line > eight_line * 1.6, "a four-pixel run keeps more of the shadow than an eight-pixel one");
}

void check_over_time(Gpu &gpu, PSSteady *steady) {
   std::vector<float> depth(kPixels);

   for (int y = 0; y < kHeight; y++) {
      for (int x = 0; x < kWidth; x++) {
         depth[index_of(x, y)] = depth_value(x, y);
      }
   }

   upload_depth(gpu, depth);

   Image base = base_image();
   std::vector<float> even(kPixels, 0.0f);

   for (int y = 0; y < kHeight; y++) {
      for (int x = 0; x < kEdge; x++) {
         even[index_of(x, y)] = 0.3f;
      }
   }

   Image wanted = darkened(base, even);
   double errors[2] = {0.0, 0.0};
   PSSteadyVerdict last = PSSteadyVerdict::skipped;

   for (int pass = 0; pass < 2; pass++) {
      bool uses_camera = pass == 1;

      ps_steady_reset(steady);

      for (int frame = 0; frame < 10; frame++) {
         std::vector<float> amount(kPixels, 0.0f);

         for (int y = 0; y < kHeight; y++) {
            for (int x = 0; x < kEdge; x++) {
               amount[index_of(x, y)] = 0.3f + 0.5f * (noise(x, y, frame) - 0.5f);
            }
         }

         PSFrameCamera camera = uses_camera ? camera_at(0.0f) : PSFrameCamera();
         Image steadied = run_frame(gpu, steady, base, darkened(base, amount), camera, &last);

         errors[pass] = rms(steadied, wanted, 8, kEdge - 8, 8, kHeight - 8);
      }
   }

   std::printf("random darkening, ten frames: %.4f in the image only, %.4f over time\n", errors[0], errors[1]);

   expect(last == PSSteadyVerdict::over_time, "with a camera, frames after the first are smoothed over time");
   expect(errors[1] < errors[0] * 0.75, "smoothing over time takes out more of the noise");
}

// A wall facing the camera at distance 10 with a darkened square on it whose darkening ramps
// from left to right across the wall. The camera moves right, so the square moves left on screen.
std::vector<float> square_on_wall(float camera_x) {
   std::vector<float> amount(kPixels, 0.0f);

   for (int y = 0; y < kHeight; y++) {
      for (int x = 0; x < kWidth; x++) {
         float ndc_x = (static_cast<float>(x) + 0.5f) / kWidth * 2.0f - 1.0f;
         float world_x = ndc_x * 10.0f + camera_x;
         bool inside = std::fabs(world_x) < 1.5f && y > 32 && y < 96;

         amount[index_of(x, y)] = inside ? 0.25f + 0.08f * world_x : 0.0f;
      }
   }

   return amount;
}

void check_moving_camera(Gpu &gpu, PSSteady *steady) {
   std::vector<float> depth(kPixels, kNear / 10.0f);

   upload_depth(gpu, depth);

   Image base = base_image();
   double lags[2] = {0.0, 0.0};
   double trails[2] = {0.0, 0.0};
   PSSteadyVerdict last = PSSteadyVerdict::skipped;
   constexpr int kFrames = 8;
   constexpr float kStep = 0.5f;
   float final_x = kStep * static_cast<float>(kFrames - 1);

   // At the last pose the square spans pixels 64 to 102 and earlier poses lay to the right of
   // it, so pixels 112 to 140 held the square before and hold only the wall now.
   for (int pass = 0; pass < 2; pass++) {
      bool reprojects = pass == 1;

      ps_steady_reset(steady);

      Image steadied;

      for (int frame = 0; frame < kFrames; frame++) {
         float camera_x = kStep * static_cast<float>(frame);
         // Told the camera stayed put, history is read at the same pixel: the known-bad way.
         PSFrameCamera camera = camera_at(reprojects ? camera_x : 0.0f);

         steadied = run_frame(gpu, steady, base, darkened(base, square_on_wall(camera_x)), camera, &last);
      }

      Image wanted = darkened(base, square_on_wall(final_x));

      lags[pass] = rms(steadied, wanted, 72, 94, 40, 88);
      trails[pass] = largest(steadied, base, 112, 140, 40, 88);
   }

   std::printf("moving camera: inside the square %.4f off told nothing moved, %.4f reprojected; "
               "where it was %.4f and %.4f\n",
               lags[0], lags[1], trails[0], trails[1]);

   expect(last == PSSteadyVerdict::over_time, "frames after the first are smoothed over time");
   expect(lags[0] > 0.004, "history read at the same pixel lags behind the ramp");
   expect(lags[1] < lags[0] * 0.5, "reprojected history follows the ramp");
   expect(trails[1] <= 2.5 / 255.0, "reprojected history leaves no trail");
}

}  // namespace

int main() {
   @autoreleasepool {
      Gpu gpu;

      gpu.device = MTLCreateSystemDefaultDevice();

      if (gpu.device == nil) {
         std::printf("no Metal device; steady effects checks skipped\n");

         return 0;
      }

      gpu.queue = [gpu.device newCommandQueue];

      MTLTextureDescriptor *scene = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                       width:kWidth
                                                                                      height:kHeight
                                                                                   mipmapped:NO];
      scene.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
      scene.storageMode = MTLStorageModeManaged;
      gpu.scene = [gpu.device newTextureWithDescriptor:scene];

      MTLTextureDescriptor *depth = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                                                                       width:kWidth
                                                                                      height:kHeight
                                                                                   mipmapped:NO];
      depth.usage = MTLTextureUsageShaderRead;
      depth.storageMode = MTLStorageModeManaged;
      gpu.depth = [gpu.device newTextureWithDescriptor:depth];
      gpu.readback = [gpu.device newBufferWithLength:kWidth * kHeight * 4 options:MTLResourceStorageModeShared];

      PSSteady *steady = ps_steady_create(gpu.device);
      auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(30);

      while (!ps_steady_ready(steady, MTLPixelFormatBGRA8Unorm) && ps_steady_problem(steady).empty()
             && std::chrono::steady_clock::now() < deadline) {
         std::this_thread::sleep_for(std::chrono::milliseconds(10));
      }

      std::string problem = ps_steady_problem(steady);

      expect(problem.empty(), "the smoothing kernels build: " + problem);
      expect(ps_steady_ready(steady, MTLPixelFormatBGRA8Unorm), "the smoothing passes are ready");

      if (g_failures == 0) {
         check_spatial(gpu, steady);
         check_narrow_pattern(gpu, steady);
         check_over_time(gpu, steady);
         check_moving_camera(gpu, steady);
      }

      ps_steady_destroy(steady);
   }

   if (g_failures != 0) {
      std::fprintf(stderr, "%d steady effects checks failed\n", g_failures);

      return 1;
   }

   std::printf("steady effects checks passed\n");

   return 0;
}
