#import <Foundation/Foundation.h>
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "PSParams.h"
#include "PSParamTable.h"
#include "PSEngine.h"
#include "PSDiagnostics.h"

PSParams g_ps_params;
os_unfair_lock g_ps_params_lock = OS_UNFAIR_LOCK_INIT;

typedef struct {
   const char *name;
   int slot;
} PSVerifyRow;

#define PS_VERIFY_ROW(name, slot, flags) {name, slot},

static void ps_params_verify_table(void) {
   static const PSVerifyRow rows[] = {PS_PARAM_TABLE(PS_VERIFY_ROW)};

   int row_count = (int)(sizeof(rows) / sizeof(rows[0]));
   int slot_count = (int)(sizeof(PSParams) / sizeof(float));

   bool seen[PS_PARAM_TABLE_COUNT] = {false};
   int duplicates = 0;
   int out_of_range = 0;

   for (int index = 0; index < row_count; index++) {
      int slot = rows[index].slot;

      bool in_range = slot >= 0 && slot < slot_count;

      if (!in_range) {
         out_of_range++;

         continue;
      }

      if (seen[slot]) {
         duplicates++;
      }

      seen[slot] = true;
   }

   int uncovered = 0;

   for (int slot = 0; slot < slot_count; slot++) {
      if (!seen[slot]) {
         uncovered++;
      }
   }

   char line[192];
   snprintf(line, sizeof(line),
            "TABLE rows=%d slots=%d duplicates=%d uncovered=%d out_of_range=%d",
            row_count, slot_count, duplicates, uncovered, out_of_range);
   ps_diag_write("/tmp/prismshade_config.txt", line);

   bool intact = duplicates == 0 && uncovered == 0 && out_of_range == 0;

   if (!intact) {
      abort();
   }
}

void ps_params_set_defaults(void) {
   static dispatch_once_t verify_once;

   dispatch_once(&verify_once, ^{
      ps_params_verify_table();
   });

   PSParams defaults;

   ps_params_defaults(&defaults);

   os_unfair_lock_lock(&g_ps_params_lock);
   g_ps_params = defaults;
   os_unfair_lock_unlock(&g_ps_params_lock);
}

PSParams ps_params_snapshot(void) {
   os_unfair_lock_lock(&g_ps_params_lock);
   PSParams copy = g_ps_params;
   os_unfair_lock_unlock(&g_ps_params_lock);
   return copy;
}

void ps_engine_set_enabled(int on) {
   os_unfair_lock_lock(&g_ps_params_lock);
   g_ps_params.enabled = on ? 1.0f : 0.0f;
   os_unfair_lock_unlock(&g_ps_params_lock);
}

int ps_engine_is_enabled(void) {
   os_unfair_lock_lock(&g_ps_params_lock);
   int on = g_ps_params.enabled >= 0.5f;
   os_unfair_lock_unlock(&g_ps_params_lock);
   return on;
}

void ps_engine_set_bypass(int bypass) {
   ps_engine_set_enabled(bypass ? 0 : 1);
}

int ps_engine_param_count(void) {
   return (int)(sizeof(PSParams) / sizeof(float));
}

float ps_engine_get_param(int index) {
   int count = ps_engine_param_count();

   if (index < 0 || index >= count) {
      return 0.0f;
   }

   os_unfair_lock_lock(&g_ps_params_lock);
   float value = ((const float *)&g_ps_params)[index];
   os_unfair_lock_unlock(&g_ps_params_lock);
   return value;
}

void ps_engine_set_param(int index, float value) {
   int count = ps_engine_param_count();
   bool is_in_range = index >= 0 && index < count;
   bool is_finite = isfinite(value);
   bool is_valid = is_in_range && is_finite;

   if (!is_valid) {
      return;
   }

   os_unfair_lock_lock(&g_ps_params_lock);
   ((float *)&g_ps_params)[index] = value;
   os_unfair_lock_unlock(&g_ps_params_lock);
}

int ps_engine_set_params(const int *indices, const float *values, int count) {
   if (count < 0) {
      return 0;
   }

   if (count == 0) {
      return 1;
   }

   if (indices == NULL || values == NULL) {
      return 0;
   }

   int slot_count = ps_engine_param_count();

   for (int position = 0; position < count; position++) {
      bool is_in_range = indices[position] >= 0 && indices[position] < slot_count;
      bool is_finite = isfinite(values[position]);
      bool is_valid = is_in_range && is_finite;

      if (!is_valid) {
         return 0;
      }
   }

   os_unfair_lock_lock(&g_ps_params_lock);

   float *slots = (float *)&g_ps_params;

   for (int position = 0; position < count; position++) {
      slots[indices[position]] = values[position];
   }

   os_unfair_lock_unlock(&g_ps_params_lock);

   return 1;
}
