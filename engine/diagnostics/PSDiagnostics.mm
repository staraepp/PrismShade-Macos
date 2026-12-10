#import <Foundation/Foundation.h>

#include <atomic>
#include <fcntl.h>
#include <mach/mach.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <sys/uio.h>
#include <time.h>
#include <unistd.h>

#include "PSDiagnostics.h"
#include "PSLogScrub.h"

static char g_diagnostics_queue_key;

static dispatch_queue_t ps_diagnostics_queue(void) {
   static dispatch_queue_t queue = nil;
   static dispatch_once_t once;

   dispatch_once(&once, ^{
      queue = dispatch_queue_create("com.prismshade.diagnostics", DISPATCH_QUEUE_SERIAL);
      dispatch_queue_set_specific(queue, &g_diagnostics_queue_key,
                                  &g_diagnostics_queue_key, NULL);
   });

   return queue;
}

static std::string ps_scrubbed(const char *line) {
   return ps_log_scrub::scrub(line, ps_log_scrub::identity_of_this_mac());
}

size_t ps_diag_scrub(const char *line, char *out, size_t capacity) {
   if (out == NULL || capacity == 0) {
      return 0;
   }

   std::string clean = line != NULL ? ps_scrubbed(line) : std::string();
   size_t length = std::min(clean.size(), capacity - 1);

   memcpy(out, clean.data(), length);
   out[length] = '\0';

   return length;
}

// A per-channel file under /tmp, which only a developer's run writes (ADR 0059): a person's Mac
// keeps the session log and the global log and nothing else.
static void ps_diagnostics_append(NSString *path, NSString *line) {
   FILE *file = fopen(path.fileSystemRepresentation, "a");

   if (file == NULL) {
      return;
   }

   fprintf(file, "%s\n", ps_scrubbed(line.UTF8String).c_str());
   fclose(file);
}

static bool ps_channel_files_requested(void) {
   static bool requested = false;
   static dispatch_once_t once;

   dispatch_once(&once, ^{
      const char *value = getenv("PS_DIAG_CHANNEL_FILES");

      requested = value != NULL && strcmp(value, "1") == 0;
   });

   return requested;
}

// The session journal. A file under /tmp is lost at a restart and never reaches the disk
// before a panic, which are the two cases the devs most need evidence for. The journal
// keeps the same lines in the user's log folder, one file per Roblox session, and asks the
// disk to keep the important ones. Everything below runs on the diagnostics queue except the
// epoch, which the callers read to stamp a line when it is written, not when it is stored.

static const int kJournalKeepFiles = 30;
static const uint64_t kJournalSoftCapBytes = 4ull << 20;
static const uint64_t kJournalHardCapBytes = 8ull << 20;
static const uint64_t kFullSyncGapNanoseconds = 2ull * NSEC_PER_SEC;
static const uint64_t kHeartbeatSeconds = 5;
static const int kMaxHeartbeatSources = 4;

static std::atomic<uint64_t> g_journal_epoch_ns{0};
static std::atomic<bool> g_journal_ended{false};

// Where this process's session log is, set before it is opened so the overlay can read it.
static char g_session_path[1024] = "";
static char g_session_name[160] = "";
static std::atomic<bool> g_session_path_ready{false};

static int g_journal_fd = -1;
static uint64_t g_journal_bytes = 0;
static uint64_t g_journal_soft_cap = kJournalSoftCapBytes;
static uint64_t g_journal_hard_cap = kJournalHardCapBytes;
static bool g_journal_soft_capped = false;
static bool g_journal_full = false;
static bool g_journal_sync_pending = false;
static uint64_t g_journal_last_full_sync_ns = 0;
static uint64_t g_peak_footprint = 0;
static PSHeartbeatSource g_heartbeat_sources[kMaxHeartbeatSources];
static int g_heartbeat_source_count = 0;
static dispatch_source_t g_heartbeat_timer = nil;
static dispatch_source_t g_pressure_source = nil;

static uint64_t ps_now_ns(void) {
   return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
}

static double ps_journal_elapsed(void) {
   uint64_t epoch = g_journal_epoch_ns.load(std::memory_order_relaxed);

   if (epoch == 0) {
      return -1.0;
   }

   return (double)(ps_now_ns() - epoch) / 1e9;
}

static uint64_t ps_env_bytes(const char *name, uint64_t fallback) {
   const char *text = getenv(name);

   if (text == NULL || text[0] == '\0') {
      return fallback;
   }

   char *end = NULL;
   unsigned long long value = strtoull(text, &end, 10);
   bool is_number = end != text && *end == '\0' && value > 0;

   return is_number ? (uint64_t)value : fallback;
}

static void ps_tag_from_path(const char *path, char *tag, size_t capacity) {
   const char *name = strrchr(path, '/');
   name = name != NULL ? name + 1 : path;

   if (strncmp(name, "prismshade_", 11) == 0) {
      name += 11;
   }

   const char *extension = strrchr(name, '.');
   size_t length = extension != NULL ? (size_t)(extension - name) : strlen(name);

   if (length >= capacity) {
      length = capacity - 1;
   }

   memcpy(tag, name, length);
   tag[length] = '\0';
}

// Lines that explain a failure or a freeze. They are written past the soft size cap and are
// pushed to the disk as soon as the gap since the last push allows it.
static bool ps_line_is_priority(const char *line) {
   static const char *const kPrefixes[] = {
      "FAULT", "GUARD", "QUARANTINE", "BYPASS", "GPU ", "MEMORY", "THERMAL",
      "HEARTBEAT", "SESSION", "JOURNAL", "PERFORMANCE",
   };
   static const char *const kWords[] = {
      "failed", "failure", "fault", "abort", "error", "timed out", "refused", "unavailable",
   };

   for (const char *prefix : kPrefixes) {
      if (strncmp(line, prefix, strlen(prefix)) == 0) {
         return true;
      }
   }

   for (const char *word : kWords) {
      if (strcasestr(line, word) != NULL) {
         return true;
      }
   }

   return false;
}

// The global log (ADR 0059): one file in the log folder that every session and the launcher add
// to, so a person can say what happened across restarts without finding the right session. The
// runtime adds the lines that open and close a session and the ones that name a failure, and the
// launcher adds what it did. A line is one open, write and close, so a launcher that starts a new
// file between two lines is followed rather than written around.
static const uint64_t kGlobalIncidentBudgetBytes = 96ull << 10;
static std::atomic<uint64_t> g_global_incident_bytes{0};
static std::atomic<bool> g_global_budget_announced{false};

static NSString *ps_log_folder(void);

static bool ps_line_is_incident(const char *line) {
   static const char *const kPrefixes[] = {
      "FAULT", "GUARD", "QUARANTINE", "BYPASS", "GPU ", "MEMORY", "THERMAL", "PERFORMANCE",
   };

   for (const char *prefix : kPrefixes) {
      if (strncmp(line, prefix, strlen(prefix)) == 0) {
         return true;
      }
   }

   return false;
}

static void ps_global_append_text(const char *source, const std::string &text) {
   NSString *folder = ps_log_folder();
   NSString *path = [folder stringByAppendingPathComponent:@"global.log"];
   char stamp[32];
   time_t now = time(NULL);
   struct tm utc;

   gmtime_r(&now, &utc);
   strftime(stamp, sizeof(stamp), "%Y-%m-%dT%H:%M:%SZ", &utc);

   int descriptor = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0600);

   if (descriptor < 0) {
      [NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
      descriptor = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0600);
   }

   if (descriptor < 0) {
      return;
   }

   char prefix[64];
   int prefix_length = snprintf(prefix, sizeof(prefix), "%s %-8s ", stamp, source);
   struct iovec parts[3] = {
      {prefix, (size_t)prefix_length},
      {(void *)text.data(), text.size()},
      {(void *)"\n", 1},
   };

   (void)writev(descriptor, parts, 3);
   close(descriptor);
}

// Session lines always count; a failure line counts against a budget, so a log that fills with
// the same fault cannot push out the line that says the session ended.
static void ps_global_append(const char *tag, const std::string &line) {
   bool is_session_line = strncmp(line.c_str(), "SESSION", 7) == 0;
   std::string text = "pid=" + std::to_string(getpid()) + " " + tag + " " + line;

   if (!is_session_line) {
      uint64_t before = g_global_incident_bytes.fetch_add(text.size() + 1);

      if (before >= kGlobalIncidentBudgetBytes) {
         if (!g_global_budget_announced.exchange(true)) {
            ps_global_append_text("runtime", "pid=" + std::to_string(getpid()) + " global budget for this process reached, later failure lines are in the session log only");
         }

         return;
      }
   }

   ps_global_append_text("runtime", text);
}

static void ps_journal_sync(bool full) {
   if (g_journal_fd < 0) {
      return;
   }

   if (full) {
      if (fcntl(g_journal_fd, F_FULLFSYNC) != 0) {
         fsync(g_journal_fd);
      }

      g_journal_last_full_sync_ns = ps_now_ns();
   } else {
      fsync(g_journal_fd);
   }

   g_journal_sync_pending = false;
}

static void ps_journal_schedule_sync(void) {
   if (g_journal_sync_pending) {
      return;
   }

   g_journal_sync_pending = true;

   dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)NSEC_PER_SEC), ps_diagnostics_queue(), ^{
      if (g_journal_sync_pending) {
         ps_journal_sync(false);
      }
   });
}

static void ps_journal_write_raw(double elapsed, const char *tag, const char *line) {
   char prefix[48];
   int prefix_length = snprintf(prefix, sizeof(prefix), "+%9.3f %-10s ", elapsed, tag);
   struct iovec parts[3] = {
      {prefix, (size_t)prefix_length},
      {(void *)line, strlen(line)},
      {(void *)"\n", 1},
   };
   ssize_t written = writev(g_journal_fd, parts, 3);

   if (written < 0) {
      close(g_journal_fd);
      g_journal_fd = -1;

      return;
   }

   g_journal_bytes += (uint64_t)written;
}

static void ps_journal_append(const char *tag, const char *raw_line, double elapsed) {
   bool is_open = g_journal_fd >= 0;

   if (!is_open) {
      return;
   }

   const std::string clean_line = ps_scrubbed(raw_line);
   const char *line = clean_line.c_str();

   // The global log hears of a session and of a failure even when this file is full.
   bool is_session_line = strncmp(line, "SESSION", 7) == 0;

   if (is_session_line || ps_line_is_incident(line)) {
      ps_global_append(tag, clean_line);
   }

   if (g_journal_full) {
      return;
   }

   bool is_priority = ps_line_is_priority(line);
   bool over_hard_cap = g_journal_bytes >= g_journal_hard_cap;
   bool over_soft_cap = g_journal_bytes >= g_journal_soft_cap;

   if (over_hard_cap) {
      ps_journal_write_raw(elapsed, "journal", "JOURNAL full, nothing more is written to this file");
      ps_journal_sync(false);
      g_journal_full = true;

      return;
   }

   if (over_soft_cap && !g_journal_soft_capped) {
      g_journal_soft_capped = true;
      ps_journal_write_raw(elapsed, "journal", "JOURNAL size cap reached, only lines that explain a failure follow");
   }

   if (over_soft_cap && !is_priority) {
      return;
   }

   ps_journal_write_raw(elapsed, tag, line);

   uint64_t now = ps_now_ns();
   bool full_sync_allowed = now - g_journal_last_full_sync_ns >= kFullSyncGapNanoseconds;

   if (is_priority && full_sync_allowed) {
      ps_journal_sync(true);
   } else {
      ps_journal_schedule_sync();
   }
}

static NSString *ps_journal_directory(void) {
   const char *override_path = getenv("PS_LOG_DIRECTORY");

   if (override_path != NULL && override_path[0] != '\0') {
      return [NSString stringWithUTF8String:override_path];
   }

   return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/PrismShade/Sessions"];
}

// The folder that holds the Sessions folder and the global log.
static NSString *ps_log_folder(void) {
   return [ps_journal_directory() stringByDeletingLastPathComponent];
}

const char *ps_diag_session_log_path(void) {
   return g_session_path_ready.load(std::memory_order_acquire) ? g_session_path : NULL;
}

const char *ps_diag_global_log_path(void) {
   static char path[1024] = "";
   static dispatch_once_t once;

   dispatch_once(&once, ^{
      NSString *file = [ps_log_folder() stringByAppendingPathComponent:@"global.log"];

      snprintf(path, sizeof(path), "%s", file.fileSystemRepresentation);
   });

   return path;
}

static void ps_journal_prune(NSString *directory) {
   NSFileManager *files = NSFileManager.defaultManager;
   NSArray<NSString *> *names = [files contentsOfDirectoryAtPath:directory error:nil];
   NSMutableArray<NSString *> *journals = [NSMutableArray array];

   for (NSString *name in names) {
      if ([name hasSuffix:@".log"]) {
         [journals addObject:name];
      }
   }

   [journals sortUsingSelector:@selector(compare:)];

   NSInteger excess = (NSInteger)journals.count - (kJournalKeepFiles - 1);

   for (NSInteger index = 0; index < excess; index++) {
      [files removeItemAtPath:[directory stringByAppendingPathComponent:journals[(NSUInteger)index]] error:nil];
   }
}

static void ps_utc_text(char *out, size_t capacity) {
   time_t now = time(NULL);
   struct tm utc;

   gmtime_r(&now, &utc);
   strftime(out, capacity, "%Y-%m-%dT%H:%M:%SZ", &utc);
}

static uint64_t ps_mebibytes(uint64_t bytes) {
   return bytes >> 20;
}

static void ps_journal_write_header(NSString *process, int pid, const char *file_name) {
   char model[64] = "";
   char cpu[128] = "";
   uint64_t memory = 0;
   int cores = 0;
   int translated = 0;
   size_t size = sizeof(model);

   sysctlbyname("hw.model", model, &size, NULL, 0);
   size = sizeof(cpu);
   sysctlbyname("machdep.cpu.brand_string", cpu, &size, NULL, 0);
   size = sizeof(memory);
   sysctlbyname("hw.memsize", &memory, &size, NULL, 0);
   size = sizeof(cores);
   sysctlbyname("hw.ncpu", &cores, &size, NULL, 0);
   size = sizeof(translated);
   sysctlbyname("sysctl.proc_translated", &translated, &size, NULL, 0);

   struct timeval boot = {};
   size = sizeof(boot);
   sysctlbyname("kern.boottime", &boot, &size, NULL, 0);
   long system_uptime = boot.tv_sec != 0 ? (long)(time(NULL) - boot.tv_sec) : -1;

#if defined(__x86_64__)
   const char *architecture = "x86_64";
#else
   const char *architecture = "arm64";
#endif

   NSString *roblox = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
   NSString *system_version = NSProcessInfo.processInfo.operatingSystemVersionString;
   char utc[32];
   char line[768];

   ps_utc_text(utc, sizeof(utc));
   snprintf(line, sizeof(line),
      "SESSION begin utc=%s pid=%d process=%s app_version=%s os=\"%s\" model=%s cpu=\"%s\" arch=%s "
      "cores=%d memory=%lluMiB translated=%d system_uptime=%lds log=%s",
      utc, pid, process.UTF8String, roblox != nil ? roblox.UTF8String : "unknown",
      system_version.UTF8String, model, cpu, architecture, cores,
      (unsigned long long)ps_mebibytes(memory), translated, system_uptime, file_name);
   ps_journal_append("session", line, ps_journal_elapsed());
}

static const char *ps_pressure_name(int level) {
   if (level >= 4) {
      return "critical";
   }

   return level >= 2 ? "warn" : "normal";
}

static const char *ps_thermal_name(NSProcessInfoThermalState state) {
   switch (state) {
      case NSProcessInfoThermalStateNominal: return "nominal";
      case NSProcessInfoThermalStateFair: return "fair";
      case NSProcessInfoThermalStateSerious: return "serious";
      case NSProcessInfoThermalStateCritical: return "critical";
   }

   return "unknown";
}

static void ps_journal_heartbeat(void) {
   @autoreleasepool {
      task_vm_info_data_t task = {};
      mach_msg_type_number_t task_count = TASK_VM_INFO_COUNT;
      uint64_t footprint = 0;

      if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&task, &task_count) == KERN_SUCCESS) {
         footprint = task.phys_footprint;
      }

      g_peak_footprint = footprint > g_peak_footprint ? footprint : g_peak_footprint;

      vm_size_t page_size = 0;
      host_page_size(mach_host_self(), &page_size);

      vm_statistics64_data_t memory = {};
      mach_msg_type_number_t memory_count = HOST_VM_INFO64_COUNT;
      uint64_t available = 0;
      uint64_t compressed = 0;

      if (host_statistics64(mach_host_self(), HOST_VM_INFO64, (host_info64_t)&memory, &memory_count) == KERN_SUCCESS) {
         available = ((uint64_t)memory.free_count + memory.inactive_count + memory.speculative_count) * page_size;
         compressed = (uint64_t)memory.compressor_page_count * page_size;
      }

      struct xsw_usage swap = {};
      size_t swap_size = sizeof(swap);
      uint64_t swap_used = sysctlbyname("vm.swapusage", &swap, &swap_size, NULL, 0) == 0 ? swap.xsu_used : 0;

      int pressure = 0;
      size_t pressure_size = sizeof(pressure);
      sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &pressure_size, NULL, 0);

      char utc[32];
      char line[512];

      ps_utc_text(utc, sizeof(utc));
      int length = snprintf(line, sizeof(line),
         "HEARTBEAT utc=%s footprint=%lluMiB peak=%lluMiB available=%lluMiB compressed=%lluMiB swap=%lluMiB "
         "pressure=%s thermal=%s",
         utc, (unsigned long long)ps_mebibytes(footprint), (unsigned long long)ps_mebibytes(g_peak_footprint),
         (unsigned long long)ps_mebibytes(available), (unsigned long long)ps_mebibytes(compressed),
         (unsigned long long)ps_mebibytes(swap_used), ps_pressure_name(pressure),
         ps_thermal_name(NSProcessInfo.processInfo.thermalState));

      for (int index = 0; index < g_heartbeat_source_count; index++) {
         char extra[160] = "";

         g_heartbeat_sources[index](extra, sizeof(extra));

         bool has_room = length > 0 && (size_t)length < sizeof(line) - 2;

         if (extra[0] != '\0' && has_room) {
            length += snprintf(line + length, sizeof(line) - (size_t)length, " %s", extra);
         }
      }

      ps_journal_append("heartbeat", line, ps_journal_elapsed());
   }
}

static void ps_journal_start_watchers(void) {
   uint64_t interval = ps_env_bytes("PS_SESSION_HEARTBEAT_SECONDS", kHeartbeatSeconds) * NSEC_PER_SEC;

   g_heartbeat_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, ps_diagnostics_queue());
   dispatch_source_set_timer(g_heartbeat_timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)interval), interval,
                             interval / 5);
   dispatch_source_set_event_handler(g_heartbeat_timer, ^{
      ps_journal_heartbeat();
   });
   dispatch_resume(g_heartbeat_timer);

   unsigned long levels = DISPATCH_MEMORYPRESSURE_NORMAL | DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL;

   g_pressure_source = dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0, levels, ps_diagnostics_queue());
   dispatch_source_set_event_handler(g_pressure_source, ^{
      unsigned long flags = dispatch_source_get_data(g_pressure_source);
      bool is_critical = (flags & DISPATCH_MEMORYPRESSURE_CRITICAL) != 0;
      bool is_warning = (flags & DISPATCH_MEMORYPRESSURE_WARN) != 0;
      char line[96];

      snprintf(line, sizeof(line), "MEMORY pressure=%s", is_critical ? "critical" : (is_warning ? "warn" : "normal"));
      ps_journal_append("memory", line, ps_journal_elapsed());
   });
   dispatch_resume(g_pressure_source);

   [NSNotificationCenter.defaultCenter
      addObserverForName:NSProcessInfoThermalStateDidChangeNotification
                  object:nil
                   queue:nil
              usingBlock:^(NSNotification *) {
                 char line[64];

                 snprintf(line, sizeof(line), "THERMAL state=%s",
                          ps_thermal_name(NSProcessInfo.processInfo.thermalState));
                 ps_diag_event("thermal", line);
              }];
}

static void ps_journal_open(NSString *process, int pid) {
   NSString *directory = ps_journal_directory();

   [NSFileManager.defaultManager createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil];
   ps_journal_prune(directory);

   g_journal_fd = open(g_session_path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600);

   if (g_journal_fd < 0) {
      return;
   }

   g_journal_soft_cap = ps_env_bytes("PS_SESSION_LOG_SOFT_CAP_BYTES", kJournalSoftCapBytes);
   g_journal_hard_cap = ps_env_bytes("PS_SESSION_LOG_HARD_CAP_BYTES", kJournalHardCapBytes);

   ps_journal_write_header(process, pid, g_session_name);
   ps_journal_start_watchers();
   ps_journal_sync(true);
}

static void ps_journal_end(void) {
   bool expected = false;

   if (!g_journal_ended.compare_exchange_strong(expected, true)) {
      return;
   }

   double elapsed = ps_journal_elapsed();

   if (elapsed < 0.0) {
      return;
   }

   void (^finish)(void) = ^{
      char line[64];

      snprintf(line, sizeof(line), "SESSION end clean after %.1fs", elapsed);
      ps_journal_append("session", line, elapsed);
      ps_journal_sync(true);
   };

   if (dispatch_get_specific(&g_diagnostics_queue_key) != NULL) {
      finish();

      return;
   }

   dispatch_sync(ps_diagnostics_queue(), finish);
}

void ps_diag_begin_session(const char *process_name) {
   static std::atomic<bool> begun{false};

   if (begun.exchange(true)) {
      return;
   }

   const char *switch_text = getenv("PS_SESSION_LOG");
   bool is_disabled = switch_text != NULL && strcmp(switch_text, "0") == 0;

   if (is_disabled) {
      return;
   }

   NSString *process = process_name != NULL ? [NSString stringWithUTF8String:process_name] : nil;
   NSCharacterSet *unsafe = [[NSCharacterSet alphanumericCharacterSet] invertedSet];
   NSString *safe_process = [[process componentsSeparatedByCharactersInSet:unsafe] componentsJoinedByString:@""];

   if (safe_process.length == 0) {
      safe_process = @"unknown";
   }

   int pid = getpid();
   time_t now = time(NULL);
   struct tm utc;
   char stamp[24];

   gmtime_r(&now, &utc);
   strftime(stamp, sizeof(stamp), "%Y%m%dT%H%M%SZ", &utc);
   snprintf(g_session_name, sizeof(g_session_name), "%s-%s-%d.log", stamp, safe_process.UTF8String, pid);
   snprintf(g_session_path, sizeof(g_session_path), "%s/%s", ps_journal_directory().fileSystemRepresentation, g_session_name);
   g_session_path_ready.store(true, std::memory_order_release);

   g_journal_epoch_ns.store(ps_now_ns());

   dispatch_async(ps_diagnostics_queue(), ^{
      ps_journal_open(safe_process, pid);
   });

   atexit(ps_journal_end);
   [NSNotificationCenter.defaultCenter addObserverForName:@"NSApplicationWillTerminateNotification"
                                                   object:nil
                                                    queue:nil
                                               usingBlock:^(NSNotification *) {
                                                  ps_journal_end();
                                               }];
}

void ps_diag_event(const char *tag, const char *line) {
   if (tag == NULL || line == NULL) {
      return;
   }

   double elapsed = ps_journal_elapsed();

   if (elapsed < 0.0) {
      return;
   }

   NSString *tag_copy = [NSString stringWithUTF8String:tag];
   NSString *line_copy = [NSString stringWithUTF8String:line];

   if (tag_copy == nil || line_copy == nil) {
      return;
   }

   dispatch_async(ps_diagnostics_queue(), ^{
      ps_journal_append(tag_copy.UTF8String, line_copy.UTF8String, elapsed);
   });
}

void ps_diag_add_heartbeat_source(PSHeartbeatSource source) {
   if (source == NULL) {
      return;
   }

   dispatch_async(ps_diagnostics_queue(), ^{
      if (g_heartbeat_source_count < kMaxHeartbeatSources) {
         g_heartbeat_sources[g_heartbeat_source_count++] = source;
      }
   });
}

void ps_diag_write(const char *path, const char *line) {
   if (path == NULL || line == NULL) {
      return;
   }

   NSString *path_copy = [NSString stringWithUTF8String:path];
   NSString *line_copy = [NSString stringWithUTF8String:line];

   if (path_copy == nil || line_copy == nil) {
      return;
   }

   double elapsed = ps_journal_elapsed();

   dispatch_async(ps_diagnostics_queue(), ^{
      bool has_journal = elapsed >= 0.0 && g_journal_fd >= 0;

      if (has_journal) {
         char tag[16];

         ps_tag_from_path(path_copy.UTF8String, tag, sizeof(tag));
         ps_journal_append(tag, line_copy.UTF8String, elapsed);
      }

      if (!has_journal || ps_channel_files_requested()) {
         ps_diagnostics_append(path_copy, line_copy);
      }
   });
}

void ps_diag_flush(void) {
   dispatch_queue_t queue = ps_diagnostics_queue();

   if (dispatch_get_specific(&g_diagnostics_queue_key) != NULL) {
      return;
   }

   dispatch_sync(queue, ^{
   });
}
