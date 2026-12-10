#include <clocale>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <sstream>
#include <string>

#include "PSConfig.h"
#include "PSEngine.h"
#include "PSLut.h"
#include "PSParamTable.h"
#include "PSParams.h"

namespace fs = std::filesystem;

typedef struct {
   const char *name;
   int slot;
   int flags;
} PSConfigTestRow;

#define PS_CONFIG_TEST_ROW(name, slot, flags) {name, slot, flags},

static const PSConfigTestRow kRows[] = {PS_PARAM_TABLE(PS_CONFIG_TEST_ROW)};

static const int kRowCount = (int)(sizeof(kRows) / sizeof(kRows[0]));

static int g_failures = 0;

static void expect(bool condition, const char *message) {
   if (condition) {
      return;
   }

   std::fprintf(stderr, "FAIL: %s\n", message);
   g_failures++;
}

// The LUT service owns Metal textures, so the tests stand in for the only part
// the config store uses: which LUT name each slot has selected.
static char g_selected_luts[PS_LUT_SLOTS][PS_LUT_NAME_MAX];

int ps_lut_copy_selected(int slot, char *out, size_t capacity) {
   bool has_output = out != nullptr && capacity > 0;
   bool is_valid_slot = slot >= 0 && slot < PS_LUT_SLOTS;

   if (!has_output || !is_valid_slot) {
      return 0;
   }

   std::snprintf(out, capacity, "%s", g_selected_luts[slot]);

   return out[0] != '\0' ? 1 : 0;
}

void ps_lut_select_a(const char *name) {
   std::snprintf(g_selected_luts[0], sizeof(g_selected_luts[0]), "%s", name != nullptr ? name : "");
}

void ps_lut_select_b(const char *name) {
   std::snprintf(g_selected_luts[1], sizeof(g_selected_luts[1]), "%s", name != nullptr ? name : "");
}

static int saved_row_count(void) {
   int count = 0;

   for (int index = 0; index < kRowCount; index++) {
      if (kRows[index].flags == PS_PARAM_SAVED) {
         count++;
      }
   }

   return count;
}

static const PSConfigTestRow *first_row_with_flags(int flags) {
   for (int index = 0; index < kRowCount; index++) {
      if (kRows[index].flags == flags) {
         return &kRows[index];
      }
   }

   return nullptr;
}

// Exactly representable, and exact in the "%.6f" the store writes, so any
// mismatch after a load is the store's doing rather than decimal rounding.
static float distinct_value(int index) {
   return 0.5f + 0.25f * (float)(index % 16);
}

static fs::path config_file(const char *name) {
   return fs::path(ps_config_directory()) / (std::string(name) + ".pscfg");
}

static void write_text(const fs::path &path, const char *text) {
   std::ofstream stream(path, std::ios::binary | std::ios::trunc);

   stream << text;
}

static std::string read_text(const fs::path &path) {
   std::ifstream stream(path, std::ios::binary);
   std::stringstream buffer;

   buffer << stream.rdbuf();

   return buffer.str();
}

static bool has_leftover_temp_files(void) {
   for (const fs::directory_entry &entry : fs::directory_iterator(ps_config_directory())) {
      if (entry.path().extension() == ".tmp") {
         return true;
      }
   }

   return false;
}

// Every test writes under CFFIXED_USER_HOME, which ctest points at a folder in
// the build tree. Without it the store would write into the real home folder,
// so the run stops before touching anything.
static bool isolate_home(void) {
   const char *home = std::getenv("CFFIXED_USER_HOME");

   if (home == nullptr || home[0] == '\0') {
      std::fprintf(stderr, "FAIL: CFFIXED_USER_HOME is not set; run through ctest\n");

      return false;
   }

   std::string directory = ps_config_directory();
   bool is_inside_home = directory.rfind(home, 0) == 0;

   if (!is_inside_home) {
      std::fprintf(stderr, "FAIL: config directory %s is outside %s\n", directory.c_str(), home);

      return false;
   }

   fs::path support = fs::path(directory).parent_path();
   std::error_code error;

   fs::remove_all(support, error);
   fs::create_directories(directory, error);

   return fs::is_directory(directory);
}

static void test_round_trip(void) {
   ps_params_set_defaults();

   for (int index = 0; index < kRowCount; index++) {
      if (kRows[index].flags == PS_PARAM_SAVED) {
         ps_engine_set_param(kRows[index].slot, distinct_value(index));
      }
   }

   ps_lut_select_a("Warm Film.cube");
   ps_lut_select_b("");

   expect(ps_config_save("Round Trip") == 1, "a config could not be saved");
   expect(fs::exists(config_file("Round Trip")), "the saved config is not in the config folder");
   expect(!has_leftover_temp_files(), "a save left its temporary file behind");

   ps_config_reset_defaults();

   PSParams defaults;

   ps_params_defaults(&defaults);

   const float *default_values = (const float *)&defaults;
   bool reset_every_slot = true;

   for (int index = 0; index < kRowCount; index++) {
      bool is_saved = kRows[index].flags == PS_PARAM_SAVED;

      if (is_saved && ps_engine_get_param(kRows[index].slot) != default_values[kRows[index].slot]) {
         reset_every_slot = false;
      }
   }

   expect(reset_every_slot, "a reset left a saved parameter off its default");
   expect(g_selected_luts[0][0] == '\0', "a reset kept the selected LUT");

   PSConfigReport report;

   expect(ps_config_load("Round Trip", &report) == 1, "a saved config did not load");
   expect(report.applied == saved_row_count(), "a load did not apply every saved parameter");
   expect(report.unknown == 0 && report.missing == 0, "a config this build wrote reported unknown or missing keys");

   bool restored_every_slot = true;

   for (int index = 0; index < kRowCount; index++) {
      bool is_saved = kRows[index].flags == PS_PARAM_SAVED;

      if (is_saved && ps_engine_get_param(kRows[index].slot) != distinct_value(index)) {
         std::fprintf(stderr, "  %s read back as %.9g\n", kRows[index].name,
                      (double)ps_engine_get_param(kRows[index].slot));
         restored_every_slot = false;
      }
   }

   expect(restored_every_slot, "a load did not restore every saved parameter");
   expect(std::strcmp(g_selected_luts[0], "Warm Film.cube") == 0, "a load did not restore LUT A");
   expect(g_selected_luts[1][0] == '\0', "a load selected a LUT the config never named");
}

static void test_defaults_survive_a_save(void) {
   ps_params_set_defaults();

   expect(ps_config_save("Defaults") == 1, "the defaults could not be saved");

   for (int index = 0; index < kRowCount; index++) {
      if (kRows[index].flags == PS_PARAM_SAVED) {
         ps_engine_set_param(kRows[index].slot, 12345.0f);
      }
   }

   expect(ps_config_load("Defaults", nullptr) == 1, "the saved defaults did not load");

   PSParams defaults;

   ps_params_defaults(&defaults);

   const float *default_values = (const float *)&defaults;
   bool kept_every_default = true;

   for (int index = 0; index < kRowCount; index++) {
      bool is_saved = kRows[index].flags == PS_PARAM_SAVED;
      float value = ps_engine_get_param(kRows[index].slot);

      if (is_saved && value != default_values[kRows[index].slot]) {
         std::fprintf(stderr, "  %s default %.9g read back as %.9g\n", kRows[index].name,
                      (double)default_values[kRows[index].slot], (double)value);
         kept_every_default = false;
      }
   }

   expect(kept_every_default, "a default changed on its way through a config file");
}

// A config must read the same whatever locale the process runs in: a comma
// locale would otherwise floor every value.
static void test_comma_locale(void) {
   const char *candidates[] = {"de_DE.UTF-8", "pt_BR.UTF-8", "fr_FR.UTF-8"};
   const char *comma_locale = nullptr;

   for (const char *candidate : candidates) {
      if (std::setlocale(LC_NUMERIC, candidate) != nullptr) {
         comma_locale = candidate;

         break;
      }
   }

   if (comma_locale == nullptr) {
      std::printf("SKIP: no comma decimal locale is installed\n");

      return;
   }

   char probe[16];

   std::snprintf(probe, sizeof(probe), "%.1f", 0.5);
   expect(std::strcmp(probe, "0,5") == 0, "the comma locale control did not format a comma");

   ps_params_set_defaults();
   ps_engine_set_param(PS_PARAM_SLOT(exposure), 1.75f);

   expect(ps_config_save("Comma Locale") == 1, "a config could not be saved under a comma locale");

   std::string text = read_text(config_file("Comma Locale"));

   expect(text.find("exposure = 1.750000\n") != std::string::npos,
          "a comma locale changed the decimal separator in a config");

   ps_engine_set_param(PS_PARAM_SLOT(exposure), 0.0f);

   expect(ps_config_load("Comma Locale", nullptr) == 1, "a config did not load under a comma locale");
   expect(ps_engine_get_param(PS_PARAM_SLOT(exposure)) == 1.75f, "a comma locale changed a loaded value");

   std::setlocale(LC_NUMERIC, "C");
}

static void test_partial_and_foreign_keys(void) {
   const PSConfigTestRow *volatile_row = first_row_with_flags(PS_PARAM_VOLATILE);

   expect(volatile_row != nullptr, "the parameter table has no engine-owned slot to test");

   if (volatile_row == nullptr) {
      return;
   }

   char text[512];

   std::snprintf(text, sizeof(text),
                 "# PrismShade config\nformat 1\nname Partial\n\n"
                 "exposure = 1.5\nretiredParameter = 3\n%s = 99\nlutFileB = Cool.cube\n",
                 volatile_row->name);
   write_text(config_file("Partial"), text);

   ps_params_set_defaults();
   ps_engine_set_param(PS_PARAM_SLOT(contrast), 1.9f);
   ps_engine_set_param(volatile_row->slot, 7.0f);

   PSConfigReport report;

   expect(ps_config_load("Partial", &report) == 1, "a config with foreign keys did not load");
   expect(report.applied == 1, "a partial config applied the wrong number of values");
   expect(report.unknown == 1, "a retired key was not reported as unknown");
   expect(report.missing == saved_row_count() - 1, "a partial config reported the wrong missing count");
   expect(ps_engine_get_param(PS_PARAM_SLOT(exposure)) == 1.5f, "a partial config did not apply its value");

   PSParams defaults;

   ps_params_defaults(&defaults);

   expect(ps_engine_get_param(PS_PARAM_SLOT(contrast)) == defaults.contrast,
          "a key the config never carried did not return to its default");
   expect(ps_engine_get_param(volatile_row->slot) == 7.0f, "a load overwrote an engine-owned slot");
   expect(std::strcmp(g_selected_luts[1], "Cool.cube") == 0, "a load did not select the named LUT");

   PSConfigDetail *detail = new PSConfigDetail();

   expect(ps_config_inspect("Partial", detail) == 1, "a config could not be inspected");
   expect(detail->present == 1, "the inspector counted the wrong present keys");
   expect(detail->unknown == 1, "the inspector did not report the retired key");
   expect(detail->ignored == 2, "the inspector did not report the engine-owned and LUT keys as ignored");
   expect(detail->missing == saved_row_count() - 1, "the inspector counted the wrong missing keys");

   delete detail;
}

static void test_rejected_files_change_nothing(void) {
   ps_params_set_defaults();
   ps_engine_set_param(PS_PARAM_SLOT(exposure), 0.75f);

   const char *invalid_files[][2] = {
      {"Not A Number", "exposure = 1.5\ncontrast = nan\n"},
      {"Comma Value", "exposure = 1.5\ncontrast = 1,5\n"},
      {"Infinite", "exposure = 1.5\ncontrast = inf\n"},
      {"Nothing Usable", "# PrismShade config\nretiredParameter = 3\n"},
   };

   for (const auto &invalid : invalid_files) {
      write_text(config_file(invalid[0]), invalid[1]);

      expect(ps_config_load(invalid[0], nullptr) == 0, "an invalid config loaded");
      expect(ps_engine_get_param(PS_PARAM_SLOT(exposure)) == 0.75f, "a rejected config changed a parameter");
   }

   expect(std::strstr(ps_config_last_error(), "no applicable values") != nullptr,
          "a config without usable values did not explain why it failed");
   expect(ps_config_load("Never Saved", nullptr) == 0, "a config that does not exist loaded");
}

static void test_exposure_compensation_is_clamped(void) {
   write_text(config_file("Wild Compensation"), "aeCompensation = 1000\n");

   expect(ps_config_load("Wild Compensation", nullptr) == 1, "a config with a wild compensation did not load");
   expect(ps_engine_get_param(PS_PARAM_SLOT(aeCompensation)) == PS_AE_COMPENSATION_LIMIT,
          "a saved compensation was not clamped to its limit");
}

static void test_names_stay_in_the_config_folder(void) {
   ps_params_set_defaults();

   expect(ps_config_save("../Escape") == 1, "a name with a path separator could not be saved");
   expect(fs::exists(config_file("..Escape")), "a path separator was not removed from a config name");
   expect(!fs::exists(fs::path(ps_config_directory()).parent_path() / "Escape.pscfg"),
          "a config name wrote outside the config folder");
   expect(ps_config_save("   ") == 0, "a blank config name was saved");
}

static void test_startup_follows_the_config(void) {
   ps_params_set_defaults();

   expect(ps_config_save("First") == 1, "a config could not be saved");

   ps_config_set_startup("First");

   expect(ps_config_rename("First", "Second") == 1, "a config could not be renamed");
   expect(std::strcmp(ps_config_startup_name(), "Second") == 0, "a rename did not move the startup mark");
   expect(ps_config_duplicate("Second", "Third") == 1, "a config could not be duplicated");
   expect(ps_config_duplicate("Second", "Third") == 0, "a duplicate replaced an existing config");
   expect(ps_config_rename("Second", "Second") == 0, "a rename onto the same name succeeded");

   PSConfigEntry entries[PS_CONFIG_MAX];
   int count = ps_config_list(entries, PS_CONFIG_MAX);
   bool listed_startup = false;

   for (int index = 0; index < count; index++) {
      if (std::strcmp(entries[index].name, "Second") == 0) {
         listed_startup = entries[index].startup == 1 && entries[index].values == saved_row_count();
      }
   }

   expect(listed_startup, "the list did not mark the startup config with its value count");
   expect(ps_config_delete("Second") == 1, "a config could not be deleted");
   expect(ps_config_startup_name()[0] == '\0', "deleting the startup config kept the startup mark");
   expect(ps_config_exists("Third") == 1 && ps_config_exists("Second") == 0,
          "delete removed the wrong config");
}

// A preset made from the defaults is written before the look resets, so a name
// the store refuses, or a folder it can't write, keeps the look and its LUT.
static void test_defaults_preset_is_saved_before_the_reset(void) {
   const PSConfigTestRow *exposure = nullptr;

   for (int index = 0; index < kRowCount; index++) {
      if (std::strcmp(kRows[index].name, "exposure") == 0) {
         exposure = &kRows[index];
      }
   }

   ps_params_set_defaults();
   float default_exposure = ps_engine_get_param(exposure->slot);
   ps_engine_set_param(exposure->slot, default_exposure + 0.5f);
   ps_lut_select_a("Warm Film.cube");

   expect(ps_config_create_from_defaults("///") == 0, "a preset named with nothing usable was created");
   expect(ps_engine_get_param(exposure->slot) == default_exposure + 0.5f,
          "a preset that could not be named reset the look");
   expect(std::strcmp(g_selected_luts[0], "Warm Film.cube") == 0, "a preset that could not be named cleared the LUT");

   fs::path directory = ps_config_directory();
   std::error_code error;
   fs::permissions(directory, fs::perms::owner_read | fs::perms::owner_exec, fs::perm_options::replace, error);

   bool written = ps_config_create_from_defaults("Unwritable") == 1;

   fs::permissions(directory, fs::perms::owner_all, fs::perm_options::replace, error);

   expect(!written, "a preset was created in a folder that can't be written");
   expect(ps_engine_get_param(exposure->slot) == default_exposure + 0.5f,
          "a preset that could not be written reset the look");
   expect(std::strcmp(g_selected_luts[0], "Warm Film.cube") == 0, "a preset that could not be written cleared the LUT");

   expect(ps_config_create_from_defaults("Fresh Start") == 1, "a preset from the defaults could not be created");
   expect(ps_engine_get_param(exposure->slot) == default_exposure, "creating a preset from the defaults kept the look");
   expect(g_selected_luts[0][0] == '\0', "creating a preset from the defaults kept the LUT");

   ps_engine_set_param(exposure->slot, default_exposure + 0.5f);
   expect(ps_config_load("Fresh Start", nullptr) == 1, "the preset from the defaults does not load");
   expect(ps_engine_get_param(exposure->slot) == default_exposure, "the preset from the defaults holds another look");
   expect(read_text(config_file("Fresh Start")).find("lutFileA") == std::string::npos,
          "the preset from the defaults names a LUT");
}

int main(void) {
   if (!isolate_home()) {
      return 1;
   }

   test_round_trip();
   test_defaults_survive_a_save();
   test_comma_locale();
   test_partial_and_foreign_keys();
   test_rejected_files_change_nothing();
   test_exposure_compensation_is_clamped();
   test_names_stay_in_the_config_folder();
   test_startup_follows_the_config();
   test_defaults_preset_is_saved_before_the_reset();

   if (g_failures != 0) {
      std::fprintf(stderr, "%d config test(s) failed\n", g_failures);

      return 1;
   }

   std::printf("PrismShade config tests passed\n");

   return 0;
}
