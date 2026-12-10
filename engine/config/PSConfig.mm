#import <Foundation/Foundation.h>

#include <ctype.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <xlocale.h>

#include "PSConfig.h"
#include "PSConfigValue.h"
#include "PSDiagnostics.h"
#include "PSGameProfile.h"
#include "PSLut.h"
#include "PSEngine.h"
#include "PSParamTable.h"

#define PS_CONFIG_FORMAT 1
#define PS_CONFIG_EXTENSION "pscfg"
#define PS_CONFIG_DIAG "/tmp/prismshade_config.txt"

typedef struct {
   const char *name;
   int slot;
   int flags;
} PSParamRow;

#define PS_CONFIG_ROW(name, slot, flags) {name, slot, flags},

static const PSParamRow kParamRows[] = {PS_PARAM_TABLE(PS_CONFIG_ROW)};

static const int kParamRowCount = (int)(sizeof(kParamRows) / sizeof(kParamRows[0]));

// Not every part of a look is a float. A LUT is identified by its name, so the
// store carries a small registry of text keys beside the numeric ones; keying
// on a library index instead would silently change the look when a file lands
// in the directory.
typedef struct {
   const char *key;
   void (*get)(char *out, size_t capacity);
   void (*set)(const char *value);
} PSConfigTextRow;

static void config_get_lut_a(char *out, size_t capacity) {
   ps_lut_copy_selected(0, out, capacity);
}

static void config_get_lut_b(char *out, size_t capacity) {
   ps_lut_copy_selected(1, out, capacity);
}

static const PSConfigTextRow kTextRows[] = {
   {"lutFileA", config_get_lut_a, ps_lut_select_a},
   {"lutFileB", config_get_lut_b, ps_lut_select_b},
};

static const int kTextRowCount = (int)(sizeof(kTextRows) / sizeof(kTextRows[0]));

static const PSConfigTextRow *config_text_row_named(const char *name) {
   for (int index = 0; index < kTextRowCount; index++) {
      if (strcmp(kTextRows[index].key, name) == 0) {
         return &kTextRows[index];
      }
   }

   return NULL;
}

static char g_config_error[192] = "";
static char g_config_startup[PS_CONFIG_NAME_MAX] = "";
static bool g_startup_loaded = false;

static void config_fail(const char *format, ...) {
   va_list args;

   va_start(args, format);
   vsnprintf(g_config_error, sizeof(g_config_error), format, args);
   va_end(args);
}

// A config is written with a decimal point whatever the host locale is, so both
// parsing and formatting pin the C locale: a comma locale would floor every
// value on read and write a value no other locale could read back.
static locale_t config_c_locale(void) {
   static locale_t locale = NULL;
   static dispatch_once_t once;

   dispatch_once(&once, ^{
      locale = newlocale(LC_NUMERIC_MASK, "C", NULL);
   });

   return locale;
}

// The metered EV is clamped to its rails before compensation is added, so a wild
// saved compensation is the one grade input that can still run exposure away.
static float config_guard_slot(int slot, float value) {
   if (slot == PS_PARAM_SLOT(aeCompensation)) {
      float limit = PS_AE_COMPENSATION_LIMIT;

      return fmaxf(-limit, fminf(limit, value));
   }

   return value;
}

static const PSParamRow *config_row_named(const char *name) {
   for (int index = 0; index < kParamRowCount; index++) {
      if (strcmp(kParamRows[index].name, name) == 0) {
         return &kParamRows[index];
      }
   }

   return NULL;
}

static int config_saved_row_count(void) {
   int count = 0;

   for (int index = 0; index < kParamRowCount; index++) {
      if (kParamRows[index].flags == PS_PARAM_SAVED) {
         count++;
      }
   }

   return count;
}

static NSString *config_support_directory(void) {
   NSString *support = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/PrismShade"];

   char game_folder[160];
   ps_game_profile_settings_folder(ps_game_profile_active(), getprogname(), game_folder, sizeof(game_folder));

   if (game_folder[0] != '\0') {
      support = [support stringByAppendingPathComponent:[NSString stringWithUTF8String:game_folder]];
   }

   [[NSFileManager defaultManager] createDirectoryAtPath:support
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];

   return support;
}

static NSString *config_directory(void) {
   NSString *configs = [config_support_directory() stringByAppendingPathComponent:@"configs"];

   [[NSFileManager defaultManager] createDirectoryAtPath:configs
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];

   return configs;
}

const char *ps_config_directory(void) {
   static char cached[512] = "";

   if (cached[0] == '\0') {
      snprintf(cached, sizeof(cached), "%s", config_directory().UTF8String);
   }

   return cached;
}

const char *ps_config_last_error(void) {
   return g_config_error;
}

static int config_path(const char *name, char *out, size_t capacity) {
   char clean[PS_CONFIG_NAME_MAX];

   if (ps_config_sanitize_name(name, clean, sizeof(clean)) == 0) {
      config_fail("name is empty");

      return 0;
   }

   snprintf(out, capacity, "%s/%s.%s", ps_config_directory(), clean, PS_CONFIG_EXTENSION);

   return 1;
}

static NSString *config_startup_path(void) {
   return [config_support_directory() stringByAppendingPathComponent:@"startup.txt"];
}

static void config_startup_read(void) {
   if (g_startup_loaded) {
      return;
   }

   g_startup_loaded = true;

   NSString *stored = [NSString stringWithContentsOfFile:config_startup_path()
                                                encoding:NSUTF8StringEncoding
                                                   error:nil];

   NSString *trimmed = [stored stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];

   if (trimmed.length > 0) {
      snprintf(g_config_startup, sizeof(g_config_startup), "%s", trimmed.UTF8String);
   } else {
      g_config_startup[0] = '\0';
   }
}

const char *ps_config_startup_name(void) {
   config_startup_read();

   return g_config_startup;
}

void ps_config_set_startup(const char *name) {
   char clean[PS_CONFIG_NAME_MAX];

   config_startup_read();
   ps_config_sanitize_name(name, clean, sizeof(clean));

   snprintf(g_config_startup, sizeof(g_config_startup), "%s", clean);

   NSString *text = [NSString stringWithUTF8String:g_config_startup];

   [text writeToFile:config_startup_path()
          atomically:YES
            encoding:NSUTF8StringEncoding
               error:nil];
}

// Reads the header block only: the listing wants each file's metadata without
// paying for a full parse of every config in the directory.
static void config_read_header(const char *path, char *saved, size_t saved_capacity, int *values) {
   FILE *file = fopen(path, "r");

   saved[0] = '\0';
   *values = 0;

   if (file == NULL) {
      return;
   }

   char line[256];

   while (fgets(line, sizeof(line), file) != NULL) {
      if (strchr(line, '=') != NULL) {
         break;
      }

      line[strcspn(line, "\r\n")] = '\0';

      if (strncmp(line, "saved ", 6) == 0) {
         snprintf(saved, saved_capacity, "%s", line + 6);
      } else if (strncmp(line, "values ", 7) == 0) {
         *values = atoi(line + 7);
      }
   }

   fclose(file);
}

int ps_config_list(PSConfigEntry *out, int capacity) {
   NSString *directory = config_directory();
   NSArray<NSString *> *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:directory error:nil];

   NSMutableArray<NSString *> *names = [NSMutableArray array];

   for (NSString *file in files) {
      if ([file.pathExtension isEqualToString:@"pscfg"]) {
         [names addObject:file.stringByDeletingPathExtension];
      }
   }

   [names sortUsingComparator:^NSComparisonResult(NSString *left, NSString *right) {
      return [left caseInsensitiveCompare:right];
   }];

   const char *startup = ps_config_startup_name();
   int count = 0;

   for (NSString *name in names) {
      if (count >= capacity) {
         break;
      }

      PSConfigEntry *entry = &out[count];
      char path[640];

      snprintf(entry->name, sizeof(entry->name), "%s", name.UTF8String);
      snprintf(path, sizeof(path), "%s/%s.%s", ps_config_directory(), entry->name, PS_CONFIG_EXTENSION);

      config_read_header(path, entry->saved, sizeof(entry->saved), &entry->values);

      entry->startup = strcmp(entry->name, startup) == 0 ? 1 : 0;

      count++;
   }

   return count;
}

int ps_config_exists(const char *name) {
   char path[640];

   if (!config_path(name, path, sizeof(path))) {
      return 0;
   }

   return [[NSFileManager defaultManager] fileExistsAtPath:[NSString stringWithUTF8String:path]] ? 1 : 0;
}

// Writes `values` under `name`, with the selected LUTs when `with_luts` is set.
static int config_write(const char *name, const PSParams &values, bool with_luts) {
   char clean[PS_CONFIG_NAME_MAX];
   char path[640];

   if (ps_config_sanitize_name(name, clean, sizeof(clean)) == 0) {
      config_fail("name is empty");

      return 0;
   }

   if (!config_path(clean, path, sizeof(path))) {
      return 0;
   }

   // Write to a sibling temp and rename over the real path: a crash mid-write
   // then destroys only the temp, and the previous config stays intact rather
   // than being left truncated and silently loadable as an empty reset.
   char tmp_path[672];
   snprintf(tmp_path, sizeof(tmp_path), "%s.tmp", path);

   FILE *file = fopen(tmp_path, "w");

   if (file == NULL) {
      config_fail("cannot write %s", tmp_path);

      return 0;
   }

   NSDateFormatter *formatter = [[NSDateFormatter alloc] init];

   formatter.dateFormat = @"yyyy-MM-dd HH:mm:ss";

   int count = config_saved_row_count();
   const float *flat = (const float *)&values;

   fprintf(file, "# PrismShade config\n");
   fprintf(file, "format %d\n", PS_CONFIG_FORMAT);
   fprintf(file, "name %s\n", clean);
   fprintf(file, "saved %s\n", [formatter stringFromDate:[NSDate date]].UTF8String);
   fprintf(file, "values %d\n\n", count);

   for (int index = 0; index < kParamRowCount; index++) {
      const PSParamRow *row = &kParamRows[index];

      if (row->flags != PS_PARAM_SAVED) {
         continue;
      }

      char formatted[64];
      snprintf_l(formatted, sizeof(formatted), config_c_locale(), "%.6f",
                 flat[row->slot]);

      fprintf(file, "%s = %s\n", row->name, formatted);
   }

   for (int index = 0; index < kTextRowCount && with_luts; index++) {
      const PSConfigTextRow *row = &kTextRows[index];
      char value[PS_LUT_NAME_MAX];

      row->get(value, sizeof(value));

      if (value[0] != '\0') {
         fprintf(file, "%s = %s\n", row->key, value);
      }
   }

   int write_failed = ferror(file) != 0;

   if (fclose(file) != 0 || write_failed) {
      remove(tmp_path);
      config_fail("write failed %s", tmp_path);

      return 0;
   }

   if (rename(tmp_path, path) != 0) {
      remove(tmp_path);
      config_fail("cannot commit %s", path);

      return 0;
   }

   char line[256];
   snprintf(line, sizeof(line), "SAVE name=%s values=%d path=%s", clean, count, path);
   ps_diag_write(PS_CONFIG_DIAG, line);

   return 1;
}

int ps_config_save(const char *name) {
   return config_write(name, ps_params_snapshot(), true);
}

static char *config_trim(char *text) {
   while (*text == ' ' || *text == '\t') {
      text++;
   }

   size_t length = strlen(text);

   while (length > 0) {
      char tail = text[length - 1];
      bool blank = tail == ' ' || tail == '\t' || tail == '\r' || tail == '\n';

      if (!blank) {
         break;
      }

      text[--length] = '\0';
   }

   return text;
}

void ps_config_reset_defaults(void) {
   PSParams defaults;

   ps_params_defaults(&defaults);

   const float *flat = (const float *)&defaults;

   for (int index = 0; index < kParamRowCount; index++) {
      const PSParamRow *row = &kParamRows[index];

      if (row->flags != PS_PARAM_SAVED) {
         continue;
      }

      ps_engine_set_param(row->slot, flat[row->slot]);
   }

   // A reset that leaves the last LUT selected is not a reset: the look would
   // survive every numeric slot going back to default.
   for (int index = 0; index < kTextRowCount; index++) {
      kTextRows[index].set("");
   }
}

int ps_config_create_from_defaults(const char *name) {
   PSParams defaults;
   ps_params_defaults(&defaults);

   if (!config_write(name, defaults, false)) {
      return 0;
   }

   ps_config_reset_defaults();

   return 1;
}

int ps_config_load(const char *name, PSConfigReport *report) {
   char clean[PS_CONFIG_NAME_MAX];
   char path[640];

   if (report != NULL) {
      *report = {};
   }

   if (ps_config_sanitize_name(name, clean, sizeof(clean)) == 0) {
      config_fail("name is empty");

      return 0;
   }

   if (!config_path(clean, path, sizeof(path))) {
      return 0;
   }

   FILE *file = fopen(path, "r");

   if (file == NULL) {
      config_fail("no config named %s", clean);

      return 0;
   }

   PSParams defaults;
   ps_params_defaults(&defaults);
   float *candidate_values = (float *)&defaults;
   bool seen[PS_PARAM_TABLE_COUNT] = {false};
   char text_values[kTextRowCount][PS_LUT_NAME_MAX] = {{0}};
   bool text_seen[kTextRowCount] = {false};
   int applied = 0;
   int unknown = 0;
   int text_applied = 0;
   int invalid = 0;
   char line[256];

   while (fgets(line, sizeof(line), file) != NULL) {
      bool has_newline = strchr(line, '\n') != NULL;
      bool reached_end = feof(file) != 0;
      bool is_truncated = !has_newline && !reached_end;

      if (is_truncated) {
         int character = 0;

         while ((character = fgetc(file)) != '\n' && character != EOF) {
         }

         invalid++;

         continue;
      }

      char *separator = strchr(line, '=');

      if (separator == NULL) {
         continue;
      }

      *separator = '\0';

      char *key = config_trim(line);
      char *value = config_trim(separator + 1);

      if (key[0] == '\0' || key[0] == '#' || value[0] == '\0') {
         continue;
      }

      const PSConfigTextRow *text_row = config_text_row_named(key);

      if (text_row != NULL) {
         int text_index = (int)(text_row - kTextRows);

         snprintf(text_values[text_index], sizeof(text_values[text_index]), "%s", value);

         if (!text_seen[text_index]) {
            text_seen[text_index] = true;
            text_applied++;
         }

         continue;
      }

      const PSParamRow *row = config_row_named(key);

      if (row == NULL) {
         unknown++;

         continue;
      }

      if (row->flags != PS_PARAM_SAVED) {
         continue;
      }

      float parsed = 0.0f;

      if (!ps_config_parse_float(value, &parsed)) {
         invalid++;

         continue;
      }

      candidate_values[row->slot] = config_guard_slot(row->slot, parsed);

      if (!seen[row->slot]) {
         seen[row->slot] = true;
         applied++;
      }
   }

   fclose(file);

   int usable = applied + text_applied;
   bool has_values = usable > 0;
   bool is_valid = invalid == 0 && has_values;

   if (!is_valid) {
      config_fail(invalid > 0 ? "invalid value in %s" : "no applicable values in %s", clean);

      return 0;
   }

   int transaction_indices[PS_PARAM_TABLE_COUNT];
   float transaction_values[PS_PARAM_TABLE_COUNT];
   int transaction_count = 0;

   for (int index = 0; index < kParamRowCount; index++) {
      const PSParamRow *row = &kParamRows[index];

      if (row->flags != PS_PARAM_SAVED) {
         continue;
      }

      transaction_indices[transaction_count] = row->slot;
      transaction_values[transaction_count] = candidate_values[row->slot];
      transaction_count++;
   }

   if (!ps_engine_set_params(transaction_indices, transaction_values, transaction_count)) {
      config_fail("cannot apply %s", clean);

      return 0;
   }

   for (int index = 0; index < kTextRowCount; index++) {
      kTextRows[index].set(text_values[index]);
   }

   int missing = config_saved_row_count() - applied;

   if (report != NULL) {
      report->applied = applied;
      report->unknown = unknown;
      report->missing = missing < 0 ? 0 : missing;
      report->values = config_saved_row_count();
   }

   char summary[256];
   snprintf(summary, sizeof(summary), "LOAD name=%s applied=%d text=%d unknown=%d missing=%d known=%d",
            clean, applied, text_applied, unknown, missing < 0 ? 0 : missing, config_saved_row_count());
   ps_diag_write(PS_CONFIG_DIAG, summary);

   return 1;
}

typedef struct {
   char key[PS_CONFIG_KEY_MAX];
   float value;
   bool claimed;
} PSConfigFileKey;

// Sized off the table so it keeps clearing the largest config this build can
// write, however many parameters get appended.
#define PS_CONFIG_FILE_KEY_MAX (PS_PARAM_TABLE_COUNT + 128)

// One pass over a config file: the header tokens up front, then every
// assignment line, kept as written so the inspector can report on keys this
// build would otherwise silently drop.
static int config_read_file(const char *path, char *name, size_t name_capacity,
                            char *saved, size_t saved_capacity, int *format,
                            PSConfigFileKey *keys, int capacity) {
   FILE *file = fopen(path, "r");

   if (file == NULL) {
      return -1;
   }

   int count = 0;
   char line[256];

   while (fgets(line, sizeof(line), file) != NULL) {
      char *separator = strchr(line, '=');

      if (separator == NULL) {
         line[strcspn(line, "\r\n")] = '\0';

         if (strncmp(line, "name ", 5) == 0 && name != NULL) {
            snprintf(name, name_capacity, "%s", line + 5);
         } else if (strncmp(line, "saved ", 6) == 0 && saved != NULL) {
            snprintf(saved, saved_capacity, "%s", line + 6);
         } else if (strncmp(line, "format ", 7) == 0 && format != NULL) {
            *format = atoi(line + 7);
         }

         continue;
      }

      if (count >= capacity) {
         continue;
      }

      *separator = '\0';

      char *key = config_trim(line);
      char *value = config_trim(separator + 1);

      bool usable = key[0] != '\0' && key[0] != '#' && value[0] != '\0';

      if (!usable) {
         continue;
      }

      snprintf(keys[count].key, sizeof(keys[count].key), "%s", key);

      float parsed = 0.0f;
      ps_config_parse_float(value, &parsed);

      keys[count].value = parsed;
      keys[count].claimed = false;

      count++;
   }

   fclose(file);

   return count;
}

int ps_config_inspect(const char *name, PSConfigDetail *detail) {
   char clean[PS_CONFIG_NAME_MAX];
   char path[640];

   if (detail == NULL) {
      return 0;
   }

   memset(detail, 0, sizeof(*detail));

   if (ps_config_sanitize_name(name, clean, sizeof(clean)) == 0) {
      config_fail("name is empty");

      return 0;
   }

   if (!config_path(clean, path, sizeof(path))) {
      return 0;
   }

   static PSConfigFileKey keys[PS_CONFIG_FILE_KEY_MAX];

   int key_count = config_read_file(path, detail->name, sizeof(detail->name),
                                    detail->saved, sizeof(detail->saved), &detail->format,
                                    keys, PS_CONFIG_FILE_KEY_MAX);

   if (key_count < 0) {
      config_fail("no config named %s", clean);

      return 0;
   }

   if (detail->name[0] == '\0') {
      snprintf(detail->name, sizeof(detail->name), "%s", clean);
   }

   PSParams defaults;

   ps_params_defaults(&defaults);

   const float *flat = (const float *)&defaults;

   // Declaration order, so the readout groups by feature the same way the panel
   // does rather than by whatever order the file happened to use.
   for (int index = 0; index < kParamRowCount; index++) {
      const PSParamRow *row = &kParamRows[index];

      PSConfigFileKey *found = NULL;

      for (int key = 0; key < key_count; key++) {
         if (!keys[key].claimed && strcmp(keys[key].key, row->name) == 0) {
            found = &keys[key];

            break;
         }
      }

      if (found != NULL) {
         found->claimed = true;
      }

      bool volatile_slot = row->flags != PS_PARAM_SAVED;

      if (volatile_slot && found == NULL) {
         continue;
      }

      if (detail->count >= PS_CONFIG_FIELD_MAX) {
         break;
      }

      PSConfigField *field = &detail->fields[detail->count];

      snprintf(field->key, sizeof(field->key), "%s", row->name);

      field->slot = row->slot;
      field->current = ps_engine_get_param(row->slot);

      if (volatile_slot) {
         field->value = found->value;
         field->state = PS_CONFIG_FIELD_IGNORED;
         detail->ignored++;
      } else if (found != NULL) {
         field->value = found->value;
         field->state = PS_CONFIG_FIELD_PRESENT;
         detail->present++;
      } else {
         field->value = flat[row->slot];
         field->state = PS_CONFIG_FIELD_MISSING;
         detail->missing++;
      }

      detail->count++;
   }

   for (int key = 0; key < key_count; key++) {
      if (keys[key].claimed) {
         continue;
      }

      if (detail->count >= PS_CONFIG_FIELD_MAX) {
         break;
      }

      PSConfigField *field = &detail->fields[detail->count];

      snprintf(field->key, sizeof(field->key), "%s", keys[key].key);

      field->value = keys[key].value;
      field->current = 0.0f;
      field->slot = -1;

      // A text key is applied by a load, so reporting it as dropped would have
      // the inspector contradict what the loader actually does with the line.
      if (config_text_row_named(keys[key].key) != NULL) {
         field->state = PS_CONFIG_FIELD_IGNORED;
         detail->ignored++;
      } else {
         field->state = PS_CONFIG_FIELD_UNKNOWN;
         detail->unknown++;
      }

      detail->count++;
   }

   char line[256];
   snprintf(line, sizeof(line), "INSPECT name=%s present=%d missing=%d unknown=%d ignored=%d rows=%d",
            clean, detail->present, detail->missing, detail->unknown, detail->ignored, detail->count);
   ps_diag_write(PS_CONFIG_DIAG, line);

   return 1;
}

int ps_config_delete(const char *name) {
   char clean[PS_CONFIG_NAME_MAX];
   char path[640];

   if (ps_config_sanitize_name(name, clean, sizeof(clean)) == 0) {
      config_fail("name is empty");

      return 0;
   }

   if (!config_path(clean, path, sizeof(path))) {
      return 0;
   }

   NSError *error = nil;
   BOOL removed = [[NSFileManager defaultManager] removeItemAtPath:[NSString stringWithUTF8String:path]
                                                             error:&error];

   if (!removed) {
      config_fail("cannot delete %s", clean);

      return 0;
   }

   if (strcmp(ps_config_startup_name(), clean) == 0) {
      ps_config_set_startup("");
   }

   char line[256];
   snprintf(line, sizeof(line), "DELETE name=%s", clean);
   ps_diag_write(PS_CONFIG_DIAG, line);

   return 1;
}

static int config_copy_file(const char *from, const char *to, bool move) {
   char from_clean[PS_CONFIG_NAME_MAX];
   char to_clean[PS_CONFIG_NAME_MAX];
   char from_path[640];
   char to_path[640];

   bool has_source_name = ps_config_sanitize_name(from, from_clean, sizeof(from_clean)) > 0;
   bool has_target_name = ps_config_sanitize_name(to, to_clean, sizeof(to_clean)) > 0;
   bool named = has_source_name && has_target_name;

   if (!named) {
      config_fail("name is empty");

      return 0;
   }

   if (strcmp(from_clean, to_clean) == 0) {
      config_fail("%s is already that name", from_clean);

      return 0;
   }

   config_path(from_clean, from_path, sizeof(from_path));
   config_path(to_clean, to_path, sizeof(to_path));

   NSFileManager *manager = [NSFileManager defaultManager];
   NSString *source = [NSString stringWithUTF8String:from_path];
   NSString *destination = [NSString stringWithUTF8String:to_path];

   if ([manager fileExistsAtPath:destination]) {
      config_fail("%s already exists", to_clean);

      return 0;
   }

   BOOL done = move ? [manager moveItemAtPath:source toPath:destination error:nil]
                    : [manager copyItemAtPath:source toPath:destination error:nil];

   if (!done) {
      config_fail("cannot %s %s", move ? "rename" : "duplicate", from_clean);

      return 0;
   }

   if (move && strcmp(ps_config_startup_name(), from_clean) == 0) {
      ps_config_set_startup(to_clean);
   }

   char line[256];
   snprintf(line, sizeof(line), "%s from=%s to=%s", move ? "RENAME" : "DUPLICATE", from_clean, to_clean);
   ps_diag_write(PS_CONFIG_DIAG, line);

   return 1;
}

int ps_config_rename(const char *from, const char *to) {
   return config_copy_file(from, to, true);
}

int ps_config_duplicate(const char *from, const char *to) {
   return config_copy_file(from, to, false);
}

void ps_config_apply_startup(void) {
   char banner[640];

   snprintf(banner, sizeof(banner), "config dir=%s params=%d saved=%d",
            ps_config_directory(), kParamRowCount, config_saved_row_count());
   ps_diag_write(PS_CONFIG_DIAG, banner);

   const char *requested = getenv("PS_CONFIG");

   if (requested == NULL || requested[0] == '\0') {
      requested = ps_config_startup_name();
   }

   if (requested == NULL || requested[0] == '\0') {
      return;
   }

   PSConfigReport report;

   if (!ps_config_load(requested, &report)) {
      char line[256];
      snprintf(line, sizeof(line), "STARTUP failed name=%s error=%s", requested, ps_config_last_error());
      ps_diag_write(PS_CONFIG_DIAG, line);
   }
}
