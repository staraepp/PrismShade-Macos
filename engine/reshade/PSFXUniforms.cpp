// Translated from ReShade runtime.cpp (reset_uniform_value, get/set_uniform_value,
// load_current_preset, save_current_preset, render_effects):
// Copyright (C) 2014 Patrick Mours
// SPDX-License-Identifier: BSD-3-Clause

#include "PSFXUniforms.h"

#include <algorithm>
#include <cfloat>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <iterator>

#include "PSFXIni.h"

namespace {

// Effects that ask for a random value without a range get Windows' RAND_MAX,
// which is what they were written and tuned against.
constexpr int kWindowsRandMax = 32767;

const reshadefx::annotation *find_annotation(const std::vector<reshadefx::annotation> &annotations,
                                             std::string_view name) {
   for (const reshadefx::annotation &annotation : annotations) {
      if (annotation.name == name) {
         return &annotation;
      }
   }

   return nullptr;
}

int next_random(uint32_t &state) {
   // xorshift32, reduced to Windows' rand() range.
   uint32_t value = state == 0 ? 0x9E3779B9u : state;

   value ^= value << 13;
   value ^= value >> 17;
   value ^= value << 5;
   state = value;

   return static_cast<int>(value % (static_cast<uint32_t>(kWindowsRandMax) + 1u));
}

bool is_float_base(const reshadefx::type &type) {
   return type.is_floating_point();
}

// A NaN or infinite float, typed in the game or hand-written in a preset, would
// otherwise reach the shader as is. NaN is held to zero, an infinity to the
// float's limit.
bool all_finite(const float *values, size_t count) {
   for (size_t index = 0; index < count; index++) {
      if (!std::isfinite(values[index])) {
         return false;
      }
   }

   return true;
}

float finite_float(float value) {
   if (std::isnan(value)) {
      return 0.0f;
   }

   return std::clamp(value, -FLT_MAX, FLT_MAX);
}

// Casting a float outside the target's range, or NaN, is undefined behavior
// in C++, and presets and annotations can hold any value. These saturate and
// read NaN as zero, which is what the ARM64 conversion instructions give, so
// values on Apple silicon are unchanged.
int32_t saturated_int(float value) {
   bool is_nan = std::isnan(value);

   if (is_nan) {
      return 0;
   }

   if (value >= 2147483648.0f) {
      return INT32_MAX;
   }

   if (value <= -2147483648.0f) {
      return INT32_MIN;
   }

   return static_cast<int32_t>(value);
}

uint32_t saturated_uint(float value) {
   bool is_nan = std::isnan(value);
   bool is_negative = value <= 0.0f;

   if (is_nan || is_negative) {
      return 0;
   }

   if (value >= 4294967296.0f) {
      return UINT32_MAX;
   }

   return static_cast<uint32_t>(value);
}

size_t array_length_of(const reshadefx::type &type) {
   return type.is_array() ? type.array_length : 1u;
}

}  // namespace

PSFXSpecial ps_fx_special_from_source(std::string_view source) {
   if (source.empty()) {
      return PSFXSpecial::none;
   }

   struct Mapping {
      const char *name;
      PSFXSpecial special;
   };

   static const Mapping mappings[] = {
      {"frametime", PSFXSpecial::frame_time},
      {"framecount", PSFXSpecial::frame_count},
      {"random", PSFXSpecial::random},
      {"pingpong", PSFXSpecial::ping_pong},
      {"date", PSFXSpecial::date},
      {"timer", PSFXSpecial::timer},
      {"key", PSFXSpecial::key},
      {"mousepoint", PSFXSpecial::mouse_point},
      {"mousedelta", PSFXSpecial::mouse_delta},
      {"mousebutton", PSFXSpecial::mouse_button},
      {"mousewheel", PSFXSpecial::mouse_wheel},
      {"ui_open", PSFXSpecial::overlay_open},
      {"overlay_open", PSFXSpecial::overlay_open},
      {"ui_active", PSFXSpecial::overlay_active},
      {"overlay_active", PSFXSpecial::overlay_active},
      {"ui_hovered", PSFXSpecial::overlay_hovered},
      {"overlay_hovered", PSFXSpecial::overlay_hovered},
      {"screenshot", PSFXSpecial::screenshot},
      {"bufready_depth", PSFXSpecial::depth_ready},
   };

   for (const Mapping &mapping : mappings) {
      if (source == mapping.name) {
         return mapping.special;
      }
   }

   return PSFXSpecial::unknown;
}

int ps_fx_annotation_int(const std::vector<reshadefx::annotation> &annotations, std::string_view name,
                         size_t index, int default_value) {
   const reshadefx::annotation *annotation = find_annotation(annotations, name);

   if (annotation == nullptr || index >= 16) {
      return default_value;
   }

   return annotation->type.is_integral() ? annotation->value.as_int[index]
                                         : saturated_int(annotation->value.as_float[index]);
}

unsigned int ps_fx_annotation_uint(const std::vector<reshadefx::annotation> &annotations,
                                   std::string_view name, size_t index, unsigned int default_value) {
   const reshadefx::annotation *annotation = find_annotation(annotations, name);

   if (annotation == nullptr || index >= 16) {
      return default_value;
   }

   return annotation->type.is_integral() ? annotation->value.as_uint[index]
                                         : saturated_uint(annotation->value.as_float[index]);
}

float ps_fx_annotation_float(const std::vector<reshadefx::annotation> &annotations,
                             std::string_view name, size_t index, float default_value) {
   const reshadefx::annotation *annotation = find_annotation(annotations, name);

   if (annotation == nullptr || index >= 16) {
      return default_value;
   }

   return annotation->type.is_floating_point() ? annotation->value.as_float[index]
                                               : static_cast<float>(annotation->value.as_int[index]);
}

std::string_view ps_fx_annotation_string(const std::vector<reshadefx::annotation> &annotations,
                                         std::string_view name, std::string_view default_value) {
   const reshadefx::annotation *annotation = find_annotation(annotations, name);

   return annotation == nullptr ? default_value : std::string_view(annotation->value.string_data);
}

bool ps_fx_has_annotation(const std::vector<reshadefx::annotation> &annotations, std::string_view name) {
   return find_annotation(annotations, name) != nullptr;
}

bool ps_fx_toggle_key_pressed(const PSFXFrameInputs &inputs, const uint32_t key[4]) {
   bool bound = key[0] != 0 && key[0] < 256;

   if (!inputs.has_input || !bound || !inputs.key_pressed[key[0]]) {
      return false;
   }

   bool control = inputs.key_down[0x11];
   bool shift = inputs.key_down[0x10];
   bool alt = inputs.key_down[0x12];

   return control == (key[1] != 0) && shift == (key[2] != 0) && alt == (key[3] != 0);
}

std::vector<size_t> PSFXUniformStore::press_toggle_keys(const PSFXFrameInputs &inputs) {
   std::vector<size_t> changed;

   for (size_t index = 0; index < variables_.size(); index++) {
      const PSFXVariable &variable = variables_[index];

      if (!variable.supports_toggle_key() || !ps_fx_toggle_key_pressed(inputs, variable.toggle_key)) {
         continue;
      }

      if (variable.info.type.base == reshadefx::type::t_bool) {
         uint32_t value = 0;
         get_uints(index, &value, 1);

         bool flipped = value == 0;
         set_bools(index, &flipped, 1);
      } else {
         // ReShade counts the items that end in a null character.
         std::string_view items = ps_fx_annotation_string(variable.info.annotations, "ui_items");
         int32_t item_count = 0;

         for (size_t offset = 0, next = 0; (next = items.find('\0', offset)) != std::string_view::npos;
              offset = next + 1) {
            item_count++;
         }

         int32_t values[4] = {};
         get_ints(index, values, 4);
         values[0] = values[0] >= item_count - 1 ? 0 : values[0] + 1;
         set_ints(index, values, 4);
      }

      changed.push_back(index);
   }

   return changed;
}

bool PSFXVariable::supports_toggle_key() const {
   if (info.type.base == reshadefx::type::t_bool) {
      return true;
   }

   bool integer_type = info.type.base == reshadefx::type::t_int
      || info.type.base == reshadefx::type::t_uint;

   if (!integer_type) {
      return false;
   }

   std::string_view ui_type = ps_fx_annotation_string(info.annotations, "ui_type");

   return ui_type == "list" || ui_type == "combo" || ui_type == "radio";
}

bool PSFXVariable::is_saved() const {
   return special == PSFXSpecial::none && ps_fx_annotation_uint(info.annotations, "nosave") == 0;
}

bool PSFXUniformStore::refresh(const reshadefx::effect_module &module) {
   if (module.uniforms.size() != variables_.size()) {
      return false;
   }

   for (size_t index = 0; index < variables_.size(); index++) {
      const reshadefx::uniform &uniform = module.uniforms[index];
      PSFXSpecial special = ps_fx_special_from_source(ps_fx_annotation_string(uniform.annotations, "source"));
      bool same_uniform = uniform.name == variables_[index].info.name;

      if (!same_uniform || special != variables_[index].special) {
         return false;
      }
   }

   for (size_t index = 0; index < variables_.size(); index++) {
      variables_[index].info = module.uniforms[index];
   }

   return true;
}

void PSFXUniformStore::assign(const reshadefx::effect_module &module) {
   variables_.clear();
   storage_.assign((static_cast<size_t>(module.total_uniform_size) + 15u) & ~static_cast<size_t>(15u),
                   0);

   for (const reshadefx::uniform &uniform : module.uniforms) {
      PSFXVariable variable;
      variable.info = uniform;
      variable.special = ps_fx_special_from_source(
         ps_fx_annotation_string(uniform.annotations, "source"));
      variables_.push_back(std::move(variable));
   }

   reset_all();
}

// Matrices keep every row 16-byte aligned and array elements start on a
// 16-byte boundary, so neither maps to a flat copy. Accesses that would
// leave the storage are dropped rather than trusted.
void PSFXUniformStore::get_data(const PSFXVariable &variable, uint8_t *data, size_t size,
                                size_t base_index) const {
   const reshadefx::type &type = variable.info.type;
   const size_t array_length = array_length_of(type);
   const size_t offset = variable.info.offset;

   size = std::min(size, static_cast<size_t>(variable.info.size));

   if (base_index >= array_length || offset + variable.info.size > storage_.size()) {
      return;
   }

   if (type.is_matrix()) {
      for (size_t element = base_index, copied = 0; element < array_length; element++) {
         for (size_t row = 0; row < type.rows; row++) {
            for (size_t column = 0; copied < size / 4 && column < type.cols; column++, copied++) {
               size_t source = offset + (element * (type.rows * 4u) + (row * 4u + column)) * 4u;
               size_t target = ((element - base_index) * type.components() + (row * type.cols + column)) * 4u;

               if (source + 4 <= storage_.size() && target + 4 <= size) {
                  std::memcpy(data + target, storage_.data() + source, 4);
               }
            }
         }
      }
   } else if (array_length > 1) {
      for (size_t element = base_index, copied = 0; element < array_length; element++) {
         for (size_t row = 0; copied < size / 4 && row < type.rows; row++, copied++) {
            size_t source = offset + (element * 4u + row) * 4u;
            size_t target = ((element - base_index) * type.components() + row) * 4u;

            if (source + 4 <= storage_.size() && target + 4 <= size) {
               std::memcpy(data + target, storage_.data() + source, 4);
            }
         }
      }
   } else {
      std::memcpy(data, storage_.data() + offset, size);
   }
}

void PSFXUniformStore::set_data(const PSFXVariable &variable, const uint8_t *data, size_t size,
                                size_t base_index) {
   const reshadefx::type &type = variable.info.type;
   const size_t array_length = array_length_of(type);
   const size_t offset = variable.info.offset;

   size = std::min(size, static_cast<size_t>(variable.info.size));

   if (base_index >= array_length || offset + variable.info.size > storage_.size()) {
      return;
   }

   if (type.is_matrix()) {
      for (size_t element = base_index, copied = 0; element < array_length; element++) {
         for (size_t row = 0; row < type.rows; row++) {
            for (size_t column = 0; copied < size / 4 && column < type.cols; column++, copied++) {
               size_t target = offset + (element * type.rows * 4u + (row * 4u + column)) * 4u;
               size_t source = ((element - base_index) * type.components() + (row * type.cols + column)) * 4u;

               if (target + 4 <= storage_.size() && source + 4 <= size) {
                  std::memcpy(storage_.data() + target, data + source, 4);
               }
            }
         }
      }
   } else if (array_length > 1) {
      for (size_t element = base_index, copied = 0; element < array_length; element++) {
         for (size_t row = 0; copied < size / 4 && row < type.rows; row++, copied++) {
            size_t target = offset + (element * 4u + row) * 4u;
            size_t source = ((element - base_index) * type.components() + row) * 4u;

            if (target + 4 <= storage_.size() && source + 4 <= size) {
               std::memcpy(storage_.data() + target, data + source, 4);
            }
         }
      }
   } else {
      std::memcpy(storage_.data() + offset, data, size);
   }
}

void PSFXUniformStore::get_floats(size_t index, float *values, size_t count,
                                  size_t array_index) const {
   if (index >= variables_.size()) {
      return;
   }

   const PSFXVariable &variable = variables_[index];

   if (is_float_base(variable.info.type)) {
      get_data(variable, reinterpret_cast<uint8_t *>(values), count * sizeof(float), array_index);

      return;
   }

   count = std::min(count, static_cast<size_t>(variable.info.size / 4));

   std::vector<uint8_t> data(variable.info.size);
   get_data(variable, data.data(), data.size(), array_index);

   for (size_t component = 0; component < count; component++) {
      if (variable.info.type.is_signed()) {
         int32_t value;
         std::memcpy(&value, data.data() + component * 4, 4);
         values[component] = static_cast<float>(value);
      } else {
         uint32_t value;
         std::memcpy(&value, data.data() + component * 4, 4);
         values[component] = static_cast<float>(value);
      }
   }
}

void PSFXUniformStore::get_ints(size_t index, int32_t *values, size_t count,
                                size_t array_index) const {
   if (index >= variables_.size()) {
      return;
   }

   const PSFXVariable &variable = variables_[index];

   if (variable.info.type.is_integral()) {
      get_data(variable, reinterpret_cast<uint8_t *>(values), count * sizeof(int32_t), array_index);

      return;
   }

   count = std::min(count, static_cast<size_t>(variable.info.size / 4));

   std::vector<uint8_t> data(variable.info.size);
   get_data(variable, data.data(), data.size(), array_index);

   for (size_t component = 0; component < count; component++) {
      float value;
      std::memcpy(&value, data.data() + component * 4, 4);
      values[component] = saturated_int(value);
   }
}

void PSFXUniformStore::get_uints(size_t index, uint32_t *values, size_t count,
                                 size_t array_index) const {
   get_ints(index, reinterpret_cast<int32_t *>(values), count, array_index);
}

void PSFXUniformStore::set_floats(size_t index, const float *values, size_t count,
                                  size_t array_index) {
   if (index >= variables_.size()) {
      return;
   }

   PSFXVariable &variable = variables_[index];

   if (is_float_base(variable.info.type) && all_finite(values, count)) {
      set_data(variable, reinterpret_cast<const uint8_t *>(values), count * sizeof(float), array_index);

      return;
   }

   if (is_float_base(variable.info.type)) {
      std::vector<float> held(count);

      for (size_t component = 0; component < count; component++) {
         held[component] = finite_float(values[component]);
      }

      set_data(variable, reinterpret_cast<const uint8_t *>(held.data()), count * sizeof(float), array_index);

      return;
   }

   std::vector<int32_t> data(count);

   for (size_t component = 0; component < count; component++) {
      data[component] = saturated_int(values[component]);
   }

   set_data(variable, reinterpret_cast<const uint8_t *>(data.data()), count * sizeof(int32_t),
            array_index);
}

void PSFXUniformStore::set_ints(size_t index, const int32_t *values, size_t count,
                                size_t array_index) {
   if (index >= variables_.size()) {
      return;
   }

   PSFXVariable &variable = variables_[index];

   if (!is_float_base(variable.info.type)) {
      set_data(variable, reinterpret_cast<const uint8_t *>(values), count * sizeof(int32_t), array_index);

      return;
   }

   std::vector<float> data(count);

   for (size_t component = 0; component < count; component++) {
      data[component] = static_cast<float>(values[component]);
   }

   set_data(variable, reinterpret_cast<const uint8_t *>(data.data()), count * sizeof(float),
            array_index);
}

void PSFXUniformStore::set_uints(size_t index, const uint32_t *values, size_t count,
                                 size_t array_index) {
   if (index >= variables_.size()) {
      return;
   }

   PSFXVariable &variable = variables_[index];

   if (!is_float_base(variable.info.type)) {
      set_data(variable, reinterpret_cast<const uint8_t *>(values), count * sizeof(uint32_t), array_index);

      return;
   }

   std::vector<float> data(count);

   for (size_t component = 0; component < count; component++) {
      data[component] = static_cast<float>(values[component]);
   }

   set_data(variable, reinterpret_cast<const uint8_t *>(data.data()), count * sizeof(float),
            array_index);
}

void PSFXUniformStore::set_bools(size_t index, const bool *values, size_t count,
                                 size_t array_index) {
   if (index >= variables_.size()) {
      return;
   }

   PSFXVariable &variable = variables_[index];

   if (is_float_base(variable.info.type)) {
      std::vector<float> data(count);

      for (size_t component = 0; component < count; component++) {
         data[component] = values[component] ? 1.0f : 0.0f;
      }

      set_data(variable, reinterpret_cast<const uint8_t *>(data.data()), count * sizeof(float),
               array_index);

      return;
   }

   std::vector<uint32_t> data(count);

   for (size_t component = 0; component < count; component++) {
      data[component] = values[component] ? 1u : 0u;
   }

   set_data(variable, reinterpret_cast<const uint8_t *>(data.data()), count * sizeof(uint32_t),
            array_index);
}

void PSFXUniformStore::reset(size_t index) {
   if (index >= variables_.size()) {
      return;
   }

   PSFXVariable &variable = variables_[index];
   const reshadefx::type &type = variable.info.type;

   if (variable.special != PSFXSpecial::none) {
      size_t end = static_cast<size_t>(variable.info.offset) + variable.info.size;

      if (end <= storage_.size()) {
         std::memset(storage_.data() + variable.info.offset, 0, variable.info.size);
      }

      return;
   }

   const reshadefx::constant zero = {};
   const size_t array_length = array_length_of(type);
   const size_t components = type.components();

   for (size_t element = 0; element < array_length; element++) {
      const reshadefx::constant *value = &zero;

      if (variable.info.has_initializer_value) {
         bool has_element = type.is_array() && element < variable.info.initializer_value.array_data.size();

         value = type.is_array() ? (has_element ? &variable.info.initializer_value.array_data[element] : &zero)
                                 : &variable.info.initializer_value;
      }

      switch (type.base) {
         case reshadefx::type::t_int:
         case reshadefx::type::t_min16int:
            set_ints(index, value->as_int, components, element);
            break;
         case reshadefx::type::t_bool:
         case reshadefx::type::t_uint:
         case reshadefx::type::t_min16uint:
            set_uints(index, value->as_uint, components, element);
            break;
         case reshadefx::type::t_float:
         case reshadefx::type::t_min16float:
            set_floats(index, value->as_float, components, element);
            break;
         default:
            break;
      }
   }
}

void PSFXUniformStore::reset_all() {
   for (size_t index = 0; index < variables_.size(); index++) {
      reset(index);
   }
}

void PSFXUniformStore::reset_sources() {
   for (size_t index = 0; index < variables_.size(); index++) {
      if (variables_[index].special != PSFXSpecial::none) {
         reset(index);
      }
   }
}

void PSFXUniformStore::load_preset(const PSFXIni &preset, const std::string &effect_name) {
   for (size_t index = 0; index < variables_.size(); index++) {
      PSFXVariable &variable = variables_[index];

      if (!variable.is_saved()) {
         continue;
      }

      if (variable.supports_toggle_key()) {
         if (!preset.get_uints(effect_name, "Key" + variable.info.name, variable.toggle_key, 4)) {
            std::memset(variable.toggle_key, 0, sizeof(variable.toggle_key));
         }
      }

      reset(index);

      const size_t components = variable.info.type.components();
      reshadefx::constant values = {};

      switch (variable.info.type.base) {
         case reshadefx::type::t_int:
         case reshadefx::type::t_min16int:
            get_ints(index, values.as_int, components);
            preset.get_ints(effect_name, variable.info.name, values.as_int, 16);
            set_ints(index, values.as_int, components);
            break;
         case reshadefx::type::t_bool:
         case reshadefx::type::t_uint:
         case reshadefx::type::t_min16uint:
            get_uints(index, values.as_uint, components);
            preset.get_uints(effect_name, variable.info.name, values.as_uint, 16);
            set_uints(index, values.as_uint, components);
            break;
         case reshadefx::type::t_float:
         case reshadefx::type::t_min16float:
            get_floats(index, values.as_float, components);
            preset.get_floats(effect_name, variable.info.name, values.as_float, 16);
            set_floats(index, values.as_float, components);
            break;
         default:
            break;
      }
   }
}

void PSFXUniformStore::save_preset(PSFXIni &preset, const std::string &effect_name) const {
   for (size_t index = 0; index < variables_.size(); index++) {
      const PSFXVariable &variable = variables_[index];

      if (!variable.is_saved()) {
         continue;
      }

      if (variable.supports_toggle_key()) {
         if (variable.toggle_key[0] != 0) {
            preset.set_uints(effect_name, "Key" + variable.info.name, variable.toggle_key, 4);
         } else {
            preset.remove_key(effect_name, "Key" + variable.info.name);
         }
      }

      const size_t components = std::min<size_t>(variable.info.type.components(), 16);
      reshadefx::constant values = {};

      switch (variable.info.type.base) {
         case reshadefx::type::t_int:
         case reshadefx::type::t_min16int:
            get_ints(index, values.as_int, components);
            preset.set_ints(effect_name, variable.info.name, values.as_int, components);
            break;
         case reshadefx::type::t_bool:
         case reshadefx::type::t_uint:
         case reshadefx::type::t_min16uint:
            get_uints(index, values.as_uint, components);
            preset.set_uints(effect_name, variable.info.name, values.as_uint, components);
            break;
         case reshadefx::type::t_float:
         case reshadefx::type::t_min16float:
            get_floats(index, values.as_float, components);
            preset.set_floats(effect_name, variable.info.name, values.as_float, components);
            break;
         default:
            break;
      }
   }
}

void PSFXUniformStore::update_specials(const PSFXFrameInputs &inputs, uint32_t &random_state) {
   const float frame_seconds = static_cast<float>(inputs.frame_time_ms / 1000.0);

   for (size_t index = 0; index < variables_.size(); index++) {
      PSFXVariable &variable = variables_[index];
      const std::vector<reshadefx::annotation> &annotations = variable.info.annotations;

      switch (variable.special) {
         case PSFXSpecial::frame_time: {
            float value = static_cast<float>(inputs.frame_time_ms);
            set_floats(index, &value, 1);
            break;
         }
         case PSFXSpecial::frame_count: {
            if (variable.info.type.is_boolean()) {
               bool value = (inputs.frame_count % 2) == 0;
               set_bools(index, &value, 1);
            } else {
               uint32_t value = static_cast<uint32_t>(inputs.frame_count % UINT32_MAX);
               set_uints(index, &value, 1);
            }
            break;
         }
         case PSFXSpecial::random: {
            const int minimum = ps_fx_annotation_int(annotations, "min", 0, 0);
            const int maximum = ps_fx_annotation_int(annotations, "max", 0, kWindowsRandMax);
            const long long span = std::llabs(static_cast<long long>(maximum) - minimum) + 1;
            int32_t value = static_cast<int32_t>(minimum + next_random(random_state) % span);
            set_ints(index, &value, 1);
            break;
         }
         case PSFXSpecial::ping_pong: {
            const float minimum = ps_fx_annotation_float(annotations, "min", 0, 0.0f);
            const float maximum = ps_fx_annotation_float(annotations, "max", 0, 1.0f);
            const float step_min = ps_fx_annotation_float(annotations, "step", 0);
            const float step_max = ps_fx_annotation_float(annotations, "step", 1);
            const float smoothing = ps_fx_annotation_float(annotations, "smoothing");
            float increment = step_max == 0.0f
               ? step_min
               : step_min + std::fmod(static_cast<float>(next_random(random_state)), step_max - step_min + 1.0f);
            float value[2] = {0.0f, 0.0f};

            get_floats(index, value, 2);

            if (value[1] >= 0.0f) {
               increment = std::max(increment - std::max(0.0f, smoothing - (maximum - value[0])), 0.05f);
               increment *= frame_seconds;

               if ((value[0] += increment) >= maximum) {
                  value[0] = maximum;
                  value[1] = -1.0f;
               }
            } else {
               increment = std::max(increment - std::max(0.0f, smoothing - (value[0] - minimum)), 0.05f);
               increment *= frame_seconds;

               if ((value[0] -= increment) <= minimum) {
                  value[0] = minimum;
                  value[1] = 1.0f;
               }
            }

            set_floats(index, value, 2);
            break;
         }
         case PSFXSpecial::date:
            set_ints(index, inputs.date, 4);
            break;
         case PSFXSpecial::timer: {
            uint32_t value = static_cast<uint32_t>(inputs.timer_ms);
            set_uints(index, &value, 1);
            break;
         }
         case PSFXSpecial::key: {
            const int keycode = ps_fx_annotation_int(annotations, "keycode");

            if (!inputs.has_input || keycode <= 7 || keycode >= 256) {
               break;
            }

            const std::string_view mode = ps_fx_annotation_string(annotations, "mode");
            const size_t key = static_cast<size_t>(keycode);

            if (mode == "toggle" || ps_fx_annotation_int(annotations, "toggle") != 0) {
               uint32_t current = 0;
               get_uints(index, &current, 1);

               if (inputs.key_pressed[key]) {
                  bool value = current == 0;
                  set_bools(index, &value, 1);
               }
            } else if (mode == "press") {
               bool value = inputs.key_pressed[key];
               set_bools(index, &value, 1);
            } else {
               bool value = inputs.key_down[key];
               set_bools(index, &value, 1);
            }
            break;
         }
         case PSFXSpecial::mouse_point: {
            if (inputs.has_input) {
               float value[2] = {inputs.mouse_x, inputs.mouse_y};
               set_floats(index, value, 2);
            }
            break;
         }
         case PSFXSpecial::mouse_delta: {
            if (inputs.has_input) {
               float value[2] = {inputs.mouse_delta_x, inputs.mouse_delta_y};
               set_floats(index, value, 2);
            }
            break;
         }
         case PSFXSpecial::mouse_button: {
            const int keycode = ps_fx_annotation_int(annotations, "keycode");

            if (!inputs.has_input || keycode < 0 || keycode >= 5) {
               break;
            }

            const std::string_view mode = ps_fx_annotation_string(annotations, "mode");
            const size_t button = static_cast<size_t>(keycode);

            if (mode == "toggle" || ps_fx_annotation_int(annotations, "toggle") != 0) {
               uint32_t current = 0;
               get_uints(index, &current, 1);

               if (inputs.mouse_pressed[button]) {
                  bool value = current == 0;
                  set_bools(index, &value, 1);
               }
            } else if (mode == "press") {
               bool value = inputs.mouse_pressed[button];
               set_bools(index, &value, 1);
            } else {
               bool value = inputs.mouse_down[button];
               set_bools(index, &value, 1);
            }
            break;
         }
         case PSFXSpecial::mouse_wheel: {
            if (!inputs.has_input) {
               break;
            }

            const float minimum = ps_fx_annotation_float(annotations, "min");
            const float maximum = ps_fx_annotation_float(annotations, "max");
            float step = ps_fx_annotation_float(annotations, "step");
            float value[2] = {0.0f, 0.0f};

            if (step == 0.0f) {
               step = 1.0f;
            }

            get_floats(index, value, 2);
            value[1] = inputs.mouse_wheel_delta;
            value[0] = value[0] + value[1] * step;

            if (minimum != maximum) {
               value[0] = std::min(std::max(value[0], minimum), maximum);
            }

            set_floats(index, value, 2);
            break;
         }
         case PSFXSpecial::overlay_open: {
            bool value = inputs.overlay_open;
            set_bools(index, &value, 1);
            break;
         }
         case PSFXSpecial::overlay_active:
         case PSFXSpecial::overlay_hovered: {
            if (!inputs.overlay_open) {
               int32_t value = 0;
               set_ints(index, &value, 1);
            }
            break;
         }
         case PSFXSpecial::screenshot: {
            bool value = inputs.screenshot;
            set_bools(index, &value, 1);
            break;
         }
         case PSFXSpecial::depth_ready: {
            bool value = inputs.depth_ready;
            set_bools(index, &value, 1);
            break;
         }
         case PSFXSpecial::none:
         case PSFXSpecial::unknown:
            break;
      }
   }
}

bool ps_fx_is_field_of_view_uniform(const reshadefx::uniform &info) {
   bool is_float_scalar = info.type.is_floating_point() && info.type.is_scalar();
   bool has_known_name = info.name == "SSR_FIELD_OF_VIEW" || info.name == "VERTICAL_FOV";

   return is_float_scalar && has_known_name;
}

float ps_fx_field_of_view_value(const reshadefx::uniform &info, float degrees) {
   float value = degrees;

   if (ps_fx_has_annotation(info.annotations, "ui_min")) {
      value = std::max(value, ps_fx_annotation_float(info.annotations, "ui_min"));
   }

   if (ps_fx_has_annotation(info.annotations, "ui_max")) {
      value = std::min(value, ps_fx_annotation_float(info.annotations, "ui_max"));
   }

   return value;
}

size_t ps_fx_write_field_of_view(const PSFXUniformStore &store, uint8_t *destination, size_t size, float degrees) {
   size_t written = 0;

   for (const PSFXVariable &variable : store.variables()) {
      const reshadefx::uniform &info = variable.info;
      bool fits = static_cast<size_t>(info.offset) + sizeof(float) <= size;

      if (!ps_fx_is_field_of_view_uniform(info) || !fits) {
         continue;
      }

      float value = ps_fx_field_of_view_value(info, degrees);

      std::memcpy(destination + info.offset, &value, sizeof(value));
      written++;
   }

   return written;
}

bool ps_fx_has_field_of_view(const PSFXUniformStore &store) {
   const std::vector<PSFXVariable> &variables = store.variables();

   return std::any_of(variables.begin(), variables.end(),
                      [](const PSFXVariable &variable) { return ps_fx_is_field_of_view_uniform(variable.info); });
}

void ps_fx_scale_mouse_to_frame(PSFXFrameInputs &inputs, uint32_t width, uint32_t height) {
   const float frame_width = static_cast<float>(width);
   const float frame_height = static_cast<float>(height);

   inputs.mouse_x *= frame_width;
   inputs.mouse_y *= frame_height;
   inputs.mouse_delta_x *= frame_width;
   inputs.mouse_delta_y *= frame_height;
}

uint32_t ps_fx_apply_frame_clock(const PSFXFrameClock &clock, PSFXFrameInputs &inputs) {
   inputs.frame_count = clock.frame_number;
   inputs.frame_time_ms = clock.frame_time_ms;
   inputs.timer_ms = clock.timer_ms;
   std::copy(std::begin(clock.date), std::end(clock.date), std::begin(inputs.date));

   // SplitMix64's finalizer, so neighbouring frames start far apart.
   uint64_t mixed = (static_cast<uint64_t>(clock.seed) << 32) ^ clock.frame_number;
   mixed += 0x9E3779B97F4A7C15ull;
   mixed = (mixed ^ (mixed >> 30)) * 0xBF58476D1CE4E5B9ull;
   mixed = (mixed ^ (mixed >> 27)) * 0x94D049BB133111EBull;
   mixed ^= mixed >> 31;

   return static_cast<uint32_t>(mixed ^ (mixed >> 32));
}
