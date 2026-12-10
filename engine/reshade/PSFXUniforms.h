#pragma once

#include <cstdint>
#include <string>
#include <string_view>
#include <vector>

#include "effect_module.hpp"

class PSFXIni;

// Uniform values of one effect, stored in the byte layout the compiled
// shaders read, with ReShade's rules for reading, writing, resetting,
// presets, and runtime-driven ("source") uniforms.

enum class PSFXSpecial {
   none,
   frame_time,
   frame_count,
   random,
   ping_pong,
   date,
   timer,
   key,
   mouse_point,
   mouse_delta,
   mouse_button,
   mouse_wheel,
   overlay_open,
   overlay_active,
   overlay_hovered,
   screenshot,
   // Set by ReShade's Generic Depth add-on, which ships with ReShade.
   depth_ready,
   unknown,
};

PSFXSpecial ps_fx_special_from_source(std::string_view source);

// Annotation lookups with ReShade's conversions: an integral annotation read
// as float converts, and a missing one yields the default.
int ps_fx_annotation_int(const std::vector<reshadefx::annotation> &annotations, std::string_view name,
                         size_t index = 0, int default_value = 0);
unsigned int ps_fx_annotation_uint(const std::vector<reshadefx::annotation> &annotations,
                                   std::string_view name, size_t index = 0,
                                   unsigned int default_value = 0);
float ps_fx_annotation_float(const std::vector<reshadefx::annotation> &annotations,
                             std::string_view name, size_t index = 0, float default_value = 0.0f);
std::string_view ps_fx_annotation_string(const std::vector<reshadefx::annotation> &annotations,
                                         std::string_view name,
                                         std::string_view default_value = std::string_view());
bool ps_fx_has_annotation(const std::vector<reshadefx::annotation> &annotations, std::string_view name);

// Per-frame state the special uniforms read. Key codes are Windows virtual-key
// codes, because that is what effects and presets name.
struct PSFXFrameInputs {
   double frame_time_ms = 0.0;
   uint64_t frame_count = 0;
   uint64_t timer_ms = 0;
   int32_t date[4] = {};

   bool key_down[256] = {};
   bool key_pressed[256] = {};
   bool mouse_down[5] = {};
   bool mouse_pressed[5] = {};
   // In window units from 0 to 1, from the top left, as the input side reports
   // them; ps_fx_scale_mouse_to_frame turns them into frame pixels.
   float mouse_x = 0.0f;
   float mouse_y = 0.0f;
   float mouse_delta_x = 0.0f;
   float mouse_delta_y = 0.0f;
   float mouse_wheel_delta = 0.0f;
   bool has_input = false;

   bool overlay_open = false;
   bool screenshot = false;
   // Whether effects get a depth buffer this frame, as the "bufready_depth"
   // source reports it.
   bool depth_ready = false;
};

// Effects read the cursor and its movement in the frame's pixels, as
// ReShade's "mousepoint" and "mousedelta" sources give them.
void ps_fx_scale_mouse_to_frame(PSFXFrameInputs &inputs, uint32_t width, uint32_t height);

// When a frame was captured, for hosts that render recordings rather than the
// game. `date` is laid out as in PSFXFrameInputs.
struct PSFXFrameClock {
   uint64_t frame_number = 0;
   double frame_time_ms = 0.0;
   uint64_t timer_ms = 0;
   int32_t date[4] = {};
   uint32_t seed = 0;
};

// Puts the clock's frame number, frame time, timer and date into `inputs` and
// returns the random state the frame's "random" sources start from. It depends
// on the seed and the frame number alone, so a frame gets the same values
// whichever frame a render started from.
uint32_t ps_fx_apply_frame_clock(const PSFXFrameClock &clock, PSFXFrameInputs &inputs);

// Whether a ReShade key binding, a Windows virtual-key code followed by whether
// Ctrl, Shift and Alt are held, was pressed this frame with exactly those
// modifiers.
bool ps_fx_toggle_key_pressed(const PSFXFrameInputs &inputs, const uint32_t key[4]);

struct PSFXVariable {
   reshadefx::uniform info;
   PSFXSpecial special = PSFXSpecial::none;
   uint32_t toggle_key[4] = {};

   bool supports_toggle_key() const;
   bool is_saved() const;
};

class PSFXUniformStore {
public:
   void assign(const reshadefx::effect_module &module);

   // Takes a recompiled module's uniform annotations and defaults, for a module
   // whose uniforms have the same names, types and places, and keeps every value.
   // Returns false, changing nothing, when a uniform's source changed, since its
   // value then comes from elsewhere; the caller assigns the module afresh.
   bool refresh(const reshadefx::effect_module &module);

   const std::vector<PSFXVariable> &variables() const { return variables_; }
   std::vector<PSFXVariable> &variables() { return variables_; }
   const std::vector<uint8_t> &storage() const { return storage_; }

   // Typed access in ReShade's semantics: the value converts to the
   // uniform's declared base type, matrices and arrays follow the 16-byte row
   // layout, and `count` is capped at the uniform's size.
   void get_floats(size_t variable, float *values, size_t count, size_t array_index = 0) const;
   void get_ints(size_t variable, int32_t *values, size_t count, size_t array_index = 0) const;
   void get_uints(size_t variable, uint32_t *values, size_t count, size_t array_index = 0) const;
   void set_floats(size_t variable, const float *values, size_t count, size_t array_index = 0);
   void set_ints(size_t variable, const int32_t *values, size_t count, size_t array_index = 0);
   void set_uints(size_t variable, const uint32_t *values, size_t count, size_t array_index = 0);
   void set_bools(size_t variable, const bool *values, size_t count, size_t array_index = 0);

   void reset(size_t variable);
   void reset_all();

   // Returns every runtime-driven ("source") uniform to zero, as assign
   // leaves it, and keeps the values presets and the overlay set.
   void reset_sources();

   // Resets every saved uniform to its default, then applies the preset's
   // values for this effect section. Values are never clamped.
   void load_preset(const PSFXIni &preset, const std::string &effect_name);
   void save_preset(PSFXIni &preset, const std::string &effect_name) const;

   void update_specials(const PSFXFrameInputs &inputs, uint32_t &random_state);

   // Applies the toggle keys pressed this frame, as ReShade does: a bool flips, and
   // an int or uint list steps to its next item, back to the first after the last.
   // Returns the variables changed.
   std::vector<size_t> press_toggle_keys(const PSFXFrameInputs &inputs);

private:
   void get_data(const PSFXVariable &variable, uint8_t *data, size_t size, size_t base_index) const;
   void set_data(const PSFXVariable &variable, const uint8_t *data, size_t size, size_t base_index);

   std::vector<PSFXVariable> variables_;
   std::vector<uint8_t> storage_;
};

// The uniforms an effect declares for the game's vertical field of view in degrees: a float
// scalar named exactly SSR_FIELD_OF_VIEW (qUINT SSR) or VERTICAL_FOV (Barbatos SSR, SSR Lite and
// GI). Other names ("fov", "FoV", "FEFoV", "GI_FOV") are fractions, horizontal angles or lens
// settings, so a guess from a name would put the wrong number in them.
bool ps_fx_is_field_of_view_uniform(const reshadefx::uniform &info);

// What such a uniform receives for a measured angle: the angle in degrees, held inside the slider
// range the effect declares for it.
float ps_fx_field_of_view_value(const reshadefx::uniform &info, float degrees);

// Overwrites every field-of-view uniform inside `destination`, a copy of the store's storage with
// the same layout, and leaves the store alone, so the measured value is never shown as a setting
// or saved to a preset. Returns how many it wrote.
size_t ps_fx_write_field_of_view(const PSFXUniformStore &store, uint8_t *destination, size_t size, float degrees);

// Whether the store declares any such uniform, so the effect can follow the measured camera.
bool ps_fx_has_field_of_view(const PSFXUniformStore &store);
