// Portions translated from ReShade runtime.cpp (load_effect):
// Copyright (C) 2014 Patrick Mours
// SPDX-License-Identifier: BSD-3-Clause

// HasResultAndType, used to track the type of every SPIR-V result.
#define SPV_ENABLE_UTILITY_CODE

#include "PSFXCompiler.h"

#include <algorithm>
#include <array>
#include <cctype>
#include <chrono>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <functional>
#include <memory>
#include <map>
#include <new>
#include <regex>
#include <set>
#include <unordered_map>
#include <vector>

#include <pthread.h>

#include "effect_codegen.hpp"
#include "effect_parser.hpp"
#include "effect_preprocessor.hpp"
#include "spirv_msl.hpp"

namespace {

using Clock = std::chrono::steady_clock;

double elapsed_ms(Clock::time_point start) {
   return std::chrono::duration<double, std::milli>(Clock::now() - start).count();
}

void append_error(std::string &errors, const std::string &text) {
   if (text.empty()) {
      return;
   }

   errors += text;

   if (errors.back() != '\n') {
      errors += '\n';
   }
}

std::string trim(const std::string &text) {
   const char *whitespace = " \t\r\n";
   size_t first = text.find_first_not_of(whitespace);

   if (first == std::string::npos) {
      return std::string();
   }

   size_t last = text.find_last_not_of(whitespace);

   return text.substr(first, last - first + 1);
}

// The overlay lists only definitions an effect author means to be edited.
// Engine-provided macros, header guards and private names are hidden, exactly
// as ReShade's own list hides them.
bool is_listed_definition(const std::string &name) {
   bool too_short = name.size() < 8;
   bool is_private = !name.empty() && name[0] == '_';
   bool is_engine_macro = name.compare(0, 7, "BUFFER_") == 0 || name.compare(0, 8, "RESHADE_") == 0;
   bool is_include_guard = name.find("INCLUDE_") != std::string::npos;

   return !(too_short || is_private || is_engine_macro || is_include_guard);
}

spirv_cross::MSLSamplerAddress metal_address(reshadefx::texture_address_mode mode) {
   switch (mode) {
      case reshadefx::texture_address_mode::wrap:
         return spirv_cross::MSL_SAMPLER_ADDRESS_REPEAT;
      case reshadefx::texture_address_mode::mirror:
         return spirv_cross::MSL_SAMPLER_ADDRESS_MIRRORED_REPEAT;
      case reshadefx::texture_address_mode::border:
         return spirv_cross::MSL_SAMPLER_ADDRESS_CLAMP_TO_BORDER;
      case reshadefx::texture_address_mode::clamp:
      default:
         return spirv_cross::MSL_SAMPLER_ADDRESS_CLAMP_TO_EDGE;
   }
}

// Sampler state is fixed at compile time in ReShade FX, so it is baked into
// the generated source as constexpr samplers. That keeps every effect clear
// of Metal's 16-sampler argument limit, which D3D and Vulkan effects do not
// observe. The filter bits follow the D3D encoding ReShade stores: 0x10
// minification, 0x04 magnification, 0x01 mip.
spirv_cross::MSLConstexprSampler metal_sampler(const reshadefx::sampler &info) {
   spirv_cross::MSLConstexprSampler sampler;
   const unsigned int filter = static_cast<unsigned int>(info.filter);
   bool anisotropic = info.filter == reshadefx::filter_mode::anisotropic;

   sampler.min_filter = (filter & 0x10u) != 0 ? spirv_cross::MSL_SAMPLER_FILTER_LINEAR
                                               : spirv_cross::MSL_SAMPLER_FILTER_NEAREST;
   sampler.mag_filter = (filter & 0x04u) != 0 ? spirv_cross::MSL_SAMPLER_FILTER_LINEAR
                                               : spirv_cross::MSL_SAMPLER_FILTER_NEAREST;
   sampler.mip_filter = (filter & 0x01u) != 0 ? spirv_cross::MSL_SAMPLER_MIP_FILTER_LINEAR
                                               : spirv_cross::MSL_SAMPLER_MIP_FILTER_NEAREST;
   sampler.s_address = metal_address(info.address_u);
   sampler.t_address = metal_address(info.address_v);
   sampler.r_address = metal_address(info.address_w);
   sampler.border_color = spirv_cross::MSL_SAMPLER_BORDER_COLOR_TRANSPARENT_BLACK;

   if (anisotropic) {
      sampler.anisotropy_enable = true;
      sampler.max_anisotropy = 16;
   }

   bool clamps_minimum = info.min_lod > 0.0f;
   bool clamps_maximum = info.max_lod < 1000.0f;

   if (clamps_minimum || clamps_maximum) {
      float minimum = std::max(info.min_lod, 0.0f);
      float maximum = std::min(info.max_lod, 1000.0f);

      sampler.lod_clamp_enable = true;
      sampler.lod_clamp_min = minimum;
      sampler.lod_clamp_max = std::max(maximum, minimum);
   }

   return sampler;
}

spv::ExecutionModel execution_model(reshadefx::shader_type type) {
   switch (type) {
      case reshadefx::shader_type::vertex:
         return spv::ExecutionModelVertex;
      case reshadefx::shader_type::pixel:
         return spv::ExecutionModelFragment;
      case reshadefx::shader_type::compute:
      default:
         return spv::ExecutionModelGLCompute;
   }
}

const reshadefx::sampler *find_sampler(const reshadefx::effect_module &module, uint32_t id) {
   for (const reshadefx::sampler &sampler : module.samplers) {
      if (sampler.id == id) {
         return &sampler;
      }
   }

   return nullptr;
}

// Function calls that form a cycle. HLSL does not allow recursion (X3500) and
// ReShade's front end does not check for it; SPIRV-Cross then follows the
// cycle until the thread's stack overflows, which takes the game down with it.
bool has_recursive_call(const std::vector<uint32_t> &words) {
   constexpr uint32_t kHeaderWords = 5;
   std::unordered_map<uint32_t, std::vector<uint32_t>> calls;
   uint32_t current = 0;

   for (size_t offset = kHeaderWords; offset < words.size();) {
      uint32_t count = words[offset] >> 16;
      uint32_t opcode = words[offset] & 0xFFFFu;

      if (count == 0 || offset + count > words.size()) {
         return false;
      }

      if (opcode == spv::OpFunction && count >= 3) {
         current = words[offset + 2];
         calls[current];
      } else if (opcode == spv::OpFunctionCall && count >= 4 && current != 0) {
         calls[current].push_back(words[offset + 3]);
      }

      offset += count;
   }

   // Iterative depth-first search: a call chain can be as deep as the
   // effect has functions, and this must not recurse itself.
   enum class Mark { unvisited, active, done };
   std::unordered_map<uint32_t, Mark> marks;
   std::vector<std::pair<uint32_t, size_t>> stack;

   for (const auto &root : calls) {
      if (marks[root.first] != Mark::unvisited) {
         continue;
      }

      stack.emplace_back(root.first, 0);
      marks[root.first] = Mark::active;

      while (!stack.empty()) {
         uint32_t function = stack.back().first;
         size_t &next = stack.back().second;
         const std::vector<uint32_t> &callees = calls[function];

         if (next == callees.size()) {
            marks[function] = Mark::done;
            stack.pop_back();
            continue;
         }

         uint32_t callee = callees[next++];
         Mark &mark = marks[callee];

         if (mark == Mark::active) {
            return true;
         }

         if (mark == Mark::unvisited) {
            mark = Mark::active;
            stack.emplace_back(callee, 0);
         }
      }
   }

   return false;
}

// Dynamic indices into arrays, vectors and matrices are clamped to the last
// element. D3D returns zero for out-of-range constant buffer reads and keeps
// other out-of-range accesses inside the resource; Metal has no such
// guarantee, and an index past a buffer or threadgroup array faults the GPU,
// which can stall the whole display. Clamping is what robust buffer access
// allows in Vulkan, and in-range indices are unaffected.
std::vector<uint32_t> with_clamped_indices(const std::vector<uint32_t> &words) {
   constexpr uint32_t kHeaderWords = 5;
   constexpr uint32_t kGlslUMin = 38;

   if (words.size() < kHeaderWords) {
      return words;
   }

   struct Composite {
      uint32_t element = 0;
      uint32_t length = 0;
      bool clampable = false;
   };

   std::unordered_map<uint32_t, uint32_t> result_types;
   std::unordered_map<uint32_t, uint32_t> int32_types;
   std::unordered_map<uint32_t, uint32_t> constants;
   std::unordered_map<uint32_t, Composite> composites;
   std::unordered_map<uint32_t, std::vector<uint32_t>> struct_members;
   std::unordered_map<uint32_t, uint32_t> pointees;
   uint32_t glsl = 0;
   size_t first_function = words.size();

   for (size_t offset = kHeaderWords; offset < words.size();) {
      uint32_t count = words[offset] >> 16;
      uint32_t opcode = words[offset] & 0xFFFFu;
      const uint32_t *operands = &words[offset + 1];

      if (count == 0 || offset + count > words.size()) {
         return words;
      }

      bool has_result = false;
      bool has_type = false;
      spv::HasResultAndType(static_cast<spv::Op>(opcode), &has_result, &has_type);

      if (has_result && has_type && count >= 3) {
         result_types[operands[1]] = operands[0];
      }

      switch (opcode) {
         case spv::OpExtInstImport:
            if (count >= 3 && std::strncmp(reinterpret_cast<const char *>(&operands[1]), "GLSL.std.450",
                                           (count - 2) * sizeof(uint32_t)) == 0) {
               glsl = operands[0];
            }
            break;
         case spv::OpTypeInt:
            if (count >= 4 && operands[1] == 32) {
               int32_types[operands[0]] = operands[2];
            }
            break;
         case spv::OpConstant:
            if (count >= 4) {
               constants[operands[1]] = operands[2];
            }
            break;
         case spv::OpTypeVector:
         case spv::OpTypeMatrix:
            if (count >= 4) {
               composites[operands[0]] = {operands[1], operands[2], true};
            }
            break;
         case spv::OpTypeArray:
            if (count >= 4) {
               auto length = constants.find(operands[2]);
               bool known = length != constants.end() && length->second > 0;
               composites[operands[0]] = {operands[1], known ? length->second : 0, known};
            }
            break;
         case spv::OpTypeRuntimeArray:
            if (count >= 3) {
               composites[operands[0]] = {operands[1], 0, false};
            }
            break;
         case spv::OpTypeStruct:
            struct_members[operands[0]].assign(operands + 1, operands + count - 1);
            break;
         case spv::OpTypePointer:
            if (count >= 4) {
               pointees[operands[0]] = operands[2];
            }
            break;
         case spv::OpFunction:
            first_function = std::min(first_function, offset);
            break;
         default:
            break;
      }

      offset += count;
   }

   if (glsl == 0 || first_function == words.size()) {
      return words;
   }

   uint32_t bound = words[3];
   std::map<std::pair<uint32_t, uint32_t>, uint32_t> new_constants;
   std::vector<uint32_t> constant_words;

   auto constant_for = [&](uint32_t type, uint32_t value) {
      for (const auto &existing : constants) {
         if (existing.second == value && result_types[existing.first] == type) {
            return existing.first;
         }
      }

      auto found = new_constants.find({type, value});

      if (found != new_constants.end()) {
         return found->second;
      }

      uint32_t id = bound++;
      constant_words.insert(constant_words.end(), {(4u << 16) | spv::OpConstant, type, id, value});
      new_constants[{type, value}] = id;

      return id;
   };

   std::vector<uint32_t> body;
   bool changed = false;

   // Emits a clamp of `index` to `length - 1` ahead of the instruction and
   // returns the id to use in its place.
   auto clamped = [&](uint32_t index, uint32_t length) {
      auto type = result_types.find(index);
      bool is_int32 = type != result_types.end() && int32_types.count(type->second) != 0;
      auto constant = constants.find(index);
      bool in_range = constant != constants.end() && constant->second < length;

      if (!is_int32 || in_range || length == 0) {
         return index;
      }

      uint32_t id = bound++;
      body.insert(body.end(), {(7u << 16) | spv::OpExtInst, type->second, id, glsl, kGlslUMin, index,
                               constant_for(type->second, length - 1)});
      result_types[id] = type->second;
      changed = true;

      return id;
   };

   for (size_t offset = first_function; offset < words.size();) {
      uint32_t count = words[offset] >> 16;
      uint32_t opcode = words[offset] & 0xFFFFu;
      std::vector<uint32_t> instruction(words.begin() + static_cast<std::ptrdiff_t>(offset),
                                        words.begin() + static_cast<std::ptrdiff_t>(offset + count));
      bool access_chain = (opcode == spv::OpAccessChain || opcode == spv::OpInBoundsAccessChain) && count >= 4;

      if (access_chain) {
         auto pointer = result_types.find(instruction[3]);
         uint32_t current = 0;

         if (pointer != result_types.end() && pointees.count(pointer->second) != 0) {
            current = pointees[pointer->second];
         }

         for (size_t operand = 4; operand < count && current != 0; operand++) {
            auto composite = composites.find(current);

            if (composite != composites.end()) {
               if (composite->second.clampable) {
                  instruction[operand] = clamped(instruction[operand], composite->second.length);
               }

               current = composite->second.element;
               continue;
            }

            auto members = struct_members.find(current);
            auto member = constants.find(instruction[operand]);
            bool valid_member = members != struct_members.end() && member != constants.end()
               && member->second < members->second.size();

            current = valid_member ? members->second[member->second] : 0;
         }
      } else if ((opcode == spv::OpVectorExtractDynamic && count >= 5)
                 || (opcode == spv::OpVectorInsertDynamic && count >= 6)) {
         size_t index_operand = opcode == spv::OpVectorExtractDynamic ? 4 : 5;
         auto vector_type = result_types.find(instruction[3]);
         auto composite = vector_type == result_types.end() ? composites.end() : composites.find(vector_type->second);

         if (composite != composites.end() && composite->second.clampable) {
            instruction[index_operand] = clamped(instruction[index_operand], composite->second.length);
         }
      }

      body.insert(body.end(), instruction.begin(), instruction.end());
      offset += count;
   }

   if (!changed) {
      return words;
   }

   std::vector<uint32_t> result(words.begin(), words.begin() + static_cast<std::ptrdiff_t>(first_function));
   result[3] = bound;
   result.insert(result.end(), constant_words.begin(), constant_words.end());
   result.insert(result.end(), body.begin(), body.end());

   return result;
}

// ReShade hands a sampler's MipLODBias to the API's sampler state, and D3D adds
// it to every level of detail, whether the shader gives the level or
// derivatives do, before MinLOD and MaxLOD clamp it. Metal samplers declared in
// shader source take no bias before MSL 4, so the bias goes onto each sample
// instead: a Bias operand where derivatives give the level, an addition where
// the shader gives it, and gradients scaled by 2^bias. Gathers and fetches
// have no level of detail to bias. `unresolved` counts samples whose sampler
// arrives through function calls that pass different biases; they keep none.
std::vector<uint32_t> with_sampler_lod_bias(const std::vector<uint32_t> &words,
                                            const reshadefx::effect_module &module, bool is_fragment,
                                            size_t &unresolved) {
   constexpr uint32_t kHeaderWords = 5;
   constexpr int kMaxCallDepth = 64;
   // D3D's range for a sampler's MipLODBias.
   constexpr float kMinBias = -16.0f;
   constexpr float kMaxBias = 15.99f;
   std::unordered_map<uint32_t, float> biases;

   for (const reshadefx::sampler &sampler : module.samplers) {
      bool has_bias = sampler.lod_bias != 0.0f && std::isfinite(sampler.lod_bias);

      if (has_bias) {
         biases[sampler.id] = std::clamp(sampler.lod_bias, kMinBias, kMaxBias);
      }
   }

   if (biases.empty() || words.size() < kHeaderWords) {
      return words;
   }

   std::unordered_map<uint32_t, uint32_t> result_types;
   std::unordered_map<uint32_t, uint32_t> sources;
   std::unordered_map<uint32_t, std::pair<uint32_t, size_t>> parameters;
   std::unordered_multimap<uint32_t, std::pair<uint32_t, std::vector<uint32_t>>> call_sites;
   std::unordered_map<uint32_t, uint32_t> vector_components;
   uint32_t float_type = 0;
   uint32_t entry_function = 0;
   uint32_t current_function = 0;
   size_t parameter_index = 0;
   size_t first_function = words.size();

   for (size_t offset = kHeaderWords; offset < words.size();) {
      uint32_t count = words[offset] >> 16;
      uint32_t opcode = words[offset] & 0xFFFFu;
      const uint32_t *operands = &words[offset + 1];

      if (count == 0 || offset + count > words.size()) {
         return words;
      }

      bool has_result = false;
      bool has_type = false;
      spv::HasResultAndType(static_cast<spv::Op>(opcode), &has_result, &has_type);

      if (has_result && has_type && count >= 3) {
         result_types[operands[1]] = operands[0];
      }

      switch (opcode) {
         case spv::OpTypeFloat:
            if (count >= 3 && operands[1] == 32 && float_type == 0) {
               float_type = operands[0];
            }
            break;
         case spv::OpTypeVector:
            if (count >= 4) {
               vector_components[operands[0]] = operands[1];
            }
            break;
         case spv::OpLoad:
         case spv::OpCopyObject:
            if (count >= 4) {
               sources[operands[1]] = operands[2];
            }
            break;
         case spv::OpEntryPoint:
            if (count >= 3 && entry_function == 0) {
               entry_function = operands[1];
            }
            break;
         case spv::OpFunction:
            first_function = std::min(first_function, offset);
            current_function = count >= 3 ? operands[1] : 0;
            parameter_index = 0;
            break;
         case spv::OpFunctionParameter:
            if (count >= 3) {
               parameters[operands[1]] = {current_function, parameter_index++};
            }
            break;
         case spv::OpFunctionCall:
            if (count >= 4) {
               std::vector<uint32_t> arguments(operands + 3, operands + count - 1);
               call_sites.emplace(current_function, std::make_pair(operands[2], std::move(arguments)));
            }
            break;
         default:
            break;
      }

      offset += count;
   }

   if (float_type == 0 || entry_function == 0 || first_function == words.size()) {
      return words;
   }

   // The module carries every function of the effect. Only those the entry
   // point reaches are translated, so only their calls and samples count.
   std::set<uint32_t> reachable = {entry_function};
   std::vector<uint32_t> pending = {entry_function};
   std::unordered_map<uint32_t, std::vector<std::vector<uint32_t>>> calls;

   while (!pending.empty()) {
      uint32_t caller = pending.back();
      pending.pop_back();

      auto sites = call_sites.equal_range(caller);

      for (auto site = sites.first; site != sites.second; ++site) {
         calls[site->second.first].push_back(site->second.second);

         if (reachable.insert(site->second.first).second) {
            pending.push_back(site->second.first);
         }
      }
   }

   struct Bias {
      bool known = false;
      float value = 0.0f;
   };

   // A sampler reached through loads, copies and function parameters. Any
   // other origin is a sampler variable without a bias.
   std::function<Bias(uint32_t, int)> resolve = [&](uint32_t id, int depth) -> Bias {
      if (depth > kMaxCallDepth) {
         return {};
      }

      auto bias = biases.find(id);

      if (bias != biases.end()) {
         return {true, bias->second};
      }

      auto source = sources.find(id);

      if (source != sources.end()) {
         return resolve(source->second, depth + 1);
      }

      auto parameter = parameters.find(id);

      if (parameter == parameters.end()) {
         return {true, 0.0f};
      }

      auto callers = calls.find(parameter->second.first);

      if (callers == calls.end() || callers->second.empty()) {
         return {};
      }

      Bias merged;

      for (const std::vector<uint32_t> &arguments : callers->second) {
         size_t index = parameter->second.second;
         Bias argument = index < arguments.size() ? resolve(arguments[index], depth + 1) : Bias();
         bool agrees = !merged.known || argument.value == merged.value;

         if (!argument.known || !agrees) {
            return {};
         }

         merged = argument;
      }

      return merged;
   };

   uint32_t bound = words[3];
   std::map<uint32_t, uint32_t> float_constants;
   std::vector<uint32_t> constant_words;

   auto constant_for = [&](float value) {
      uint32_t bits = 0;
      std::memcpy(&bits, &value, sizeof(bits));

      auto found = float_constants.find(bits);

      if (found != float_constants.end()) {
         return found->second;
      }

      uint32_t id = bound++;
      constant_words.insert(constant_words.end(), {(4u << 16) | spv::OpConstant, float_type, id, bits});
      float_constants[bits] = id;

      return id;
   };

   std::vector<uint32_t> body;
   bool changed = false;

   // Emits `value` times `scale` ahead of the instruction for a float or float
   // vector and returns the id to use in its place.
   auto scaled = [&](uint32_t value, float scale) {
      uint32_t type = result_types.count(value) != 0 ? result_types[value] : 0;
      bool is_scalar = type == float_type;
      bool is_vector = vector_components.count(type) != 0 && vector_components[type] == float_type;

      if (!is_scalar && !is_vector) {
         return value;
      }

      uint32_t id = bound++;
      spv::Op multiply = is_scalar ? spv::OpFMul : spv::OpVectorTimesScalar;
      body.insert(body.end(), {(5u << 16) | multiply, type, id, value, constant_for(scale)});
      changed = true;

      return id;
   };

   for (size_t offset = first_function; offset < words.size();) {
      uint32_t count = words[offset] >> 16;
      uint32_t opcode = words[offset] & 0xFFFFu;
      std::vector<uint32_t> instruction(words.begin() + static_cast<std::ptrdiff_t>(offset),
                                        words.begin() + static_cast<std::ptrdiff_t>(offset + count));

      if (opcode == spv::OpFunction && count >= 3) {
         current_function = instruction[2];
      }

      bool translated = reachable.count(current_function) != 0;
      bool implicit_lod = translated && opcode == spv::OpImageSampleImplicitLod && count >= 5;
      bool explicit_lod = translated && opcode == spv::OpImageSampleExplicitLod && count >= 7;
      Bias bias = implicit_lod || explicit_lod ? resolve(instruction[3], 0) : Bias{true, 0.0f};

      unresolved += bias.known ? 0 : 1;

      if (bias.known && bias.value != 0.0f) {
         uint32_t mask = count >= 6 ? instruction[5] : 0;

         if (implicit_lod && is_fragment && (mask & spv::ImageOperandsBiasMask) == 0) {
            // Bias is the lowest operand bit, so its value comes first.
            if (count == 5) {
               instruction.push_back(spv::ImageOperandsBiasMask);
               instruction.push_back(constant_for(bias.value));
            } else {
               instruction[5] = mask | spv::ImageOperandsBiasMask;
               instruction.insert(instruction.begin() + 6, constant_for(bias.value));
            }

            changed = true;
         } else if (explicit_lod && (mask & spv::ImageOperandsLodMask) != 0) {
            uint32_t lod = instruction[6];
            bool is_float = result_types.count(lod) != 0 && result_types[lod] == float_type;

            if (is_float) {
               uint32_t id = bound++;
               body.insert(body.end(), {(5u << 16) | spv::OpFAdd, float_type, id, lod, constant_for(bias.value)});
               instruction[6] = id;
               changed = true;
            }
         } else if (explicit_lod && (mask & spv::ImageOperandsGradMask) != 0 && count >= 8) {
            float scale = std::exp2(bias.value);

            instruction[6] = scaled(instruction[6], scale);
            instruction[7] = scaled(instruction[7], scale);
         }

         instruction[0] = (static_cast<uint32_t>(instruction.size()) << 16) | opcode;
      }

      body.insert(body.end(), instruction.begin(), instruction.end());
      offset += count;
   }

   if (!changed) {
      return words;
   }

   std::vector<uint32_t> result(words.begin(), words.begin() + static_cast<std::ptrdiff_t>(first_function));
   result[3] = bound;
   result.insert(result.end(), constant_words.begin(), constant_words.end());
   result.insert(result.end(), body.begin(), body.end());

   return result;
}

// Texel reads and writes outside a texture, or at a missing mip level, are
// undefined in Metal. D3D returns zero for such reads and drops such writes,
// and effects rely on it at their edges, so every read and write goes through
// a helper that checks the coordinate first.
const char *kGuardedTextureAccess = R"(template<typename T>
inline vec<T, 4> ps_fx_read(texture2d<T, access::sample> texture, uint2 coord, uint lod = 0)
{
    bool inside = lod < texture.get_num_mip_levels() && coord.x < texture.get_width(lod) && coord.y < texture.get_height(lod);
    return inside ? texture.read(coord, lod) : vec<T, 4>(0);
}
template<typename T>
inline vec<T, 4> ps_fx_read(texture2d<T, access::read> texture, uint2 coord, uint lod = 0)
{
    bool inside = lod < texture.get_num_mip_levels() && coord.x < texture.get_width(lod) && coord.y < texture.get_height(lod);
    return inside ? texture.read(coord, lod) : vec<T, 4>(0);
}
template<typename T>
inline vec<T, 4> ps_fx_read(texture2d<T, access::read_write> texture, uint2 coord, uint lod = 0)
{
    bool inside = lod == 0 && coord.x < texture.get_width() && coord.y < texture.get_height();
    return inside ? texture.read(coord) : vec<T, 4>(0);
}
template<typename T>
inline vec<T, 4> ps_fx_read(texture3d<T, access::sample> texture, uint3 coord, uint lod = 0)
{
    bool inside = lod < texture.get_num_mip_levels() && coord.x < texture.get_width(lod) && coord.y < texture.get_height(lod) && coord.z < texture.get_depth(lod);
    return inside ? texture.read(coord, lod) : vec<T, 4>(0);
}
template<typename T>
inline vec<T, 4> ps_fx_read(texture3d<T, access::read> texture, uint3 coord, uint lod = 0)
{
    bool inside = lod < texture.get_num_mip_levels() && coord.x < texture.get_width(lod) && coord.y < texture.get_height(lod) && coord.z < texture.get_depth(lod);
    return inside ? texture.read(coord, lod) : vec<T, 4>(0);
}
template<typename T>
inline vec<T, 4> ps_fx_read(texture3d<T, access::read_write> texture, uint3 coord, uint lod = 0)
{
    bool inside = lod == 0 && coord.x < texture.get_width() && coord.y < texture.get_height() && coord.z < texture.get_depth();
    return inside ? texture.read(coord) : vec<T, 4>(0);
}
template<typename T, typename V>
inline void ps_fx_write(texture2d<T, access::write> texture, V value, uint2 coord, uint lod = 0)
{
    if (lod == 0 && coord.x < texture.get_width() && coord.y < texture.get_height())
        texture.write(vec<T, 4>(value), coord);
}
template<typename T, typename V>
inline void ps_fx_write(texture2d<T, access::read_write> texture, V value, uint2 coord, uint lod = 0)
{
    if (lod == 0 && coord.x < texture.get_width() && coord.y < texture.get_height())
        texture.write(vec<T, 4>(value), coord);
}
template<typename T, typename V>
inline void ps_fx_write(texture3d<T, access::write> texture, V value, uint3 coord, uint lod = 0)
{
    if (lod == 0 && coord.x < texture.get_width() && coord.y < texture.get_height() && coord.z < texture.get_depth())
        texture.write(vec<T, 4>(value), coord);
}
template<typename T, typename V>
inline void ps_fx_write(texture3d<T, access::read_write> texture, V value, uint3 coord, uint lod = 0)
{
    if (lod == 0 && coord.x < texture.get_width() && coord.y < texture.get_height() && coord.z < texture.get_depth())
        texture.write(vec<T, 4>(value), coord);
}

)";

bool is_identifier_char(char character) {
   return std::isalnum(static_cast<unsigned char>(character)) != 0 || character == '_';
}

std::string trimmed(const std::string &text) {
   size_t first = text.find_first_not_of(" \t\n");
   size_t last = text.find_last_not_of(" \t\n");

   return first == std::string::npos ? std::string() : text.substr(first, last - first + 1);
}

// The type `name` was last declared with before `position`, read back from a declaration
// such as `float s = 0.0;` or `for (half s = ...`. Empty when no declaration is found.
std::string declared_type_before(const std::string &msl, size_t position, const std::string &name) {
   static const std::regex numeric_type(R"((?:float|half|int|uint|short|ushort|char|uchar|long|ulong|bool)[234]?)");

   for (size_t at = msl.rfind(name, position); at != std::string::npos; at = at == 0 ? std::string::npos : msl.rfind(name, at - 1)) {
      size_t after = at + name.size();
      bool whole_word = (at == 0 || !is_identifier_char(msl[at - 1])) && (after >= msl.size() || !is_identifier_char(msl[after]));

      if (!whole_word) {
         continue;
      }

      size_t type_end = at;

      while (type_end > 0 && msl[type_end - 1] == ' ') {
         type_end--;
      }

      size_t type_start = type_end;

      while (type_start > 0 && is_identifier_char(msl[type_start - 1])) {
         type_start--;
      }

      size_t next = msl.find_first_not_of(' ', after);
      bool initialized_or_ended = next != std::string::npos && (msl[next] == '=' || msl[next] == ';');
      std::string type = msl.substr(type_start, type_end - type_start);
      bool declares = type_end < at && initialized_or_ended && std::regex_match(type, numeric_type);

      if (declares) {
         return type;
      }
   }

   return std::string();
}

// The text between the parentheses of the `for` whose opening parenthesis is at `open`,
// split at its two top-level semicolons. False when the header does not close.
bool split_for_header(const std::string &msl, size_t open, std::array<std::string, 3> &parts, size_t &close) {
   int depth = 0;
   size_t part = 0;
   size_t part_start = open + 1;

   for (size_t index = open; index < msl.size(); index++) {
      char character = msl[index];
      bool opens = character == '(' || character == '[' || character == '{';
      bool closes = character == ')' || character == ']' || character == '}';

      if (opens) {
         depth++;
      } else if (closes && --depth == 0) {
         if (part != 2) {
            return false;
         }

         parts[2] = msl.substr(part_start, index - part_start);
         close = index;

         return true;
      } else if (character == ';' && depth == 1) {
         if (part == 2) {
            return false;
         }

         parts[part++] = msl.substr(part_start, index - part_start);
         part_start = index + 1;
      }
   }

   return false;
}

// The expressions of a for loop's step, split at top-level commas.
std::vector<std::string> step_expressions(const std::string &step) {
   std::vector<std::string> expressions;
   int depth = 0;
   size_t start = 0;

   for (size_t index = 0; index <= step.size(); index++) {
      char character = index < step.size() ? step[index] : ',';

      if (character == '(' || character == '[') {
         depth++;
      } else if (character == ')' || character == ']') {
         depth--;
      } else if (character == ',' && depth == 0) {
         expressions.push_back(trimmed(step.substr(start, index - start)));
         start = index + 1;
      }
   }

   return expressions;
}

// A loop whose float counter steps by a number the counter holds exactly (`i++`,
// `i += 2.0`, `d.x += 1.0`) runs the same on every compiler. A step such as 1.0 / 20.0 does not, and a
// step this check cannot read is treated the same way. The counter's type comes from its
// declaration, inside the for or before it: SPIRV-Cross declares counters before the loop
// when a loop steps more than one variable, as every loop with ADR 0066's count does.
bool has_inexact_float_counter_loop(const std::string &msl) {
   static const std::regex for_keyword(R"(\bfor \()");
   static const std::regex stepped_variable(R"((?:\+\+|--)?\s*([A-Za-z_][A-Za-z0-9_]*)[\s\S]*)");
   static const std::regex whole_number_step(
      R"(\s*(?:(?:\+\+|--)\s*[\w.]+|[\w.]+\s*(?:\+\+|--)|[\w.]+\s*[+-]=\s*\d+(?:\.0*)?)\s*)");

   for (std::sregex_iterator it(msl.begin(), msl.end(), for_keyword), end; it != end; ++it) {
      size_t open = static_cast<size_t>(it->position(0) + it->length(0) - 1);
      std::array<std::string, 3> parts;
      size_t close = 0;

      if (!split_for_header(msl, open, parts, close)) {
         continue;
      }

      for (const std::string &expression : step_expressions(parts[2])) {
         std::smatch variable;

         if (!std::regex_match(expression, variable, stepped_variable)) {
            continue;
         }

         std::string type = declared_type_before(msl, close, variable[1].str());
         bool float_counter = type.rfind("float", 0) == 0 || type.rfind("half", 0) == 0;
         bool exact_step = std::regex_match(expression, whole_number_step);

         if (float_counter && !exact_step) {
            return true;
         }
      }
   }

   return false;
}

// Relaxed and fast math let Metal's GPU compiler reassociate float math. It then
// unrolls a loop with a float counter (`for (float s = 0.0; s <= 1.0; s += 1.0 / 20.0)`)
// and merges the exit tests of the copies, so the loop runs 25 times where Direct3D
// runs it 20. Reassociation is turned off for a source that has such a loop, which keeps
// the counter exact and the other relaxations; sources without one are untouched,
// because the pragma costs a few percent of GPU time on the heavy effects.
std::string with_strict_reassociation(const std::string &msl) {
   const std::string marker = "using namespace metal;\n";
   size_t position = msl.find(marker);

   if (position == std::string::npos || !has_inexact_float_counter_loop(msl)) {
      return msl;
   }

   position += marker.size();

   return msl.substr(0, position) + "#pragma clang fp reassociate(off)\n" + msl.substr(position);
}

std::string with_guarded_texture_access(const std::string &msl) {
   static const std::regex access_call(R"(\b([A-Za-z_][A-Za-z0-9_]*)\.(read|write)\()");
   const std::string marker = "using namespace metal;\n";
   size_t position = msl.find(marker);

   if (position == std::string::npos || !std::regex_search(msl, access_call)) {
      return msl;
   }

   position += marker.size();

   std::string body = std::regex_replace(msl.substr(position), access_call, "ps_fx_$2($1, ");

   return msl.substr(0, position) + "\n" + kGuardedTextureAccess + body;
}

// ReShade emits every global variable into every entry point, including
// groupshared ones. D3D compilers drop those from vertex and pixel shaders;
// Metal rejects threadgroup variables outside kernels, so they are removed
// here. A graphics stage that really used one would be invalid in D3D too, and
// then fails translation with a missing-id error instead of compiling.
std::vector<uint32_t> without_workgroup_variables(const std::vector<uint32_t> &words) {
   constexpr uint32_t kHeaderWords = 5;
   constexpr uint32_t kOpName = 5;
   constexpr uint32_t kOpEntryPoint = 15;
   constexpr uint32_t kOpVariable = 59;
   constexpr uint32_t kOpDecorate = 71;
   constexpr uint32_t kStorageClassWorkgroup = 4;

   if (words.size() < kHeaderWords) {
      return words;
   }

   std::vector<uint32_t> removed;

   for (size_t offset = kHeaderWords; offset < words.size();) {
      uint32_t count = words[offset] >> 16;
      uint32_t opcode = words[offset] & 0xFFFFu;

      if (count == 0 || offset + count > words.size()) {
         return words;
      }

      if (opcode == kOpVariable && count >= 4 && words[offset + 3] == kStorageClassWorkgroup) {
         removed.push_back(words[offset + 2]);
      }

      offset += count;
   }

   if (removed.empty()) {
      return words;
   }

   auto is_removed = [&removed](uint32_t id) {
      return std::find(removed.begin(), removed.end(), id) != removed.end();
   };

   std::vector<uint32_t> result(words.begin(), words.begin() + kHeaderWords);

   for (size_t offset = kHeaderWords; offset < words.size();) {
      uint32_t count = words[offset] >> 16;
      uint32_t opcode = words[offset] & 0xFFFFu;
      bool targets_removed = (opcode == kOpName || opcode == kOpDecorate) && count >= 2
         && is_removed(words[offset + 1]);
      bool declares_removed = opcode == kOpVariable && count >= 4 && is_removed(words[offset + 2]);

      if (opcode == kOpEntryPoint && count >= 3) {
         // Execution model, function id, then a null-terminated name padded to
         // whole words, then the interface ids.
         size_t cursor = offset + 3;

         while (cursor < offset + count) {
            uint32_t word = words[cursor++];

            if ((word & 0xFF000000u) == 0 || (word & 0x00FF0000u) == 0
                || (word & 0x0000FF00u) == 0 || (word & 0x000000FFu) == 0) {
               break;
            }
         }

         std::vector<uint32_t> instruction(words.begin() + static_cast<std::ptrdiff_t>(offset),
                                           words.begin() + static_cast<std::ptrdiff_t>(cursor));

         for (size_t interface = cursor; interface < offset + count; interface++) {
            if (!is_removed(words[interface])) {
               instruction.push_back(words[interface]);
            }
         }

         instruction[0] = (static_cast<uint32_t>(instruction.size()) << 16) | opcode;
         result.insert(result.end(), instruction.begin(), instruction.end());
      } else if (!targets_removed && !declares_removed) {
         result.insert(result.end(), words.begin() + static_cast<std::ptrdiff_t>(offset),
                       words.begin() + static_cast<std::ptrdiff_t>(offset + count));
      }

      offset += count;
   }

   return result;
}

// HLSL has integer matrices; SPIR-V and Metal do not, yet ReShade emits them
// and SPIRV-Cross prints them by name. Effects only build and index them
// (dither tables), so a small column-array type per name used is enough. Any
// other use still fails in the Metal compiler with the type's name in it.
std::string with_integer_matrix_types(const std::string &msl) {
   static const std::regex matrix_name(R"(\b(int|uint|short|ushort)([234])x([234])\b)");
   std::set<std::string> names;
   std::string declarations;

   for (std::sregex_iterator it(msl.begin(), msl.end(), matrix_name), end; it != end; ++it) {
      names.insert(it->str());
   }

   if (names.empty()) {
      return msl;
   }

   for (const std::string &name : names) {
      const size_t cross = name.find('x');
      const std::string base = name.substr(0, cross - 1);
      const int columns = name[cross - 1] - '0';
      const std::string column = base + name[cross + 1];

      std::string parameters;
      std::string initializers;

      for (int index = 0; index < columns; index++) {
         std::string separator = index == 0 ? "" : ", ";

         parameters += separator + column + " c" + std::to_string(index);
         initializers += separator + "c" + std::to_string(index);
      }

      declarations += "struct " + name + "\n{\n"
         + "    " + column + " columns[" + std::to_string(columns) + "];\n"
         + "    " + name + "() = default;\n"
         + "    constexpr " + name + "(" + parameters + ") : columns{" + initializers + "} {}\n"
         + "    thread " + column + " &operator[](int i) thread { return columns[i]; }\n"
         + "    " + column + " operator[](int i) const thread { return columns[i]; }\n"
         + "    " + column + " operator[](int i) const constant { return columns[i]; }\n"
         + "};\n\n";
   }

   const std::string marker = "using namespace metal;\n";
   size_t position = msl.find(marker);

   if (position == std::string::npos) {
      return msl;
   }

   position += marker.size();

   return msl.substr(0, position) + "\n" + declarations + msl.substr(position);
}

// Metal forbids bool in stage outputs, so SPIRV-Cross declares a boolean
// varying as a short vector but still assigns the boolean to it. The explicit
// conversion it leaves out is added here; converting a short to itself is a
// no-op, so every assignment to such a member is wrapped.
std::string with_converted_boolean_outputs(const std::string &msl) {
   static const std::regex short_member(R"(\n\s+((?:u)?short[234]?) (m_\w+) \[\[user\()");
   std::map<std::string, std::string> members;

   for (std::sregex_iterator it(msl.begin(), msl.end(), short_member), end; it != end; ++it) {
      members[(*it)[2].str()] = (*it)[1].str();
   }

   std::string result = msl;

   for (const auto &member : members) {
      const std::regex assignment("(\\bout\\." + member.first + " = )([^;]+);");

      result = std::regex_replace(result, assignment, "$1" + member.second + "($2);");
   }

   // On the reading side the member is only converted where it lands in a
   // boolean local, so a varying that really is a 16-bit integer is untouched.
   for (const auto &member : members) {
      const std::regex read("(\\b(_\\w+) = )in\\." + member.first + ";");
      std::smatch match;
      std::string::const_iterator cursor = result.cbegin();
      std::string rewritten;

      while (std::regex_search(cursor, result.cend(), match, read)) {
         const std::regex declaration("\\b(bool[234]?) " + match[2].str() + "\\b");
         std::smatch declared;
         std::string replacement = match[0].str();

         if (std::regex_search(result, declared, declaration)) {
            replacement = match[1].str() + declared[1].str() + "(in." + member.first + ");";
         }

         rewritten.append(cursor, match[0].first);
         rewritten += replacement;
         cursor = match[0].second;
      }

      rewritten.append(cursor, result.cend());
      result = std::move(rewritten);
   }

   return result;
}

// Component kinds a pixel shader's color outputs must have, per location,
// from the formats of the render targets the passes using it write: 'f'
// float, 'i' signed, 'u' unsigned, 0 unknown or disagreeing between passes.
using PSFXOutputKinds = std::array<char, 8>;

char format_kind(reshadefx::texture_format format) {
   switch (format) {
      case reshadefx::texture_format::r32i:
      case reshadefx::texture_format::rgba32i:
         return 'i';
      case reshadefx::texture_format::r32u:
      case reshadefx::texture_format::rgba32u:
         return 'u';
      default:
         return 'f';
   }
}

std::unordered_map<std::string, PSFXOutputKinds> pixel_output_kinds(const reshadefx::effect_module &module) {
   std::unordered_map<std::string, PSFXOutputKinds> kinds;
   std::unordered_map<std::string, bool> seen;

   for (const reshadefx::technique &technique : module.techniques) {
      for (const reshadefx::pass &pass : technique.passes) {
         if (pass.ps_entry_point.empty()) {
            continue;
         }

         PSFXOutputKinds pass_kinds = {};

         if (pass.render_target_names[0].empty()) {
            pass_kinds[0] = 'f';
         }

         for (size_t target = 0; target < 8 && !pass.render_target_names[target].empty(); target++) {
            for (const reshadefx::texture &texture : module.textures) {
               if (texture.unique_name == pass.render_target_names[target]) {
                  pass_kinds[target] = format_kind(texture.format);
               }
            }
         }

         PSFXOutputKinds &merged = kinds[pass.ps_entry_point];

         if (!seen[pass.ps_entry_point]) {
            merged = pass_kinds;
            seen[pass.ps_entry_point] = true;
            continue;
         }

         for (size_t target = 0; target < 8; target++) {
            if (merged[target] != pass_kinds[target]) {
               merged[target] = 0;
            }
         }
      }
   }

   return kinds;
}

// D3D stores a pixel shader's integer output into a render target of the
// other signedness, or converts between float and integer targets; Metal
// rejects the pipeline instead. Each color output is retyped to what its
// render target holds and every write into it converted: a bit cast between
// signed and unsigned, a value conversion otherwise.
std::string with_matched_color_outputs(const std::string &msl, const PSFXOutputKinds &kinds) {
   static const std::regex color_member(R"(\n(\s+)(float|half|int|uint|short|ushort)([234]?) (m_\w+|\w+) \[\[color\((\d)\)\]\];)");
   std::string result = msl;
   std::vector<std::smatch> members;

   for (std::sregex_iterator it(msl.begin(), msl.end(), color_member), end; it != end; ++it) {
      members.push_back(*it);
   }

   for (const std::smatch &member : members) {
      const std::string base = member[2].str();
      const std::string width = member[3].str();
      const std::string name = member[4].str();
      const size_t location = static_cast<size_t>(member[5].str()[0] - '0');
      const char kind = location < kinds.size() ? kinds[location] : 0;
      const char declared = base == "int" || base == "short" ? 'i'
         : (base == "uint" || base == "ushort" ? 'u' : 'f');

      if (kind == 0 || kind == declared) {
         continue;
      }

      const std::string target_base = kind == 'i' ? "int" : (kind == 'u' ? "uint" : "float");
      const bool bit_cast = kind != 'f' && declared != 'f';

      result = std::regex_replace(result, std::regex(" " + base + width + " " + name + " \\[\\[color\\("),
                                  " " + target_base + width + " " + name + " [[color(");

      const std::regex write("(\\bout\\." + name + ")(\\.[xyzw]+)? = ([^;]+);");
      std::smatch match;
      std::string::const_iterator cursor = result.cbegin();
      std::string rewritten;

      while (std::regex_search(cursor, result.cend(), match, write)) {
         const size_t components = match[2].matched ? static_cast<size_t>(match[2].length()) - 1
                                                    : (width.empty() ? 1u : static_cast<size_t>(width[0] - '0'));
         const std::string type = target_base + (components > 1 ? std::to_string(components) : std::string());
         const std::string value = bit_cast ? "as_type<" + type + ">(" + match[3].str() + ")"
                                            : type + "(" + match[3].str() + ")";

         rewritten.append(cursor, match[0].first);
         rewritten += match[1].str() + match[2].str() + " = " + value + ";";
         cursor = match[0].second;
      }

      rewritten.append(cursor, result.cend());
      result = std::move(rewritten);
   }

   return result;
}

bool translate_entry_point(reshadefx::codegen &backend, const reshadefx::effect_module &module,
                           const std::string &name, reshadefx::shader_type type,
                           uint32_t msl_version, const PSFXOutputKinds *output_kinds,
                           PSFXEntryPoint &out, std::string &errors) {
   std::string spirv;
   std::string assembly;
   std::string assembly_errors;

   if (!backend.assemble_code_for_entry_point(name, spirv, assembly, assembly_errors)) {
      append_error(errors, assembly_errors);
      append_error(errors, "error: " + name + ": no SPIR-V was generated for this entry point");

      return false;
   }

   if (spirv.empty() || spirv.size() % sizeof(uint32_t) != 0) {
      append_error(errors, "error: " + name + ": generated SPIR-V is malformed");

      return false;
   }

   std::vector<uint32_t> words(spirv.size() / sizeof(uint32_t));
   std::memcpy(words.data(), spirv.data(), spirv.size());

   if (has_recursive_call(words)) {
      append_error(errors, "error X3500: " + name + ": recursive function calls are not allowed");

      return false;
   }

   if (type != reshadefx::shader_type::compute) {
      words = without_workgroup_variables(words);
   }

   words = with_clamped_indices(words);

   size_t unbiased_samples = 0;
   words = with_sampler_lod_bias(words, module, type == reshadefx::shader_type::pixel, unbiased_samples);

   if (unbiased_samples > 0) {
      append_error(errors, "warning: " + name + ": " + std::to_string(unbiased_samples)
                              + " sample(s) take no MipLODBias because their function receives samplers"
                                " with different biases");
   }

   spirv_cross::CompilerMSL compiler(std::move(words));
   const spv::ExecutionModel model = execution_model(type);

   // Performance Mode: each specialization constant takes its filled-in value
   // and loses its SpecId, so SPIRV-Cross declares a plain Metal constant the
   // compiler folds, rather than a function constant every pipeline would
   // have to specialize.
   for (const spirv_cross::SpecializationConstant &constant : compiler.get_specialization_constants()) {
      if (constant.constant_id < module.spec_constants.size()) {
         compiler.get_constant(constant.id).m.c[0].r[0].u32 =
            module.spec_constants[constant.constant_id].initializer_value.as_uint[0];
      }

      compiler.unset_decoration(constant.id, spv::DecorationSpecId);
   }

   spirv_cross::CompilerMSL::Options options = compiler.get_msl_options();
   options.platform = spirv_cross::CompilerMSL::Options::macOS;
   options.msl_version = spirv_cross::CompilerMSL::Options::make_msl_version(msl_version / 100,
                                                                             msl_version % 100);

   // Metal 1D textures have no mipmaps and no level-of-detail sampling, both of
   // which effects use, so they become 2D textures one texel high. The runtime
   // allocates them the same way.
   options.texture_1D_as_2D = true;

   // ReShade targets APIs that let a pixel shader write fewer components than
   // the render target holds. Metal requires the full width, so outputs are
   // widened here rather than by rewriting generated text.
   options.pad_fragment_output_components = true;
   compiler.set_msl_options(options);

   for (uint32_t location = 0; location < 8; location++) {
      compiler.set_fragment_output_components(location, 4);
   }

   spirv_cross::ShaderResources resources = compiler.get_shader_resources();
   uint32_t sampled_count = 0;
   uint32_t storage_count = 0;

   for (const spirv_cross::Resource &resource : resources.sampled_images) {
      uint32_t binding = compiler.get_decoration(resource.id, spv::DecorationBinding);

      sampled_count = std::max(sampled_count, binding + 1);
   }

   for (const spirv_cross::Resource &resource : resources.storage_images) {
      uint32_t binding = compiler.get_decoration(resource.id, spv::DecorationBinding);

      storage_count = std::max(storage_count, binding + 1);
   }

   bool has_separate_resources = !resources.separate_images.empty()
      || !resources.separate_samplers.empty();

   if (has_separate_resources) {
      append_error(errors, "error: " + name
                              + ": separate texture and sampler objects are not supported");

      return false;
   }

   if (sampled_count + storage_count > kPSFXMaxTextureBindings) {
      append_error(errors, "error: " + name + ": uses " + std::to_string(sampled_count)
                              + " textures and " + std::to_string(storage_count)
                              + " storages, more than the " + std::to_string(kPSFXMaxTextureBindings)
                              + " texture bindings Metal allows per shader");

      return false;
   }

   for (const spirv_cross::Resource &resource : resources.sampled_images) {
      uint32_t binding = compiler.get_decoration(resource.id, spv::DecorationBinding);
      uint32_t set = compiler.get_decoration(resource.id, spv::DecorationDescriptorSet);
      const reshadefx::sampler *sampler = find_sampler(module, resource.id);

      if (sampler == nullptr) {
         append_error(errors, "error: " + name + ": a sampled texture does not match any sampler");

         return false;
      }

      spirv_cross::MSLResourceBinding remap;
      remap.stage = model;
      remap.desc_set = set;
      remap.binding = binding;
      remap.count = 1;
      remap.msl_texture = binding;
      remap.msl_sampler = binding;
      compiler.add_msl_resource_binding(remap);
      compiler.remap_constexpr_sampler_by_binding(set, binding, metal_sampler(*sampler));
   }

   for (const spirv_cross::Resource &resource : resources.storage_images) {
      uint32_t binding = compiler.get_decoration(resource.id, spv::DecorationBinding);
      uint32_t set = compiler.get_decoration(resource.id, spv::DecorationDescriptorSet);

      spirv_cross::MSLResourceBinding remap;
      remap.stage = model;
      remap.desc_set = set;
      remap.binding = binding;
      remap.count = 1;
      remap.msl_texture = sampled_count + binding;
      compiler.add_msl_resource_binding(remap);
   }

   for (const spirv_cross::Resource &resource : resources.uniform_buffers) {
      uint32_t binding = compiler.get_decoration(resource.id, spv::DecorationBinding);
      uint32_t set = compiler.get_decoration(resource.id, spv::DecorationDescriptorSet);

      spirv_cross::MSLResourceBinding remap;
      remap.stage = model;
      remap.desc_set = set;
      remap.binding = binding;
      remap.count = 1;
      remap.msl_buffer = 0;
      compiler.add_msl_resource_binding(remap);
      out.uses_uniform_buffer = true;
   }

   out.msl = with_converted_boolean_outputs(
      with_integer_matrix_types(with_guarded_texture_access(with_strict_reassociation(compiler.compile()))));

   if (output_kinds != nullptr) {
      out.msl = with_matched_color_outputs(out.msl, *output_kinds);
   }
   out.name = name;
   out.type = type;
   out.function_name = compiler.get_cleansed_entry_point_name(name, model);
   out.sampled_texture_count = sampled_count;
   out.storage_texture_base = sampled_count;
   out.storage_texture_count = storage_count;

   if (type == reshadefx::shader_type::compute) {
      for (uint32_t axis = 0; axis < 3; axis++) {
         uint32_t size = compiler.get_execution_mode_argument(spv::ExecutionModeLocalSize, axis);

         out.threads[axis] = size == 0 ? 1 : size;
      }
   }

   return true;
}

// ReShade rejects these after parsing, before any resource exists.
bool validate_module(const reshadefx::effect_module &module, std::string &errors) {
   bool valid = true;

   for (const reshadefx::texture &texture : module.textures) {
      bool semantic_is_written = !texture.semantic.empty()
         && (texture.render_target || texture.storage_access);

      if (semantic_is_written) {
         append_error(errors, "error: " + texture.unique_name
                                 + ": texture with a semantic used as a render target or storage");
         valid = false;
      }
   }

   return valid;
}

void warn_of_render_target_reads(const reshadefx::effect_module &module, std::string &errors) {
   for (const reshadefx::technique &technique : module.techniques) {
      for (size_t pass_index = 0; pass_index < technique.passes.size(); pass_index++) {
         const reshadefx::pass &pass = technique.passes[pass_index];
         std::vector<std::string> warned;

         for (const reshadefx::texture_binding &binding : pass.texture_bindings) {
            if (binding.index >= module.samplers.size()) {
               continue;
            }

            const std::string &texture = module.samplers[binding.index].texture_name;
            bool is_warned = std::find(warned.begin(), warned.end(), texture) != warned.end();

            if (is_warned || !ps_fx_pass_renders_to(pass, texture)) {
               continue;
            }

            warned.push_back(texture);
            append_error(errors, "warning: " + technique.name + " pass " + std::to_string(pass_index) + ": '"
                                    + texture + "' reads as zero in the pass that renders to it, as on Direct3D 11");
         }
      }
   }
}

// ReShade fills every specialization constant from the preset once the effect
// is parsed. The SPIR-V generator splits a uniform into one scalar constant
// per component, in component order, so the n-th constant of a uniform takes
// the n-th value the preset lists for it, read as the uniform store reads it.
void fill_spec_constants(reshadefx::effect_module &module, const PSFXIni &preset,
                         const std::string &section) {
   // A preset value holds at most 16 components, as reshadefx::constant does.
   constexpr size_t listed_components = 16;
   std::unordered_map<std::string, size_t> components_seen;

   for (reshadefx::uniform &constant : module.spec_constants) {
      const size_t component = components_seen[constant.name]++;
      bool preset_lists_value = preset.has(section, constant.name) && component < listed_components;

      if (!preset_lists_value) {
         continue;
      }

      reshadefx::constant values = {};

      switch (constant.type.base) {
         case reshadefx::type::t_int:
         case reshadefx::type::t_min16int:
            preset.get_ints(section, constant.name, values.as_int, listed_components);
            break;
         case reshadefx::type::t_bool:
            preset.get_uints(section, constant.name, values.as_uint, listed_components);
            values.as_uint[component] = values.as_uint[component] != 0 ? 1 : 0;
            break;
         case reshadefx::type::t_uint:
         case reshadefx::type::t_min16uint:
            preset.get_uints(section, constant.name, values.as_uint, listed_components);
            break;
         case reshadefx::type::t_float:
         case reshadefx::type::t_min16float:
            preset.get_floats(section, constant.name, values.as_float, listed_components);
            break;
         default:
            continue;
      }

      constant.initializer_value.as_uint[0] = values.as_uint[component];
   }
}

// Folds a macro the way the effect's code would: its name, expanded by the
// effect's own preprocessor, initializes a float uniform in a separate parse,
// so (250*2), 500.0f and the name of another macro all give the number the
// effect used. Runs after the effect's parse, whose input it must not join.
bool fold_macro(reshadefx::preprocessor &preprocessor, const std::string &name, float &value) {
   size_t start = preprocessor.output().size();

   if (!preprocessor.append_string("uniform float PSMacroValue = " + name + ";\n")) {
      return false;
   }

   std::unique_ptr<reshadefx::codegen> backend(reshadefx::create_codegen_spirv(true, false, false, false, false));
   reshadefx::parser parser;

   if (!parser.parse(preprocessor.output().substr(start), backend.get())) {
      return false;
   }

   const std::vector<reshadefx::uniform> &uniforms = backend->module().uniforms;
   bool is_folded = uniforms.size() == 1 && uniforms[0].has_initializer_value && uniforms[0].type.is_scalar()
      && uniforms[0].type.is_floating_point();

   if (!is_folded || !std::isfinite(uniforms[0].initializer_value.as_float[0])) {
      return false;
   }

   value = uniforms[0].initializer_value.as_float[0];

   return true;
}

void compile_into(const PSFXCompileRequest &request, PSFXCompileResult &result) {
   Clock::time_point start = Clock::now();

   reshadefx::preprocessor preprocessor;

   preprocessor.add_macro_definition("__RESHADE__", std::to_string(kPSFXReShadeVersion));
   preprocessor.add_macro_definition("__RESHADE_PERMUTATION__", "0");
   preprocessor.add_macro_definition("__RESHADE_PERFORMANCE_MODE__", request.performance_mode ? "1" : "0");
   preprocessor.add_macro_definition("__VENDOR__", std::to_string(request.vendor_id));
   preprocessor.add_macro_definition("__DEVICE__", std::to_string(request.device_id));
   uint32_t renderer_id = ps_fx_renderer_id_from_text(std::getenv("PS_FX_RENDERER_ID"), request.renderer_id);

   preprocessor.add_macro_definition("__RENDERER__", std::to_string(renderer_id));
   preprocessor.add_macro_definition("__APPLICATION__", "0");
   preprocessor.add_macro_definition("BUFFER_WIDTH", std::to_string(request.buffer_width));
   preprocessor.add_macro_definition("BUFFER_HEIGHT", std::to_string(request.buffer_height));
   preprocessor.add_macro_definition("BUFFER_RCP_WIDTH", "(1.0 / BUFFER_WIDTH)");
   preprocessor.add_macro_definition("BUFFER_RCP_HEIGHT", "(1.0 / BUFFER_HEIGHT)");
   preprocessor.add_macro_definition("BUFFER_COLOR_SPACE", std::to_string(request.color_space));
   preprocessor.add_macro_definition("BUFFER_COLOR_FORMAT", std::to_string(request.color_format));
   preprocessor.add_macro_definition("BUFFER_COLOR_BIT_DEPTH",
                                     std::to_string(request.color_bit_depth));

   for (const std::pair<std::string, std::string> &definition : request.definitions) {
      if (definition.first.empty()) {
         continue;
      }

      preprocessor.add_macro_definition(definition.first,
                                        definition.second.empty() ? "1" : definition.second);
   }

   for (const std::filesystem::path &include_path : request.include_paths) {
      preprocessor.add_include_path(include_path);
   }

   // Conversion macros ReShade adds for effects written against older versions.
   preprocessor.append_string(
      "#define tex2Doffset(s, coords, offset) tex2D(s, coords, offset)\n"
      "#define tex2Dlodoffset(s, coords, offset) tex2Dlod(s, coords, offset)\n"
      "#define tex2Dgather(s, t, c) tex2Dgather##c(s, t)\n"
      "#define tex2Dgatheroffset(s, t, o, c) tex2Dgather##c(s, t, o)\n"
      "#define tex2Dgather0 tex2DgatherR\n"
      "#define tex2Dgather1 tex2DgatherG\n"
      "#define tex2Dgather2 tex2DgatherB\n"
      "#define tex2Dgather3 tex2DgatherA\n");

   bool preprocessed = preprocessor.append_file(request.source_file);

   append_error(result.errors, preprocessor.errors());
   result.included_files = preprocessor.included_files();
   std::sort(result.included_files.begin(), result.included_files.end());

   std::vector<std::string> depth_macros;

   for (const std::pair<std::string, std::string> &definition :
        preprocessor.used_macro_definitions()) {
      if (is_listed_definition(definition.first)) {
         result.used_definitions.emplace_back(definition.first, trim(definition.second));
      }

      if (definition.first.compare(0, 14, "RESHADE_DEPTH_") == 0) {
         depth_macros.push_back(definition.first);
      }
   }

   std::sort(result.used_definitions.begin(), result.used_definitions.end());
   result.preprocess_ms = elapsed_ms(start);

   if (!preprocessed) {
      return;
   }

   start = Clock::now();

   // Without debug names SPIRV-Cross names every function and variable by id.
   // Effect names otherwise collide with Metal built-ins such as max3, which
   // turns valid effects into ambiguous calls.
   std::unique_ptr<reshadefx::codegen> backend(
      reshadefx::create_codegen_spirv(true, false, request.performance_mode, false, false));
   reshadefx::parser parser;

   bool parsed = parser.parse(preprocessor.output(), backend.get());

   append_error(result.errors, parser.errors());
   result.module = backend->module();

   if (parsed) {
      for (const std::string &name : depth_macros) {
         float value = 0.0f;

         if (fold_macro(preprocessor, name, value)) {
            result.depth_constants.emplace_back(name, value);
         } else {
            result.unresolved_depth_definitions.push_back(name);
         }
      }
   }

   result.parse_ms = elapsed_ms(start);

   if (!parsed || !validate_module(result.module, result.errors)) {
      return;
   }

   warn_of_render_target_reads(result.module, result.errors);
   fill_spec_constants(result.module, request.preset, request.preset_section);

   start = Clock::now();

   bool translated = true;
   const std::unordered_map<std::string, PSFXOutputKinds> output_kinds = pixel_output_kinds(result.module);

   for (const std::pair<std::string, reshadefx::shader_type> &entry : result.module.entry_points) {
      PSFXEntryPoint entry_point;
      auto kinds = output_kinds.find(entry.first);
      const PSFXOutputKinds *entry_kinds = kinds == output_kinds.end() ? nullptr : &kinds->second;

      try {
         if (!translate_entry_point(*backend, result.module, entry.first, entry.second,
                                    request.msl_version, entry_kinds, entry_point, result.errors)) {
            translated = false;
            continue;
         }
      } catch (const std::exception &failure) {
         append_error(result.errors, "error: " + entry.first + ": SPIR-V to Metal translation failed: "
                                        + failure.what());
         translated = false;
         continue;
      }

      result.entry_points.emplace(entry.first, std::move(entry_point));
   }

   result.translate_ms = elapsed_ms(start);
   result.success = translated;
}

}  // namespace

uint32_t ps_fx_renderer_id_from_text(const char *text, uint32_t fallback) {
   constexpr unsigned long kLargestRendererId = 0xfffff;

   if (text == nullptr || text[0] == '\0') {
      return fallback;
   }

   char *end = nullptr;
   bool is_hex = text[0] == '0' && (text[1] == 'x' || text[1] == 'X');
   unsigned long value = std::strtoul(text, &end, is_hex ? 16 : 10);
   bool whole_text = end != text && *end == '\0';
   bool in_range = value >= 1 && value <= kLargestRendererId;

   return whole_text && in_range && text[0] != '-' ? static_cast<uint32_t>(value) : fallback;
}

PSFXCompileResult ps_fx_compile(const PSFXCompileRequest &request) {
   PSFXCompileResult result;

   try {
      compile_into(request, result);
   } catch (const std::bad_alloc &) {
      result.success = false;
      append_error(result.errors, "error: ran out of memory while compiling the effect");
   } catch (const std::exception &failure) {
      result.success = false;
      append_error(result.errors, std::string("error: internal compiler error: ") + failure.what());
   } catch (...) {
      result.success = false;
      append_error(result.errors, "error: internal compiler error");
   }

   return result;
}

namespace {

constexpr size_t kCompilerStackBytes = 64u * 1024u * 1024u;

struct StackJob {
   const PSFXCompileRequest *request;
   PSFXCompileResult *result;
};

void *run_stack_job(void *argument) {
   StackJob *job = static_cast<StackJob *>(argument);

   *job->result = ps_fx_compile(*job->request);

   return nullptr;
}

}  // namespace

PSFXCompileResult ps_fx_compile_on_large_stack(const PSFXCompileRequest &request) {
   PSFXCompileResult result;
   StackJob job = {&request, &result};
   pthread_attr_t attributes;
   pthread_t thread;

   bool started = pthread_attr_init(&attributes) == 0
      && pthread_attr_setstacksize(&attributes, kCompilerStackBytes) == 0
      && pthread_create(&thread, &attributes, run_stack_job, &job) == 0;

   pthread_attr_destroy(&attributes);

   if (!started) {
      result.errors = "error: could not start a compiler thread\n";

      return result;
   }

   pthread_join(thread, nullptr);

   return result;
}

bool ps_fx_pass_renders_to(const reshadefx::pass &pass, const std::string &texture_name) {
   // ReShade binds the render targets from slot 0 up to the first empty one, and a pass whose
   // slot 0 is empty draws to the back buffer alone. A name after a gap is never bound.
   for (const std::string &target : pass.render_target_names) {
      if (target.empty()) {
         break;
      }

      if (target == texture_name) {
         return true;
      }
   }

   return false;
}
