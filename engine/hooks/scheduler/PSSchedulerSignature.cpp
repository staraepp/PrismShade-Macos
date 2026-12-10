#include "PSSchedulerSignature.h"

#include <limits.h>

bool ps_scheduler_cpu_type_supported(int32_t cpu_type) {
   return cpu_type == kPSCpuTypeArm64;
}

const char *ps_scheduler_cpu_type_name(int32_t cpu_type) {
   if (cpu_type == kPSCpuTypeArm64) {
      return "arm64";
   }

   if (cpu_type == kPSCpuTypeX86_64) {
      return "x86_64";
   }

   return "unknown";
}

static int64_t sign_extend_21(uint64_t value) {
   const uint64_t sign_bit = 1ULL << 20;
   const uint64_t value_mask = (1ULL << 21) - 1;
   uint64_t masked_value = value & value_mask;

   return static_cast<int64_t>((masked_value ^ sign_bit) - sign_bit);
}

uintptr_t ps_scheduler_decode_target_address(const uint32_t *instructions) {
   if (instructions == nullptr) {
      return 0;
   }

   uint32_t adrp = instructions[0];
   uint32_t load = instructions[1];
   uint64_t immediate_low = (adrp >> 29) & 0x3;
   uint64_t immediate_high = (adrp >> 5) & 0x7ffff;
   int64_t page_delta = sign_extend_21((immediate_high << 2) | immediate_low) << 12;
   uintptr_t instruction_page = reinterpret_cast<uintptr_t>(instructions) & ~uintptr_t{0xfff};
   bool page_delta_is_positive = page_delta >= 0;
   uintptr_t magnitude = static_cast<uintptr_t>(page_delta_is_positive ? page_delta : -page_delta);
   uintptr_t target_page = page_delta_is_positive ? instruction_page + magnitude
                                                   : instruction_page - magnitude;
   uintptr_t load_offset = ((load >> 10) & 0xfff) * sizeof(uint32_t);

   return target_page + load_offset;
}

bool ps_scheduler_cap_signature_matches(const uint32_t *instructions) {
   if (instructions == nullptr) {
      return false;
   }

   bool has_adrp_x8 = (instructions[0] & 0x9f00001f) == 0x90000008;
   bool has_load_w8 = (instructions[1] & 0xffc003ff) == 0xb9400108;
   bool has_cap_constant = instructions[2] == 0x52801e09;
   bool has_cap_compare = instructions[3] == 0x7103c11f;
   bool has_cap_select = instructions[4] == kSchedulerCapInstruction;
   bool has_default_constant = instructions[5] == 0x5280078a;
   bool has_zero_compare = instructions[6] == 0x7100011f;
   bool has_default_select = instructions[7] == 0x1a890140;
   bool address_load_matches = has_adrp_x8 && has_load_w8;
   bool cap_matches = has_cap_constant && has_cap_compare && has_cap_select;
   bool default_matches = has_default_constant && has_zero_compare && has_default_select;

   return address_load_matches && cap_matches && default_matches;
}

bool ps_scheduler_period_signature_matches(const uint32_t *instructions) {
   if (instructions == nullptr) {
      return false;
   }

   bool has_period_constant = instructions[0] == 0x52801e09;
   bool has_period_compare = instructions[1] == 0x7103c11f;
   bool has_period_select = instructions[2] == kSchedulerPeriodClampInstruction;
   bool has_period_ucvtf = instructions[3] == kSchedulerPeriodUcvtfInstruction;
   bool has_period_fmov_one = instructions[4] == kSchedulerPeriodFmovOneInstruction;
   bool has_period_fdiv = instructions[5] == kSchedulerPeriodFdivInstruction;
   bool clamp_matches = has_period_constant && has_period_compare && has_period_select;
   bool conversion_matches = has_period_ucvtf && has_period_fmov_one && has_period_fdiv;

   return clamp_matches && conversion_matches;
}

static bool cap_tail_matches(const uint32_t *instructions) {
   bool has_cap = instructions[2] == 0x52801e09 && instructions[3] == 0x7103c11f;
   has_cap = has_cap && instructions[4] == kSchedulerCapInstruction;
   bool has_default = instructions[5] == 0x5280078a && instructions[6] == 0x7100011f;
   has_default = has_default && instructions[7] == 0x1a890140;

   return has_cap && has_default;
}

PSSchedulerSignatureMatches ps_scheduler_find_signatures(const uint32_t *instructions,
                                                         size_t instruction_count) {
   PSSchedulerSignatureMatches matches = {};
   matches.cap_index = SIZE_MAX;
   matches.period_index = SIZE_MAX;

   bool input_is_scannable = instructions != nullptr && instruction_count >= 6;

   if (!input_is_scannable) {
      return matches;
   }

   for (size_t index = 0; index + 6 <= instruction_count; index += 1) {
      const uint32_t *candidate = &instructions[index];

      if (ps_scheduler_period_signature_matches(candidate)) {
         matches.period_index = index;
         matches.period_count += 1;
      }

      bool can_check_cap = index + 8 <= instruction_count;

      if (!can_check_cap) {
         continue;
      }

      if (cap_tail_matches(candidate)) {
         matches.cap_tail_count += 1;
      }

      if (ps_scheduler_cap_signature_matches(candidate)) {
         matches.cap_index = index;
         matches.cap_count += 1;
      }
   }

   return matches;
}
