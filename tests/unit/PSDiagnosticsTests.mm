#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <sstream>
#include <string>
#include <thread>
#include <unistd.h>
#include <vector>

#include "PSDiagnostics.h"
#include "PSLogScrub.h"

namespace fs = std::filesystem;

static int g_failures = 0;

static void expect(bool condition, const char *message) {
   if (condition) {
      return;
   }

   std::fprintf(stderr, "FAIL: %s\n", message);
   g_failures++;
}

static std::string read_file(const fs::path &path) {
   std::ifstream stream(path);
   std::stringstream text;

   text << stream.rdbuf();

   return text.str();
}

static bool contains(const std::string &text, const char *needle) {
   return text.find(needle) != std::string::npos;
}

static bool contains(const std::string &text, const std::string &needle) {
   return text.find(needle) != std::string::npos;
}

static void heartbeat_frames(char *out, size_t capacity) {
   std::snprintf(out, capacity, "frames=42");
}

// Each scenario runs in a child process of this program: a session can only begin once per
// process, and the exit scenarios need a real exit.

static int run_child_scenario(const std::string &scenario, const fs::path &work) {
   const std::string log_file = (work / "prismshade_scene.txt").string();

   if (scenario == "before-session") {
      ps_diag_event("early", "this must not create a journal");
      ps_diag_flush();

      return 0;
   }

   ps_diag_begin_session("RobloxPlayer");

   if (scenario == "lines") {
      ps_diag_add_heartbeat_source(heartbeat_frames);
      ps_diag_write(log_file.c_str(), "first line");
      ps_diag_write((work / "prismshade_depth.txt").string().c_str(), "depth line");
      ps_diag_event("custom", "journal only line");
      ps_diag_flush();
      std::this_thread::sleep_for(std::chrono::milliseconds(2600));
      ps_diag_flush();

      return 0;
   }

   if (scenario == "caps") {
      for (int index = 0; index < 400; index++) {
         char line[96];

         std::snprintf(line, sizeof(line), "plain line number %d with some padding to take room", index);
         ps_diag_write(log_file.c_str(), line);
      }

      ps_diag_write(log_file.c_str(), "FAULT after the soft cap");
      ps_diag_flush();

      for (int index = 0; index < 600; index++) {
         ps_diag_write(log_file.c_str(), "FAULT filler line that is important enough to pass the soft cap");
      }

      ps_diag_flush();

      return 0;
   }

   if (scenario == "identity") {
      // HOME and USER are set by the test, so the lines name a person this Mac does not have.
      ps_diag_write(log_file.c_str(), "config at /Users/testperson/Library/Application Support/PrismShade/config.ini");
      ps_diag_write(log_file.c_str(), "signed in as testperson, mail testperson@example.com from 10.1.2.3");
      ps_diag_write(log_file.c_str(), "FAULT sample at /Users/testperson/Movies userId=424242");
      ps_diag_event("custom", "token=SECRETVALUE kept out");
      ps_diag_flush();

      return 0;
   }

   if (scenario == "faults") {
      for (int index = 0; index < 3000; index++) {
         ps_diag_write(log_file.c_str(), "FAULT the same failure over and over again so the global log fills up");
      }

      ps_diag_write(log_file.c_str(), "GUARD one more after the budget");
      ps_diag_flush();

      return 0;
   }

   if (scenario == "abrupt-exit") {
      ps_diag_write(log_file.c_str(), "written before the abrupt exit");
      ps_diag_flush();
      _exit(0);
   }

   if (scenario == "clean-exit") {
      ps_diag_write(log_file.c_str(), "written before the clean exit");

      return 0;
   }

   if (scenario == "flushed") {
      ps_diag_write(log_file.c_str(), "written and flushed");
      ps_diag_flush();

      return 0;
   }

   return 2;
}

static int run_scenario(const char *program, const std::string &scenario, const fs::path &journals,
                        const std::string &extra_environment) {
   const fs::path work = journals.parent_path();
   std::string command = "PS_LOG_DIRECTORY='" + journals.string() + "' PS_SESSION_HEARTBEAT_SECONDS=1 " +
                         extra_environment + " '" + program + "' --child " + scenario + " '" + work.string() + "'";

   return std::system(command.c_str());
}

static fs::path fresh_work_folder(const char *name) {
   fs::path work = fs::temp_directory_path() / (std::string("prismshade-diag-tests-") + name + "-" + std::to_string(getpid()));

   fs::remove_all(work);
   fs::create_directories(work);

   return work;
}

static std::vector<fs::path> journals_in(const fs::path &folder) {
   std::vector<fs::path> found;

   if (!fs::exists(folder)) {
      return found;
   }

   for (const fs::directory_entry &entry : fs::directory_iterator(folder)) {
      if (entry.path().extension() == ".log") {
         found.push_back(entry.path());
      }
   }

   return found;
}

static void test_lines_are_mirrored_and_the_heartbeat_runs(const char *program) {
   fs::path work = fresh_work_folder("lines");
   fs::path journals = work / "Sessions";

   expect(run_scenario(program, "lines", journals, "PS_DIAG_CHANNEL_FILES=1") == 0, "the lines scenario exits normally");

   std::vector<fs::path> found = journals_in(journals);

   expect(found.size() == 1, "one session writes one journal");

   if (found.size() != 1) {
      return;
   }

   std::string journal = read_file(found[0]);

   expect(found[0].filename().string().find("-RobloxPlayer-") != std::string::npos, "the file name carries the process");
   expect(contains(journal, "SESSION begin utc="), "the journal starts with the session line");
   expect(contains(journal, "process=RobloxPlayer"), "the session line names the process");
   expect(contains(journal, "memory="), "the session line names the memory");
   expect(contains(journal, "scene      first line"), "a /tmp line is mirrored with its tag");
   expect(contains(journal, "depth      depth line"), "another file gets its own tag");
   expect(contains(journal, "custom     journal only line"), "an event reaches the journal");
   expect(contains(journal, "HEARTBEAT utc="), "the heartbeat runs");
   expect(contains(journal, "footprint="), "the heartbeat reports memory");
   expect(contains(journal, "pressure="), "the heartbeat reports memory pressure");
   expect(contains(journal, "frames=42"), "a heartbeat source adds its text");
   expect(contains(journal, "SESSION end clean"), "a normal exit writes the end line");
   expect(journal.find("+") == 0, "every line starts with the elapsed seconds");

   std::string plain = read_file(work / "prismshade_scene.txt");

   expect(plain == "first line\n", "the /tmp style file keeps its plain format when a developer asks for it");
   expect(!contains(read_file(work / "prismshade_depth.txt"), "journal only"), "events stay out of the plain files");

   fs::remove_all(work);
}

static void test_a_session_writes_no_channel_files_by_default(const char *program) {
   fs::path work = fresh_work_folder("nochannel");
   fs::path journals = work / "Sessions";

   expect(run_scenario(program, "lines", journals, "") == 0, "the lines scenario exits normally");

   std::vector<fs::path> found = journals_in(journals);

   expect(found.size() == 1, "a session writes one session log");
   expect(!fs::exists(work / "prismshade_scene.txt"), "no per-channel file is written next to the session log");
   expect(!fs::exists(work / "prismshade_depth.txt"), "another channel writes none either");

   if (found.size() == 1) {
      std::string journal = read_file(found[0]);

      expect(contains(journal, "scene      first line"), "the line is in the session log with its channel");
      expect(contains(journal, "depth      depth line"), "so is the other channel");
   }

   fs::remove_all(work);
}

static void test_the_session_log_names_itself_in_the_global_log(const char *program) {
   fs::path work = fresh_work_folder("global");
   fs::path journals = work / "Sessions";

   expect(run_scenario(program, "lines", journals, "") == 0, "the lines scenario exits normally");

   std::vector<fs::path> found = journals_in(journals);
   std::string global = read_file(work / "global.log");

   expect(found.size() == 1, "one session log");
   expect(contains(global, " runtime  pid="), "a global line says which source wrote it");
   expect(contains(global, "SESSION begin utc="), "the session start is in the global log");
   expect(found.size() == 1 && contains(global, "log=" + found[0].filename().string()), "it names the session log file");
   expect(contains(global, "SESSION end clean"), "the clean end is in the global log");
   expect(!contains(global, "HEARTBEAT"), "heartbeats stay in the session log");
   expect(!contains(global, "first line"), "ordinary lines stay in the session log");

   fs::remove_all(work);
}

static void test_a_failure_line_reaches_the_global_log(const char *program) {
   fs::path work = fresh_work_folder("incident");
   fs::path journals = work / "Sessions";

   expect(run_scenario(program, "caps", journals, "") == 0, "the caps scenario exits normally");
   expect(contains(read_file(work / "global.log"), "FAULT after the soft cap"), "a failure line is copied to the global log");
   expect(!contains(read_file(work / "global.log"), "plain line number"), "ordinary lines are not");

   fs::remove_all(work);
}

static void test_the_global_log_keeps_the_session_end_when_failures_flood_it(const char *program) {
   fs::path work = fresh_work_folder("flood");
   fs::path journals = work / "Sessions";

   expect(run_scenario(program, "faults", journals, "") == 0, "the faults scenario exits normally");

   std::string global = read_file(work / "global.log");
   size_t faults = 0;

   for (size_t at = global.find("the same failure"); at != std::string::npos; at = global.find("the same failure", at + 1)) {
      faults += 1;
   }

   expect(faults > 100 && faults < 2500, "the failure lines are limited by a budget");
   expect(contains(global, "global budget for this process reached"), "the log says it stopped copying");
   expect(!contains(global, "one more after the budget"), "later failure lines stay in the session log");
   expect(contains(global, "SESSION end clean"), "the end of the session is still recorded");
   expect(fs::file_size(work / "global.log") < 200 * 1024, "the global log stays small");

   fs::remove_all(work);
}

static void test_nothing_that_identifies_a_person_is_written(const char *program) {
   fs::path work = fresh_work_folder("identity");
   fs::path journals = work / "Sessions";

   expect(run_scenario(program, "identity", journals, "HOME=/Users/testperson USER=testperson PS_DIAG_CHANNEL_FILES=1") == 0,
          "the identity scenario exits normally");

   std::vector<fs::path> found = journals_in(journals);
   std::string global = read_file(work / "global.log");
   std::string plain = read_file(work / "prismshade_scene.txt");

   expect(found.size() == 1, "one session log");

   if (found.size() == 1) {
      std::string journal = read_file(found[0]);

      expect(contains(journal, "config at ~/Library/Application Support/PrismShade/config.ini"), "the home folder is written as ~");
      expect(contains(journal, "signed in as user, mail EMAIL from IP"), "the name, the email and the address are removed");
      expect(contains(journal, "userId=REDACTED"), "the account id is removed");
      expect(contains(journal, "token=REDACTED kept out"), "a login secret is removed");
      expect(!contains(journal, "testperson"), "the account name is nowhere in the session log");
      expect(!contains(journal, "424242") && !contains(journal, "SECRETVALUE"), "neither are the id or the secret");
   }

   expect(contains(global, "FAULT sample at ~/Movies userId=REDACTED"), "the global log has the same line, cleaned");
   expect(!contains(global, "testperson"), "the account name is nowhere in the global log");
   expect(contains(plain, "config at ~/Library") && !contains(plain, "testperson"), "a developer's per-channel file is cleaned too");

   fs::remove_all(work);
}

// The cases in tests/fixtures/log-scrub-cases.txt are also run by the launcher's tests, so the
// two sets of rules stay the same.
static std::vector<std::string> split_names(const std::string &text) {
   std::vector<std::string> parts;
   size_t start = 0;

   while (start <= text.size()) {
      size_t end = text.find('|', start);

      if (end == std::string::npos) {
         end = text.size();
      }

      if (end > start) {
         parts.push_back(text.substr(start, end - start));
      }

      start = end + 1;
   }

   return parts;
}

static void test_the_shared_scrub_cases(void) {
   std::ifstream cases(fs::path(PS_FIXTURES_DIRECTORY) / "log-scrub-cases.txt");
   std::string line;
   std::string home;
   std::vector<std::string> people;
   std::vector<std::string> hosts;
   int checked = 0;

   expect(cases.good(), "the shared scrub cases can be read");

   while (std::getline(cases, line)) {
      if (line.empty() || line[0] == '#') {
         continue;
      }

      size_t tab = line.find('\t');

      if (tab == std::string::npos) {
         size_t equals = line.find('=');

         if (equals == std::string::npos) {
            continue;
         }

         std::string key = line.substr(0, equals);
         std::string value = line.substr(equals + 1);

         if (key == "home") {
            home = value;
         } else if (key == "people") {
            people = split_names(value);
         } else if (key == "hosts") {
            hosts = split_names(value);
         }

         continue;
      }

      std::string input = line.substr(0, tab);
      std::string expected = line.substr(tab + 1);
      std::string actual = ps_log_scrub::scrub(input, ps_log_scrub::make_identity(home, people, hosts));

      checked += 1;

      if (actual != expected) {
         std::fprintf(stderr, "scrub case failed\n  input:    %s\n  actual:   %s\n  expected: %s\n", input.c_str(), actual.c_str(), expected.c_str());
         expect(false, "a shared scrub case comes out as written");
      }
   }

   expect(checked >= 50, "the shared scrub cases were read");
}

static void test_the_words_of_a_full_name_are_names_too(void) {
   std::vector<std::string> parts = ps_log_scrub::name_parts("Corin De Marlow Ashby");
   std::vector<std::string> expected = {"Corin", "Marlow", "Ashby"};

   expect(parts == expected, "the long words of a full name are its parts");
   expect(ps_log_scrub::name_parts("Pat Lee").empty(), "a short word is too common to hide");

   std::vector<std::string> people = ps_log_scrub::name_parts("Corin De Marlow Ashby");

   people.push_back("Corin De Marlow Ashby");

   std::string clean = ps_log_scrub::scrub("InputDevice 1: corin's iPhone Microphone([f56fc09a]) 48000/1/4", ps_log_scrub::make_identity("/Users/corin", people, {}));

   expect(clean == "InputDevice 1: user's iPhone Microphone([f56fc09a]) 48000/1/4", "a device named after a person loses the name");
}

static void test_nothing_is_written_before_a_session(const char *program) {
   fs::path work = fresh_work_folder("before");
   fs::path journals = work / "Sessions";

   expect(run_scenario(program, "before-session", journals, "") == 0, "the early scenario exits normally");
   expect(!fs::exists(journals), "an event before the session creates nothing");

   fs::remove_all(work);
}

static void test_the_journal_can_be_turned_off(const char *program) {
   fs::path work = fresh_work_folder("off");
   fs::path journals = work / "Sessions";

   expect(run_scenario(program, "flushed", journals, "PS_SESSION_LOG=0") == 0, "the switched off scenario exits normally");
   expect(journals_in(journals).empty(), "PS_SESSION_LOG=0 writes no journal");
   expect(read_file(work / "prismshade_scene.txt") == "written and flushed\n", "the /tmp style file is still written");

   fs::remove_all(work);
}

static void test_an_abrupt_exit_leaves_no_end_line(const char *program) {
   fs::path work = fresh_work_folder("abrupt");
   fs::path journals = work / "Sessions";

   expect(run_scenario(program, "abrupt-exit", journals, "") == 0, "the abrupt scenario exits");

   std::vector<fs::path> found = journals_in(journals);

   expect(found.size() == 1, "an abrupt exit still leaves a journal");

   if (found.size() == 1) {
      std::string journal = read_file(found[0]);

      expect(contains(journal, "written before the abrupt exit"), "lines flushed before the exit are on disk");
      expect(!contains(journal, "SESSION end clean"), "no end line means the session did not end normally");
   }

   fs::remove_all(work);
}

static void test_only_the_newest_journals_are_kept(const char *program) {
   fs::path work = fresh_work_folder("retention");
   fs::path journals = work / "Sessions";

   fs::create_directories(journals);

   for (int index = 0; index < 35; index++) {
      char name[64];

      std::snprintf(name, sizeof(name), "2020010%dT000000Z-RobloxPlayer-%d.log", index % 10, index);
      std::ofstream(journals / name) << "old\n";
   }

   std::ofstream(journals / "keep-me.txt") << "not a journal\n";

   expect(run_scenario(program, "clean-exit", journals, "") == 0, "the retention scenario exits normally");

   std::vector<fs::path> found = journals_in(journals);

   expect(found.size() == 30, "the newest 30 journals are kept, the new one included");
   expect(fs::exists(journals / "keep-me.txt"), "files that are not journals are left alone");

   fs::remove_all(work);
}

static void test_a_full_journal_stops_but_failures_go_on(const char *program) {
   fs::path work = fresh_work_folder("caps");
   fs::path journals = work / "Sessions";

   expect(run_scenario(program, "caps", journals, "PS_SESSION_LOG_SOFT_CAP_BYTES=4000 PS_SESSION_LOG_HARD_CAP_BYTES=20000") == 0,
          "the caps scenario exits normally");

   std::vector<fs::path> found = journals_in(journals);

   expect(found.size() == 1, "the caps scenario writes one journal");

   if (found.size() == 1) {
      std::string journal = read_file(found[0]);
      uintmax_t size = fs::file_size(found[0]);

      expect(contains(journal, "JOURNAL size cap reached"), "passing the soft cap is noted");
      expect(!contains(journal, "plain line number 399"), "plain lines stop after the soft cap");
      expect(contains(journal, "FAULT after the soft cap"), "failure lines still pass the soft cap");
      expect(contains(journal, "JOURNAL full"), "the hard cap ends the file");
      expect(size < 20000 + 1024, "the file stays near the hard cap");
   }

   fs::remove_all(work);
}

int main(int argc, char **argv) {
   if (argc >= 4 && std::strcmp(argv[1], "--child") == 0) {
      return run_child_scenario(argv[2], argv[3]);
   }

   test_the_shared_scrub_cases();
   test_the_words_of_a_full_name_are_names_too();
   test_lines_are_mirrored_and_the_heartbeat_runs(argv[0]);
   test_a_session_writes_no_channel_files_by_default(argv[0]);
   test_the_session_log_names_itself_in_the_global_log(argv[0]);
   test_a_failure_line_reaches_the_global_log(argv[0]);
   test_the_global_log_keeps_the_session_end_when_failures_flood_it(argv[0]);
   test_nothing_that_identifies_a_person_is_written(argv[0]);
   test_nothing_is_written_before_a_session(argv[0]);
   test_the_journal_can_be_turned_off(argv[0]);
   test_an_abrupt_exit_leaves_no_end_line(argv[0]);
   test_only_the_newest_journals_are_kept(argv[0]);
   test_a_full_journal_stops_but_failures_go_on(argv[0]);

   if (g_failures != 0) {
      std::fprintf(stderr, "%d diagnostics test(s) failed\n", g_failures);

      return 1;
   }

   std::printf("PrismShade diagnostics tests passed\n");

   return 0;
}
