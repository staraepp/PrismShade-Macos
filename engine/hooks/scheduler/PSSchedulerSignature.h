#pragma once

#include <stddef.h>
#include <stdint.h>

static constexpr uint32_t kSchedulerCapInstruction = 0x1a89b109;
static constexpr uint32_t kSchedulerCapBypassInstruction = 0x2a0803e9;
static constexpr uint32_t kSchedulerPeriodClampInstruction = 0x1a893108;
static constexpr uint32_t kSchedulerPeriodClampBypassInstruction = 0x2a0803e8;
static constexpr uint32_t kSchedulerPeriodUcvtfInstruction = 0x1e630100;
static constexpr uint32_t kSchedulerPeriodFmovOneInstruction = 0x1e6e1001;
static constexpr uint32_t kSchedulerPeriodFdivInstruction = 0x1e601820;

typedef struct {
   size_t cap_index;
   size_t cap_count;
   size_t cap_tail_count;
   size_t period_index;
   size_t period_count;
} PSSchedulerSignatureMatches;

static constexpr int32_t kPSCpuTypeArm64 = 0x0100000c;
static constexpr int32_t kPSCpuTypeX86_64 = 0x01000007;

bool ps_scheduler_cpu_type_supported(int32_t cpu_type);
const char *ps_scheduler_cpu_type_name(int32_t cpu_type);
bool ps_scheduler_cap_signature_matches(const uint32_t *instructions);
bool ps_scheduler_period_signature_matches(const uint32_t *instructions);
uintptr_t ps_scheduler_decode_target_address(const uint32_t *instructions);
PSSchedulerSignatureMatches ps_scheduler_find_signatures(const uint32_t *instructions,
                                                         size_t instruction_count);
