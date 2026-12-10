#import <Cocoa/Cocoa.h>
#import <QuartzCore/CAMetalLayer.h>

#include "PSOverlay.h"
#import <Metal/Metal.h>
#import <objc/runtime.h>
#import <os/lock.h>
#include <libkern/OSCacheControl.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <dlfcn.h>
#include <limits.h>
#include <math.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <atomic>
#include <unordered_set>

#include "PSHooking.h"
#include "PSDepthConvention.h"
#include "PSDiagnostics.h"
#include "PSGameProfile.h"
#include "PSGpuWatchdog.h"
#include "PSGeometryCapture.h"
#include "PSGeometryScene.h"
#include "PSFXRuntime.h"
#include "PSFXInputDump.h"
#include "PSFrameCapture.h"
#include "PSFrameGenLayer.h"
#include "PSFrameGenPresent.h"
#include "PSFrameGenStage.h"
#include "PSGpuCaps.h"
#include "PSSceneDetect.h"
#include "PSRecorder.h"
#include "PSDepthResolveProbe.h"
#include "PSRenderPass.h"
#include "PSParams.h"
#include "PSEngine.h"
#include "PSSchedulerSignature.h"

static BOOL g_enable_present_grade = NO;
static BOOL g_enable_scene_grade = YES;

static IMP g_original_next_drawable = NULL;

typedef void (*present_imp_t)(id, SEL, id);
typedef void (*present_at_time_imp_t)(id, SEL, id, CFTimeInterval);
typedef void (*present_after_min_imp_t)(id, SEL, id, CFTimeInterval);

static present_imp_t g_original_present = NULL;
static present_at_time_imp_t g_original_present_at_time = NULL;
static present_after_min_imp_t g_original_present_after_min = NULL;

typedef id (*rce_imp_t)(id, SEL, MTLRenderPassDescriptor *);
static rce_imp_t g_original_rce = NULL;

typedef void (*end_encoding_imp_t)(id, SEL);
static end_encoding_imp_t g_original_end_encoding = NULL;

static std::unordered_set<uint64_t> g_seen_signature_keys;
static os_unfair_lock g_hook_lock = OS_UNFAIR_LOCK_INIT;

static char kSceneEncoderStateKey;
static char kCommandBufferGradedKey;
static char kOverlayCommandBufferKey;
// Drawables of the frame generation stage's own layer, presented as they are.
static char kStageDrawableKey;

static bool is_stage_drawable(id drawable) {
   return drawable != nil && objc_getAssociatedObject(drawable, &kStageDrawableKey) != nil;
}

// One holder retained off the scene render encoder, so the grade path sets a
// single associated object and endEncoding reads a single key before its
// early-out instead of four separate runtime lookups per encoder.
@interface PSSceneEncoderState : NSObject
@property (nonatomic, strong) id commandBuffer;
@property (nonatomic, strong) id<MTLTexture> sceneTexture;
@property (nonatomic, strong) id<MTLTexture> depthTexture;
@property (nonatomic, strong) id<MTLTexture> originalResolve;
@end

@implementation PSSceneEncoderState
@end

static _Atomic unsigned long long g_scene_grade_count = 0;
static NSString *g_last_scene_signature = nil;

// Per-present workload counters. Encoders accumulate as Roblox creates them and
// latch into the reported value at each present, so the UI reads a whole frame
// rather than a partially built one.
static _Atomic unsigned long long g_rce_running = 0;
static _Atomic unsigned long long g_rce_per_frame = 0;
static _Atomic unsigned long long g_grade_running = 0;
static _Atomic unsigned long long g_grade_per_frame = 0;
static _Atomic unsigned long long g_present_total = 0;
static id<MTLDevice> g_heartbeat_device = nil;
static _Atomic unsigned long g_scene_width = 0;
static _Atomic unsigned long g_scene_height = 0;
static _Atomic unsigned long g_scene_samples = 0;
static _Atomic int g_scene_has_depth = 0;
static id<MTLTexture> g_pending_scene_texture = nil;
static id<MTLTexture> g_pending_scene_depth = nil;
// Roblox's own resolve target when the scene was resolved into a swap instead;
// Roblox reads this one, so the finished grade is copied into it.
static id<MTLTexture> g_pending_scene_original = nil;
static uint64_t g_scene_epoch = 0;
static uint64_t g_scene_epoch_at_present = 0;
// Threads, so a log shows whether the pending scene is ever handed between them: the
// coordinator and these globals assume one render thread.
static uint64_t g_pending_scene_thread = 0;
static uint64_t g_last_scene_thread = 0;
static _Atomic unsigned long long g_scene_thread_changes = 0;
static _Atomic unsigned long long g_composite_on_other_thread = 0;
static uint64_t g_present_effects_index = 0;
static uint32_t g_presents_without_scene = 0;
static uint32_t g_present_window_count = 0;
static uint32_t g_present_window_scene_gaps = 0;
static uint32_t g_present_window_without_depth = 0;
static uint32_t g_present_window_composite_pending = 0;
static uint32_t g_present_window_deferred = 0;
static double g_present_window_delay_max_ms = 0.0;
static id<MTLTexture> g_present_depth = nil;
static PSFrameCamera g_present_camera = {};
// The camera has to come from this frame's scene draws; one older than a few frames belongs
// to another view.
static const uint32_t kCameraMaximumAgeMilliseconds = 100;
static __weak id<MTLCommandBuffer> g_last_composite_command_buffer = nil;

static id<MTLCommandQueue> g_our_queue = nil;
static id<MTLCommandQueue> g_roblox_queue = nil;

typedef void (*drawable_present_imp_t)(id, SEL);
typedef void (*drawable_present_at_imp_t)(id, SEL, CFTimeInterval);
static drawable_present_imp_t g_original_drawable_present = NULL;
static drawable_present_at_imp_t g_original_drawable_present_at = NULL;
static drawable_present_at_imp_t g_original_drawable_present_after = NULL;

typedef void (*set_display_sync_imp_t)(id, SEL, BOOL);
static set_display_sync_imp_t g_original_set_display_sync = NULL;

typedef struct {
   unsigned long long next_count;
   unsigned long long present_count;
   unsigned long long plain_present_count;
   unsigned long long timed_present_count;
   unsigned long long duration_present_count;
   unsigned long long callback_count;
   unsigned long long displayed_count;
   unsigned long long skipped_count;
   unsigned long long forced_corrections;
   unsigned long long external_set_count;
   double last_next_entry_ms;
   double request_interval_total_ms;
   double next_wait_total_ms;
   double next_wait_worst_ms;
   double last_present_ms;
   double submit_interval_total_ms;
   double last_presented_ms;
   double displayed_interval_total_ms;
} PSVsyncProbeStats;

static os_unfair_lock g_vsync_probe_lock = OS_UNFAIR_LOCK_INIT;
static PSVsyncProbeStats g_vsync_probe_stats = {};
static BOOL g_vsync_probe_enabled = NO;
static BOOL g_vsync_track_presented = NO;
static int g_vsync_forced_mode = -1;
static unsigned long long g_vsync_report_interval = 600;
static __weak CAMetalLayer *g_active_metal_layer = nil;

#define PS_FRAME_HIST_WINDOW 600
static BOOL g_frame_hist_enabled = NO;
static double g_frame_hist_last_ms = 0.0;
static int g_frame_hist_last_visible = -1;
static unsigned int g_frame_hist_fill = 0;
static unsigned long long g_frame_hist_window_index = 0;
static float g_frame_hist_samples[PS_FRAME_HIST_WINDOW];

static int *g_scheduler_target_fps = NULL;
static int g_scheduler_forced_target_fps = -1;
static uint32_t *g_scheduler_cap_instruction = NULL;
static uint32_t *g_scheduler_cap_constant_instruction = NULL;
static uint32_t *g_scheduler_cap_compare_instruction = NULL;
static uint32_t g_scheduler_original_cap_instruction = 0;
static uint32_t g_scheduler_original_cap_constant_instruction = 0;
static uint32_t g_scheduler_original_cap_compare_instruction = 0;
static int g_scheduler_cap_enabled = 1;
static uint32_t *g_scheduler_period_clamp_instruction = NULL;
static uint32_t g_scheduler_original_period_clamp_instruction = 0;
static int g_scheduler_period_cap_enabled = 1;
typedef int (*scheduler_target_getter_t)(void);
static scheduler_target_getter_t g_scheduler_target_getter = NULL;
static BOOL g_scheduler_test_cap_active = NO;

static const int kUncappedTargetFps = 300;

static void frame_pacing_log(const char *format, ...) {
   char line[384];
   va_list arguments;
   va_start(arguments, format);
   vsnprintf(line, sizeof(line), format, arguments);
   va_end(arguments);
   ps_diag_write("/tmp/prismshade_pacing.txt", line);
}

static void discover_scheduler_controls(void) {
   const struct mach_header_64 *header = NULL;
   intptr_t slide = 0;
   uint32_t image_count = _dyld_image_count();

   for (uint32_t image_index = 0; image_index < image_count; image_index++) {
      const char *image_path = _dyld_get_image_name(image_index);
      const char *image_name = image_path != NULL ? strrchr(image_path, '/') : NULL;
      image_name = image_name != NULL ? image_name + 1 : image_path;
      BOOL is_roblox_player = image_name != NULL &&
         strcmp(image_name, "RobloxPlayer") == 0;

      if (is_roblox_player) {
         header = (const struct mach_header_64 *)_dyld_get_image_header(image_index);
         slide = _dyld_get_image_vmaddr_slide(image_index);
         break;
      }
   }

   if (header == NULL || header->magic != MH_MAGIC_64) {
      frame_pacing_log("SCHEDULER unavailable reason=roblox-player-image-missing");
      return;
   }

   if (!ps_scheduler_cpu_type_supported(header->cputype)) {
      frame_pacing_log("SCHEDULER unavailable reason=unsupported-cpu cpu=%s",
                       ps_scheduler_cpu_type_name(header->cputype));
      return;
   }

   const uint8_t *command_bytes = (const uint8_t *)(header + 1);
   uint32_t *text_instructions = NULL;
   size_t instruction_count = 0;

   for (uint32_t command_index = 0; command_index < header->ncmds; command_index++) {
      const struct load_command *command = (const struct load_command *)command_bytes;
      BOOL is_segment = command->cmd == LC_SEGMENT_64;

      if (is_segment) {
         const struct segment_command_64 *segment =
            (const struct segment_command_64 *)command;
         const struct section_64 *sections =
            (const struct section_64 *)(segment + 1);

         for (uint32_t section_index = 0; section_index < segment->nsects; section_index++) {
            const struct section_64 *section = &sections[section_index];
            BOOL is_text_segment = strncmp(section->segname, "__TEXT", 16) == 0;
            BOOL is_text_section = strncmp(section->sectname, "__text", 16) == 0;

            if (is_text_segment && is_text_section) {
               uintptr_t section_offset = section->addr - segment->vmaddr;
               text_instructions = (uint32_t *)((uintptr_t)header + section_offset);
               instruction_count = section->size / sizeof(uint32_t);
            }
         }
      }

      command_bytes += command->cmdsize;
   }

   if (text_instructions == NULL || instruction_count < 8) {
      frame_pacing_log("SCHEDULER unavailable reason=text-section-missing");
      return;
   }

   PSSchedulerSignatureMatches signatures =
      ps_scheduler_find_signatures(text_instructions, instruction_count);
   uint32_t *period_match = signatures.period_count > 0
      ? &text_instructions[signatures.period_index]
      : NULL;
   uint32_t *match = signatures.cap_count > 0
      ? &text_instructions[signatures.cap_index]
      : NULL;

   BOOL has_unique_period_match = signatures.period_count == 1;

   if (has_unique_period_match) {
      g_scheduler_period_clamp_instruction = &period_match[2];
      g_scheduler_original_period_clamp_instruction = period_match[2];

      uintptr_t unslid_period_clamp =
         (uintptr_t)g_scheduler_period_clamp_instruction - (uintptr_t)slide;
      frame_pacing_log(
         "SCHEDULER period-clamp available addr=0x%llx unslid=0x%llx original=0x%08x",
         (unsigned long long)(uintptr_t)g_scheduler_period_clamp_instruction,
         (unsigned long long)unslid_period_clamp,
         g_scheduler_original_period_clamp_instruction);
   } else {
      frame_pacing_log("SCHEDULER period-clamp unavailable count=%zu",
                       signatures.period_count);
   }

   if (signatures.cap_count != 1) {
      frame_pacing_log(
         "SCHEDULER unavailable reason=signature-count count=%zu tails=%zu header=%p slide=0x%llx text=%p words=%zu",
         signatures.cap_count, signatures.cap_tail_count, header, (unsigned long long)slide,
         text_instructions, instruction_count);
      return;
   }

   g_scheduler_target_fps = (int *)ps_scheduler_decode_target_address(match);
   g_scheduler_cap_constant_instruction = &match[2];
   g_scheduler_cap_compare_instruction = &match[3];
   g_scheduler_cap_instruction = &match[4];
   g_scheduler_original_cap_constant_instruction = match[2];
   g_scheduler_original_cap_compare_instruction = match[3];
   g_scheduler_original_cap_instruction = match[4];

   BOOL has_function_prefix = match >= text_instructions + 7;

   if (has_function_prefix) {
      uint32_t *function_start = match - 7;
      BOOL has_stack_save = function_start[0] == 0xa9be4ff4;
      BOOL has_frame_save = function_start[1] == 0xa9017bfd;
      BOOL has_frame_setup = function_start[2] == 0x910043fd;
      BOOL has_guard_branch = function_start[6] == 0x36000188;
      BOOL has_valid_prologue = has_stack_save && has_frame_save &&
         has_frame_setup && has_guard_branch;

      if (has_valid_prologue) {
         g_scheduler_target_getter =
            (scheduler_target_getter_t)(void *)function_start;
      }
   }

   uintptr_t unslid_clamp = (uintptr_t)match - (uintptr_t)slide;
   uintptr_t unslid_target = (uintptr_t)g_scheduler_target_fps - (uintptr_t)slide;
   frame_pacing_log(
      "SCHEDULER available clamp=0x%llx target=0x%llx value=%d cap=240",
      (unsigned long long)unslid_clamp, (unsigned long long)unslid_target,
      __atomic_load_n(g_scheduler_target_fps, __ATOMIC_ACQUIRE));
}

static thread_act_array_t suspend_peer_threads(mach_msg_type_number_t *thread_count) {
   thread_act_array_t threads = NULL;
   kern_return_t listed = task_threads(mach_task_self(), &threads, thread_count);

   if (listed != KERN_SUCCESS) {
      *thread_count = 0;
      return NULL;
   }

   thread_t current_thread = pthread_mach_thread_np(pthread_self());
   mach_msg_type_number_t failed_index = *thread_count;

   for (mach_msg_type_number_t thread_index = 0; thread_index < *thread_count;
        thread_index++) {
      thread_t thread = threads[thread_index];
      BOOL is_current_thread = thread == current_thread;

      if (!is_current_thread) {
         kern_return_t suspended = thread_suspend(thread);

         if (suspended != KERN_SUCCESS) {
            failed_index = thread_index;
            break;
         }
      }
   }

   BOOL all_threads_suspended = failed_index == *thread_count;

   if (!all_threads_suspended) {
      for (mach_msg_type_number_t thread_index = 0; thread_index < *thread_count;
           thread_index++) {
         thread_t thread = threads[thread_index];
         BOOL is_current_thread = thread == current_thread;
         BOOL was_suspended = thread_index < failed_index && !is_current_thread;

         if (was_suspended) {
            thread_resume(thread);
         }

         mach_port_deallocate(mach_task_self(), thread);
      }

      vm_deallocate(mach_task_self(), (vm_address_t)threads,
                    *thread_count * sizeof(thread_t));
      *thread_count = 0;

      return NULL;
   }

   return threads;
}

static void resume_peer_threads(thread_act_array_t threads,
                                mach_msg_type_number_t thread_count) {
   if (threads == NULL) {
      return;
   }

   thread_t current_thread = pthread_mach_thread_np(pthread_self());

   for (mach_msg_type_number_t thread_index = 0; thread_index < thread_count;
        thread_index++) {
      thread_t thread = threads[thread_index];
      BOOL is_current_thread = thread == current_thread;
      BOOL was_suspended = thread != MACH_PORT_NULL && !is_current_thread;

      if (was_suspended) {
         thread_resume(thread);
      }

      if (thread != MACH_PORT_NULL) {
         mach_port_deallocate(mach_task_self(), thread);
      }
   }

   vm_deallocate(mach_task_self(), (vm_address_t)threads,
                 thread_count * sizeof(thread_t));
}

static int replace_instruction(uint32_t *instruction, uint32_t expected,
                               uint32_t replacement) {
   if (instruction == NULL) {
      return 0;
   }

   uint32_t current = __atomic_load_n(instruction, __ATOMIC_ACQUIRE);
   BOOL has_expected_instruction = current == expected;
   BOOL already_replaced = current == replacement;

   if (!has_expected_instruction && !already_replaced) {
      frame_pacing_log(
         "SCHEDULER patch-refused address=%p current=0x%08x expected=0x%08x",
         instruction, current, expected);
      return 0;
   }

   if (already_replaced) {
      return 1;
   }

   mach_vm_address_t page_address =
      (mach_vm_address_t)((uintptr_t)instruction & ~((uintptr_t)vm_page_size - 1));
   mach_msg_type_number_t thread_count = 0;
   thread_act_array_t threads = suspend_peer_threads(&thread_count);

   if (threads == NULL) {
      frame_pacing_log("SCHEDULER patch-failed address=%p threads=unavailable",
                       instruction);
      return 0;
   }

   kern_return_t writable = mach_vm_protect(
      mach_task_self(), page_address, vm_page_size, FALSE,
      VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);

   if (writable != KERN_SUCCESS) {
      resume_peer_threads(threads, thread_count);
      frame_pacing_log("SCHEDULER patch-failed address=%p protect=%d",
                       instruction, writable);
      return 0;
   }

   __atomic_store_n(instruction, replacement, __ATOMIC_RELEASE);
   sys_icache_invalidate(instruction, sizeof(*instruction));

   kern_return_t restored = mach_vm_protect(
      mach_task_self(), page_address, vm_page_size, FALSE,
      VM_PROT_READ | VM_PROT_EXECUTE);
   resume_peer_threads(threads, thread_count);
   BOOL restore_succeeded = restored == KERN_SUCCESS;

   if (!restore_succeeded) {
      frame_pacing_log("SCHEDULER patch-warning address=%p restore=%d",
                       instruction, restored);
   }

   return restore_succeeded ? 1 : 0;
}

static int set_scheduler_period_cap_enabled(int enabled) {
   if (g_scheduler_period_clamp_instruction == NULL) {
      frame_pacing_log("SCHEDULER period-clamp-refused available=0");
      return 0;
   }

   uint32_t *clamp = g_scheduler_period_clamp_instruction;
   uint32_t neighbor_ucvtf = __atomic_load_n(&clamp[1], __ATOMIC_ACQUIRE);
   uint32_t neighbor_fmov_one = __atomic_load_n(&clamp[2], __ATOMIC_ACQUIRE);
   uint32_t neighbor_fdiv = __atomic_load_n(&clamp[3], __ATOMIC_ACQUIRE);
   BOOL has_ucvtf = neighbor_ucvtf == kSchedulerPeriodUcvtfInstruction;
   BOOL has_fmov_one = neighbor_fmov_one == kSchedulerPeriodFmovOneInstruction;
   BOOL has_fdiv = neighbor_fdiv == kSchedulerPeriodFdivInstruction;
   BOOL is_period_routine = has_ucvtf && has_fmov_one && has_fdiv;

   if (!is_period_routine) {
      frame_pacing_log(
         "SCHEDULER period-clamp-refused reason=neighbor-mismatch ucvtf=0x%08x fmov=0x%08x fdiv=0x%08x",
         neighbor_ucvtf, neighbor_fmov_one, neighbor_fdiv);
      return 0;
   }

   int requested_mode = enabled != 0 ? 1 : 0;
   uint32_t before = __atomic_load_n(clamp, __ATOMIC_ACQUIRE);
   uint32_t expected = requested_mode != 0
      ? kSchedulerPeriodClampBypassInstruction
      : g_scheduler_original_period_clamp_instruction;
   uint32_t replacement = requested_mode != 0
      ? g_scheduler_original_period_clamp_instruction
      : kSchedulerPeriodClampBypassInstruction;
   int changed = replace_instruction(clamp, expected, replacement);

   if (changed) {
      __atomic_store_n(&g_scheduler_period_cap_enabled, requested_mode, __ATOMIC_RELEASE);
   }

   uint32_t after = __atomic_load_n(clamp, __ATOMIC_ACQUIRE);
   frame_pacing_log(
      "SCHEDULER period-clamp patched enabled=%d applied=%d before=0x%08x after=0x%08x",
      requested_mode, changed, before, after);

   return changed;
}

static void configure_scheduler_controls(void) {
   discover_scheduler_controls();

   if (g_scheduler_target_fps == NULL || g_scheduler_cap_instruction == NULL) {
      return;
   }

   const char *fps_env = getenv("PS_SCHEDULER_FPS");
   const char *cap_env = getenv("PS_SCHEDULER_CAP");
   const char *test_cap_env = getenv("PS_SCHEDULER_TEST_CAP");
   int forced_vsync_mode = __atomic_load_n(
      &g_vsync_forced_mode, __ATOMIC_ACQUIRE);
   BOOL has_forced_vsync_mode = forced_vsync_mode >= 0;

   if (fps_env != NULL) {
      ps_hooking_set_scheduler_target_fps(atoi(fps_env));
   } else if (has_forced_vsync_mode) {
      int target_fps = forced_vsync_mode == 0 ? kUncappedTargetFps : 0;
      ps_hooking_set_scheduler_target_fps(target_fps);
   }

   BOOL has_test_cap = g_vsync_probe_enabled && test_cap_env != NULL;

   if (has_test_cap && g_scheduler_cap_constant_instruction != NULL) {
      int requested_cap = atoi(test_cap_env);
      BOOL valid_test_cap = requested_cap > 0 && requested_cap <= 240;

      if (valid_test_cap) {
         uint32_t constant_replacement =
            0x52800009 | ((uint32_t)requested_cap << 5);
         uint32_t compare_replacement =
            0x7100011f | ((uint32_t)requested_cap << 10);
         int constant_changed = replace_instruction(
            g_scheduler_cap_constant_instruction,
            g_scheduler_original_cap_constant_instruction, constant_replacement);
         int compare_changed = replace_instruction(
            g_scheduler_cap_compare_instruction,
            g_scheduler_original_cap_compare_instruction, compare_replacement);
         BOOL changed = constant_changed && compare_changed;

         if (!changed && constant_changed) {
            replace_instruction(
               g_scheduler_cap_constant_instruction, constant_replacement,
               g_scheduler_original_cap_constant_instruction);
         }

         if (!changed && compare_changed) {
            replace_instruction(
               g_scheduler_cap_compare_instruction, compare_replacement,
               g_scheduler_original_cap_compare_instruction);
         }

         uint32_t live_constant = __atomic_load_n(
            g_scheduler_cap_constant_instruction, __ATOMIC_ACQUIRE);
         uint32_t live_compare = __atomic_load_n(
            g_scheduler_cap_compare_instruction, __ATOMIC_ACQUIRE);
         frame_pacing_log(
            "SCHEDULER test-cap requested=%d applied=%d constant=0x%08x compare=0x%08x",
            requested_cap, changed, live_constant, live_compare);
         g_scheduler_test_cap_active = changed;
      }
   }

   if (has_forced_vsync_mode) {
      ps_hooking_set_scheduler_cap_enabled(forced_vsync_mode);
   } else if (cap_env != NULL && cap_env[0] == '0') {
      ps_hooking_set_scheduler_cap_enabled(0);
   } else if (cap_env != NULL && cap_env[0] == '1') {
      ps_hooking_set_scheduler_cap_enabled(1);
   }

   const char *period_cap_env = getenv("PS_SCHEDULER_PERIOD_CAP");
   BOOL has_period_cap_env = period_cap_env != NULL;

   if (has_period_cap_env) {
      int period_cap_intact = period_cap_env[0] == '1' ? 1 : 0;
      set_scheduler_period_cap_enabled(period_cap_intact);
   } else if (has_forced_vsync_mode) {
      set_scheduler_period_cap_enabled(forced_vsync_mode);
   } else if (cap_env != NULL && cap_env[0] == '0') {
      set_scheduler_period_cap_enabled(0);
   } else if (cap_env != NULL && cap_env[0] == '1') {
      set_scheduler_period_cap_enabled(1);
   }
}

static double vsync_probe_now_ms(void) {
   return CACurrentMediaTime() * 1000.0;
}

static const char *vsync_probe_mode_name(void) {
   int forced_mode = __atomic_load_n(&g_vsync_forced_mode, __ATOMIC_ACQUIRE);

   if (forced_mode == 0) {
      return "off";
   }

   if (forced_mode == 1) {
      return "on";
   }

   return "default";
}

static void configure_vsync_probe(void) {
   const char *probe_env = getenv("PS_VSYNC_PROBE");
   const char *presented_env = getenv("PS_VSYNC_PRESENTED");
   const char *frames_env = getenv("PS_VSYNC_PROBE_FRAMES");
   const char *mode_env = getenv("PS_VSYNC");
   BOOL has_probe_env = probe_env != NULL;
   BOOL probe_requested = has_probe_env && probe_env[0] == '1';
   BOOL has_presented_env = presented_env != NULL;
   BOOL presented_requested = has_presented_env && presented_env[0] == '1';
   BOOL has_frames_env = frames_env != NULL;
   BOOL has_mode_env = mode_env != NULL;
   BOOL force_off = has_mode_env && mode_env[0] == '0';
   BOOL force_on = has_mode_env && mode_env[0] == '1';

   g_vsync_probe_enabled = probe_requested;
   g_vsync_track_presented = presented_requested;

   if (has_frames_env) {
      int requested_frames = atoi(frames_env);
      BOOL valid_frame_count = requested_frames >= 30 && requested_frames <= 6000;

      if (valid_frame_count) {
         g_vsync_report_interval = (unsigned long long)requested_frames;
      }
   }

   if (force_off) {
      __atomic_store_n(&g_vsync_forced_mode, 0, __ATOMIC_RELEASE);
   } else if (force_on) {
      __atomic_store_n(&g_vsync_forced_mode, 1, __ATOMIC_RELEASE);
   }

   if (g_vsync_probe_enabled) {
      g_enable_scene_grade = NO;
   }
}

static void replacement_set_display_sync(id self, SEL _cmd, BOOL enabled) {
   int forced_mode = __atomic_load_n(&g_vsync_forced_mode, __ATOMIC_ACQUIRE);
   BOOL has_forced_mode = forced_mode >= 0;
   BOOL applied = has_forced_mode ? forced_mode != 0 : enabled;
   unsigned long long set_index = 0;

   if (g_vsync_probe_enabled) {
      os_unfair_lock_lock(&g_vsync_probe_lock);
      g_vsync_probe_stats.external_set_count += 1;
      set_index = g_vsync_probe_stats.external_set_count;
      os_unfair_lock_unlock(&g_vsync_probe_lock);
   }

   BOOL should_log = g_vsync_probe_enabled && set_index <= 8;

   if (should_log) {
      void *return_address = __builtin_return_address(0);
      Dl_info caller = {};
      int resolved = dladdr(return_address, &caller);
      BOOL has_image = resolved != 0 && caller.dli_fname != NULL;
      const char *image_path = has_image ? caller.dli_fname : "unknown";
      const char *image_name = strrchr(image_path, '/');

      if (image_name != NULL) {
         image_name += 1;
      } else {
         image_name = image_path;
      }

      uintptr_t image_base = has_image ? (uintptr_t)caller.dli_fbase : 0;
      uintptr_t image_offset = image_base > 0 ? (uintptr_t)return_address - image_base : 0;
      char line[256];
      snprintf(line, sizeof(line),
               "VSYNC SET #%llu requested=%s applied=%s caller=%s+0x%llx",
               set_index, enabled ? "on" : "off", applied ? "on" : "off",
               image_name, (unsigned long long)image_offset);
      ps_diag_write("/tmp/prismshade_vsync.txt", line);
   }

   g_original_set_display_sync(self, _cmd, applied);
}

static double vsync_probe_next_begin(void) {
   if (!g_vsync_probe_enabled) {
      return 0.0;
   }

   double now = vsync_probe_now_ms();

   os_unfair_lock_lock(&g_vsync_probe_lock);
   BOOL has_previous = g_vsync_probe_stats.last_next_entry_ms > 0.0;

   if (has_previous) {
      g_vsync_probe_stats.request_interval_total_ms +=
         now - g_vsync_probe_stats.last_next_entry_ms;
   }

   g_vsync_probe_stats.last_next_entry_ms = now;
   g_vsync_probe_stats.next_count += 1;
   os_unfair_lock_unlock(&g_vsync_probe_lock);

   return now;
}

static void vsync_probe_next_end(double started_ms) {
   if (!g_vsync_probe_enabled) {
      return;
   }

   double wait_ms = vsync_probe_now_ms() - started_ms;

   os_unfair_lock_lock(&g_vsync_probe_lock);
   g_vsync_probe_stats.next_wait_total_ms += wait_ms;

   if (wait_ms > g_vsync_probe_stats.next_wait_worst_ms) {
      g_vsync_probe_stats.next_wait_worst_ms = wait_ms;
   }

   os_unfair_lock_unlock(&g_vsync_probe_lock);
}

static void vsync_probe_presented(id<MTLDrawable> drawable) {
   CFTimeInterval presented_time = drawable.presentedTime;
   BOOL was_displayed = presented_time > 0.0;
   PSVsyncProbeStats snapshot = {};
   BOOL should_report = NO;

   os_unfair_lock_lock(&g_vsync_probe_lock);
   g_vsync_probe_stats.callback_count += 1;

   if (was_displayed) {
      double presented_ms = presented_time * 1000.0;
      BOOL has_previous = g_vsync_probe_stats.last_presented_ms > 0.0;

      if (has_previous) {
         g_vsync_probe_stats.displayed_interval_total_ms +=
            presented_ms - g_vsync_probe_stats.last_presented_ms;
      }

      g_vsync_probe_stats.last_presented_ms = presented_ms;
      g_vsync_probe_stats.displayed_count += 1;
   } else {
      g_vsync_probe_stats.skipped_count += 1;
   }

   should_report = g_vsync_probe_stats.callback_count % g_vsync_report_interval == 0;

   if (should_report) {
      snapshot = g_vsync_probe_stats;
   }

   os_unfair_lock_unlock(&g_vsync_probe_lock);

   if (!should_report) {
      return;
   }

   unsigned long long displayed_intervals = snapshot.displayed_count > 1
      ? snapshot.displayed_count - 1
      : 0;
   double displayed_mean = displayed_intervals > 0
      ? snapshot.displayed_interval_total_ms / (double)displayed_intervals
      : 0.0;
   char line[256];
   snprintf(line, sizeof(line),
            "VSYNC DISPLAY mode=%s callbacks=%llu displayed=%llu skipped=%llu mean=%.3fms",
            vsync_probe_mode_name(), snapshot.callback_count, snapshot.displayed_count,
            snapshot.skipped_count, displayed_mean);
   ps_diag_write("/tmp/prismshade_vsync.txt", line);
}

static void vsync_probe_before_present(id drawable, int method) {
   if (!g_vsync_probe_enabled) {
      return;
   }

   double now = vsync_probe_now_ms();

   os_unfair_lock_lock(&g_vsync_probe_lock);
   BOOL has_previous = g_vsync_probe_stats.last_present_ms > 0.0;

   if (has_previous) {
      g_vsync_probe_stats.submit_interval_total_ms += now - g_vsync_probe_stats.last_present_ms;
   }

   g_vsync_probe_stats.last_present_ms = now;
   g_vsync_probe_stats.present_count += 1;

   if (method == 0) {
      g_vsync_probe_stats.plain_present_count += 1;
   } else if (method == 1) {
      g_vsync_probe_stats.timed_present_count += 1;
   } else {
      g_vsync_probe_stats.duration_present_count += 1;
   }

   os_unfair_lock_unlock(&g_vsync_probe_lock);

   if (g_vsync_track_presented) {
      id<MTLDrawable> metal_drawable = (id<MTLDrawable>)drawable;
      [metal_drawable addPresentedHandler:^(id<MTLDrawable> presented_drawable) {
         vsync_probe_presented(presented_drawable);
      }];
   }
}

static void vsync_probe_report(id drawable) {
   if (!g_vsync_probe_enabled) {
      return;
   }

   PSVsyncProbeStats snapshot = {};

   os_unfair_lock_lock(&g_vsync_probe_lock);
   BOOL should_report =
      g_vsync_probe_stats.present_count % g_vsync_report_interval == 0;

   if (should_report) {
      snapshot = g_vsync_probe_stats;
   }

   os_unfair_lock_unlock(&g_vsync_probe_lock);

   if (!should_report) {
      return;
   }

   unsigned long long request_intervals = snapshot.next_count > 1 ? snapshot.next_count - 1 : 0;
   unsigned long long submit_intervals = snapshot.present_count > 1 ? snapshot.present_count - 1 : 0;
   double request_mean = request_intervals > 0
      ? snapshot.request_interval_total_ms / (double)request_intervals
      : 0.0;
   double next_wait_mean = snapshot.next_count > 0
      ? snapshot.next_wait_total_ms / (double)snapshot.next_count
      : 0.0;
   double submit_mean = submit_intervals > 0
      ? snapshot.submit_interval_total_ms / (double)submit_intervals
      : 0.0;
   id<CAMetalDrawable> metal_drawable = (id<CAMetalDrawable>)drawable;
   CAMetalLayer *layer = metal_drawable.layer;
   BOOL actual_sync = layer != nil ? layer.displaySyncEnabled : YES;
   NSInteger refresh_hz = NSScreen.mainScreen.maximumFramesPerSecond;
   char line[512];
   snprintf(line, sizeof(line),
            "VSYNC SUMMARY pid=%d mode=%s actual=%s refresh=%ld presents=%llu methods=%llu/%llu/%llu request=%.3fms nextWait=%.3fms waitWorst=%.3fms submit=%.3fms callbacks=%llu displayed=%llu skipped=%llu corrections=%llu externalSets=%llu",
            getpid(), vsync_probe_mode_name(), actual_sync ? "on" : "off", (long)refresh_hz,
            snapshot.present_count, snapshot.plain_present_count,
            snapshot.timed_present_count, snapshot.duration_present_count,
            request_mean, next_wait_mean, snapshot.next_wait_worst_ms, submit_mean,
            snapshot.callback_count, snapshot.displayed_count, snapshot.skipped_count,
            snapshot.forced_corrections, snapshot.external_set_count);
   ps_diag_write("/tmp/prismshade_vsync.txt", line);
}

static void log_first_present(const char *which) {
   static dispatch_once_t once;
   dispatch_once(&once, ^{
      char line[128];
      snprintf(line, sizeof(line), "first present via %s", which);
      ps_diag_write("/tmp/prismshade_scene.txt", line);
   });
}

static void run_post_process_standalone(id drawable) {
   id<CAMetalDrawable> metal_drawable = (id<CAMetalDrawable>)drawable;

   if (![metal_drawable respondsToSelector:@selector(texture)]) {
      return;
   }

   id<MTLTexture> drawable_texture = metal_drawable.texture;

   if (drawable_texture == nil || g_our_queue == nil) {
      return;
   }

   id<MTLCommandBuffer> command_buffer = [g_our_queue commandBuffer];
   ps_render_post_process(command_buffer, drawable);
   [command_buffer commit];
   [command_buffer waitUntilScheduled];
}

static void replacement_present(id self, SEL _cmd, id drawable) {
   if (is_stage_drawable(drawable)) {
      if (g_original_present != NULL) {
         g_original_present(self, _cmd, drawable);
      }

      return;
   }

   PSGeometryOwnWork own_work;

   log_first_present("presentDrawable:");

   if (g_enable_present_grade) {
      ps_render_post_process((id<MTLCommandBuffer>)self, drawable);
   }

   if (g_original_present != NULL) {
      g_original_present(self, _cmd, drawable);
   }
}

static void replacement_present_after_min(id self, SEL _cmd, id drawable, CFTimeInterval duration) {
   if (is_stage_drawable(drawable)) {
      if (g_original_present_after_min != NULL) {
         g_original_present_after_min(self, _cmd, drawable, duration);
      }

      return;
   }

   PSGeometryOwnWork own_work;

   log_first_present("presentDrawable:afterMinimumDuration:");

   if (g_enable_present_grade) {
      ps_render_post_process((id<MTLCommandBuffer>)self, drawable);
   }

   if (g_original_present_after_min != NULL) {
      g_original_present_after_min(self, _cmd, drawable, duration);
   }
}

static void replacement_present_at_time(id self, SEL _cmd, id drawable, CFTimeInterval presentation_time) {
   if (is_stage_drawable(drawable)) {
      if (g_original_present_at_time != NULL) {
         g_original_present_at_time(self, _cmd, drawable, presentation_time);
      }

      return;
   }

   PSGeometryOwnWork own_work;

   log_first_present("presentDrawable:atTime:");

   if (g_enable_present_grade) {
      ps_render_post_process((id<MTLCommandBuffer>)self, drawable);
   }

   if (g_original_present_at_time != NULL) {
      g_original_present_at_time(self, _cmd, drawable, presentation_time);
   }
}

static uint64_t current_thread_id(void) {
   uint64_t thread = 0;

   pthread_threadid_np(NULL, &thread);

   return thread;
}

static void replacement_end_encoding(id self, SEL _cmd) {
   PSGeometryOwnWork own_work;

   PSSceneEncoderState *state = objc_getAssociatedObject(self, &kSceneEncoderStateKey);

   g_original_end_encoding(self, _cmd);

   if (state == nil || state.sceneTexture == nil) {
      return;
   }

   os_unfair_lock_lock(&g_hook_lock);
   g_pending_scene_texture = state.sceneTexture;
   g_pending_scene_depth = state.depthTexture;
   g_pending_scene_original = state.originalResolve;
   g_scene_epoch++;

   uint64_t scene_thread = current_thread_id();

   if (g_last_scene_thread != 0 && g_last_scene_thread != scene_thread) {
      g_scene_thread_changes++;
   }

   g_last_scene_thread = scene_thread;
   g_pending_scene_thread = scene_thread;
   os_unfair_lock_unlock(&g_hook_lock);

   // Passes before the composite read Roblox's resolve too, so it gets the scene
   // as rendered now and the graded scene again at the composite.
   if (state.originalResolve != nil) {
      id<MTLCommandBuffer> command_buffer = (id<MTLCommandBuffer>)state.commandBuffer;
      id<MTLBlitCommandEncoder> copy_back = [command_buffer blitCommandEncoder];
      [copy_back copyFromTexture:state.sceneTexture toTexture:state.originalResolve];
      [copy_back endEncoding];
   }
}

static void install_end_encoding_hook(id render_encoder) {
   static dispatch_once_t once_token;
   dispatch_once(&once_token, ^{
      Class encoder_class = object_getClass(render_encoder);
      Method end_method = class_getInstanceMethod(encoder_class, @selector(endEncoding));

      if (end_method != NULL) {
         g_original_end_encoding = (end_encoding_imp_t)method_getImplementation(end_method);
         method_setImplementation(end_method, (IMP)replacement_end_encoding);

         char line[256];
         snprintf(line, sizeof(line), "endEncoding hook installed on %s", class_getName(encoder_class));
         ps_diag_write("/tmp/prismshade_scene.txt", line);
      }
   });
}

// The render-command-encoder hook runs on Roblox's hottest loop, so the
// per-pass signature is reduced to an integer key and tested against a C set;
// the heap NSString is only formatted and written when the key is new.
static uint64_t pack_scene_signature_key(unsigned long pixel_format, unsigned long width,
                                         unsigned long height, unsigned long sample_count,
                                         unsigned long load_action, unsigned long store_action,
                                         BOOL has_depth) {
   uint64_t key = 0;
   key |= (uint64_t)0;
   key |= (uint64_t)(pixel_format & 0x3ff) << 2;
   key |= (uint64_t)(width & 0x3fff) << 12;
   key |= (uint64_t)(height & 0x3fff) << 26;
   key |= (uint64_t)(sample_count & 0xf) << 40;
   key |= (uint64_t)(load_action & 0x7) << 44;
   key |= (uint64_t)(store_action & 0x7) << 47;
   key |= (uint64_t)(has_depth ? 1 : 0) << 50;

   return key;
}

static uint64_t pack_depth_signature_key(unsigned long pixel_format, unsigned long width,
                                         unsigned long height, unsigned long sample_count,
                                         unsigned long usage, unsigned long load_action,
                                         unsigned long store_action, double clear_depth) {
   double clamped_clear = clear_depth < 0.0 ? 0.0 : (clear_depth > 1.0 ? 1.0 : clear_depth);
   uint64_t clear_bucket = (uint64_t)(clamped_clear * 15.0 + 0.5);
   uint64_t key = 1;
   key |= (uint64_t)(pixel_format & 0x3ff) << 2;
   key |= (uint64_t)(width & 0x3fff) << 12;
   key |= (uint64_t)(height & 0x3fff) << 26;
   key |= (uint64_t)(sample_count & 0xf) << 40;
   key |= (uint64_t)(usage & 0xff) << 44;
   key |= (uint64_t)(load_action & 0x7) << 52;
   key |= (uint64_t)(store_action & 0x7) << 55;
   key |= (clear_bucket & 0xf) << 58;

   return key;
}

static BOOL signature_key_is_new(uint64_t key) {
   os_unfair_lock_lock(&g_hook_lock);
   BOOL is_new = g_seen_signature_keys.insert(key).second;
   os_unfair_lock_unlock(&g_hook_lock);

   return is_new;
}

static NSString *build_scene_signature(id<MTLTexture> color0, MTLRenderPassDescriptor *descriptor) {
   return [NSString stringWithFormat:@"fmt=%lu %lux%lu samples=%lu load=%lu store=%lu depth=%d usage=0x%lx storage=%lu framebufferOnly=%d",
      (unsigned long)color0.pixelFormat,
      (unsigned long)color0.width,
      (unsigned long)color0.height,
      (unsigned long)color0.sampleCount,
      (unsigned long)descriptor.colorAttachments[0].loadAction,
      (unsigned long)descriptor.colorAttachments[0].storeAction,
      descriptor.depthAttachment.texture != nil,
      (unsigned long)color0.usage,
      (unsigned long)color0.storageMode,
      color0.framebufferOnly ? 1 : 0];
}

static void maybe_grade_at_composite(id command_buffer) {
   NSNumber *already_graded = objc_getAssociatedObject(command_buffer, &kCommandBufferGradedKey);

   os_unfair_lock_lock(&g_hook_lock);
   id<MTLTexture> pending_scene = g_pending_scene_texture;
   id<MTLTexture> pending_depth = g_pending_scene_depth;
   id<MTLTexture> pending_original = g_pending_scene_original;
   uint64_t scene_epoch = g_scene_epoch;
   uint64_t scene_thread = g_pending_scene_thread;
   os_unfair_lock_unlock(&g_hook_lock);

   BOOL should_grade = (already_graded == nil) && (pending_scene != nil);

   if (!should_grade) {
      return;
   }

   uint64_t composite_thread = current_thread_id();
   BOOL scene_from_another_thread = scene_thread != 0 && scene_thread != composite_thread;

   if (scene_from_another_thread) {
      unsigned long long crossings = ++g_composite_on_other_thread;

      if (crossings == 1) {
         char line[160];
         snprintf(line, sizeof(line), "THREADS first composite on thread %llu of a scene a pass ended on thread %llu",
                  (unsigned long long)composite_thread, (unsigned long long)scene_thread);
         ps_diag_write("/tmp/prismshade_scene.txt", line);
      }
   }

   objc_setAssociatedObject(command_buffer, &kCommandBufferGradedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

   // Live effects pause while recording, so the recording holds Roblox's own frame.
   BOOL recording = ps_recorder_capturing() ? YES : NO;

   // The scene's camera, for frame generation, Steady effects and neural lighting; kept with the
   // frame's depth.
   bool frame_generation = ps_frame_gen_present_wanted();
   PSParams camera_params = ps_params_snapshot();
   bool neural_lighting = camera_params.enabled >= 0.5f && camera_params.neuralEnabled >= 0.5f;
   bool has_camera_source = ps_geometry_capture_enabled();
   bool reads_camera = has_camera_source && (frame_generation || ps_fx_steady_effects() || neural_lighting);
   PSFrameCamera frame_camera = {};

   ps_geometry_scene_set_camera_wanted(PSCameraRequester::present, reads_camera);

   if (reads_camera) {
      ps_geometry_scene_latest_camera(&frame_camera, kCameraMaximumAgeMilliseconds);
   }

   const PSFrameCamera *scene_camera = has_camera_source ? &frame_camera : nullptr;

   if (!recording) {
      ps_render_scene_grade((id<MTLCommandBuffer>)command_buffer, pending_scene, pending_depth, scene_epoch,
                            scene_camera);
   }

   BOOL graded_into_swap = !recording && pending_original != nil;

   if (graded_into_swap) {
      id<MTLBlitCommandEncoder> copy_back = [(id<MTLCommandBuffer>)command_buffer blitCommandEncoder];
      [copy_back copyFromTexture:pending_scene toTexture:pending_original];
      [copy_back endEncoding];
   }

   id<MTLTexture> present_depth = ps_render_snapshot_present_depth((id<MTLCommandBuffer>)command_buffer,
                                                                   pending_depth, recording || frame_generation);

   os_unfair_lock_lock(&g_hook_lock);
   g_present_depth = present_depth;
   g_present_camera = frame_camera;
   g_last_composite_command_buffer = (id<MTLCommandBuffer>)command_buffer;
   os_unfair_lock_unlock(&g_hook_lock);

   unsigned long long count = ++g_scene_grade_count;

   g_grade_running += 1;

   BOOL should_log = (count == 1) || (count % 300 == 0);

   if (should_log) {
      char line[320];
      const char *sig = g_last_scene_signature != nil ? g_last_scene_signature.UTF8String : "?";
      snprintf(line, sizeof(line), "GRADE #%llu scene=%s composites_on_other_thread=%llu scene_thread_changes=%llu", count, sig,
               (unsigned long long)g_composite_on_other_thread, (unsigned long long)g_scene_thread_changes);
      ps_diag_write("/tmp/prismshade_scene.txt", line);
   }
}

static unsigned long long g_depth_cleared_to_zero = 0;
static unsigned long long g_depth_cleared_to_one = 0;
static unsigned long long g_depth_cleared_to_other = 0;

// Counts how this pass clears depth, when it is a large colour pass that clears it, so the
// journal can say which encoding the game draws with. Observation only: nothing reads the verdict.
static void note_depth_clear(MTLRenderPassDescriptor *descriptor, id<MTLTexture> color0) {
   MTLRenderPassDepthAttachmentDescriptor *depth = descriptor.depthAttachment;

   if (depth.texture == nil || depth.loadAction != MTLLoadActionClear) {
      return;
   }

   BOOL is_large = color0.width * color0.height >= 250000;

   if (!is_large) {
      return;
   }

   int bucket = ps_depth_clear_bucket(depth.clearDepth);
   unsigned long long *counter = bucket == 0 ? &g_depth_cleared_to_zero
      : bucket == 1 ? &g_depth_cleared_to_one : &g_depth_cleared_to_other;

   __atomic_fetch_add(counter, 1, __ATOMIC_RELAXED);
}

static unsigned long long g_observed_depth_passes = 0;

static BOOL observing_depth_only(void) {
   static BOOL observing = NO;
   static dispatch_once_t once_token;

   dispatch_once(&once_token, ^{
      const char *override_value = getenv("PS_OBSERVE_DEPTH");
      BOOL disabled_by_env = override_value != NULL && strcmp(override_value, "0") == 0;

      observing = ps_game_profile_active()->observes_depth && !disabled_by_env;
   });

   return observing;
}

// For a game whose scene pass cannot be graded safely: keeps the game's own depth texture for the
// present effects and changes nothing about the pass. The pass must be drawable-sized with a
// depth attachment of the same size that is readable, single-sample and stored, so a shadow map,
// an unstored pre-pass or a multisampled attachment never counts. The newest such pass in a
// frame wins.
static void note_observed_depth(id<MTLTexture> color0, MTLRenderPassDescriptor *descriptor,
                                BOOL is_drawable_sized) {
   MTLRenderPassDepthAttachmentDescriptor *depth = descriptor.depthAttachment;
   id<MTLTexture> depth_tex = depth.texture;

   if (depth_tex == nil || !is_drawable_sized) {
      return;
   }

   BOOL single_sample = depth_tex.sampleCount == 1;
   BOOL readable = (depth_tex.usage & MTLTextureUsageShaderRead) != 0;
   BOOL stored = depth.storeAction == MTLStoreActionStore;
   BOOL same_size = depth_tex.width == color0.width && depth_tex.height == color0.height;

   if (!single_sample || !readable || !stored || !same_size) {
      return;
   }

   os_unfair_lock_lock(&g_hook_lock);
   g_pending_scene_depth = depth_tex;
   g_scene_epoch++;
   unsigned long long observed = ++g_observed_depth_passes;
   os_unfair_lock_unlock(&g_hook_lock);

   if (observed <= 3) {
      char line[224];
      snprintf(line, sizeof(line),
               "DEPTH OBSERVED pass=%llu fmt=%lu %lux%lu usage=0x%lx load=%lu clear=%.3f (no scene, no grade)",
               observed, (unsigned long)depth_tex.pixelFormat, (unsigned long)depth_tex.width,
               (unsigned long)depth_tex.height, (unsigned long)depth_tex.usage,
               (unsigned long)depth.loadAction, depth.clearDepth);
      ps_diag_write("/tmp/prismshade_scene.txt", line);
   }
}

static id replacement_render_command_encoder(id self, SEL _cmd, MTLRenderPassDescriptor *descriptor) {
   NSNumber *is_overlay_command = objc_getAssociatedObject(self, &kOverlayCommandBufferKey);

   if (is_overlay_command != nil) {
      id overlay_encoder = g_original_rce(self, _cmd, descriptor);

      ps_geometry_capture_begin_encoder(overlay_encoder, descriptor, false);

      return overlay_encoder;
   }

   if (g_roblox_queue == nil) {
      static dispatch_once_t roblox_queue_once;
      dispatch_once(&roblox_queue_once, ^{
         g_roblox_queue = [(id<MTLCommandBuffer>)self commandQueue];
      });
   }

   id<MTLTexture> color0 = descriptor.colorAttachments[0].texture;
   MTLLoadAction load_action = descriptor.colorAttachments[0].loadAction;

   BOOL is_scene = NO;
   BOOL is_scene_geometry = NO;

   if (color0 != nil) {
      uint64_t signature_key = pack_scene_signature_key(
         color0.pixelFormat, color0.width, color0.height, color0.sampleCount,
         load_action, descriptor.colorAttachments[0].storeAction,
         descriptor.depthAttachment.texture != nil);

      if (signature_key_is_new(signature_key)) {
         @autoreleasepool {
            NSString *signature = build_scene_signature(color0, descriptor);
            ps_diag_write("/tmp/prismshade_rce.txt", signature.UTF8String);
         }
      }

      note_depth_clear(descriptor, color0);

      is_scene = ps_signature_is_scene(color0, descriptor);
      is_scene_geometry = is_scene || ps_signature_is_scene_geometry(color0, descriptor);

      BOOL is_bgra = color0.pixelFormat == MTLPixelFormatBGRA8Unorm;
      BOOL large_enough = (color0.width * color0.height) >= 1000000;

      // A stray BGRA pass could otherwise consume the grade slot. The real
      // composite renders to the drawable, so once the drawable's size is
      // known the pass must match it, at any window size. Only until then does
      // a pass count by being large, so grading can still start on the first
      // frames.
      CAMetalLayer *composite_layer = g_active_metal_layer;
      CGSize drawable_size = composite_layer != nil ? composite_layer.drawableSize : CGSizeZero;
      BOOL have_drawable_size = drawable_size.width >= 1.0 && drawable_size.height >= 1.0;
      BOOL matches_drawable = labs((long)color0.width - lround(drawable_size.width)) <= 2 &&
         labs((long)color0.height - lround(drawable_size.height)) <= 2;
      BOOL is_composite_size = have_drawable_size ? matches_drawable : large_enough;

      BOOL is_ui_composite = is_bgra && is_composite_size;

      if (observing_depth_only()) {
         note_observed_depth(color0, descriptor, is_bgra && is_composite_size);
      }

      if (is_ui_composite && g_enable_scene_grade) {
         maybe_grade_at_composite(self);
      }
   }

   id<MTLTexture> original_resolve = nil;

   BOOL msaa_scene = is_scene && color0.sampleCount > 1 && load_action == MTLLoadActionLoad;

   if (msaa_scene) {
      id<MTLTexture> roblox_resolve = descriptor.colorAttachments[0].resolveTexture;

      if (roblox_resolve != nil) {
         BOOL writable = (roblox_resolve.usage & MTLTextureUsageRenderTarget) != 0;

         if (!writable) {
            id<MTLTexture> swap = nil;

            {
               PSGeometryOwnWork own_work;
               swap = ps_resolve_swap_for(roblox_resolve);
            }


            if (swap != nil) {
               descriptor.colorAttachments[0].resolveTexture = swap;
               original_resolve = roblox_resolve;

               static dispatch_once_t swap_logged;
               dispatch_once(&swap_logged, ^{
                  char line[192];
                  snprintf(line, sizeof(line), "SCENE resolve swapped: Roblox's resolve has usage 0x%lx, no RenderTarget",
                           (unsigned long)roblox_resolve.usage);
                  ps_diag_write("/tmp/prismshade_scene.txt", line);
               });
            }
         }
      }
   }

   id<MTLTexture> grade_scene = ps_scene_grade_texture(descriptor);
   BOOL grade_this_pass = is_scene && (load_action == MTLLoadActionLoad) && (grade_scene != nil);
   id<MTLTexture> grade_depth = nil;

   if (grade_this_pass) {
      id<MTLTexture> depth_tex = descriptor.depthAttachment.texture;

      uint64_t depth_key = pack_depth_signature_key(
         depth_tex.pixelFormat, depth_tex.width, depth_tex.height,
         depth_tex.sampleCount, depth_tex.usage,
         descriptor.depthAttachment.loadAction,
         descriptor.depthAttachment.storeAction,
         descriptor.depthAttachment.clearDepth);

      if (signature_key_is_new(depth_key)) {
         @autoreleasepool {
            NSString *depth_signature = [NSString stringWithFormat:@"DEPTHATT fmt=%lu %lux%lu samples=%lu usage=0x%lx load=%lu store=%lu clear=%.3f",
               (unsigned long)depth_tex.pixelFormat,
               (unsigned long)depth_tex.width,
               (unsigned long)depth_tex.height,
               (unsigned long)depth_tex.sampleCount,
               (unsigned long)depth_tex.usage,
               (unsigned long)descriptor.depthAttachment.loadAction,
               (unsigned long)descriptor.depthAttachment.storeAction,
               descriptor.depthAttachment.clearDepth];
            ps_diag_write("/tmp/prismshade_rce.txt", depth_signature.UTF8String);
         }
      }
      BOOL depth_readable = (depth_tex.usage & MTLTextureUsageShaderRead) != 0;
      BOOL single_sample_readable = depth_tex.sampleCount == 1 && depth_readable;

      if (single_sample_readable) {
         if (descriptor.depthAttachment.storeAction == MTLStoreActionDontCare) {
            descriptor.depthAttachment.storeAction = MTLStoreActionStore;
         }

         grade_depth = depth_tex;
      } else if (depth_tex.sampleCount > 1) {
         id<MTLTexture> resolve = nil;

         {
            // The probe and the resolve's priming pass are PrismShade's encoders, not the game's.
            PSGeometryOwnWork own_work;
            BOOL max_resolve_verified = ps_depth_resolve_max_verified(depth_tex.device, depth_tex.pixelFormat,
                                                                      depth_tex.sampleCount);
            resolve = max_resolve_verified ? ps_depth_resolve_for(depth_tex) : nil;
         }

         if (resolve != nil) {
            descriptor.depthAttachment.resolveTexture = resolve;
            descriptor.depthAttachment.depthResolveFilter = ps_depth_resolve_game_filter();
            descriptor.depthAttachment.storeAction = MTLStoreActionStoreAndMultisampleResolve;

            grade_depth = resolve;
         }
      }
   }

   id render_encoder = g_original_rce(self, _cmd, descriptor);

   ps_geometry_capture_install(render_encoder);
   ps_geometry_capture_begin_encoder(render_encoder, descriptor, is_scene_geometry);

   g_rce_running += 1;

   if (grade_this_pass && render_encoder != nil) {
      g_scene_width = (unsigned long)grade_scene.width;
      g_scene_height = (unsigned long)grade_scene.height;
      g_scene_samples = (unsigned long)color0.sampleCount;
      g_scene_has_depth = descriptor.depthAttachment.texture != nil ? 1 : 0;

      install_end_encoding_hook(render_encoder);

      PSSceneEncoderState *state = [[PSSceneEncoderState alloc] init];
      state.commandBuffer = self;
      state.sceneTexture = grade_scene;
      state.depthTexture = grade_depth;
      state.originalResolve = original_resolve;
      objc_setAssociatedObject(render_encoder, &kSceneEncoderStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

      if (g_last_scene_signature == nil) {
         @autoreleasepool {
            g_last_scene_signature = [build_scene_signature(color0, descriptor) copy];
         }
      }
   }

   return render_encoder;
}

// Discovers the concrete private command-buffer class (for example
// AGXG14XFamilyCommandBuffer) by asking the device for one and reading its
// class. Never link against the AGX class by name.
static Class agx_command_buffer_class(id<MTLDevice> device) {
   id<MTLCommandQueue> discovery_queue = [device newCommandQueue];
   id<MTLCommandBuffer> discovery_buffer = [discovery_queue commandBuffer];

   return object_getClass(discovery_buffer);
}

// Runs on the diagnostics queue. The device is set before this is registered and never changes.
static void depth_convention_text(char *out, size_t capacity) {
   PSDepthClearTally tally = {};

   tally.cleared_to_zero = __atomic_load_n(&g_depth_cleared_to_zero, __ATOMIC_RELAXED);
   tally.cleared_to_one = __atomic_load_n(&g_depth_cleared_to_one, __ATOMIC_RELAXED);
   tally.cleared_to_other = __atomic_load_n(&g_depth_cleared_to_other, __ATOMIC_RELAXED);

   snprintf(out, capacity, "depth_clears=%s(zero=%llu,one=%llu,other=%llu) depth_passes=%llu",
            ps_depth_convention_name(ps_depth_convention_decide(&tally)), tally.cleared_to_zero,
            tally.cleared_to_one, tally.cleared_to_other,
            __atomic_load_n(&g_observed_depth_passes, __ATOMIC_RELAXED));
}

static void hooking_heartbeat(char *out, size_t capacity) {
   unsigned long long presents = g_present_total;
   id<MTLDevice> device = g_heartbeat_device;

   unsigned long long grades = g_scene_grade_count;
   char depth_text[96];

   depth_convention_text(depth_text, sizeof(depth_text));

   if (device == nil) {
      snprintf(out, capacity, "presents=%llu grades=%llu %s", presents, grades, depth_text);

      return;
   }

   snprintf(out, capacity, "presents=%llu grades=%llu gpu_allocated=%lluMiB gpu_budget=%lluMiB %s", presents, grades,
            (unsigned long long)(device.currentAllocatedSize >> 20),
            (unsigned long long)(device.recommendedMaxWorkingSetSize >> 20), depth_text);
}

static void install_present_hooks_for_device(id<MTLDevice> device) {
   static dispatch_once_t once_token;
   dispatch_once(&once_token, ^{
      g_heartbeat_device = device;
      ps_diag_add_heartbeat_source(hooking_heartbeat);
      ps_gpu_watchdog_start(device);

      Class command_buffer_class = agx_command_buffer_class(device);

      Method present_method = class_getInstanceMethod(command_buffer_class, @selector(presentDrawable:));
      if (present_method != NULL) {
         g_original_present = (present_imp_t)method_getImplementation(present_method);
         method_setImplementation(present_method, (IMP)replacement_present);
      }

      Method present_at_time_method = class_getInstanceMethod(command_buffer_class, @selector(presentDrawable:atTime:));
      if (present_at_time_method != NULL) {
         g_original_present_at_time = (present_at_time_imp_t)method_getImplementation(present_at_time_method);
         method_setImplementation(present_at_time_method, (IMP)replacement_present_at_time);
      }

      Method present_after_min_method = class_getInstanceMethod(command_buffer_class, @selector(presentDrawable:afterMinimumDuration:));
      if (present_after_min_method != NULL) {
         g_original_present_after_min = (present_after_min_imp_t)method_getImplementation(present_after_min_method);
         method_setImplementation(present_after_min_method, (IMP)replacement_present_after_min);
      }

      Method rce_method = class_getInstanceMethod(command_buffer_class, @selector(renderCommandEncoderWithDescriptor:));
      if (rce_method != NULL) {
         g_original_rce = (rce_imp_t)method_getImplementation(rce_method);
         method_setImplementation(rce_method, (IMP)replacement_render_command_encoder);
      }

#if defined(__x86_64__)
      const char *process_architecture = "x86_64";
#else
      const char *process_architecture = "arm64";
#endif

      char gpu_line[384];
      snprintf(gpu_line, sizeof(gpu_line),
         "GPU name=\"%s\" apple_family=%d unified_memory=%d low_power=%d removable=%d process=%s",
         device.name.UTF8String,
         ps_gpu_is_apple_family(device),
         device.hasUnifiedMemory,
         device.isLowPower,
         device.isRemovable,
         process_architecture);
      ps_diag_write("/tmp/prismshade_scene.txt", gpu_line);

      char line[256];
      snprintf(line, sizeof(line), "present hooks installed on %s (present:%d atTime:%d afterMin:%d rce:%d)",
         class_getName(command_buffer_class),
         g_original_present != NULL,
         g_original_present_at_time != NULL,
         g_original_present_after_min != NULL,
         g_original_rce != NULL);
      ps_diag_write("/tmp/prismshade_scene.txt", line);
   });
}

// Roll the running per-frame counters into the reported pair at each present.
// The SSR jitter frame index steps here too - once per present, never per
// grade invocation, because the scene signature matches ~2.5x per present and
// a per-invocation counter would step the jitter mid-frame.
static void latch_frame_counters(void) {
   g_present_total += 1;
   g_rce_per_frame = g_rce_running;
   g_grade_per_frame = g_grade_running;
   g_rce_running = 0;
   g_grade_running = 0;

   os_unfair_lock_lock(&g_ps_params_lock);
   float next_frame_index = g_ps_params.ssrFrameIndex + 1.0f;

   if (next_frame_index >= 4096.0f) {
      next_frame_index = 0.0f;
   }

   g_ps_params.ssrFrameIndex = next_frame_index;
   os_unfair_lock_unlock(&g_ps_params_lock);
}

// Per-present interval distribution, so a mean that reads 240fps can be told
// apart from a genuine 4.16ms frame-time floor. Gated behind PS_FRAME_HIST and
// entirely separate from the mean cadence logging in the overlay.
static int frame_hist_compare(const void *a, const void *b) {
   float left = *(const float *)a;
   float right = *(const float *)b;

   if (left < right) {
      return -1;
   }

   if (left > right) {
      return 1;
   }

   return 0;
}

static double frame_hist_percentile(const float *sorted, unsigned int count, double fraction) {
   double rank = fraction * (double)count;
   long index = (long)ceil(rank) - 1;

   if (index < 0) {
      index = 0;
   }

   if (index >= (long)count) {
      index = (long)count - 1;
   }

   return sorted[index];
}

static void frame_hist_emit(id drawable) {
   unsigned int count = g_frame_hist_fill;

   if (count == 0) {
      return;
   }

   static float sorted[PS_FRAME_HIST_WINDOW];
   memcpy(sorted, g_frame_hist_samples, count * sizeof(float));
   qsort(sorted, count, sizeof(float), frame_hist_compare);

   double min_ms = sorted[0];
   double max_ms = sorted[count - 1];
   double p1_ms = frame_hist_percentile(sorted, count, 0.01);
   double p50_ms = frame_hist_percentile(sorted, count, 0.50);
   double p99_ms = frame_hist_percentile(sorted, count, 0.99);

   unsigned int buckets[9] = {0};

   for (unsigned int i = 0; i < count; i += 1) {
      float interval = g_frame_hist_samples[i];

      if (interval < 3.6f) {
         buckets[0] += 1;
      } else if (interval < 4.0f) {
         buckets[1] += 1;
      } else if (interval < 4.16f) {
         buckets[2] += 1;
      } else if (interval < 4.3f) {
         buckets[3] += 1;
      } else if (interval < 5.0f) {
         buckets[4] += 1;
      } else if (interval < 6.0f) {
         buckets[5] += 1;
      } else if (interval < 8.5f) {
         buckets[6] += 1;
      } else if (interval < 17.0f) {
         buckets[7] += 1;
      } else {
         buckets[8] += 1;
      }
   }

   int target_fps = g_scheduler_target_fps != NULL
      ? __atomic_load_n(g_scheduler_target_fps, __ATOMIC_ACQUIRE)
      : -1;

   NSInteger refresh_hz = NSScreen.mainScreen.maximumFramesPerSecond;

   id<CAMetalDrawable> metal_drawable = (id<CAMetalDrawable>)drawable;
   CAMetalLayer *layer = metal_drawable != nil ? metal_drawable.layer : nil;
   const char *sync_state = layer != nil ? (layer.displaySyncEnabled ? "on" : "off") : "unknown";

   g_frame_hist_window_index += 1;

   char line[512];
   snprintf(line, sizeof(line),
            "FRAMEHIST w=%llu n=%u pid=%d refresh=%ld target=%d sync=%s vis=%s "
            "min=%.3f p1=%.3f p50=%.3f p99=%.3f max=%.3f | "
            "<3.6=%u 3.6-4.0=%u 4.0-4.16=%u 4.16-4.3=%u 4.3-5=%u 5-6=%u 6-8.5=%u 8.5-17=%u >17=%u",
            g_frame_hist_window_index, count, getpid(), (long)refresh_hz, target_fps,
            sync_state, g_frame_hist_last_visible ? "on" : "off",
            min_ms, p1_ms, p50_ms, p99_ms, max_ms,
            buckets[0], buckets[1], buckets[2], buckets[3], buckets[4],
            buckets[5], buckets[6], buckets[7], buckets[8]);
   ps_diag_write("/tmp/prismshade_framehist.txt", line);
}

static void frame_hist_track(id drawable) {
   if (!g_frame_hist_enabled) {
      return;
   }

   int visible_now = ps_overlay_is_visible();
   double now = vsync_probe_now_ms();

   bool visibility_flipped = g_frame_hist_last_visible != visible_now;

   if (visibility_flipped) {
      g_frame_hist_last_visible = visible_now;
      g_frame_hist_last_ms = now;
      g_frame_hist_fill = 0;

      return;
   }

   bool has_previous = g_frame_hist_last_ms > 0.0;
   bool has_room = g_frame_hist_fill < PS_FRAME_HIST_WINDOW;

   if (has_previous && has_room) {
      g_frame_hist_samples[g_frame_hist_fill] = (float)(now - g_frame_hist_last_ms);
      g_frame_hist_fill += 1;
   }

   g_frame_hist_last_ms = now;

   bool window_complete = g_frame_hist_fill >= PS_FRAME_HIST_WINDOW;

   if (!window_complete) {
      return;
   }

   frame_hist_emit(drawable);
   g_frame_hist_fill = 0;
}

// A present can come before, between or after the next frame's scene passes.
// Withholding depth on each present without a new scene pass would switch
// every depth effect between the scene and an empty depth from one frame to
// the next, and Roblox's own depth may already hold part of the next frame, so
// the effects read the copy taken at the composite. Depth stays until this
// many presents in a row found no new scene pass, so a menu shown after a game
// still drops that game's stale depth. The PRESENT EFFECTS line counts the
// scene gaps, the presents without depth, the presents whose composite
// command buffer was not committed yet, whose effects Roblox would draw over,
// the presents held for scheduling, and the longest such hold.
static const uint32_t kPresentsBeforeSceneDepthIsStale = 3;
static const uint32_t kPresentDepthWindow = 600;

// With effects applied after Roblox's UI they run here, on the image about to
// be presented, ahead of the frame capture and the PrismShade overlay.
// Returns true when it committed effects onto the drawable.
static bool encode_present_effects(id drawable) {
   if (!ps_render_present_effects_wanted() || ps_recorder_capturing()) {
      return false;
   }

   id<CAMetalDrawable> metal_drawable = (id<CAMetalDrawable>)drawable;
   id<MTLCommandQueue> queue = g_roblox_queue;

   if (queue == nil || ![metal_drawable respondsToSelector:@selector(texture)]) {
      return false;
   }

   id<MTLTexture> target = metal_drawable.texture;

   if (target == nil) {
      return false;
   }

   os_unfair_lock_lock(&g_hook_lock);
   BOOL scene_ended = g_scene_epoch != g_scene_epoch_at_present;
   g_presents_without_scene = scene_ended ? 0 : g_presents_without_scene + 1;
   BOOL depth_is_current = g_presents_without_scene < kPresentsBeforeSceneDepthIsStale;
   id<MTLTexture> frame_depth = g_present_depth != nil ? g_present_depth : g_pending_scene_depth;
   id<MTLTexture> depth = depth_is_current ? frame_depth : nil;
   PSFrameCamera camera = g_present_camera;
   id<MTLCommandBuffer> composite = g_last_composite_command_buffer;
   g_scene_epoch_at_present = g_scene_epoch;
   uint64_t present_index = ++g_present_effects_index;

   bool composite_pending = composite != nil && composite.status < MTLCommandBufferStatusCommitted;

   g_present_window_count += 1;
   g_present_window_scene_gaps += scene_ended ? 0 : 1;
   g_present_window_without_depth += depth != nil ? 0 : 1;
   g_present_window_composite_pending += composite_pending ? 1 : 0;

   bool window_complete = g_present_window_count >= kPresentDepthWindow;
   uint32_t window_scene_gaps = g_present_window_scene_gaps;
   uint32_t window_without_depth = g_present_window_without_depth;
   uint32_t window_composite_pending = g_present_window_composite_pending;
   uint32_t window_deferred = g_present_window_deferred;
   double window_delay_max_ms = g_present_window_delay_max_ms;
   bool uses_snapshot = g_present_depth != nil;

   if (window_complete) {
      g_present_window_count = 0;
      g_present_window_scene_gaps = 0;
      g_present_window_without_depth = 0;
      g_present_window_composite_pending = 0;
      g_present_window_deferred = 0;
      g_present_window_delay_max_ms = 0.0;
   }

   os_unfair_lock_unlock(&g_hook_lock);

   if (window_complete) {
      char line[256];
      snprintf(line, sizeof(line),
               "PRESENT EFFECTS presents=%u sceneGaps=%u withoutDepth=%u compositePending=%u "
               "deferred=%u presentDelayMaxMs=%.2f depth=%s",
               kPresentDepthWindow, window_scene_gaps, window_without_depth, window_composite_pending,
               window_deferred, window_delay_max_ms, uses_snapshot ? "composite-copy" : "scene");
      ps_diag_write("/tmp/prismshade_scene.txt", line);
   }

   id<MTLCommandBuffer> command_buffer = [queue commandBuffer];

   if (command_buffer == nil) {
      return false;
   }

   // Keeps the scene hooks away from the effects' own render passes.
   objc_setAssociatedObject(command_buffer, &kOverlayCommandBufferKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

   if (ps_fx_input_dump_pending()) {
      float depth_near = 0.0f;
      float depth_far = 0.0f;

      ps_render_present_clip_planes(&depth_near, &depth_far);
      ps_fx_input_dump_encode((__bridge void *)queue, (__bridge void *)target, (__bridge void *)depth, present_index,
                              depth_near, depth_far);
   }

   const PSFrameCamera *frame_camera = ps_geometry_capture_enabled() ? &camera : nullptr;

   if (!ps_render_present_effects(command_buffer, target, depth, present_index, frame_camera)) {
      return false;
   }

   [command_buffer commit];

   return true;
}

// Kept apart from the present effects' count, so each reads the depth copy by the
// same rule without counting a present twice.
static uint64_t g_scene_epoch_at_recording = 0;
static uint32_t g_recording_presents_without_scene = 0;

// While recording, the image about to be presented goes to the recorder with the
// depth copied at the composite, ahead of the frame capture and the overlay, so
// neither is recorded. Returns true when it committed work that reads the drawable.
static bool encode_present_recording(id drawable) {
   ps_recorder_poll_control();

   id<CAMetalDrawable> metal_drawable = (id<CAMetalDrawable>)drawable;
   id<MTLCommandQueue> queue = g_roblox_queue;
   bool can_read = queue != nil && [metal_drawable respondsToSelector:@selector(texture)];

   if (!can_read || !ps_recorder_capturing()) {
      return false;
   }

   id<MTLTexture> color = metal_drawable.texture;

   if (color == nil) {
      return false;
   }

   os_unfair_lock_lock(&g_hook_lock);
   BOOL scene_ended = g_scene_epoch != g_scene_epoch_at_recording;
   g_recording_presents_without_scene = scene_ended ? 0 : g_recording_presents_without_scene + 1;
   BOOL depth_is_current = g_recording_presents_without_scene < kPresentsBeforeSceneDepthIsStale;
   id<MTLTexture> depth = depth_is_current ? g_present_depth : nil;
   g_scene_epoch_at_recording = g_scene_epoch;
   os_unfair_lock_unlock(&g_hook_lock);

   id<MTLCommandBuffer> command_buffer = [queue commandBuffer];

   if (command_buffer == nil) {
      return false;
   }

   objc_setAssociatedObject(command_buffer, &kOverlayCommandBufferKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

   PSRecorderFrame frame;
   frame.color = color;
   frame.depth = depth;
   ps_render_present_clip_planes(&frame.near_plane, &frame.far_plane);

   if (!ps_recorder_encode(command_buffer, frame)) {
      return false;
   }

   [command_buffer commit];

   return true;
}

// Kept apart from the effects' and the recording's counts, so each reads the depth copy by the
// same rule without counting a present twice.
static uint64_t g_scene_epoch_at_frame_gen = 0;
static uint32_t g_frame_gen_presents_without_scene = 0;

// The refresh rate of the screen the game's window is on, read on the main thread, which owns
// AppKit; 0 until it is read, or when the window's screen is not known.
static std::atomic<double> g_window_refresh_hz{0.0};
// Whether any of the window shows on screen; a covered window's frames never reach it.
static std::atomic<bool> g_window_visible{true};
static std::atomic<bool> g_window_refresh_reading{false};
static uint32_t g_presents_since_refresh_read = 0;
static const uint32_t kPresentsPerRefreshRead = 30;

static void read_window_refresh_hz(CAMetalLayer *layer) {
   bool is_due = g_presents_since_refresh_read++ % kPresentsPerRefreshRead == 0;

   if (layer == nil || !is_due || g_window_refresh_reading.exchange(true)) {
      return;
   }

   dispatch_async(dispatch_get_main_queue(), ^{
      double refresh_hz = 0.0;
      bool visible = true;

      for (CALayer *candidate = layer; candidate != nil; candidate = candidate.superlayer) {
         id delegate = candidate.delegate;

         if ([delegate isKindOfClass:[NSView class]]) {
            NSWindow *window = ((NSView *)delegate).window;
            NSScreen *screen = window.screen;

            refresh_hz = screen != nil ? static_cast<double>(screen.maximumFramesPerSecond) : 0.0;
            visible = window == nil || (window.occlusionState & NSWindowOcclusionStateVisible) != 0;
            break;
         }
      }

      g_window_refresh_hz.store(refresh_hz);
      g_window_visible.store(visible);
      g_window_refresh_reading.store(false);
   });
}

// While the window shows, a frame the generator skips, such as after a camera cut, is still
// copied to it; only this many skipped in a row hide it, so a short gap never flickers.
static const uint32_t kPresentsWithoutGeneratedBeforeHiding = 30;
static uint32_t g_presents_without_generated = kPresentsWithoutGeneratedBeforeHiding;

// What frame generation sends to its window for one game frame: a slot holding the generated
// image, when there is one, and a copy of the frame. No slot when the window stays hidden.
struct FrameGenPresents {
   PSFrameGenLayerSlot slot;
   bool has_generated = false;
   double hold_seconds = 0.0;
   bool committed = false;
};

static const char *frame_gen_pause_reason(void) {
   if (ps_recorder_capturing()) {
      return "a recording is running";
   }

   if (ps_overlay_is_visible()) {
      return kPSFrameGenPauseMenuOpen;
   }

   if (!g_window_visible.load()) {
      return "Roblox's window is covered";
   }

   return nullptr;
}

// Frame generation, behind its switch: runs before the overlay, on the image about to be
// presented, so the generator never moves the overlay's text with the scene; the overlay is
// drawn onto both images afterwards. The images go to frame generation's own window over the
// game's (PSFrameGenLayer), which is hidden whenever it is not generating.
static FrameGenPresents encode_frame_generation(id drawable) {
   FrameGenPresents presents;
   id<CAMetalDrawable> metal_drawable = (id<CAMetalDrawable>)drawable;
   id<MTLCommandQueue> queue = g_roblox_queue;
   bool can_read = queue != nil && [metal_drawable respondsToSelector:@selector(texture)]
      && [metal_drawable respondsToSelector:@selector(layer)];
   id<MTLTexture> color = can_read ? metal_drawable.texture : nil;
   id<MTLCommandBuffer> command_buffer = ps_frame_gen_present_wanted() && color != nil ? [queue commandBuffer] : nil;

   if (command_buffer == nil) {
      ps_frame_gen_present_encode(nil, PSFrameGenPresentFrame());
      ps_frame_gen_layer_hide();
      g_presents_without_generated = kPresentsWithoutGeneratedBeforeHiding;

      return presents;
   }

   os_unfair_lock_lock(&g_hook_lock);
   BOOL scene_ended = g_scene_epoch != g_scene_epoch_at_frame_gen;
   g_frame_gen_presents_without_scene = scene_ended ? 0 : g_frame_gen_presents_without_scene + 1;
   BOOL depth_is_current = g_frame_gen_presents_without_scene < kPresentsBeforeSceneDepthIsStale;
   PSFrameGenPresentFrame frame;
   frame.color = color;
   frame.depth = depth_is_current ? g_present_depth : nil;
   frame.camera = g_present_camera;
   g_scene_epoch_at_frame_gen = g_scene_epoch;
   os_unfair_lock_unlock(&g_hook_lock);

   CAMetalLayer *game_layer = metal_drawable.layer;

   read_window_refresh_hz(game_layer);
   frame.refresh_hz = g_window_refresh_hz.load();
   frame.seconds = CACurrentMediaTime();
   frame.pause_reason = frame_gen_pause_reason();

   objc_setAssociatedObject(command_buffer, &kOverlayCommandBufferKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

   PSFrameGenPresentPlan plan = ps_frame_gen_present_encode(command_buffer, frame);
   bool has_generated = plan.generated != nil;

   g_presents_without_generated = has_generated ? 0 : g_presents_without_generated + 1;

   bool keeps_showing = frame.pause_reason == nullptr
      && g_presents_without_generated < kPresentsWithoutGeneratedBeforeHiding;
   bool window_ready = keeps_showing && ps_frame_gen_layer_ready(game_layer);
   bool has_slot = window_ready && ps_frame_gen_layer_take_slot(color, &presents.slot);

   if (has_slot) {
      id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];

      if (has_generated) {
         [blit copyFromTexture:plan.generated toTexture:presents.slot.generated];
      }

      [blit copyFromTexture:color toTexture:presents.slot.frame];
      [blit endEncoding];
   }

   if (has_generated && !has_slot) {
      ps_frame_gen_present_shown(!window_ready ? "its window is not ready yet" : "its window fell behind");
   }

   if (!keeps_showing) {
      ps_frame_gen_layer_hide();
   }

   [command_buffer commit];

   presents.committed = true;
   presents.has_generated = has_slot && has_generated;
   presents.hold_seconds = plan.hold_seconds;

   return presents;
}

// The overlay drew onto the game's drawable, so the same drawing goes onto frame generation's
// images; then they go to its window.
static void finish_frame_generation(const FrameGenPresents &presents, bool overlay_committed) {
   if (presents.slot.index < 0) {
      return;
   }

   if (overlay_committed) {
      if (presents.has_generated) {
         ps_overlay_encode_again((__bridge void *)presents.slot.generated);
      }

      ps_overlay_encode_again((__bridge void *)presents.slot.frame);
   }

   ps_frame_gen_layer_submit(presents.slot, g_roblox_queue, presents.has_generated, presents.hold_seconds);
}

// Roblox presents from a scheduled handler of its own command buffer, on
// Metal's serial completion queue, so waiting there for a later buffer to be
// scheduled never returns. The display only waits for drawable work scheduled
// before -present, so the present runs from the scheduled handler of an empty
// buffer committed after all present-time work, as presentDrawable: does.
static bool present_once_scheduled(void (^present)(void)) {
   id<MTLCommandQueue> queue = g_roblox_queue;
   id<MTLCommandBuffer> fence = [queue commandBuffer];

   if (fence == nil) {
      return false;
   }

   objc_setAssociatedObject(fence, &kOverlayCommandBufferKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

   double deferred_at_ms = CACurrentMediaTime() * 1000.0;

   [fence addScheduledHandler:^(id<MTLCommandBuffer>) {
      double delay_ms = CACurrentMediaTime() * 1000.0 - deferred_at_ms;

      os_unfair_lock_lock(&g_hook_lock);
      g_present_window_deferred += 1;
      g_present_window_delay_max_ms = delay_ms > g_present_window_delay_max_ms
         ? delay_ms : g_present_window_delay_max_ms;
      os_unfair_lock_unlock(&g_hook_lock);

      present();
   }];
   [fence commit];

   return true;
}


// Frame generation (engine/framegen/PSFrameGenStage.mm, from the Performance build): the stage
// measures the game's frame rate, copies each finished frame, and shows the game on a layer of its
// own at the display's rate with frames made between them. Behind the menu's switch, paused while
// a recording runs, the menu is open or the window is covered.
typedef enum {
   kStageNotRunning = 0,
   kStageCaptured = 1,
   kStageDropped = 2,
} StageOutcome;

static void *stage_next_drawable(void *layer_ref) {
   CAMetalLayer *layer = (__bridge CAMetalLayer *)layer_ref;
   id (*original)(id, SEL) = (id (*)(id, SEL))g_original_next_drawable;
   id drawable = original != NULL ? original(layer, @selector(nextDrawable)) : nil;

   if (drawable == nil) {
      return NULL;
   }

   objc_setAssociatedObject(drawable, &kStageDrawableKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

   return (__bridge_retained void *)drawable;
}

static void stage_queue_present(void *command_buffer_ref, void *drawable_ref, double time) {
   id<MTLCommandBuffer> command_buffer = (__bridge id<MTLCommandBuffer>)command_buffer_ref;
   id<MTLDrawable> drawable = (__bridge id<MTLDrawable>)drawable_ref;

   objc_setAssociatedObject(command_buffer, &kOverlayCommandBufferKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

   if (time > 0.0) {
      [command_buffer presentDrawable:drawable atTime:time];
   } else {
      [command_buffer presentDrawable:drawable];
   }
}

static StageOutcome run_frame_generation_stage(id drawable) {
   bool wanted = ps_fx_frame_generation() && frame_gen_pause_reason() == nullptr;

   ps_framegen_set_wanted(wanted ? 1 : 0);

   id<CAMetalDrawable> metal_drawable = (id<CAMetalDrawable>)drawable;
   id<MTLCommandQueue> queue = g_roblox_queue;
   bool can_read = wanted && queue != nil && [metal_drawable respondsToSelector:@selector(texture)]
      && [metal_drawable respondsToSelector:@selector(layer)];
   id<MTLTexture> real = can_read ? metal_drawable.texture : nil;
   CAMetalLayer *layer = can_read ? metal_drawable.layer : nil;

   // Called while off too, so a stage that was showing takes its layer away.
   PSFrameGenPlan plan = ps_framegen_begin((__bridge void *)real, (__bridge void *)layer, (__bridge void *)queue);
   StageOutcome outcome = plan.drop != 0 ? kStageDropped : kStageNotRunning;

   if (plan.capture == 0 || real == nil) {
      return outcome;
   }

   id<MTLCommandBuffer> capture_buffer = [queue commandBuffer];

   if (capture_buffer == nil) {
      return outcome;
   }

   capture_buffer.label = @"PrismShade frame generation capture";
   objc_setAssociatedObject(capture_buffer, &kOverlayCommandBufferKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
   ps_framegen_encode_frame((__bridge void *)capture_buffer, (__bridge void *)real, plan.slot);

   // A drawable that is not presented goes back to the layer at once; it is kept until the copy ran.
   [capture_buffer addCompletedHandler:^(id<MTLCommandBuffer> __unused finished) {
      (void)drawable;
   }];
   [capture_buffer commit];

   return plan.drop != 0 ? kStageDropped : kStageCaptured;
}

static void replacement_drawable_present(id self, SEL _cmd) {
   if (is_stage_drawable(self)) {
      if (g_original_drawable_present != NULL) {
         g_original_drawable_present(self, _cmd);
      }

      return;
   }

   PSGeometryOwnWork own_work;

   log_first_present("drawable present");

   latch_frame_counters();
   frame_hist_track(self);
   vsync_probe_before_present(self, 0);

   if (g_enable_present_grade && !ps_recorder_capturing()) {
      run_post_process_standalone(self);
   }

   bool recording_committed = encode_present_recording(self);
   bool effects_committed = encode_present_effects(self);
   ps_frame_capture_encode((__bridge void *)self, ps_hooking_render_queue());
   FrameGenPresents frame_gen = encode_frame_generation(self);
   bool frame_gen_committed = frame_gen.committed;
   bool overlay_committed = ps_overlay_encode((__bridge void *)self) != 0;

   finish_frame_generation(frame_gen, overlay_committed);

   StageOutcome stage = run_frame_generation_stage(self);

   // The stage shows this frame later, between its neighbours, on its own layer.
   if (stage == kStageDropped) {
      vsync_probe_report(self);

      return;
   }

   drawable_present_imp_t original = g_original_drawable_present;
   // While recording every present is held, not only those it captured, so one
   // presented at once never overtakes a held one. The overlay's buffer holds it
   // too: committed just before the present, it is scheduled in time only when
   // the GPU is idle, so a busy frame otherwise shows the game without it.
   bool holds_present = effects_committed || recording_committed || overlay_committed || frame_gen_committed
      || stage == kStageCaptured
      || ps_recorder_capturing();
   bool can_defer = original != NULL && holds_present;
   bool deferred = can_defer && present_once_scheduled(^{
      original(self, _cmd);
   });

   if (original != NULL && !deferred) {
      original(self, _cmd);
   }

   vsync_probe_report(self);
}

static void replacement_drawable_present_at(id self, SEL _cmd, CFTimeInterval t) {
   if (is_stage_drawable(self)) {
      if (g_original_drawable_present_at != NULL) {
         g_original_drawable_present_at(self, _cmd, t);
      }

      return;
   }

   PSGeometryOwnWork own_work;

   log_first_present("drawable presentAtTime:");

   latch_frame_counters();
   frame_hist_track(self);
   vsync_probe_before_present(self, 1);

   if (g_enable_present_grade && !ps_recorder_capturing()) {
      run_post_process_standalone(self);
   }

   bool recording_committed = encode_present_recording(self);
   bool effects_committed = encode_present_effects(self);
   ps_frame_capture_encode((__bridge void *)self, ps_hooking_render_queue());
   FrameGenPresents frame_gen = encode_frame_generation(self);
   bool frame_gen_committed = frame_gen.committed;
   bool overlay_committed = ps_overlay_encode((__bridge void *)self) != 0;

   finish_frame_generation(frame_gen, overlay_committed);

   StageOutcome stage = run_frame_generation_stage(self);

   // The stage shows this frame later, between its neighbours, on its own layer.
   if (stage == kStageDropped) {
      vsync_probe_report(self);

      return;
   }

   drawable_present_at_imp_t original = g_original_drawable_present_at;
   // While recording every present is held, not only those it captured, so one
   // presented at once never overtakes a held one. The overlay's buffer holds it
   // too: committed just before the present, it is scheduled in time only when
   // the GPU is idle, so a busy frame otherwise shows the game without it.
   bool holds_present = effects_committed || recording_committed || overlay_committed || frame_gen_committed
      || stage == kStageCaptured
      || ps_recorder_capturing();
   bool can_defer = original != NULL && holds_present;
   bool deferred = can_defer && present_once_scheduled(^{
      original(self, _cmd, t);
   });

   if (original != NULL && !deferred) {
      original(self, _cmd, t);
   }

   vsync_probe_report(self);
}

static void replacement_drawable_present_after(id self, SEL _cmd, CFTimeInterval t) {
   if (is_stage_drawable(self)) {
      if (g_original_drawable_present_after != NULL) {
         g_original_drawable_present_after(self, _cmd, t);
      }

      return;
   }

   PSGeometryOwnWork own_work;

   log_first_present("drawable presentAfterMinimumDuration:");

   latch_frame_counters();
   frame_hist_track(self);
   vsync_probe_before_present(self, 2);

   if (g_enable_present_grade && !ps_recorder_capturing()) {
      run_post_process_standalone(self);
   }

   bool recording_committed = encode_present_recording(self);
   bool effects_committed = encode_present_effects(self);
   ps_frame_capture_encode((__bridge void *)self, ps_hooking_render_queue());
   FrameGenPresents frame_gen = encode_frame_generation(self);
   bool frame_gen_committed = frame_gen.committed;
   bool overlay_committed = ps_overlay_encode((__bridge void *)self) != 0;

   finish_frame_generation(frame_gen, overlay_committed);

   StageOutcome stage = run_frame_generation_stage(self);

   // The stage shows this frame later, between its neighbours, on its own layer.
   if (stage == kStageDropped) {
      vsync_probe_report(self);

      return;
   }

   drawable_present_at_imp_t original = g_original_drawable_present_after;
   // While recording every present is held, not only those it captured, so one
   // presented at once never overtakes a held one. The overlay's buffer holds it
   // too: committed just before the present, it is scheduled in time only when
   // the GPU is idle, so a busy frame otherwise shows the game without it.
   bool holds_present = effects_committed || recording_committed || overlay_committed || frame_gen_committed
      || stage == kStageCaptured
      || ps_recorder_capturing();
   bool can_defer = original != NULL && holds_present;
   bool deferred = can_defer && present_once_scheduled(^{
      original(self, _cmd, t);
   });

   if (original != NULL && !deferred) {
      original(self, _cmd, t);
   }

   vsync_probe_report(self);
}

static void install_drawable_hooks(id drawable, id<MTLDevice> device) {
   static dispatch_once_t once_token;
   dispatch_once(&once_token, ^{
      g_our_queue = [device newCommandQueue];

      Class drawable_class = object_getClass(drawable);

      Method present_method = class_getInstanceMethod(drawable_class, @selector(present));
      if (present_method != NULL) {
         g_original_drawable_present = (drawable_present_imp_t)method_getImplementation(present_method);
         method_setImplementation(present_method, (IMP)replacement_drawable_present);
      }

      Method present_at_method = class_getInstanceMethod(drawable_class, @selector(presentAtTime:));
      if (present_at_method != NULL) {
         g_original_drawable_present_at = (drawable_present_at_imp_t)method_getImplementation(present_at_method);
         method_setImplementation(present_at_method, (IMP)replacement_drawable_present_at);
      }

      Method present_after_method = class_getInstanceMethod(drawable_class, @selector(presentAfterMinimumDuration:));
      if (present_after_method != NULL) {
         g_original_drawable_present_after = (drawable_present_at_imp_t)method_getImplementation(present_after_method);
         ps_frame_gen_layer_set_originals(g_original_next_drawable, (IMP)g_original_drawable_present_after);
         method_setImplementation(present_after_method, (IMP)replacement_drawable_present_after);
      }

      char line[256];
      snprintf(line, sizeof(line), "drawable hooks installed on %s (present:%d at:%d after:%d)",
         class_getName(drawable_class),
         g_original_drawable_present != NULL,
         g_original_drawable_present_at != NULL,
         g_original_drawable_present_after != NULL);
      ps_diag_write("/tmp/prismshade_scene.txt", line);
   });
}

static id replacement_next_drawable(id self, SEL _cmd) {
   ps_geometry_capture_frame();
   CAMetalLayer *layer = (CAMetalLayer *)self;

   g_active_metal_layer = layer;
   layer.framebufferOnly = NO;

   CGSize layer_drawable_size = layer.drawableSize;
   ps_scene_detect_note_drawable_size((unsigned long)layer_drawable_size.width,
                                      (unsigned long)layer_drawable_size.height);

   int forced_target_fps = __atomic_load_n(
      &g_scheduler_forced_target_fps, __ATOMIC_ACQUIRE);
   BOOL can_force_target = forced_target_fps >= 0 && g_scheduler_target_fps != NULL;

   if (can_force_target) {
      int live_target_fps = __atomic_load_n(g_scheduler_target_fps, __ATOMIC_ACQUIRE);

      if (live_target_fps != forced_target_fps) {
         __atomic_store_n(g_scheduler_target_fps, forced_target_fps, __ATOMIC_RELEASE);
      }
   }

   BOOL can_probe_getter = g_scheduler_test_cap_active &&
      g_scheduler_target_getter != NULL;

   if (can_probe_getter) {
      static dispatch_once_t getter_probe_once;
      dispatch_once(&getter_probe_once, ^{
         int live_target = __atomic_load_n(g_scheduler_target_fps, __ATOMIC_ACQUIRE);
         int getter_result = g_scheduler_target_getter();
         int cap_enabled = __atomic_load_n(
            &g_scheduler_cap_enabled, __ATOMIC_ACQUIRE);
         frame_pacing_log(
            "SCHEDULER getter-proof target=%d result=%d cap-enabled=%d",
            live_target, getter_result, cap_enabled);

         int alternate_mode = cap_enabled == 0 ? 1 : 0;
         int alternate_applied =
            ps_hooking_set_scheduler_cap_enabled(alternate_mode);
         int alternate_result = alternate_applied
            ? g_scheduler_target_getter()
            : -1;
         int restored = ps_hooking_set_scheduler_cap_enabled(cap_enabled);
         int restored_result = restored ? g_scheduler_target_getter() : -1;
         frame_pacing_log(
            "SCHEDULER toggle-proof initial=%d alternate=%d restored=%d applied=%d/%d",
            getter_result, alternate_result, restored_result,
            alternate_applied, restored);
      });
   }

   int forced_mode = __atomic_load_n(&g_vsync_forced_mode, __ATOMIC_ACQUIRE);
   BOOL has_forced_mode = forced_mode >= 0;
   BOOL diagnostics_active = g_vsync_probe_enabled || has_forced_mode;
   BOOL sync_before = diagnostics_active ? layer.displaySyncEnabled : YES;

   BOOL can_force_mode = has_forced_mode && g_original_set_display_sync != NULL;

   if (can_force_mode) {
      BOOL requested_sync = forced_mode != 0;
      BOOL needs_correction = sync_before != requested_sync;

      if (needs_correction) {
         g_original_set_display_sync(layer, @selector(setDisplaySyncEnabled:), requested_sync);

         if (g_vsync_probe_enabled) {
            os_unfair_lock_lock(&g_vsync_probe_lock);
            g_vsync_probe_stats.forced_corrections += 1;
            os_unfair_lock_unlock(&g_vsync_probe_lock);
         }
      }
   }

   BOOL sync_after = diagnostics_active ? layer.displaySyncEnabled : YES;

   if (diagnostics_active) {
      static dispatch_once_t layer_log_once;
      dispatch_once(&layer_log_once, ^{
         NSInteger refresh_hz = NSScreen.mainScreen.maximumFramesPerSecond;
         char line[320];
         snprintf(line, sizeof(line),
                  "VSYNC LAYER pid=%d mode=%s before=%s after=%s refresh=%ld drawable=%.0fx%.0f maxDrawables=%lu transaction=%d timeout=%d probe=%d presented=%d grade=%d",
                  getpid(), vsync_probe_mode_name(), sync_before ? "on" : "off",
                  sync_after ? "on" : "off", (long)refresh_hz,
                  layer.drawableSize.width, layer.drawableSize.height,
                  (unsigned long)layer.maximumDrawableCount, layer.presentsWithTransaction,
                  layer.allowsNextDrawableTimeout, g_vsync_probe_enabled,
                  g_vsync_track_presented, g_enable_scene_grade);
         ps_diag_write("/tmp/prismshade_vsync.txt", line);
      });
   }

   id<MTLDevice> device = layer.device;

   if (device != nil) {
      install_present_hooks_for_device(device);
   }

   id (*original)(id, SEL) = (id (*)(id, SEL))g_original_next_drawable;
   double next_started_ms = vsync_probe_next_begin();
   id drawable = original(self, _cmd);
   vsync_probe_next_end(next_started_ms);

   BOOL can_hook_drawable = drawable != nil && device != nil;

   if (can_hook_drawable) {
      install_drawable_hooks(drawable, device);
   }

   return drawable;
}

int ps_hooking_install_layer_hook(void) {
   Class layer_class = objc_getClass("CAMetalLayer");

   if (layer_class == NULL) {
      ps_diag_write("/tmp/prismshade_scene.txt", "CAMetalLayer not found, aborting");
      return 0;
   }

   configure_vsync_probe();
   configure_scheduler_controls();

   PSFrameGenHost frame_generation_host = {stage_next_drawable, stage_queue_present};

   ps_framegen_set_host(frame_generation_host);

   const char *frame_hist_env = getenv("PS_FRAME_HIST");
   g_frame_hist_enabled = frame_hist_env != NULL && frame_hist_env[0] == '1';

   Method display_sync_method = class_getInstanceMethod(layer_class, @selector(setDisplaySyncEnabled:));
   BOOL can_hook_display_sync = display_sync_method != NULL;

   if (can_hook_display_sync) {
      g_original_set_display_sync =
         (set_display_sync_imp_t)method_getImplementation(display_sync_method);
      method_setImplementation(display_sync_method, (IMP)replacement_set_display_sync);
   }

   Method next_drawable_method = class_getInstanceMethod(layer_class, @selector(nextDrawable));

   if (next_drawable_method == NULL) {
      ps_diag_write("/tmp/prismshade_scene.txt", "-[CAMetalLayer nextDrawable] not found, aborting");
      return 0;
   }

   g_original_next_drawable = method_getImplementation(next_drawable_method);
   method_setImplementation(next_drawable_method, (IMP)replacement_next_drawable);

   char line[192];
   snprintf(line, sizeof(line), "nextDrawable hook installed pid=%d (displaySyncHook:%d mode:%s probe:%d)", getpid(),
            g_original_set_display_sync != NULL, vsync_probe_mode_name(), g_vsync_probe_enabled);
   ps_diag_write("/tmp/prismshade_scene.txt", line);
   return 1;
}

int ps_hooking_set_vsync_enabled(int enabled) {
   int requested_mode = enabled != 0 ? 1 : 0;
   __atomic_store_n(&g_vsync_forced_mode, requested_mode, __ATOMIC_RELEASE);
   int target_fps = requested_mode == 0 ? kUncappedTargetFps : 0;
   int target_applied = ps_hooking_set_scheduler_target_fps(target_fps);
   int cap_applied = ps_hooking_set_scheduler_cap_enabled(requested_mode);
   set_scheduler_period_cap_enabled(requested_mode);

   CAMetalLayer *layer = g_active_metal_layer;
   BOOL can_apply = layer != nil && g_original_set_display_sync != NULL;

   if (can_apply) {
      g_original_set_display_sync(
         layer, @selector(setDisplaySyncEnabled:), requested_mode != 0);
   }

   frame_pacing_log("VSYNC source-set mode=%s applied=%d target=%d/%d cap=%d",
                    requested_mode != 0 ? "on" : "off", can_apply,
                    target_fps, target_applied, cap_applied);

   return g_original_set_display_sync != NULL ? 1 : 0;
}

int ps_hooking_toggle_vsync(void) {
   int current_mode = ps_hooking_vsync_enabled();
   int next_mode = current_mode == 1 ? 0 : 1;
   int accepted = ps_hooking_set_vsync_enabled(next_mode);

   return accepted ? next_mode : -1;
}

int ps_hooking_vsync_enabled(void) {
   int forced_mode = __atomic_load_n(&g_vsync_forced_mode, __ATOMIC_ACQUIRE);

   if (forced_mode >= 0) {
      return forced_mode;
   }

   CAMetalLayer *layer = g_active_metal_layer;

   return layer != nil ? (layer.displaySyncEnabled ? 1 : 0) : -1;
}

int ps_hooking_set_scheduler_target_fps(int fps) {
   BOOL has_valid_target = fps >= 0 && fps <= 10000;
   BOOL has_control = g_scheduler_target_fps != NULL;

   if (!has_valid_target || !has_control) {
      frame_pacing_log("SCHEDULER target-refused value=%d available=%d",
                       fps, has_control);
      return 0;
   }

   __atomic_store_n(g_scheduler_target_fps, fps, __ATOMIC_RELEASE);
   __atomic_store_n(&g_scheduler_forced_target_fps, fps, __ATOMIC_RELEASE);
   int applied = __atomic_load_n(g_scheduler_target_fps, __ATOMIC_ACQUIRE);
   frame_pacing_log("SCHEDULER target-set requested=%d applied=%d", fps, applied);

   return applied == fps ? 1 : 0;
}

int ps_hooking_scheduler_target_fps(void) {
   if (g_scheduler_target_fps == NULL) {
      return -1;
   }

   return __atomic_load_n(g_scheduler_target_fps, __ATOMIC_ACQUIRE);
}

int ps_hooking_set_scheduler_cap_enabled(int enabled) {
   if (g_scheduler_cap_instruction == NULL) {
      frame_pacing_log("SCHEDULER cap-refused available=0");
      return 0;
   }

   int requested_mode = enabled != 0 ? 1 : 0;
   uint32_t expected = requested_mode != 0
      ? kSchedulerCapBypassInstruction
      : g_scheduler_original_cap_instruction;
   uint32_t replacement = requested_mode != 0
      ? g_scheduler_original_cap_instruction
      : kSchedulerCapBypassInstruction;
   int changed = replace_instruction(g_scheduler_cap_instruction, expected, replacement);

   if (changed) {
      __atomic_store_n(&g_scheduler_cap_enabled, requested_mode, __ATOMIC_RELEASE);
   }

   frame_pacing_log("SCHEDULER cap-set enabled=%d applied=%d instruction=0x%08x",
                    requested_mode, changed,
                    __atomic_load_n(g_scheduler_cap_instruction, __ATOMIC_ACQUIRE));

   return changed;
}

int ps_hooking_scheduler_cap_enabled(void) {
   if (g_scheduler_cap_instruction == NULL) {
      return -1;
   }

   return __atomic_load_n(&g_scheduler_cap_enabled, __ATOMIC_ACQUIRE);
}

int ps_hooking_scheduler_controls_available(void) {
   BOOL has_target = g_scheduler_target_fps != NULL;
   BOOL has_cap = g_scheduler_cap_instruction != NULL;

   return has_target && has_cap ? 1 : 0;
}

void ps_hooking_frame_stats(PSHookingFrameStats *stats) {
   if (stats == NULL) {
      return;
   }

   stats->render_encoders = g_rce_per_frame;
   stats->grade_passes = g_grade_per_frame;
   stats->grade_total = g_scene_grade_count;
   stats->scene_width = g_scene_width;
   stats->scene_height = g_scene_height;
   stats->scene_samples = g_scene_samples;
   stats->scene_has_depth = g_scene_has_depth;
}

void *ps_hooking_render_queue(void) {
   return (__bridge void *)g_roblox_queue;
}

void ps_hooking_mark_overlay_command_buffer(void *command_buffer_ref) {
   if (command_buffer_ref == NULL) {
      return;
   }

   id command_buffer = (__bridge id)command_buffer_ref;
   objc_setAssociatedObject(command_buffer, &kOverlayCommandBufferKey, @YES,
                            OBJC_ASSOCIATION_RETAIN_NONATOMIC);

   static dispatch_once_t once_token;
   dispatch_once(&once_token, ^{
      ps_diag_write("/tmp/prismshade_ui.txt", "overlay command-buffer exclusion active");
   });
}
