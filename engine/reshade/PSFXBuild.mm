// Translated from ReShade runtime.cpp (create_effect, create_texture,
// load_textures, update_texture, render_technique):
// Copyright (C) 2014 Patrick Mours
// SPDX-License-Identifier: BSD-3-Clause

#import "PSFXBuild.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>
#include <dispatch/dispatch.h>

#include "PSFXImage.h"
#include "PSFXSafety.h"
#include "PSFXUniforms.h"
#include "stb_image_resize2.h"

namespace {

constexpr uint32_t kMax2DTextureSize = 16384;
constexpr uint32_t kMax3DTextureSize = 2048;
constexpr uint64_t kMetalCompileTimeoutSeconds = 180;

std::string describe(NSError *error) {
   if (error == nil) {
      return "unknown error";
   }

   return error.localizedDescription != nil ? std::string(error.localizedDescription.UTF8String)
                                            : std::string("unknown error");
}

MTLPixelFormat metal_format(reshadefx::texture_format format) {
   switch (format) {
      case reshadefx::texture_format::r8: return MTLPixelFormatR8Unorm;
      case reshadefx::texture_format::r16: return MTLPixelFormatR16Unorm;
      case reshadefx::texture_format::r16f: return MTLPixelFormatR16Float;
      case reshadefx::texture_format::r32i: return MTLPixelFormatR32Sint;
      case reshadefx::texture_format::r32u: return MTLPixelFormatR32Uint;
      case reshadefx::texture_format::r32f: return MTLPixelFormatR32Float;
      case reshadefx::texture_format::rg8: return MTLPixelFormatRG8Unorm;
      case reshadefx::texture_format::rg16: return MTLPixelFormatRG16Unorm;
      case reshadefx::texture_format::rg16f: return MTLPixelFormatRG16Float;
      case reshadefx::texture_format::rg32f: return MTLPixelFormatRG32Float;
      case reshadefx::texture_format::rgba8: return MTLPixelFormatRGBA8Unorm;
      case reshadefx::texture_format::rgba16: return MTLPixelFormatRGBA16Unorm;
      case reshadefx::texture_format::rgba16f: return MTLPixelFormatRGBA16Float;
      case reshadefx::texture_format::rgba32i: return MTLPixelFormatRGBA32Sint;
      case reshadefx::texture_format::rgba32u: return MTLPixelFormatRGBA32Uint;
      case reshadefx::texture_format::rgba32f: return MTLPixelFormatRGBA32Float;
      case reshadefx::texture_format::rgb10a2: return MTLPixelFormatRGB10A2Unorm;
      case reshadefx::texture_format::rg11b10f: return MTLPixelFormatRG11B10Float;
      case reshadefx::texture_format::unknown:
      default: return MTLPixelFormatInvalid;
   }
}

MTLPixelFormat srgb_variant(MTLPixelFormat format) {
   switch (format) {
      case MTLPixelFormatRGBA8Unorm: return MTLPixelFormatRGBA8Unorm_sRGB;
      case MTLPixelFormatBGRA8Unorm: return MTLPixelFormatBGRA8Unorm_sRGB;
      default: return MTLPixelFormatInvalid;
   }
}

uint32_t bytes_per_pixel(MTLPixelFormat format) {
   switch (format) {
      case MTLPixelFormatR8Unorm: return 1;
      case MTLPixelFormatR16Unorm:
      case MTLPixelFormatR16Float:
      case MTLPixelFormatRG8Unorm: return 2;
      case MTLPixelFormatR32Sint:
      case MTLPixelFormatR32Uint:
      case MTLPixelFormatR32Float:
      case MTLPixelFormatRG16Unorm:
      case MTLPixelFormatRG16Float:
      case MTLPixelFormatRGBA8Unorm:
      case MTLPixelFormatBGRA8Unorm:
      case MTLPixelFormatRGB10A2Unorm:
      case MTLPixelFormatRG11B10Float: return 4;
      case MTLPixelFormatRG32Float:
      case MTLPixelFormatRGBA16Unorm:
      case MTLPixelFormatRGBA16Float: return 8;
      case MTLPixelFormatRGBA32Sint:
      case MTLPixelFormatRGBA32Uint:
      case MTLPixelFormatRGBA32Float: return 16;
      default: return 16;
   }
}

bool is_integer_format(MTLPixelFormat format) {
   switch (format) {
      case MTLPixelFormatR32Sint:
      case MTLPixelFormatR32Uint:
      case MTLPixelFormatRGBA32Sint:
      case MTLPixelFormatRGBA32Uint: return true;
      default: return false;
   }
}

bool is_32bit_float_format(MTLPixelFormat format) {
   return format == MTLPixelFormatR32Float || format == MTLPixelFormatRG32Float
      || format == MTLPixelFormatRGBA32Float;
}

bool can_generate_mipmaps(id<MTLDevice> device, MTLPixelFormat format) {
   if (is_integer_format(format)) {
      return false;
   }

   if (is_32bit_float_format(format)) {
      if (@available(macOS 14.0, *)) {
         return device.supports32BitFloatFiltering;
      }

      return false;
   }

   return true;
}

MTLBlendFactor blend_factor(reshadefx::blend_factor factor) {
   switch (factor) {
      case reshadefx::blend_factor::zero: return MTLBlendFactorZero;
      case reshadefx::blend_factor::source_color: return MTLBlendFactorSourceColor;
      case reshadefx::blend_factor::one_minus_source_color: return MTLBlendFactorOneMinusSourceColor;
      case reshadefx::blend_factor::dest_color: return MTLBlendFactorDestinationColor;
      case reshadefx::blend_factor::one_minus_dest_color: return MTLBlendFactorOneMinusDestinationColor;
      case reshadefx::blend_factor::source_alpha: return MTLBlendFactorSourceAlpha;
      case reshadefx::blend_factor::one_minus_source_alpha: return MTLBlendFactorOneMinusSourceAlpha;
      case reshadefx::blend_factor::dest_alpha: return MTLBlendFactorDestinationAlpha;
      case reshadefx::blend_factor::one_minus_dest_alpha: return MTLBlendFactorOneMinusDestinationAlpha;
      case reshadefx::blend_factor::one:
      default: return MTLBlendFactorOne;
   }
}

MTLBlendOperation blend_operation(reshadefx::blend_op operation) {
   switch (operation) {
      case reshadefx::blend_op::subtract: return MTLBlendOperationSubtract;
      case reshadefx::blend_op::reverse_subtract: return MTLBlendOperationReverseSubtract;
      case reshadefx::blend_op::min: return MTLBlendOperationMin;
      case reshadefx::blend_op::max: return MTLBlendOperationMax;
      case reshadefx::blend_op::add:
      default: return MTLBlendOperationAdd;
   }
}

// ReShade stores D3D write-mask bits: 1 red, 2 green, 4 blue, 8 alpha.
MTLColorWriteMask write_mask(uint8_t mask) {
   MTLColorWriteMask result = MTLColorWriteMaskNone;

   if ((mask & 0x1u) != 0) {
      result |= MTLColorWriteMaskRed;
   }
   if ((mask & 0x2u) != 0) {
      result |= MTLColorWriteMaskGreen;
   }
   if ((mask & 0x4u) != 0) {
      result |= MTLColorWriteMaskBlue;
   }
   if ((mask & 0x8u) != 0) {
      result |= MTLColorWriteMaskAlpha;
   }

   return result;
}

MTLStencilOperation stencil_operation(reshadefx::stencil_op operation) {
   switch (operation) {
      case reshadefx::stencil_op::zero: return MTLStencilOperationZero;
      case reshadefx::stencil_op::replace: return MTLStencilOperationReplace;
      case reshadefx::stencil_op::increment_saturate: return MTLStencilOperationIncrementClamp;
      case reshadefx::stencil_op::decrement_saturate: return MTLStencilOperationDecrementClamp;
      case reshadefx::stencil_op::invert: return MTLStencilOperationInvert;
      case reshadefx::stencil_op::increment: return MTLStencilOperationIncrementWrap;
      case reshadefx::stencil_op::decrement: return MTLStencilOperationDecrementWrap;
      case reshadefx::stencil_op::keep:
      default: return MTLStencilOperationKeep;
   }
}

MTLCompareFunction stencil_compare(reshadefx::stencil_func function) {
   switch (function) {
      case reshadefx::stencil_func::never: return MTLCompareFunctionNever;
      case reshadefx::stencil_func::less: return MTLCompareFunctionLess;
      case reshadefx::stencil_func::equal: return MTLCompareFunctionEqual;
      case reshadefx::stencil_func::less_equal: return MTLCompareFunctionLessEqual;
      case reshadefx::stencil_func::greater: return MTLCompareFunctionGreater;
      case reshadefx::stencil_func::not_equal: return MTLCompareFunctionNotEqual;
      case reshadefx::stencil_func::greater_equal: return MTLCompareFunctionGreaterEqual;
      case reshadefx::stencil_func::always:
      default: return MTLCompareFunctionAlways;
   }
}

MTLPrimitiveType primitive_type(reshadefx::primitive_topology topology) {
   switch (topology) {
      case reshadefx::primitive_topology::point_list: return MTLPrimitiveTypePoint;
      case reshadefx::primitive_topology::line_list: return MTLPrimitiveTypeLine;
      case reshadefx::primitive_topology::line_strip: return MTLPrimitiveTypeLineStrip;
      case reshadefx::primitive_topology::triangle_strip: return MTLPrimitiveTypeTriangleStrip;
      case reshadefx::primitive_topology::triangle_list:
      default: return MTLPrimitiveTypeTriangle;
   }
}

uint32_t max_levels(uint32_t width, uint32_t height, uint32_t depth) {
   uint32_t largest = std::max(width, std::max(height, depth));
   uint32_t levels = 1;

   while (largest > 1) {
      largest >>= 1;
      levels++;
   }

   return levels;
}

uint64_t texture_bytes(const reshadefx::texture &info, MTLPixelFormat format) {
   uint64_t total = 0;
   uint64_t width = info.width;
   uint64_t height = info.height;
   uint64_t depth = info.depth;

   for (uint32_t level = 0; level < info.levels; level++) {
      total += width * height * depth * bytes_per_pixel(format);
      width = std::max<uint64_t>(1, width / 2);
      height = std::max<uint64_t>(1, height / 2);
      depth = std::max<uint64_t>(1, depth / 2);
   }

   return total;
}

uint64_t memory_budget(id<MTLDevice> device) {
   return ps_fx_texture_budget(device.recommendedMaxWorkingSetSize);
}

bool find_texture_file(const std::vector<std::filesystem::path> &search_paths,
                       std::filesystem::path &path) {
   std::error_code error;

   if (path.is_absolute()) {
      return std::filesystem::exists(path, error);
   }

   for (const std::filesystem::path &directory : search_paths) {
      std::filesystem::path candidate = directory / path;

      if (std::filesystem::exists(candidate, error)) {
         path = candidate;

         return true;
      }
   }

   return false;
}

bool resize_image(PSFXImage &image, reshadefx::texture_format format, uint32_t width,
                  uint32_t height) {
   stbir_pixel_layout layout;
   stbir_datatype type;

   switch (format) {
      case reshadefx::texture_format::r8: layout = STBIR_1CHANNEL; type = STBIR_TYPE_UINT8; break;
      case reshadefx::texture_format::rg8: layout = STBIR_2CHANNEL; type = STBIR_TYPE_UINT8; break;
      case reshadefx::texture_format::rgba8: layout = STBIR_RGBA; type = STBIR_TYPE_UINT8; break;
      case reshadefx::texture_format::r32f: layout = STBIR_1CHANNEL; type = STBIR_TYPE_FLOAT; break;
      case reshadefx::texture_format::rg32f: layout = STBIR_2CHANNEL; type = STBIR_TYPE_FLOAT; break;
      case reshadefx::texture_format::rgba32f: layout = STBIR_RGBA; type = STBIR_TYPE_FLOAT; break;
      default: return false;
   }

   std::vector<uint8_t> resized(static_cast<size_t>(width) * height * image.bytes_per_pixel);
   void *result = stbir_resize(image.pixels.data(), static_cast<int>(image.width),
                               static_cast<int>(image.height), 0, resized.data(),
                               static_cast<int>(width), static_cast<int>(height), 0, layout, type,
                               STBIR_EDGE_CLAMP, STBIR_FILTER_DEFAULT);

   if (result == nullptr) {
      return false;
   }

   image.pixels = std::move(resized);
   image.width = width;
   image.height = height;

   return true;
}

// Metal compiles every entry point of the effect at once and this waits for
// all of them. A compiler that never answers fails the effect instead of
// leaving it compiling forever.
bool compile_functions(const PSFXFrameConfig &config, const PSFXCompileResult &compiled,
                       std::unordered_map<std::string, id<MTLFunction>> &functions,
                       std::string &errors) {
   MTLCompileOptions *options = [MTLCompileOptions new];

   switch (config.msl_version) {
      case 302:
         if (@available(macOS 15.0, *)) {
            options.languageVersion = MTLLanguageVersion3_2;
         }
         break;
      case 301:
         if (@available(macOS 14.0, *)) {
            options.languageVersion = MTLLanguageVersion3_1;
         }
         break;
      default:
         options.languageVersion = MTLLanguageVersion3_0;
         break;
   }

   // Keep infinities and NaNs meaningful, as D3D compilers do; effects test
   // for both and rely on max(NaN, 0) style clean-up.
   if (@available(macOS 15.0, *)) {
      options.mathMode = MTLMathModeRelaxed;

      if (ps_fx_precise_functions_for(config.device)) {
         options.mathFloatingPointFunctions = MTLMathFloatingPointFunctionsPrecise;
      }
   }

   struct Results {
      std::mutex lock;
      std::vector<std::pair<std::string, id<MTLFunction>>> functions;
      std::string failures;
   };

   // Completion handlers may outlive this call when the wait times out, so
   // they share ownership of the results instead of pointing into the stack.
   auto results = std::make_shared<Results>();
   dispatch_group_t group = dispatch_group_create();

   for (const auto &entry : compiled.entry_points) {
      NSString *source = [[NSString alloc] initWithBytes:entry.second.msl.data()
                                                  length:entry.second.msl.size()
                                                encoding:NSUTF8StringEncoding];
      NSString *function_name = [NSString stringWithUTF8String:entry.second.function_name.c_str()];
      std::string entry_name = entry.first;

      if (source == nil || function_name == nil) {
         errors += "error: " + entry_name + ": generated Metal source is not valid UTF-8\n";

         return false;
      }

      dispatch_group_enter(group);
      [config.device newLibraryWithSource:source
                                  options:options
                        completionHandler:^(id<MTLLibrary> library, NSError *error) {
                           id<MTLFunction> function = [library newFunctionWithName:function_name];
                           std::lock_guard<std::mutex> guard(results->lock);

                           if (function == nil) {
                              results->failures += "error: " + entry_name + ": Metal compiler: " + describe(error) + "\n";
                           } else {
                              results->functions.emplace_back(entry_name, function);
                           }

                           dispatch_group_leave(group);
                        }];
   }

   dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW,
                                            static_cast<int64_t>(kMetalCompileTimeoutSeconds * NSEC_PER_SEC));

   if (dispatch_group_wait(group, deadline) != 0) {
      errors += "error: the Metal compiler did not finish within "
         + std::to_string(kMetalCompileTimeoutSeconds) + " seconds\n";

      return false;
   }

   std::lock_guard<std::mutex> guard(results->lock);

   errors += results->failures;

   for (auto &function : results->functions) {
      functions[function.first] = function.second;
   }

   return results->failures.empty();
}

void clear_texture(id<MTLCommandBuffer> command_buffer, const PSFXTexture &texture,
                   id<MTLBuffer> zero_buffer) {
   const reshadefx::texture &info = texture.info;
   const bool is_3d = info.type == reshadefx::texture_type::texture_3d;

   if (!is_3d && (texture.texture.usage & MTLTextureUsageRenderTarget) != 0) {
      for (NSUInteger level = 0; level < texture.texture.mipmapLevelCount; level++) {
         MTLRenderPassDescriptor *descriptor = [MTLRenderPassDescriptor renderPassDescriptor];
         descriptor.colorAttachments[0].texture = texture.texture;
         descriptor.colorAttachments[0].level = level;
         descriptor.colorAttachments[0].loadAction = MTLLoadActionClear;
         descriptor.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
         descriptor.colorAttachments[0].storeAction = MTLStoreActionStore;

         id<MTLRenderCommandEncoder> encoder = [command_buffer renderCommandEncoderWithDescriptor:descriptor];
         [encoder endEncoding];
      }

      return;
   }

   id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];
   NSUInteger width = texture.texture.width;
   NSUInteger height = texture.texture.height;
   NSUInteger depth = texture.texture.depth;
   NSUInteger pixel_bytes = bytes_per_pixel(texture.texture.pixelFormat);

   for (NSUInteger level = 0; level < texture.texture.mipmapLevelCount; level++) {
      NSUInteger row_bytes = width * pixel_bytes;
      NSUInteger slice_bytes = row_bytes * height;

      if (slice_bytes <= zero_buffer.length) {
         for (NSUInteger slice = 0; slice < depth; slice++) {
            [blit copyFromBuffer:zero_buffer
                    sourceOffset:0
               sourceBytesPerRow:row_bytes
             sourceBytesPerImage:slice_bytes
                      sourceSize:MTLSizeMake(width, height, 1)
                       toTexture:texture.texture
                destinationSlice:0
                destinationLevel:level
               destinationOrigin:MTLOriginMake(0, 0, slice)];
         }
      }

      width = std::max<NSUInteger>(1, width / 2);
      height = std::max<NSUInteger>(1, height / 2);
      depth = std::max<NSUInteger>(1, depth / 2);
   }

   [blit endEncoding];
}

std::shared_ptr<PSFXTexture> create_texture(const PSFXFrameConfig &config, const reshadefx::texture &info,
                                            PSFXTextureRegistry &registry, std::string &errors) {
   const MTLPixelFormat format = metal_format(info.format);
   const bool is_3d = info.type == reshadefx::texture_type::texture_3d;
   const uint32_t limit = is_3d ? kMax3DTextureSize : kMax2DTextureSize;
   const uint32_t height = info.type == reshadefx::texture_type::texture_1d ? 1u : info.height;
   const uint32_t depth = is_3d ? info.depth : 1u;

   if (format == MTLPixelFormatInvalid) {
      errors += "error: " + info.unique_name + ": texture format "
         + std::to_string(static_cast<int>(info.format)) + " has no Metal equivalent\n";

      return nullptr;
   }

   bool size_valid = info.width >= 1 && height >= 1 && depth >= 1 && info.width <= limit
      && height <= limit && depth <= limit;

   if (!size_valid) {
      errors += "error: " + info.unique_name + ": texture size " + std::to_string(info.width) + "x"
         + std::to_string(height) + "x" + std::to_string(depth) + " is outside what Metal allows ("
         + std::to_string(limit) + ")\n";

      return nullptr;
   }

   if (info.levels < 1 || info.levels > max_levels(info.width, height, depth)) {
      errors += "error: " + info.unique_name + ": " + std::to_string(info.levels)
         + " mipmap levels is more than a " + std::to_string(info.width) + "x" + std::to_string(height)
         + " texture can have\n";

      return nullptr;
   }

   const uint64_t bytes = texture_bytes(info, format);

   if (!ps_fx_gpu_has_headroom(config.device.currentAllocatedSize, bytes, config.device.recommendedMaxWorkingSetSize)) {
      errors += "error: " + info.unique_name + ": the GPU has too little free memory left for this "
         + std::to_string(bytes / (1024 * 1024)) + " MiB texture\n";

      return nullptr;
   }

   if (registry.allocated_bytes + bytes > memory_budget(config.device)) {
      errors += "error: " + info.unique_name + ": effects would use more than "
         + std::to_string(memory_budget(config.device) / (1024 * 1024))
         + " MiB of texture memory with this texture\n";

      return nullptr;
   }

   const MTLPixelFormat srgb = srgb_variant(format);
   MTLTextureDescriptor *descriptor = [MTLTextureDescriptor new];
   descriptor.textureType = is_3d ? MTLTextureType3D : MTLTextureType2D;
   descriptor.pixelFormat = format;
   descriptor.width = info.width;
   descriptor.height = height;
   descriptor.depth = depth;
   descriptor.mipmapLevelCount = info.levels;
   descriptor.storageMode = MTLStorageModePrivate;
   descriptor.usage = MTLTextureUsageShaderRead;

   // 2D textures are always renderable so they can be cleared with a load
   // action; ReShade starts every texture at zero.
   if (!is_3d || info.render_target) {
      descriptor.usage |= MTLTextureUsageRenderTarget;
   }

   if (info.storage_access) {
      descriptor.usage |= MTLTextureUsageShaderWrite;
   }

   // A view that only switches between linear and sRGB needs no pixel format view
   // usage, and that usage would stop Apple GPUs compressing the texture losslessly.
   bool has_srgb_view = srgb != MTLPixelFormatInvalid && !info.storage_access;

   auto texture = std::make_shared<PSFXTexture>();
   texture->info = info;
   texture->texture = [config.device newTextureWithDescriptor:descriptor];

   if (texture->texture == nil) {
      errors += "error: " + info.unique_name + ": failed to create a " + std::to_string(info.width) + "x"
         + std::to_string(height) + " texture\n";

      return nullptr;
   }

   texture->texture.label = [NSString stringWithUTF8String:info.unique_name.c_str()];

   if (has_srgb_view) {
      texture->srgb_view = [texture->texture newTextureViewWithPixelFormat:srgb];
   }

   if (info.storage_access) {
      for (uint32_t level = 0; level < info.levels; level++) {
         id<MTLTexture> view = [texture->texture newTextureViewWithPixelFormat:format
                                                                  textureType:descriptor.textureType
                                                                       levels:NSMakeRange(level, 1)
                                                                       slices:NSMakeRange(0, 1)];

         if (view == nil) {
            errors += "error: " + info.unique_name + ": failed to create a storage view for level "
               + std::to_string(level) + "\n";

            return nullptr;
         }

         texture->level_views.push_back(view);
      }
   }

   registry.allocated_bytes += bytes;
   texture->bytes = bytes;

   return texture;
}

void upload_source(const PSFXFrameConfig &config, PSFXTexture &texture, id<MTLCommandBuffer> command_buffer,
                   std::string &warnings) {
   const reshadefx::texture &info = texture.info;
   std::string source_name(ps_fx_annotation_string(info.annotations, "source"));

   // ReShade on Windows reads the name as a Windows path; on macOS a
   // backslash would be part of a file name instead of a folder separator.
   std::replace(source_name.begin(), source_name.end(), '\\', '/');

   std::filesystem::path source = std::filesystem::u8path(source_name);

   if (source.empty()) {
      return;
   }

   if (!find_texture_file(config.texture_search_paths, source)) {
      warnings += "error: " + info.unique_name + ": source '" + source.u8string()
         + "' was not found in any of the texture search paths\n";

      return;
   }

   PSFXImage image;
   std::string error;

   if (!ps_fx_load_image(source, info.format, image, error)) {
      warnings += "error: " + info.unique_name + ": " + error + "\n";

      return;
   }

   const bool is_3d = info.type == reshadefx::texture_type::texture_3d;
   const uint32_t height = info.type == reshadefx::texture_type::texture_1d ? 1u : info.height;
   const uint32_t depth = is_3d ? info.depth : 1u;

   if (image.depth != depth || (depth != 1 && (image.width != info.width || image.height != height))) {
      warnings += "error: " + info.unique_name + ": resizing image data is not supported for 3D textures\n";

      return;
   }

   if ((image.width != info.width || image.height != height)
       && !resize_image(image, info.format, info.width, height)) {
      warnings += "error: " + info.unique_name + ": could not resize '" + source.filename().u8string() + "'\n";

      return;
   }

   id<MTLBuffer> staging = [config.device newBufferWithBytes:image.pixels.data()
                                                      length:image.pixels.size()
                                                     options:MTLResourceStorageModeShared];

   if (staging == nil) {
      warnings += "error: " + info.unique_name + ": out of memory uploading its source image\n";

      return;
   }

   const NSUInteger row_bytes = static_cast<NSUInteger>(image.width) * image.bytes_per_pixel;
   const NSUInteger slice_bytes = row_bytes * image.height;
   id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];

   for (uint32_t slice = 0; slice < image.depth; slice++) {
      [blit copyFromBuffer:staging
              sourceOffset:slice * slice_bytes
         sourceBytesPerRow:row_bytes
       sourceBytesPerImage:slice_bytes
                sourceSize:MTLSizeMake(image.width, image.height, 1)
                 toTexture:texture.texture
          destinationSlice:0
          destinationLevel:0
         destinationOrigin:MTLOriginMake(0, 0, slice)];
   }

   if (info.levels > 1 && can_generate_mipmaps(config.device, texture.texture.pixelFormat)) {
      [blit generateMipmapsForTexture:texture.texture];
   }

   [blit endEncoding];
   texture.loaded_from_source = true;
}

// Clears each texture to zero and loads its source image, as ReShade does
// when it creates an effect's textures.
void initialize_textures(const PSFXFrameConfig &config, const std::vector<std::shared_ptr<PSFXTexture>> &textures,
                         id<MTLCommandBuffer> command_buffer, std::string &warnings) {
   NSUInteger zero_bytes = 0;

   for (const auto &texture : textures) {
      bool needs_blit_clear = texture->info.type == reshadefx::texture_type::texture_3d
         && (texture->texture.usage & MTLTextureUsageRenderTarget) == 0;

      if (needs_blit_clear) {
         zero_bytes = std::max<NSUInteger>(zero_bytes, texture->texture.width * texture->texture.height
                                                          * bytes_per_pixel(texture->texture.pixelFormat));
      }
   }

   id<MTLBuffer> zero_buffer = zero_bytes > 0
      ? [config.device newBufferWithLength:zero_bytes options:MTLResourceStorageModePrivate]
      : nil;

   if (zero_buffer != nil) {
      id<MTLBlitCommandEncoder> fill = [command_buffer blitCommandEncoder];
      [fill fillBuffer:zero_buffer range:NSMakeRange(0, zero_bytes) value:0];
      [fill endEncoding];
   }

   for (const auto &texture : textures) {
      clear_texture(command_buffer, *texture, zero_buffer);
      upload_source(config, *texture, command_buffer, warnings);
   }
}

const reshadefx::texture *find_module_texture(const reshadefx::effect_module &module,
                                              const std::string &unique_name) {
   for (const reshadefx::texture &texture : module.textures) {
      if (texture.unique_name == unique_name) {
         return &texture;
      }
   }

   return nullptr;
}

const PSFXEntryPoint *find_entry(const PSFXCompileResult &compiled, const std::string &name) {
   auto it = compiled.entry_points.find(name);

   return it == compiled.entry_points.end() ? nullptr : &it->second;
}

struct BuildState {
   const PSFXFrameConfig &config;
   const PSFXCompileResult &compiled;
   std::unordered_map<std::string, std::shared_ptr<PSFXTexture>> &textures;
   std::unordered_map<std::string, id<MTLFunction>> &functions;
   std::string &errors;
   std::string &warnings;
};

bool bind_sampled_textures(BuildState &state, const reshadefx::pass &pass, PSFXBuiltPass &built) {
   const reshadefx::effect_module &module = state.compiled.module;

   for (const reshadefx::texture_binding &binding : pass.texture_bindings) {
      if (binding.index >= module.samplers.size()) {
         state.errors += "error: pass references a sampler that does not exist\n";

         return false;
      }

      const reshadefx::sampler &sampler = module.samplers[binding.index];
      const reshadefx::texture *texture = find_module_texture(module, sampler.texture_name);
      PSFXBinding entry;
      entry.index = binding.entry_point_binding;

      if (texture == nullptr) {
         state.errors += "error: " + sampler.unique_name + ": references unknown texture '"
            + sampler.texture_name + "'\n";

         return false;
      }

      if (texture->semantic == "COLOR") {
         bool frame_has_srgb_view = srgb_variant(state.config.color_format) != MTLPixelFormatInvalid;

         entry.slot = PSFXTextureSlot::color;
         entry.srgb = binding.srgb && frame_has_srgb_view;
      } else if (texture->semantic == "DEPTH") {
         entry.slot = PSFXTextureSlot::depth;
      } else if (!texture->semantic.empty()) {
         entry.slot = PSFXTextureSlot::empty;
      } else if (ps_fx_pass_renders_to(pass, texture->unique_name)) {
         entry.slot = PSFXTextureSlot::empty;
      } else {
         auto it = state.textures.find(texture->unique_name);

         if (it == state.textures.end()) {
            state.errors += "error: " + texture->unique_name + ": texture was not created\n";

            return false;
         }

         entry.texture = binding.srgb && it->second->srgb_view != nil ? it->second->srgb_view
                                                                      : it->second->texture;
      }

      built.textures.push_back(entry);
   }

   return true;
}

bool build_compute_pass(BuildState &state, const reshadefx::pass &pass, PSFXBuiltPass &built) {
   const PSFXEntryPoint *entry = find_entry(state.compiled, pass.cs_entry_point);
   id<MTLFunction> function = state.functions[pass.cs_entry_point];

   if (entry == nullptr || function == nil) {
      state.errors += "error: " + pass.cs_entry_point + ": compute shader was not compiled\n";

      return false;
   }

   const uint64_t thread_count = static_cast<uint64_t>(entry->threads[0]) * entry->threads[1] * entry->threads[2];

   // A kernel that shares work across its whole group, such as a tile-wide prefix sum, cannot be
   // split into smaller groups. Without this hint the compiler allocates registers freely and
   // may leave a heavy kernel with a lower group limit than the one the effect declared. Naming
   // the declared size makes it fit the kernel to that size instead.
   MTLComputePipelineDescriptor *pipeline_descriptor = [[MTLComputePipelineDescriptor alloc] init];
   pipeline_descriptor.computeFunction = function;
   pipeline_descriptor.maxTotalThreadsPerThreadgroup = static_cast<NSUInteger>(thread_count);

   NSError *error = nil;
   built.compute = true;
   built.compute_pipeline = [state.config.device newComputePipelineStateWithDescriptor:pipeline_descriptor
                                                                               options:MTLPipelineOptionNone
                                                                            reflection:nil
                                                                                 error:&error];

   if (built.compute_pipeline == nil) {
      state.errors += "error: " + pass.cs_entry_point + ": " + describe(error) + "\n";

      return false;
   }

   if (thread_count > built.compute_pipeline.maxTotalThreadsPerThreadgroup) {
      state.errors += "error: " + pass.cs_entry_point + ": " + std::to_string(thread_count)
         + " threads per group is more than the "
         + std::to_string(built.compute_pipeline.maxTotalThreadsPerThreadgroup) + " Metal allows here\n";

      return false;
   }

   if (built.compute_pipeline.staticThreadgroupMemoryLength > state.config.device.maxThreadgroupMemoryLength) {
      state.errors += "error: " + pass.cs_entry_point + ": uses "
         + std::to_string(built.compute_pipeline.staticThreadgroupMemoryLength)
         + " bytes of groupshared memory, more than the "
         + std::to_string(state.config.device.maxThreadgroupMemoryLength) + " Metal allows\n";

      return false;
   }

   for (uint32_t axis = 0; axis < 3; axis++) {
      built.threads[axis] = entry->threads[axis];
   }

   built.dispatch[0] = std::max(1u, pass.viewport_width);
   built.dispatch[1] = std::max(1u, pass.viewport_height);
   built.dispatch[2] = std::max(1u, pass.viewport_dispatch_z);
   built.compute_uses_uniforms = entry->uses_uniform_buffer;

   const reshadefx::effect_module &module = state.compiled.module;

   for (const reshadefx::storage_binding &binding : pass.storage_bindings) {
      if (binding.index >= module.storages.size()) {
         state.errors += "error: pass references a storage that does not exist\n";

         return false;
      }

      const reshadefx::storage &storage = module.storages[binding.index];
      auto it = state.textures.find(storage.texture_name);

      if (it == state.textures.end() || storage.level >= it->second->level_views.size()) {
         state.errors += "error: " + storage.unique_name + ": storage texture '" + storage.texture_name
            + "' has no view for level " + std::to_string(storage.level) + "\n";

         return false;
      }

      PSFXBinding entry_binding;
      entry_binding.index = entry->storage_texture_base + binding.entry_point_binding;
      entry_binding.texture = it->second->level_views[storage.level];
      built.storages.push_back(entry_binding);

      bool wants_mipmaps = pass.generate_mipmaps && it->second->info.levels > 1
         && can_generate_mipmaps(state.config.device, it->second->texture.pixelFormat);

      if (wants_mipmaps
          && std::find(built.generate_mipmaps.begin(), built.generate_mipmaps.end(), it->second->texture)
                == built.generate_mipmaps.end()) {
         built.generate_mipmaps.push_back(it->second->texture);
      }
   }

   return bind_sampled_textures(state, pass, built);
}

bool build_render_pass(BuildState &state, const reshadefx::pass &pass, PSFXBuiltPass &built) {
   const PSFXEntryPoint *vertex_entry = find_entry(state.compiled, pass.vs_entry_point);
   const PSFXEntryPoint *fragment_entry = find_entry(state.compiled, pass.ps_entry_point);
   id<MTLFunction> vertex_function = pass.vs_entry_point.empty() ? nil : state.functions[pass.vs_entry_point];
   id<MTLFunction> fragment_function = pass.ps_entry_point.empty() ? nil : state.functions[pass.ps_entry_point];

   if (vertex_entry == nullptr || vertex_function == nil) {
      state.errors += "error: pass has no compiled vertex shader '" + pass.vs_entry_point + "'\n";

      return false;
   }

   MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
   descriptor.vertexFunction = vertex_function;
   descriptor.fragmentFunction = fragment_function;
   descriptor.rasterSampleCount = 1;

   std::vector<MTLPixelFormat> formats;

   if (pass.render_target_names[0].empty()) {
      built.writes_backbuffer = true;
      built.viewport_width = state.config.width;
      built.viewport_height = state.config.height;

      MTLPixelFormat backbuffer_srgb = srgb_variant(state.config.color_format);
      bool frame_has_srgb_view = backbuffer_srgb != MTLPixelFormatInvalid;

      built.srgb_backbuffer = pass.srgb_write_enable && frame_has_srgb_view;
      formats.push_back(built.srgb_backbuffer ? backbuffer_srgb : state.config.color_format);
   } else {
      built.viewport_width = pass.viewport_width;
      built.viewport_height = pass.viewport_height;

      for (int target = 0; target < 8 && !pass.render_target_names[target].empty(); target++) {
         auto it = state.textures.find(pass.render_target_names[target]);

         if (it == state.textures.end()) {
            state.errors += "error: render target '" + pass.render_target_names[target] + "' was not created\n";

            return false;
         }

         bool srgb = pass.srgb_write_enable && it->second->srgb_view != nil;
         id<MTLTexture> attachment = srgb ? it->second->srgb_view : it->second->texture;

         built.render_targets.push_back(attachment);
         formats.push_back(attachment.pixelFormat);

         bool wants_mipmaps = pass.generate_mipmaps && it->second->info.levels > 1
            && can_generate_mipmaps(state.config.device, it->second->texture.pixelFormat);

         if (wants_mipmaps
             && std::find(built.generate_mipmaps.begin(), built.generate_mipmaps.end(), it->second->texture)
                   == built.generate_mipmaps.end()) {
            built.generate_mipmaps.push_back(it->second->texture);
         }
      }
   }

   for (size_t target = 0; target < formats.size(); target++) {
      MTLRenderPipelineColorAttachmentDescriptor *attachment = descriptor.colorAttachments[target];
      bool blendable = !is_integer_format(formats[target]);

      attachment.pixelFormat = formats[target];
      attachment.writeMask = write_mask(pass.render_target_write_mask[target]);

      if (pass.blend_enable[target] && !blendable) {
         state.warnings += "warning: blending is not possible on integer render target "
            + std::to_string(target) + " and was turned off\n";
      }

      attachment.blendingEnabled = pass.blend_enable[target] && blendable;
      attachment.sourceRGBBlendFactor = blend_factor(pass.source_color_blend_factor[target]);
      attachment.destinationRGBBlendFactor = blend_factor(pass.dest_color_blend_factor[target]);
      attachment.rgbBlendOperation = blend_operation(pass.color_blend_op[target]);
      attachment.sourceAlphaBlendFactor = blend_factor(pass.source_alpha_blend_factor[target]);
      attachment.destinationAlphaBlendFactor = blend_factor(pass.dest_alpha_blend_factor[target]);
      attachment.alphaBlendOperation = blend_operation(pass.alpha_blend_op[target]);
   }

   // Stencil exists only at the frame's size, so a pass drawing elsewhere runs
   // without it, as in ReShade.
   built.uses_stencil = pass.stencil_enable && built.viewport_width == state.config.width
      && built.viewport_height == state.config.height;

   if (built.uses_stencil) {
      descriptor.stencilAttachmentPixelFormat = MTLPixelFormatStencil8;

      MTLStencilDescriptor *stencil = [MTLStencilDescriptor new];
      stencil.stencilCompareFunction = stencil_compare(pass.stencil_comparison_func);
      stencil.stencilFailureOperation = stencil_operation(pass.stencil_fail_op);
      stencil.depthFailureOperation = stencil_operation(pass.stencil_depth_fail_op);
      stencil.depthStencilPassOperation = stencil_operation(pass.stencil_pass_op);
      stencil.readMask = pass.stencil_read_mask;
      stencil.writeMask = pass.stencil_write_mask;

      MTLDepthStencilDescriptor *depth_stencil = [MTLDepthStencilDescriptor new];
      depth_stencil.depthCompareFunction = MTLCompareFunctionAlways;
      depth_stencil.depthWriteEnabled = NO;
      depth_stencil.frontFaceStencil = stencil;
      depth_stencil.backFaceStencil = stencil;
      built.depth_stencil = [state.config.device newDepthStencilStateWithDescriptor:depth_stencil];
      // ReShade 5.0 and later never hands a pass's StencilRef to the device, so every pass
      // writes and tests reference 0 (ADR 0040). Effects tuned on Windows look as that does.
      built.stencil_reference = 0;
   }

   NSError *error = nil;
   built.render_pipeline = [state.config.device newRenderPipelineStateWithDescriptor:descriptor error:&error];

   if (built.render_pipeline == nil) {
      state.errors += "error: pass '" + pass.name + "': " + describe(error) + "\n";

      return false;
   }

   built.clear_render_targets = pass.clear_render_targets;
   built.primitive = primitive_type(pass.topology);
   built.vertex_count = pass.num_vertices;
   built.vertex_uses_uniforms = vertex_entry->uses_uniform_buffer;
   built.fragment_uses_uniforms = fragment_entry != nullptr && fragment_entry->uses_uniform_buffer;

   return bind_sampled_textures(state, pass, built);
}

}  // namespace

MTLPixelFormat ps_fx_srgb_variant(MTLPixelFormat format) {
   return srgb_variant(format);
}

uint32_t ps_fx_reshade_format(MTLPixelFormat format) {
   switch (format) {
      case MTLPixelFormatRGBA8Unorm: return 28;
      case MTLPixelFormatRGBA8Unorm_sRGB: return 29;
      case MTLPixelFormatBGRA8Unorm: return 87;
      case MTLPixelFormatBGRA8Unorm_sRGB: return 91;
      case MTLPixelFormatRGB10A2Unorm: return 24;
      case MTLPixelFormatRGBA16Float: return 10;
      case MTLPixelFormatRGBA16Unorm: return 11;
      case MTLPixelFormatRG11B10Float: return 26;
      case MTLPixelFormatRGBA32Float: return 2;
      default: return 0;
   }
}

uint32_t ps_fx_format_bit_depth(MTLPixelFormat format) {
   switch (format) {
      case MTLPixelFormatRGB10A2Unorm: return 10;
      case MTLPixelFormatRGBA16Float:
      case MTLPixelFormatRGBA16Unorm: return 16;
      case MTLPixelFormatRG11B10Float: return 11;
      case MTLPixelFormatRGBA32Float: return 32;
      default: return 8;
   }
}

const char *ps_fx_format_name(MTLPixelFormat format) {
   switch (format) {
      case MTLPixelFormatRGBA8Unorm: return "RGBA8";
      case MTLPixelFormatBGRA8Unorm: return "BGRA8";
      case MTLPixelFormatRGB10A2Unorm: return "RGB10A2";
      case MTLPixelFormatRGBA16Float: return "RGBA16F";
      case MTLPixelFormatRG11B10Float: return "RG11B10F";
      default: return "other";
   }
}

bool ps_fx_precise_functions_for(id<MTLDevice> device) {
   // A verification aid for comparing the two modes on one GPU; unset, the device decides.
   const char *forced = getenv("PS_FX_PRECISE_MATH");
   bool is_forced = forced != NULL && (forced[0] == '0' || forced[0] == '1');

   if (is_forced) {
      return forced[0] == '1';
   }

   if (@available(macOS 15.0, *)) {
      return ![device supportsFamily:MTLGPUFamilyApple1];
   }

   return false;
}

uint32_t ps_fx_msl_version_for(id<MTLDevice> device) {
   (void)device;

   if (@available(macOS 15.0, *)) {
      return 302;
   }

   if (@available(macOS 14.0, *)) {
      return 301;
   }

   return 300;
}

std::shared_ptr<PSFXBuiltEffect> ps_fx_build_effect(const PSFXFrameConfig &config,
                                                    const PSFXCompileResult &compiled,
                                                    PSFXTextureRegistry &registry,
                                                    id<MTLCommandQueue> queue, size_t owner,
                                                    std::string &errors) {
   auto started = std::chrono::steady_clock::now();
   auto built = std::make_shared<PSFXBuiltEffect>();
   std::unordered_map<std::string, id<MTLFunction>> functions;

   if (!compile_functions(config, compiled, functions, errors)) {
      return nullptr;
   }

   std::unordered_map<std::string, std::shared_ptr<PSFXTexture>> textures;
   std::vector<std::shared_ptr<PSFXTexture>> created;

   {
      std::lock_guard<std::mutex> guard(registry.lock);

      for (const reshadefx::texture &info : compiled.module.textures) {
         if (!info.semantic.empty()) {
            continue;
         }

         auto existing = registry.textures.find(info.unique_name);

         if (existing != registry.textures.end()) {
            const reshadefx::texture &shared = existing->second->info;
            bool same_description = shared.type == info.type && shared.width == info.width
               && shared.height == info.height && shared.levels == info.levels && shared.format == info.format;
            bool lacks_usage = (info.render_target && (existing->second->texture.usage & MTLTextureUsageRenderTarget) == 0)
               || (info.storage_access && (existing->second->texture.usage & MTLTextureUsageShaderWrite) == 0);

            if (!same_description) {
               built->warnings += "warning: " + info.unique_name
                  + ": another effect already created a texture with the same name but different dimensions\n";
            }

            if (lacks_usage) {
               errors += "error: " + info.unique_name
                  + ": another effect created this shared texture without the render target or storage access this effect needs; reload effects\n";

               return nullptr;
            }

            textures[info.unique_name] = existing->second;

            if (std::find(existing->second->users.begin(), existing->second->users.end(), owner)
                == existing->second->users.end()) {
               existing->second->users.push_back(owner);
            }

            continue;
         }

         std::shared_ptr<PSFXTexture> texture = create_texture(config, info, registry, errors);

         if (texture == nullptr) {
            return nullptr;
         }

         texture->users.push_back(owner);
         registry.textures[info.unique_name] = texture;
         textures[info.unique_name] = texture;
         created.push_back(texture);
      }

      bool needs_stencil = false;

      for (const reshadefx::technique &technique : compiled.module.techniques) {
         for (const reshadefx::pass &pass : technique.passes) {
            needs_stencil = needs_stencil || pass.stencil_enable;
         }
      }

      if (needs_stencil && registry.stencil == nil) {
         MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatStencil8
                                                                                              width:config.width
                                                                                             height:config.height
                                                                                          mipmapped:NO];
         descriptor.storageMode = MTLStorageModePrivate;
         descriptor.usage = MTLTextureUsageRenderTarget;
         registry.stencil = [config.device newTextureWithDescriptor:descriptor];
      }
   }

   if (!created.empty()) {
      id<MTLCommandBuffer> command_buffer = [queue commandBuffer];

      initialize_textures(config, created, command_buffer, built->warnings);
      [command_buffer commit];
      [command_buffer waitUntilCompleted];

      if (command_buffer.status == MTLCommandBufferStatusError) {
         errors += "error: initializing textures failed on the GPU: " + describe(command_buffer.error) + "\n";

         return nullptr;
      }
   }

   std::string warnings;
   BuildState state = {config, compiled, textures, functions, errors, warnings};

   for (const reshadefx::technique &technique : compiled.module.techniques) {
      PSFXBuiltTechnique built_technique;
      built_technique.name = technique.name;

      for (const reshadefx::pass &pass : technique.passes) {
         PSFXBuiltPass built_pass;
         bool ok = pass.cs_entry_point.empty() ? build_render_pass(state, pass, built_pass)
                                               : build_compute_pass(state, pass, built_pass);

         if (!ok) {
            errors = "error: technique '" + technique.name + "': " + errors;

            return nullptr;
         }

         built_technique.passes.push_back(std::move(built_pass));
      }

      built->techniques.push_back(std::move(built_technique));
   }

   for (auto &texture : textures) {
      built->textures.push_back(texture.second);
   }

   built->warnings += warnings;
   built->uniform_bytes = static_cast<uint32_t>((compiled.module.total_uniform_size + 15u) & ~15u);
   built->build_ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - started).count();

   return built;
}

bool ps_fx_compile_metal_functions(const PSFXFrameConfig &config, const PSFXCompileResult &compiled,
                                   std::string &errors) {
   std::unordered_map<std::string, id<MTLFunction>> functions;

   return compile_functions(config, compiled, functions, errors);
}

void ps_fx_reset_textures(const PSFXFrameConfig &config, PSFXTextureRegistry &registry,
                          id<MTLCommandBuffer> command_buffer, std::string &warnings) {
   std::vector<std::shared_ptr<PSFXTexture>> writable;

   {
      std::lock_guard<std::mutex> guard(registry.lock);

      for (const auto &entry : registry.textures) {
         const reshadefx::texture &info = entry.second->info;

         if (info.render_target || info.storage_access) {
            writable.push_back(entry.second);
         }
      }
   }

   initialize_textures(config, writable, command_buffer, warnings);
}

void ps_fx_release_effect_textures(PSFXTextureRegistry &registry, size_t owner) {
   std::lock_guard<std::mutex> guard(registry.lock);

   for (auto it = registry.textures.begin(); it != registry.textures.end();) {
      std::vector<size_t> &users = it->second->users;

      users.erase(std::remove(users.begin(), users.end(), owner), users.end());

      if (users.empty()) {
         registry.allocated_bytes -= std::min(registry.allocated_bytes, it->second->bytes);
         it = registry.textures.erase(it);
      } else {
         ++it;
      }
   }
}

namespace {

id<MTLTexture> resolve(const PSFXBinding &binding, const PSFXFrameTargets &targets) {
   switch (binding.slot) {
      case PSFXTextureSlot::color: {
         bool reads_srgb_view = binding.srgb && targets.color_srgb != nil;

         return reads_srgb_view ? targets.color_srgb : targets.color;
      }
      case PSFXTextureSlot::depth:
         return targets.depth != nil ? targets.depth : targets.empty;
      case PSFXTextureSlot::empty:
         return targets.empty;
      case PSFXTextureSlot::owned:
      default:
         return binding.texture;
   }
}

// Which of the technique's timestamps an encoder writes.
struct TimestampPoints {
   bool start = false;
   bool end = false;
};

bool samples_timestamps(const PSFXFrameTargets &targets, TimestampPoints points) {
   return targets.timestamps != nil && (points.start || points.end);
}

NSUInteger start_sample(const PSFXFrameTargets &targets, TimestampPoints points) {
   return points.start ? targets.timestamp_index : MTLCounterDontSample;
}

NSUInteger end_sample(const PSFXFrameTargets &targets, TimestampPoints points) {
   return points.end ? targets.timestamp_index + 1 : MTLCounterDontSample;
}

id<MTLBlitCommandEncoder> blit_encoder(id<MTLCommandBuffer> command_buffer, const PSFXFrameTargets &targets,
                                       TimestampPoints points) {
   if (!samples_timestamps(targets, points)) {
      return [command_buffer blitCommandEncoder];
   }

   MTLBlitPassDescriptor *descriptor = [MTLBlitPassDescriptor blitPassDescriptor];
   MTLBlitPassSampleBufferAttachmentDescriptor *attachment = descriptor.sampleBufferAttachments[0];

   attachment.sampleBuffer = targets.timestamps;
   attachment.startOfEncoderSampleIndex = start_sample(targets, points);
   attachment.endOfEncoderSampleIndex = end_sample(targets, points);

   return [command_buffer blitCommandEncoderWithDescriptor:descriptor];
}

id<MTLComputeCommandEncoder> compute_encoder(id<MTLCommandBuffer> command_buffer,
                                             const PSFXFrameTargets &targets, TimestampPoints points) {
   if (!samples_timestamps(targets, points)) {
      return [command_buffer computeCommandEncoder];
   }

   MTLComputePassDescriptor *descriptor = [MTLComputePassDescriptor computePassDescriptor];
   MTLComputePassSampleBufferAttachmentDescriptor *attachment = descriptor.sampleBufferAttachments[0];

   descriptor.dispatchType = MTLDispatchTypeSerial;
   attachment.sampleBuffer = targets.timestamps;
   attachment.startOfEncoderSampleIndex = start_sample(targets, points);
   attachment.endOfEncoderSampleIndex = end_sample(targets, points);

   return [command_buffer computeCommandEncoderWithDescriptor:descriptor];
}

void attach_render_timestamps(MTLRenderPassDescriptor *descriptor, const PSFXFrameTargets &targets,
                              TimestampPoints points) {
   if (!samples_timestamps(targets, points)) {
      return;
   }

   MTLRenderPassSampleBufferAttachmentDescriptor *attachment = descriptor.sampleBufferAttachments[0];

   attachment.sampleBuffer = targets.timestamps;
   attachment.startOfVertexSampleIndex = start_sample(targets, points);
   attachment.endOfVertexSampleIndex = MTLCounterDontSample;
   attachment.startOfFragmentSampleIndex = MTLCounterDontSample;
   attachment.endOfFragmentSampleIndex = end_sample(targets, points);
}

}  // namespace

void ps_fx_encode_technique(id<MTLCommandBuffer> command_buffer, const PSFXBuiltTechnique &technique,
                            const PSFXFrameTargets &targets) {
   bool needs_backbuffer_copy = true;
   bool stencil_cleared = false;
   bool start_sampled = false;

   // The first encoder records the start, however the technique begins.
   auto take_start = [&start_sampled]() {
      bool is_first = !start_sampled;
      start_sampled = true;

      return is_first;
   };

   for (const PSFXBuiltPass &pass : technique.passes) {
      bool is_last_pass = &pass == &technique.passes.back();
      bool ends_with_mipmaps = !pass.generate_mipmaps.empty();
      bool pass_encoder_ends_technique = is_last_pass && !ends_with_mipmaps;

      if (needs_backbuffer_copy && targets.color != nil && targets.backbuffer != nil) {
         id<MTLBlitCommandEncoder> copy = blit_encoder(command_buffer, targets, {take_start(), false});
         [copy copyFromTexture:targets.backbuffer toTexture:targets.color];
         [copy endEncoding];
      }

      TimestampPoints pass_points = {take_start(), pass_encoder_ends_technique};

      if (pass.compute) {
         // Compute passes cannot write the back buffer.
         needs_backbuffer_copy = false;

         id<MTLComputeCommandEncoder> encoder = compute_encoder(command_buffer, targets, pass_points);
         [encoder setComputePipelineState:pass.compute_pipeline];

         if (pass.compute_uses_uniforms && targets.uniforms != nil) {
            [encoder setBuffer:targets.uniforms offset:targets.uniform_offset atIndex:0];
         }

         for (const PSFXBinding &binding : pass.textures) {
            [encoder setTexture:resolve(binding, targets) atIndex:binding.index];
         }

         for (const PSFXBinding &binding : pass.storages) {
            [encoder setTexture:binding.texture atIndex:binding.index];
         }

         [encoder dispatchThreadgroups:MTLSizeMake(pass.dispatch[0], pass.dispatch[1], pass.dispatch[2])
                 threadsPerThreadgroup:MTLSizeMake(pass.threads[0], pass.threads[1], pass.threads[2])];
         [encoder endEncoding];
      } else {
         MTLRenderPassDescriptor *descriptor = [MTLRenderPassDescriptor renderPassDescriptor];
         MTLLoadAction load = pass.clear_render_targets ? MTLLoadActionClear : MTLLoadActionLoad;
         NSUInteger attachment_width = 0;
         NSUInteger attachment_height = 0;

         if (pass.writes_backbuffer) {
            // The pipeline was built for the sRGB view; without one the pass
            // would hit a format mismatch, so it is skipped.
            bool srgb_view_missing = pass.srgb_backbuffer && targets.backbuffer_srgb == nil;

            if (srgb_view_missing) {
               continue;
            }

            needs_backbuffer_copy = true;
            descriptor.colorAttachments[0].texture = pass.srgb_backbuffer ? targets.backbuffer_srgb : targets.backbuffer;
            descriptor.colorAttachments[0].loadAction = load;
            descriptor.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
            descriptor.colorAttachments[0].storeAction = MTLStoreActionStore;
            attachment_width = targets.backbuffer.width;
            attachment_height = targets.backbuffer.height;
         } else {
            needs_backbuffer_copy = false;

            for (size_t target = 0; target < pass.render_targets.size(); target++) {
               descriptor.colorAttachments[target].texture = pass.render_targets[target];
               descriptor.colorAttachments[target].loadAction = load;
               descriptor.colorAttachments[target].clearColor = MTLClearColorMake(0, 0, 0, 0);
               descriptor.colorAttachments[target].storeAction = MTLStoreActionStore;
            }

            attachment_width = pass.render_targets.front().width;
            attachment_height = pass.render_targets.front().height;
         }

         bool attach_stencil = pass.uses_stencil && targets.stencil != nil
            && targets.stencil.width == attachment_width && targets.stencil.height == attachment_height;

         if (attach_stencil) {
            descriptor.stencilAttachment.texture = targets.stencil;
            descriptor.stencilAttachment.loadAction = stencil_cleared ? MTLLoadActionLoad : MTLLoadActionClear;
            descriptor.stencilAttachment.clearStencil = 0;
            descriptor.stencilAttachment.storeAction = MTLStoreActionStore;
            stencil_cleared = true;
         }

         attach_render_timestamps(descriptor, targets, pass_points);
         id<MTLRenderCommandEncoder> encoder = [command_buffer renderCommandEncoderWithDescriptor:descriptor];

         if (pass.uses_stencil && !attach_stencil) {
            // The pipeline was built with a stencil attachment this frame
            // cannot provide; skipping the pass is safer than a mismatch.
            [encoder endEncoding];
            continue;
         }

         [encoder setRenderPipelineState:pass.render_pipeline];

         if (attach_stencil && pass.depth_stencil != nil) {
            [encoder setDepthStencilState:pass.depth_stencil];
            [encoder setStencilReferenceValue:pass.stencil_reference];
         }

         MTLViewport viewport = {
            0.0,
            0.0,
            static_cast<double>(std::min<NSUInteger>(pass.viewport_width, attachment_width)),
            static_cast<double>(std::min<NSUInteger>(pass.viewport_height, attachment_height)),
            0.0,
            1.0,
         };
         [encoder setViewport:viewport];

         if (targets.uniforms != nil) {
            if (pass.vertex_uses_uniforms) {
               [encoder setVertexBuffer:targets.uniforms offset:targets.uniform_offset atIndex:0];
            }

            if (pass.fragment_uses_uniforms) {
               [encoder setFragmentBuffer:targets.uniforms offset:targets.uniform_offset atIndex:0];
            }
         }

         for (const PSFXBinding &binding : pass.textures) {
            id<MTLTexture> texture = resolve(binding, targets);

            [encoder setVertexTexture:texture atIndex:binding.index];
            [encoder setFragmentTexture:texture atIndex:binding.index];
         }

         [encoder drawPrimitives:pass.primitive vertexStart:0 vertexCount:pass.vertex_count];
         [encoder endEncoding];
      }

      if (ends_with_mipmaps) {
         id<MTLBlitCommandEncoder> mipmaps = blit_encoder(command_buffer, targets, {false, is_last_pass});

         for (id<MTLTexture> texture : pass.generate_mipmaps) {
            [mipmaps generateMipmapsForTexture:texture];
         }

         [mipmaps endEncoding];
      }
   }
}
