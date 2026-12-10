#import <Foundation/Foundation.h>

#include <algorithm>
#include <cfloat>
#include <climits>
#include <cmath>
#include <set>
#include <string>
#include <string_view>
#include <vector>

#include "PSFXRuntime.h"
#include "PSFXUniforms.h"
#include "PSLookSettings.h"

namespace fs = std::filesystem;

namespace {

// Components a setting sends; matrices and arrays are left to the overlay's advanced view.
constexpr size_t kMaxComponents = 4;

// ReShade's ui_items: entries separated by '\0', the last one without its terminator too,
// as PSReShadeWidgets.cpp reads them.
NSArray *item_names(std::string_view items) {
   NSMutableArray *names = [NSMutableArray array];
   size_t offset = 0;

   while (offset < items.size()) {
      size_t next = items.find('\0', offset);

      if (next == std::string_view::npos) {
         next = items.size();
      }

      std::string entry(items.substr(offset, next - offset));
      [names addObject:@(entry.c_str())];
      offset = next + 1;
   }

   return names;
}

NSString *text(std::string_view value) {
   return @(std::string(value).c_str());
}

// JSON has no infinities or NaN; a preset can hold them, and they come as the nearest
// finite value, or zero.
NSNumber *finite(double value) {
   if (std::isnan(value)) {
      return @0;
   }

   return @(std::clamp(value, -double(FLT_MAX), double(FLT_MAX)));
}

bool has_range(const std::vector<reshadefx::annotation> &annotations) {
   return ps_fx_has_annotation(annotations, "ui_min") && ps_fx_has_annotation(annotations, "ui_max");
}

// The control the overlay draws for the setting: its ui_type, with a "drag" that has both
// limits drawn as a slider, as the overlay's default preference does.
std::string control_for(const PSFXVariable &variable) {
   const reshadefx::type &type = variable.info.type;
   const auto &annotations = variable.info.annotations;
   std::string_view ui_type = ps_fx_annotation_string(annotations, "ui_type");
   bool slider = ui_type == "slider" || (ui_type == "drag" && has_range(annotations));

   if (type.is_boolean()) {
      return ui_type == "combo" ? "switch-list" : "checkbox";
   }

   if (type.is_integral()) {
      bool listed = ui_type == "list" || ui_type == "combo" || ui_type == "radio";

      return listed ? "list" : slider ? "slider" : "number";
   }

   if (ui_type == "color" && (type.rows == 3 || type.rows == 4)) {
      return "color";
   }

   return slider || ui_type == "color" ? "slider" : "number";
}

NSArray *numbers(const PSFXUniformStore &store, size_t index, size_t components) {
   const reshadefx::type &type = store.variables()[index].info.type;
   NSMutableArray *values = [NSMutableArray arrayWithCapacity:components];

   if (type.is_floating_point()) {
      float read[kMaxComponents] = {};
      store.get_floats(index, read, components);

      for (size_t component = 0; component < components; component++) {
         [values addObject:finite(read[component])];
      }
   } else if (type.is_signed()) {
      int32_t read[kMaxComponents] = {};
      store.get_ints(index, read, components);

      for (size_t component = 0; component < components; component++) {
         [values addObject:@(read[component])];
      }
   } else {
      uint32_t read[kMaxComponents] = {};
      store.get_uints(index, read, components);

      for (size_t component = 0; component < components; component++) {
         [values addObject:@(type.is_boolean() ? (read[component] != 0 ? 1u : 0u) : read[component])];
      }
   }

   return values;
}

NSArray *defaults(const PSFXVariable &variable, size_t components) {
   const reshadefx::type &type = variable.info.type;
   const reshadefx::constant &initial = variable.info.initializer_value;
   bool given = variable.info.has_initializer_value;
   NSMutableArray *values = [NSMutableArray arrayWithCapacity:components];

   for (size_t component = 0; component < components; component++) {
      if (!given) {
         [values addObject:@0];
      } else if (type.is_floating_point()) {
         [values addObject:finite(initial.as_float[component])];
      } else if (type.is_signed()) {
         [values addObject:@(initial.as_int[component])];
      } else {
         [values addObject:@(type.is_boolean() ? (initial.as_uint[component] != 0 ? 1u : 0u)
                                               : initial.as_uint[component])];
      }
   }

   return values;
}

NSString *base_type(const reshadefx::type &type) {
   return type.is_boolean() ? @"bool" : type.is_floating_point() ? @"float" : type.is_signed() ? @"int" : @"uint";
}

// One setting as the editor draws it, or nil for one the simple view does not show.
NSDictionary *describe_setting(const PSFXUniformStore &store, size_t index) {
   const PSFXVariable &variable = store.variables()[index];
   const reshadefx::type &type = variable.info.type;
   const auto &annotations = variable.info.annotations;
   bool hidden = ps_fx_annotation_int(annotations, "hidden") != 0;
   bool shaped = type.is_matrix() || type.is_array() || type.components() > kMaxComponents;

   if (hidden || variable.special != PSFXSpecial::none || shaped) {
      return nil;
   }

   std::string control = control_for(variable);
   size_t components = type.components();
   std::string label(ps_fx_annotation_string(annotations, "ui_label"));
   NSMutableDictionary *setting = [NSMutableDictionary dictionary];

   setting[@"variable"] = @(index);
   setting[@"name"] = @(variable.info.name.c_str());
   setting[@"label"] = @((label.empty() ? variable.info.name : label).c_str());
   setting[@"tooltip"] = text(ps_fx_annotation_string(annotations, "ui_tooltip"));
   setting[@"text"] = text(ps_fx_annotation_string(annotations, "ui_text"));
   setting[@"category"] = text(ps_fx_annotation_string(annotations, "ui_category"));
   setting[@"categoryToggle"] = @(ps_fx_annotation_uint(annotations, "ui_category_toggle") != 0);
   setting[@"categoryClosed"] = @(ps_fx_annotation_int(annotations, "ui_category_closed") != 0);
   setting[@"units"] = text(ps_fx_annotation_string(annotations, "ui_units"));
   setting[@"type"] = base_type(type);
   setting[@"control"] = @(control.c_str());
   setting[@"value"] = numbers(store, index, components);
   setting[@"default"] = defaults(variable, components);
   setting[@"editable"] = @(ps_fx_annotation_uint(annotations, "noedit") == 0);
   setting[@"resettable"] = @(ps_fx_annotation_uint(annotations, "noreset") == 0);

   // As the overlay: a slider without limits spans 0 to 1, and the step sets the precision.
   bool slider = control == "slider";

   if (type.is_floating_point()) {
      float step = ps_fx_annotation_float(annotations, "ui_step", 0, 0.001f);
      setting[@"min"] = finite(ps_fx_annotation_float(annotations, "ui_min", 0, slider ? 0.0f : -FLT_MAX));
      setting[@"max"] = finite(ps_fx_annotation_float(annotations, "ui_max", 0, slider ? 1.0f : FLT_MAX));
      setting[@"step"] = finite(step > 0.0f ? step : 0.001f);
   } else if (type.is_integral()) {
      int step = ps_fx_annotation_int(annotations, "ui_step", 0, 1);
      setting[@"min"] = @(ps_fx_annotation_int(annotations, "ui_min", 0, slider ? 0 : INT_MIN));
      setting[@"max"] = @(ps_fx_annotation_int(annotations, "ui_max", 0, slider ? 1 : INT_MAX));
      setting[@"step"] = @(std::max(1, step));
   }

   setting[@"items"] = item_names(ps_fx_annotation_string(annotations, "ui_items"));

   return setting;
}

NSString *status_name(PSFXEffectStatus status) {
   switch (status) {
   case PSFXEffectStatus::ready:
      return @"ready";
   case PSFXEffectStatus::failed:
      return @"failed";
   default:
      return @"loading";
   }
}

// The first line of why an effect failed, which the editor shows beside it.
std::string first_line(const std::string &errors) {
   size_t end = errors.find('\n');

   return errors.substr(0, std::min<size_t>(end, 240));
}

bool whole_number(id value) {
   return [value isKindOfClass:[NSNumber class]] && [value doubleValue] >= 0.0
      && [value doubleValue] == std::floor([value doubleValue]);
}

}  // namespace

NSArray *ps_look_effects(PSSimpleEffectList &list) {
   std::vector<PSFXTechniqueView> techniques = ps_fx_techniques();
   std::vector<PSFXEffectView> effects = ps_fx_effects();
   std::vector<PSSimpleTechnique> input;

   input.reserve(techniques.size());

   for (const PSFXTechniqueView &technique : techniques) {
      PSSimpleTechnique item;
      item.id = technique.index;
      item.enabled = technique.enabled;
      item.listable = !technique.hidden && !technique.forced;
      input.push_back(item);
   }

   std::vector<size_t> listed = list.update(ps_fx_preset_path().u8string(), input);
   std::set<size_t> effects_described;
   NSMutableArray *rows = [NSMutableArray array];

   for (size_t id : listed) {
      auto found = std::find_if(techniques.begin(), techniques.end(),
                                [id](const PSFXTechniqueView &technique) { return technique.index == id; });

      if (found == techniques.end() || found->effect >= effects.size()) {
         continue;
      }

      const PSFXTechniqueView &technique = *found;
      const PSFXEffectView &effect = effects[technique.effect];
      NSMutableDictionary *row = [NSMutableDictionary dictionary];

      row[@"technique"] = @(technique.index);
      row[@"label"] = @(technique.label.c_str());
      row[@"tooltip"] = @(technique.tooltip.c_str());
      row[@"file"] = @(technique.effect_name.c_str());
      row[@"effect"] = @(technique.effect);
      row[@"enabled"] = @(technique.enabled);
      row[@"status"] = status_name(technique.status);

      if (technique.status == PSFXEffectStatus::failed) {
         row[@"problem"] = @(first_line(effect.errors).c_str());
      }

      if (effects_described.insert(technique.effect).second) {
         NSMutableArray *settings = [NSMutableArray array];

         ps_fx_edit_uniforms(technique.effect, [settings](PSFXUniformStore &store) {
            for (size_t index = 0; index < store.variables().size(); index++) {
               NSDictionary *setting = describe_setting(store, index);

               if (setting != nil) {
                  [settings addObject:setting];
               }
            }

            return false;
         });

         row[@"settings"] = settings;
      }

      [rows addObject:row];
   }

   return rows;
}

namespace {

bool techniques_known(PSFXEffectStatus status) {
   return status == PSFXEffectStatus::compiled || status == PSFXEffectStatus::building
      || status == PSFXEffectStatus::ready;
}

bool technique_switchable(const PSFXTechniqueView &technique) {
   return !technique.hidden && !technique.forced;
}

// Turns on the first technique of `effect` that is off and people can switch, as adding
// from ReShade's list turns on one technique: an effect with several, such as a
// Before/After pair or a set of overlays, shows one, and the others are added by name.
void turn_effect_on(size_t effect, const std::vector<PSFXTechniqueView> &techniques) {
   for (const PSFXTechniqueView &technique : techniques) {
      bool switchable = technique.effect == effect && technique_switchable(technique) && technique.blocked.empty();

      if (switchable && !technique.enabled) {
         ps_fx_set_technique_enabled(technique.index, true);

         return;
      }
   }
}

}  // namespace

NSArray *ps_look_catalog() {
   std::vector<PSFXTechniqueView> techniques = ps_fx_techniques();
   std::vector<PSFXEffectView> effects = ps_fx_effects();
   NSMutableArray *rows = [NSMutableArray arrayWithCapacity:effects.size()];

   for (const PSFXEffectView &effect : effects) {
      NSMutableDictionary *row = [NSMutableDictionary dictionary];
      NSMutableArray *listed = [NSMutableArray array];

      for (const PSFXTechniqueView &technique : techniques) {
         if (technique.effect == effect.index && technique_switchable(technique)) {
            [listed addObject:@{
               @"technique": @(technique.index),
               @"label": @(technique.label.c_str()),
               @"enabled": @(technique.enabled),
               @"blocked": @(technique.blocked.c_str()),
            }];
         }
      }

      row[@"effect"] = @(effect.index);
      row[@"file"] = @(effect.name.c_str());
      row[@"status"] = effect.status == PSFXEffectStatus::discovered ? @"skipped" : status_name(effect.status);
      row[@"techniques"] = listed;

      if (effect.status == PSFXEffectStatus::failed) {
         row[@"problem"] = @(first_line(effect.errors).c_str());
      }

      [rows addObject:row];
   }

   return rows;
}

bool ps_look_add_effect(NSDictionary *request, std::set<size_t> &adding, std::string &problem) {
   if (!whole_number(request[@"add"])) {
      problem = "an effect is added by its index";

      return false;
   }

   size_t index = [request[@"add"] unsignedLongValue];
   std::vector<PSFXEffectView> effects = ps_fx_effects();

   if (index >= effects.size()) {
      problem = "there is no effect " + std::to_string(index);

      return false;
   }

   const PSFXEffectView &effect = effects[index];

   if (effect.status == PSFXEffectStatus::failed) {
      problem = effect.name + " did not load: " + first_line(effect.errors);

      return false;
   }

   if (techniques_known(effect.status)) {
      turn_effect_on(index, ps_fx_techniques());

      return true;
   }

   if (effect.status == PSFXEffectStatus::discovered) {
      ps_fx_request_effect(index);
   }

   adding.insert(index);

   return true;
}

void ps_look_finish_adds(std::set<size_t> &adding) {
   if (adding.empty()) {
      return;
   }

   std::vector<PSFXEffectView> effects = ps_fx_effects();
   std::vector<PSFXTechniqueView> techniques = ps_fx_techniques();

   for (auto it = adding.begin(); it != adding.end();) {
      bool gone = *it >= effects.size() || effects[*it].status == PSFXEffectStatus::failed;
      bool loaded = !gone && techniques_known(effects[*it].status);
      // The runtime loads an effect only once a frame has shown it the frame size, so
      // one asked for before any frame is asked for again.
      bool still_skipped = !gone && effects[*it].status == PSFXEffectStatus::discovered;

      if (loaded) {
         turn_effect_on(*it, techniques);
      } else if (still_skipped) {
         ps_fx_request_effect(*it);
      }

      it = gone || loaded ? adding.erase(it) : std::next(it);
   }
}

bool ps_look_set_technique(NSDictionary *request, std::string &problem) {
   id technique = request[@"technique"];
   id enabled = request[@"enabled"];
   bool known = whole_number(technique) && [enabled isKindOfClass:[NSNumber class]];

   if (!known) {
      problem = "a technique is switched with its id and \"enabled\"";

      return false;
   }

   size_t id_asked = [technique unsignedLongValue];
   std::vector<PSFXTechniqueView> techniques = ps_fx_techniques();
   bool exists = std::any_of(techniques.begin(), techniques.end(),
                             [id_asked](const PSFXTechniqueView &view) { return view.index == id_asked; });

   if (!exists) {
      problem = "the look has no technique " + std::to_string(id_asked);

      return false;
   }

   ps_fx_set_technique_enabled(id_asked, [enabled boolValue]);

   return true;
}

bool ps_look_change_setting(NSDictionary *setting, std::string &problem) {
   if (![setting isKindOfClass:[NSDictionary class]] || !whole_number(setting[@"effect"])) {
      problem = "a setting names its effect";

      return false;
   }

   size_t effect = [setting[@"effect"] unsignedLongValue];
   bool resets = [setting[@"reset"] isEqual:@YES];

   if (effect >= ps_fx_effects().size()) {
      problem = "the look has no effect " + std::to_string(effect);

      return false;
   }

   if (setting[@"variable"] == nil) {
      if (!resets) {
         problem = "a whole effect can only be reset";

         return false;
      }

      ps_fx_reset_effect(effect);

      return true;
   }

   NSArray *value = setting[@"value"];
   bool value_given = [value isKindOfClass:[NSArray class]] && value.count > 0 && value.count <= kMaxComponents;

   if (!whole_number(setting[@"variable"]) || (!resets && !value_given)) {
      problem = "a setting names its variable and gives a value or \"reset\"";

      return false;
   }

   for (id component in value_given ? value : @[]) {
      if (![component isKindOfClass:[NSNumber class]] || !std::isfinite([component doubleValue])) {
         problem = "a setting's value is a list of numbers";

         return false;
      }
   }

   // JSON numbers reach here as doubles; one past what the variable's type holds
   // (1e300, say) is held to the type's limit rather than becoming infinite.
   auto to_float = [](double given) { return float(std::clamp(given, -double(FLT_MAX), double(FLT_MAX))); };
   auto to_int = [](double given) { return int32_t(std::clamp(given, double(INT32_MIN), double(INT32_MAX))); };
   auto to_uint = [](double given) { return uint32_t(std::clamp(given, 0.0, double(UINT32_MAX))); };

   size_t variable = [setting[@"variable"] unsignedLongValue];
   bool found = false;

   ps_fx_edit_uniforms(effect, [&](PSFXUniformStore &store) {
      found = variable < store.variables().size();

      if (!found) {
         return false;
      }

      if (resets) {
         store.reset(variable);

         return true;
      }

      const reshadefx::type &type = store.variables()[variable].info.type;
      size_t count = std::min<size_t>(value.count, type.components());
      float floats[kMaxComponents] = {};
      int32_t ints[kMaxComponents] = {};
      uint32_t uints[kMaxComponents] = {};

      for (size_t component = 0; component < count; component++) {
         double given = [value[component] doubleValue];

         floats[component] = to_float(given);
         ints[component] = to_int(given);
         uints[component] = to_uint(given);
      }

      if (type.is_floating_point()) {
         store.set_floats(variable, floats, count);
      } else if (type.is_signed()) {
         store.set_ints(variable, ints, count);
      } else {
         store.set_uints(variable, uints, count);
      }

      return true;
   });

   if (!found) {
      problem = "the effect has no setting " + std::to_string(variable);

      return false;
   }

   return true;
}

bool ps_look_save(const fs::path &path, std::string &problem) {
   std::error_code error;
   fs::path working = ps_fx_preset_path();
   fs::path partial = path.parent_path() / ("." + path.filename().string() + ".partial");

   if (!ps_fx_save_preset()) {
      problem = "the look could not be written";

      return false;
   }

   fs::copy_file(working, partial, fs::copy_options::overwrite_existing, error);

   if (!error) {
      fs::rename(partial, path, error);
   }

   if (error) {
      std::error_code ignored;
      fs::remove(partial, ignored);
      problem = path.filename().string() + " could not be written: " + error.message();

      return false;
   }

   return true;
}
