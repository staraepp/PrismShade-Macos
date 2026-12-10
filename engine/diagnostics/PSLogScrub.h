#pragma once

// Takes what identifies a person out of a diagnostic line before it is written: the account name
// and home folder, the Mac's host name, email and network addresses, the Roblox account's id and
// name, and the secrets a launch carries. The launcher applies the same rules to what it logs
// (launcher/src-tauri/src/log_scrub.rs) and both are held to the cases in
// tests/fixtures/log-scrub-cases.txt. Names are matched as ASCII; a byte of a longer UTF-8
// sequence counts as part of a word.

#include <algorithm>
#include <cctype>
#include <cstdlib>
#include <cstring>
#include <pwd.h>
#include <string>
#include <unistd.h>
#include <vector>

namespace ps_log_scrub {

struct Identity {
   std::string home;
   std::vector<std::string> people;
   std::vector<std::string> hosts;
};

// A shorter name would match inside ordinary words.
static const size_t kMinimumNameLength = 3;

struct SecretKey {
   const char *key;
   bool to_line_end;
};

// A key and whether its value runs to the end of the line, as `Authorization: Bearer <token>` does.
static const SecretKey kSecretKeys[] = {
   {"ticket=", false},
   {"token=", false},
   {"token: ", false},
   {"roblosecurity=", false},
   {"authorization: ", true},
};

// Fields that hold the signed-in Roblox account or the Mac's own identity. Each is followed by
// `=` or `:` and a value, optionally quoted, as in `userId=123` or `"username":"name"`.
static const char *const kFieldKeys[] = {
   "userid",
   "user_id",
   "username",
   "user_name",
   "displayname",
   "display_name",
   "alternatename",
   "modelname",
   "accountid",
   "characterappearanceid",
   "appearanceid",
   "serial number",
   "hardware uuid",
   "provisioning udid",
   "platform uuid",
};

// Folders under /Users and /Volumes that belong to the system, not to a person.
static const char *const kSharedUserFolders[] = {"Shared", "user", "Guest"};
static const char *const kSystemVolumes[] = {
   "Macintosh HD", "Macintosh HD - Data", "Data", "Preboot", "Recovery", "VM", "Update", "volume",
};

struct Span {
   size_t start;
   size_t end;
   const char *token;
};

inline unsigned char byte_at(const std::string &text, size_t index) {
   return static_cast<unsigned char>(text[index]);
}

inline bool ascii_digit(unsigned char byte) {
   return byte >= '0' && byte <= '9';
}

inline bool ascii_alpha(unsigned char byte) {
   return (byte >= 'a' && byte <= 'z') || (byte >= 'A' && byte <= 'Z');
}

inline bool ascii_alnum(unsigned char byte) {
   return ascii_digit(byte) || ascii_alpha(byte);
}

inline bool ascii_xdigit(unsigned char byte) {
   return ascii_digit(byte) || (byte >= 'a' && byte <= 'f') || (byte >= 'A' && byte <= 'F');
}

inline bool ascii_space(unsigned char byte) {
   return byte == ' ' || (byte >= '\t' && byte <= '\r');
}

inline unsigned char ascii_lower(unsigned char byte) {
   return (byte >= 'A' && byte <= 'Z') ? static_cast<unsigned char>(byte + ('a' - 'A')) : byte;
}

inline std::string lowered(const std::string &text) {
   std::string copy = text;

   for (char &character : copy) {
      character = static_cast<char>(ascii_lower(static_cast<unsigned char>(character)));
   }

   return copy;
}

inline bool is_word_byte(unsigned char byte) {
   return ascii_alnum(byte) || byte >= 0x80;
}

inline bool is_space_byte(unsigned char byte) {
   return ascii_space(byte);
}

inline bool ends_unquoted_value(char character) {
   unsigned char byte = static_cast<unsigned char>(character);

   return is_space_byte(byte) || std::strchr("\"'&;,)}]", character) != nullptr;
}

inline size_t find_value_end(const std::string &text, size_t from, bool to_line_end) {
   for (size_t at = from; at < text.size(); at += 1) {
      bool ends = to_line_end ? text[at] == '\n' : ends_unquoted_value(text[at]);

      if (ends) {
         return at;
      }
   }

   return text.size();
}

// Replaces what follows a ticket, token, cookie or authorization key with REDACTED.
inline std::string redact_secrets(const std::string &text) {
   const std::string lower = lowered(text);
   std::string redacted;
   size_t cursor = 0;

   while (cursor < text.size()) {
      size_t best_at = std::string::npos;
      size_t best_value_start = 0;
      bool best_to_line_end = false;

      for (const SecretKey &secret : kSecretKeys) {
         size_t at = lower.find(secret.key, cursor);
         bool is_earlier = at != std::string::npos && (best_at == std::string::npos || at < best_at);

         if (is_earlier) {
            best_at = at;
            best_value_start = at + std::strlen(secret.key);
            best_to_line_end = secret.to_line_end;
         }
      }

      if (best_at == std::string::npos) {
         redacted.append(text, cursor, std::string::npos);
         break;
      }

      // A ticket that is itself a JSON object holds quotes, commas and the account's fields, and a
      // quote ends no part of it.
      bool opens_an_object = best_value_start < text.size() && text[best_value_start] == '{';

      redacted.append(text, cursor, best_value_start - cursor);
      redacted.append("REDACTED");
      cursor = find_value_end(text, best_value_start, best_to_line_end || opens_an_object);
   }

   return redacted;
}

inline size_t skip_spaces(const std::string &text, size_t at) {
   while (at < text.size() && (text[at] == ' ' || text[at] == '\t')) {
      at += 1;
   }

   return at;
}

// An unquoted field value stops where the text around it goes on: a separator, a closing
// bracket, an escape or the next percent-encoded character.
inline bool ends_field_value(char character) {
   return ends_unquoted_value(character) || character == '\\' || character == '%';
}

// The length of a quote at `at`: `"`, `'`, `\"`, `\'` or `%22`; zero when there is none.
inline size_t quote_length(const std::string &text, size_t at) {
   if (at >= text.size()) {
      return 0;
   }

   char first = text[at];
   char second = at + 1 < text.size() ? text[at + 1] : '\0';
   char third = at + 2 < text.size() ? text[at + 2] : '\0';

   if (first == '"' || first == '\'') {
      return 1;
   }

   if (first == '\\' && (second == '"' || second == '\'')) {
      return 2;
   }

   if (first == '%' && second == '2' && third == '2') {
      return 3;
   }

   return 0;
}

// The length of `=`, `:`, `%3d` or `%3a` at `at`; zero when there is none.
inline size_t separator_length(const std::string &text, size_t at) {
   if (at >= text.size()) {
      return 0;
   }

   if (text[at] == '=' || text[at] == ':') {
      return 1;
   }

   char second = at + 1 < text.size() ? text[at + 1] : '\0';
   char third = at + 2 < text.size() ? text[at + 2] : '\0';
   bool is_escape = text[at] == '%' && second == '3' && (third == 'd' || third == 'D' || third == 'a' || third == 'A');

   return is_escape ? 3 : 0;
}

// Whether the byte at `at` follows `%` and two hexadecimal digits, as in `%26userId=1`.
inline bool follows_percent_escape(const std::string &text, size_t at) {
   if (at < 3 || text[at - 3] != '%') {
      return false;
   }

   auto is_hex = [](char character) {
      bool is_digit = character >= '0' && character <= '9';
      bool is_lower = character >= 'a' && character <= 'f';
      bool is_upper = character >= 'A' && character <= 'F';

      return is_digit || is_lower || is_upper;
   };

   return is_hex(text[at - 2]) && is_hex(text[at - 1]);
}

// Where the value of a field begins and ends, when `key_end` is followed by a separator. Roblox
// writes its account fields inside URLs and JSON that are written inside other JSON, so a quote
// may be `\"` or `%22` and a separator `%3a` or `%3d`.
inline bool field_value(const std::string &text, size_t key_end, size_t *value_start, size_t *value_end) {
   size_t at = skip_spaces(text, key_end);

   // "Serial Number (system): ..." names the scope in brackets before the colon.
   if (at < text.size() && text[at] == '(') {
      size_t close = text.find(')', at);

      if (close == std::string::npos) {
         return false;
      }

      at = skip_spaces(text, close + 1);
   }

   at += quote_length(text, at);
   at = skip_spaces(text, at);

   size_t separator = separator_length(text, at);

   if (separator == 0) {
      return false;
   }

   at = skip_spaces(text, at + separator);

   size_t opening = quote_length(text, at);

   if (opening > 0) {
      size_t start = at + opening;
      size_t end = text.size();

      if (opening == 1) {
         size_t close = text.find(text[at], start);

         end = close == std::string::npos ? text.size() : close;
      } else {
         size_t close = text.find_first_of("\\\"'%", start);

         end = close == std::string::npos ? text.size() : close;
      }

      *value_start = start;
      *value_end = end;

      return end > start;
   }

   size_t end = at;

   while (end < text.size() && !ends_field_value(text[end])) {
      end += 1;
   }

   *value_start = at;
   *value_end = end;

   return end > at;
}

// Replaces the value of an account or hardware field: `userId=123`, `"username": "name"`,
// `Serial Number (system): ABC`.
inline std::string redact_fields(const std::string &text) {
   const std::string lower = lowered(text);
   std::string redacted;
   size_t cursor = 0;

   while (cursor < text.size()) {
      size_t best_key_start = std::string::npos;
      size_t best_value_start = 0;
      size_t best_value_end = 0;

      for (const char *key : kFieldKeys) {
         size_t key_length = std::strlen(key);
         size_t from = cursor;

         for (size_t at = lower.find(key, from); at != std::string::npos; at = lower.find(key, from)) {
            size_t key_end = at + key_length;
            bool starts_a_word = at == 0 || !ascii_alnum(byte_at(text, at - 1)) || follows_percent_escape(text, at);
            size_t value_start = 0;
            size_t value_end = 0;

            if (starts_a_word && field_value(text, key_end, &value_start, &value_end)) {
               bool is_earlier = best_key_start == std::string::npos || at < best_key_start;

               if (is_earlier) {
                  best_key_start = at;
                  best_value_start = value_start;
                  best_value_end = value_end;
               }

               break;
            }

            from = key_end;
         }
      }

      if (best_key_start == std::string::npos) {
         redacted.append(text, cursor, std::string::npos);
         break;
      }

      redacted.append(text, cursor, best_value_start - cursor);
      redacted.append("REDACTED");
      cursor = best_value_end;
   }

   return redacted;
}

// The home folder written as `~`, where the folder ends at a path separator or a non-name character.
inline std::string replace_home(const std::string &text, const std::string &home) {
   bool has_home = home.size() > 1 && home[0] == '/';

   if (!has_home) {
      return text;
   }

   std::string replaced;
   size_t cursor = 0;

   for (size_t start = text.find(home, cursor); start != std::string::npos; start = text.find(home, cursor)) {
      size_t end = start + home.size();
      bool continues_a_name = end < text.size() &&
                              (ascii_alnum(byte_at(text, end)) || text[end] == '_' || text[end] == '-' ||
                               byte_at(text, end) >= 0x80);

      replaced.append(text, cursor, start - cursor);
      replaced.append(continues_a_name ? home : std::string("~"));
      cursor = end;
   }

   replaced.append(text, cursor, std::string::npos);

   return replaced;
}

// A folder name ends at the next `/`. Volume names hold spaces, so a name is read to the slash
// when one comes before the line or the quote ends, and to the next space otherwise.
inline size_t folder_name_end(const std::string &text, size_t start) {
   size_t line_end = text.find_first_of("\n\"'", start);

   if (line_end == std::string::npos) {
      line_end = text.size();
   }

   size_t slash = text.find('/', start);

   if (slash != std::string::npos && slash < line_end) {
      return slash;
   }

   size_t end = start;

   while (end < text.size() && !is_space_byte(byte_at(text, end)) && std::strchr(":,;)]}\"'", text[end]) == nullptr) {
      end += 1;
   }

   return end;
}

template <size_t Count>
inline bool is_one_of(const std::string &name, const char *const (&names)[Count]) {
   for (const char *candidate : names) {
      if (name == candidate) {
         return true;
      }
   }

   return false;
}

inline std::string replace_folder_names(const std::string &text, const std::string &prefix, bool is_volume) {
   std::string replaced;
   size_t cursor = 0;

   for (size_t at = text.find(prefix, cursor); at != std::string::npos; at = text.find(prefix, cursor)) {
      size_t name_start = at + prefix.size();
      size_t name_end = folder_name_end(text, name_start);
      std::string name = text.substr(name_start, name_end - name_start);
      bool is_kept = name.empty() || (is_volume ? is_one_of(name, kSystemVolumes) : is_one_of(name, kSharedUserFolders));

      replaced.append(text, cursor, name_start - cursor);
      replaced.append(is_kept ? name : std::string(is_volume ? "volume" : "user"));
      cursor = name_end;
   }

   replaced.append(text, cursor, std::string::npos);

   return replaced;
}

// Any other account's folder and any volume with a name of its own.
inline std::string generalize_folders(const std::string &text) {
   return replace_folder_names(replace_folder_names(text, "/Users/", false), "/Volumes/", true);
}

// Every whole-word, case-insensitive occurrence of `name` becomes `token`.
inline std::string replace_name(const std::string &text, const std::string &name, const char *token) {
   const std::string lower = lowered(text);
   const std::string needle = lowered(name);
   std::string replaced;
   size_t cursor = 0;

   for (size_t start = lower.find(needle, cursor); start != std::string::npos; start = lower.find(needle, cursor)) {
      size_t end = start + needle.size();
      bool before_is_word = start > 0 && is_word_byte(byte_at(text, start - 1));
      bool after_is_word = end < text.size() && is_word_byte(byte_at(text, end));

      replaced.append(text, cursor, start - cursor);

      if (before_is_word || after_is_word) {
         replaced.append(text, start, end - start);
      } else {
         replaced.append(token);
      }

      cursor = end;
   }

   replaced.append(text, cursor, std::string::npos);

   return replaced;
}

inline std::string replace_names(const std::string &text, const std::vector<std::string> &names, const char *token) {
   std::string current = text;

   for (const std::string &name : names) {
      current = replace_name(current, name, token);
   }

   return current;
}

inline bool is_local_part(unsigned char byte) {
   return ascii_alnum(byte) || byte == '.' || byte == '_' || byte == '%' || byte == '+' || byte == '-';
}

inline bool is_domain_part(unsigned char byte) {
   return ascii_alnum(byte) || byte == '.' || byte == '-';
}

inline void add_email_spans(const std::string &text, std::vector<Span> *spans) {
   for (size_t at = text.find('@'); at != std::string::npos; at = text.find('@', at + 1)) {
      size_t start = at;

      while (start > 0 && is_local_part(byte_at(text, start - 1))) {
         start -= 1;
      }

      size_t end = at + 1;

      while (end < text.size() && is_domain_part(byte_at(text, end))) {
         end += 1;
      }

      while (end > at + 1 && (text[end - 1] == '.' || text[end - 1] == '-')) {
         end -= 1;
      }

      const std::string domain = text.substr(at + 1, end - at - 1);
      size_t last_dot = domain.rfind('.');
      const std::string last_label = last_dot == std::string::npos ? domain : domain.substr(last_dot + 1);
      size_t first_dot = domain.find('.');
      const std::string first_label = first_dot == std::string::npos ? domain : domain.substr(0, first_dot);
      bool has_local_part = start < at;
      bool last_label_is_letters = std::all_of(last_label.begin(), last_label.end(), [](char character) {
         return ascii_alpha(static_cast<unsigned char>(character));
      });
      bool has_domain = last_dot != std::string::npos && last_label.size() >= 2 && last_label_is_letters;
      // "icon@2x.png" names a resolution, not a mailbox.
      bool is_resolution = first_label.size() >= 2 && first_label.back() == 'x' &&
                           std::all_of(first_label.begin(), first_label.end() - 1, [](char character) {
                              return ascii_digit(static_cast<unsigned char>(character));
                           });

      // "Vibrance@Vibrance.fx" names a technique and its effect file, not a mailbox.
      std::string lower_label = last_label;
      std::transform(lower_label.begin(), lower_label.end(), lower_label.begin(), [](char character) {
         return static_cast<char>(std::tolower(static_cast<unsigned char>(character)));
      });
      bool is_effect_file = lower_label == "fx" || lower_label == "fxh";

      if (has_local_part && has_domain && !is_resolution && !is_effect_file) {
         spans->push_back({start, end, "EMAIL"});
      }
   }
}

inline bool is_digit_at(const std::string &text, size_t index) {
   return index < text.size() && ascii_digit(byte_at(text, index));
}

// The end of a dotted quad that starts at `start`, when the digits there form one that stands alone.
inline bool read_ipv4(const std::string &text, size_t start, size_t *end_out) {
   size_t at = start;

   for (int group = 0; group < 4; group += 1) {
      size_t digits_start = at;

      while (is_digit_at(text, at) && at - digits_start < 3) {
         at += 1;
      }

      if (at == digits_start) {
         return false;
      }

      int value = 0;

      for (size_t digit = digits_start; digit < at; digit += 1) {
         value = value * 10 + (text[digit] - '0');
      }

      if (value > 255) {
         return false;
      }

      if (group < 3) {
         if (at >= text.size() || text[at] != '.') {
            return false;
         }

         at += 1;
      }
   }

   bool continues_a_number = is_digit_at(text, at) || (at < text.size() && text[at] == '.' && is_digit_at(text, at + 1));

   if (continues_a_number) {
      return false;
   }

   *end_out = at;

   return true;
}

inline void add_ipv4_spans(const std::string &text, std::vector<Span> *spans) {
   size_t at = 0;

   while (at < text.size()) {
      bool follows_a_number = at > 0 && (is_digit_at(text, at - 1) || (text[at - 1] == '.' && at >= 2 && is_digit_at(text, at - 2)));
      bool begins_a_number = is_digit_at(text, at) && !follows_a_number;

      if (!begins_a_number) {
         at += 1;
         continue;
      }

      size_t end = 0;

      if (read_ipv4(text, at, &end)) {
         spans->push_back({at, end, "IP"});
         at = end;
      } else {
         while (is_digit_at(text, at)) {
            at += 1;
         }
      }
   }
}

inline void add_mac_spans(const std::string &text, std::vector<Span> *spans) {
   const size_t length = 17;
   size_t at = 0;

   while (at + length <= text.size()) {
      char separator = text[at + 2];
      bool shaped = separator == ':' || separator == '-';

      for (size_t group = 0; group < 6 && shaped; group += 1) {
         bool pair_is_hex = ascii_xdigit(byte_at(text, at + group * 3)) &&
                            ascii_xdigit(byte_at(text, at + group * 3 + 1));
         bool separator_follows = group == 5 || text[at + group * 3 + 2] == separator;

         shaped = pair_is_hex && separator_follows;
      }

      bool starts_alone = at == 0 || !(ascii_xdigit(byte_at(text, at - 1)) || text[at - 1] == separator);
      bool ends_alone = at + length >= text.size() ||
                        !(ascii_xdigit(byte_at(text, at + length)) || text[at + length] == separator);

      if (shaped && starts_alone && ends_alone) {
         spans->push_back({at, at + length, "MAC"});
         at += length;
      } else {
         at += 1;
      }
   }
}

// Email addresses, IPv4 addresses and hardware (MAC) addresses.
inline std::string redact_addresses(const std::string &text) {
   std::vector<Span> spans;

   add_email_spans(text, &spans);
   add_ipv4_spans(text, &spans);
   add_mac_spans(text, &spans);
   std::stable_sort(spans.begin(), spans.end(), [](const Span &left, const Span &right) { return left.start < right.start; });

   std::string replaced;
   size_t cursor = 0;

   for (const Span &span : spans) {
      if (span.start < cursor) {
         continue;
      }

      replaced.append(text, cursor, span.start - cursor);
      replaced.append(span.token);
      cursor = span.end;
   }

   replaced.append(text, cursor, std::string::npos);

   return replaced;
}

inline std::string trimmed(const std::string &text) {
   size_t first = 0;
   size_t last = text.size();

   while (first < last && is_space_byte(byte_at(text, first))) {
      first += 1;
   }

   while (last > first && is_space_byte(byte_at(text, last - 1))) {
      last -= 1;
   }

   return text.substr(first, last - first);
}

// Names long enough to match safely, the longest first so a short one inside it cannot leave
// the rest behind.
inline std::vector<std::string> usable_names(const std::vector<std::string> &names) {
   std::vector<std::string> usable;

   for (const std::string &name : names) {
      std::string clean = trimmed(name);

      if (clean.size() >= kMinimumNameLength) {
         usable.push_back(clean);
      }
   }

   std::stable_sort(usable.begin(), usable.end(), [](const std::string &left, const std::string &right) {
      return left.size() > right.size();
   });

   return usable;
}

inline Identity make_identity(const std::string &home, const std::vector<std::string> &people,
                              const std::vector<std::string> &hosts) {
   std::string trimmed_home = home;

   while (trimmed_home.size() > 1 && trimmed_home.back() == '/') {
      trimmed_home.pop_back();
   }

   return {trimmed_home, usable_names(people), usable_names(hosts)};
}

inline std::string scrub(const std::string &text, const Identity &identity) {
   // The fields come first, as in the launcher's copy of these rules, where a ticket's account
   // fields teach the rest of the text who to hide.
   const std::string fields_removed = redact_fields(text);
   const std::string secrets_removed = redact_secrets(fields_removed);
   const std::string home_replaced = replace_home(secrets_removed, identity.home);
   const std::string folders_generalized = generalize_folders(home_replaced);
   const std::string hosts_replaced = replace_names(folders_generalized, identity.hosts, "host");
   const std::string people_replaced = replace_names(hosts_replaced, identity.people, "user");

   return redact_addresses(people_replaced);
}

// A word of a full name shorter than this is too common to hide on its own.
static const size_t kMinimumNamePartLength = 4;

// The words of a full name long enough to be told apart from ordinary words. A device called
// "Pat's iPhone" reaches a log without the full name in it.
inline std::vector<std::string> name_parts(const std::string &full_name) {
   std::vector<std::string> parts;
   std::string word;
   size_t characters = 0;

   auto finish = [&] {
      if (characters >= kMinimumNamePartLength) {
         parts.push_back(word);
      }

      word.clear();
      characters = 0;
   };

   for (char character : full_name) {
      unsigned char byte = static_cast<unsigned char>(character);

      if (!is_word_byte(byte)) {
         finish();

         continue;
      }

      word.push_back(character);

      // A continuation byte of a multibyte character is not a character of its own.
      bool is_continuation = byte >= 0x80 && byte < 0xC0;

      characters += is_continuation ? 0 : 1;
   }

   finish();

   return parts;
}

// This Mac's account and host names, read once. Nothing here starts a process or waits on the
// network, since it runs inside Roblox.
inline const Identity &identity_of_this_mac() {
   static const Identity identity = [] {
      std::vector<std::string> people;
      std::vector<std::string> hosts;
      const char *home_environment = std::getenv("HOME");
      std::string home = home_environment != nullptr ? home_environment : "";
      struct passwd *entry = getpwuid(getuid());

      if (entry != nullptr) {
         people.push_back(entry->pw_name != nullptr ? entry->pw_name : "");

         // The first field of the comment is the full name; its words are names too.
         std::string comment = entry->pw_gecos != nullptr ? entry->pw_gecos : "";
         std::string full_name = comment.substr(0, comment.find(','));

         for (const std::string &part : name_parts(full_name)) {
            people.push_back(part);
         }

         people.push_back(full_name);

         if (home.empty() && entry->pw_dir != nullptr) {
            home = entry->pw_dir;
         }
      }

      const char *user_environment = std::getenv("USER");

      if (user_environment != nullptr) {
         people.push_back(user_environment);
      }

      char host[256] = "";

      if (gethostname(host, sizeof(host) - 1) == 0) {
         std::string name = host;
         const std::string local = ".local";
         bool ends_local = name.size() > local.size() && name.compare(name.size() - local.size(), local.size(), local) == 0;

         hosts.push_back(ends_local ? name.substr(0, name.size() - local.size()) : name);
         hosts.push_back(name);
      }

      return make_identity(home, people, hosts);
   }();

   return identity;
}

}  // namespace ps_log_scrub
