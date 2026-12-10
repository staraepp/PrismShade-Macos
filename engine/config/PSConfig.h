#pragma once

#include "PSParamTable.h"
#include "PSParams.h"

#ifdef __cplusplus
extern "C" {
#endif

// Named snapshots of the parameter vector, stored as flat text keyed by the
// names in PSParamTable.h. Nothing here knows what a parameter means, so the
// store keeps working as features are added, renamed or retired: a load applies
// every key the running build still recognises, drops the ones it does not, and
// leaves anything the file never mentioned sitting on its default.

#define PS_CONFIG_NAME_MAX 64
#define PS_CONFIG_MAX 128
#define PS_CONFIG_KEY_MAX 48
#define PS_CONFIG_EXTRA_MAX 64
#define PS_CONFIG_FIELD_MAX (PS_PARAM_TABLE_COUNT + PS_CONFIG_EXTRA_MAX)

// What a load would do with one line of a config file, decided against the
// parameters this build actually has.
typedef enum {
   PS_CONFIG_FIELD_PRESENT = 0,   // in the file and still a parameter here
   PS_CONFIG_FIELD_MISSING = 1,   // a parameter here that the file never carried
   PS_CONFIG_FIELD_UNKNOWN = 2,   // in the file, not a parameter in this build
   PS_CONFIG_FIELD_IGNORED = 3,   // in the file, but an engine-owned runtime slot
} PSConfigFieldState;

typedef struct {
   char key[PS_CONFIG_KEY_MAX];
   float value;
   float current;
   int slot;
   int state;
} PSConfigField;

typedef struct {
   char name[PS_CONFIG_NAME_MAX];
   char saved[32];
   int format;
   PSConfigField fields[PS_CONFIG_FIELD_MAX];
   int count;
   int present;
   int missing;
   int unknown;
   int ignored;
} PSConfigDetail;

typedef struct {
   char name[PS_CONFIG_NAME_MAX];
   char saved[32];
   int values;
   int startup;
} PSConfigEntry;

typedef struct {
   int applied;
   int unknown;
   int missing;
   int values;
} PSConfigReport;

const char *ps_config_directory(void);
const char *ps_config_last_error(void);

int ps_config_list(PSConfigEntry *out, int capacity);
int ps_config_exists(const char *name);

int ps_config_save(const char *name);
int ps_config_load(const char *name, PSConfigReport *report);
// Reads a config without applying it: every parameter this build has plus every
// key the file carries, each labelled with what a load would do with it.
int ps_config_inspect(const char *name, PSConfigDetail *detail);

int ps_config_delete(const char *name);
int ps_config_rename(const char *from, const char *to);
int ps_config_duplicate(const char *from, const char *to);

// Restores every non-volatile slot to its built-in default without disturbing
// the engine-owned runtime slots.
void ps_config_reset_defaults(void);

// Saves a new config holding the built-in defaults, then resets to them. A save
// that fails, for a name with nothing usable in it or a file that can't be
// written, leaves the current values and LUTs as they were.
int ps_config_create_from_defaults(const char *name);

void ps_config_set_startup(const char *name);
const char *ps_config_startup_name(void);

// Called once at injection: applies PS_CONFIG=<name> if set, otherwise the
// config marked as startup, if any.
void ps_config_apply_startup(void);

#ifdef __cplusplus
}
#endif
