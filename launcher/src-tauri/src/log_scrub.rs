//! Takes what identifies a person out of diagnostic text before it is written or shared: the
//! account name and home folder, the Mac's host name, email and network addresses, the Roblox
//! account's id and name, and the secrets a launch carries. The runtime applies the same rules to
//! the lines it logs (`engine/diagnostics/PSLogScrub.h`), and both are held to the cases in
//! `tests/fixtures/log-scrub-cases.txt`.
//!
//! The launcher adds one thing the runtime does not need: Roblox's own text names the signed-in
//! account in ways no fixed rule can list, such as `Workspace.<name>.PlayerGui`. A name found in a
//! `username` or `displayName` field, or after `Players.`, is remembered and replaced wherever it
//! appears in that text and in what follows (`Memory`).

use std::process::Command;
use std::sync::OnceLock;

/// A key and whether its value runs to the end of the line, as `Authorization: Bearer <token>` does.
const SECRET_KEYS: [(&str, bool); 5] = [
   ("ticket=", false),
   ("token=", false),
   ("token: ", false),
   ("roblosecurity=", false),
   ("authorization: ", true),
];
/// Fields that hold the signed-in Roblox account or the Mac's own identity. Each is followed by
/// `=` or `:` and a value, optionally quoted, as in `userId=123` or `"username":"name"`.
const FIELD_KEYS: [&str; 15] = [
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
];
/// The fields among `FIELD_KEYS` whose value is a name the text may repeat elsewhere.
const NAME_FIELDS: [&str; 6] = ["username", "user_name", "displayname", "display_name", "alternatename", "modelname"];
/// The fields among `FIELD_KEYS` whose value is a number the text may repeat elsewhere.
const ID_FIELDS: [&str; 5] = ["userid", "user_id", "accountid", "characterappearanceid", "appearanceid"];
/// A shorter number is too likely to be an ordinary count.
const MINIMUM_ID_DIGITS: usize = 5;
/// What Roblox writes in a field that has no value.
const EMPTY_VALUES: [&str; 5] = ["null", "none", "true", "false", "undefined"];
/// Names remembered from one run of text; a relay that lives for a whole launch needs a bound.
const MEMORY_LIMIT: usize = 32;
const PLAYERS_PATH: &str = "Players.";
/// The one child of `Players` that is not a person.
const LOCAL_PLAYER: &str = "LocalPlayer";
const REDACTED: &str = "REDACTED";
const HOME_TOKEN: &str = "~";
const USER_FOLDER_TOKEN: &str = "user";
const VOLUME_TOKEN: &str = "volume";
const PERSON_TOKEN: &str = "user";
const HOST_TOKEN: &str = "host";
const EMAIL_TOKEN: &str = "EMAIL";
const ADDRESS_TOKEN: &str = "IP";
const HARDWARE_ADDRESS_TOKEN: &str = "MAC";
/// A word of a full name shorter than this is too common to hide on its own.
const MINIMUM_NAME_PART_LENGTH: usize = 4;
/// A shorter name would match inside ordinary words.
const MINIMUM_NAME_LENGTH: usize = 3;
/// Folders under `/Users` and `/Volumes` that belong to the system, not to a person.
const SHARED_USER_FOLDERS: [&str; 3] = ["Shared", "user", "Guest"];
const SYSTEM_VOLUMES: [&str; 8] = [
   "Macintosh HD",
   "Macintosh HD - Data",
   "Data",
   "Preboot",
   "Recovery",
   "VM",
   "Update",
   "volume",
];

/// What identifies the person at this Mac: where their files live, the names they are known by
/// and the names the Mac is known by on a network.
#[derive(Debug, Default, Clone)]
pub struct Identity {
   home: String,
   people: Vec<String>,
   hosts: Vec<String>,
}

impl Identity {
   pub fn new(home: &str, people: &[&str], hosts: &[&str]) -> Self {
      Identity {
         home: home.trim_end_matches('/').to_string(),
         people: usable_names(people),
         hosts: usable_names(hosts),
      }
   }

   /// This Mac's account and host names, read once.
   pub fn of_this_mac() -> &'static Identity {
      static IDENTITY: OnceLock<Identity> = OnceLock::new();

      IDENTITY.get_or_init(read_this_mac)
   }
}

/// Removes what identifies the person at this Mac from `text`.
pub fn scrub_for_this_mac(text: &str) -> String {
   scrub(text, Identity::of_this_mac())
}

pub fn scrub(text: &str, identity: &Identity) -> String {
   scrub_remembering(text, identity, &mut Memory::default())
}

/// The names the text itself gave away, kept for the next piece of the same stream.
#[derive(Debug, Default)]
pub struct Memory {
   names: Vec<String>,
   ids: Vec<String>,
}

impl Memory {
   fn learn(&mut self, name: &str) {
      let name = name.trim();
      let is_empty_value = EMPTY_VALUES.iter().any(|empty| name.eq_ignore_ascii_case(empty));
      let is_known = self.names.iter().any(|known| known.eq_ignore_ascii_case(name));

      if name.len() < MINIMUM_NAME_LENGTH || name == REDACTED || is_empty_value || is_known || self.names.len() >= MEMORY_LIMIT {
         return;
      }

      self.names.push(name.to_string());
      // A longer name goes first so a short one inside it cannot leave the rest behind.
      self.names.sort_by_key(|known| std::cmp::Reverse(known.len()));
   }

   fn learn_id(&mut self, id: &str) {
      let is_number = id.len() >= MINIMUM_ID_DIGITS && id.bytes().all(|byte| byte.is_ascii_digit());

      if is_number && !self.ids.iter().any(|known| known == id) && self.ids.len() < MEMORY_LIMIT {
         self.ids.push(id.to_string());
      }
   }
}

pub fn scrub_remembering(text: &str, identity: &Identity, memory: &mut Memory) -> String {
   // The fields come first: a ticket holds the account's name and id, and removing the ticket
   // first would remove what tells the rest of the text who to hide.
   let fields_removed = redact_fields(text, memory);
   let secrets_removed = redact_secrets(&fields_removed);

   learn_players(&secrets_removed, memory);

   let home_replaced = replace_home(&secrets_removed, &identity.home);
   let folders_generalized = generalize_folders(&home_replaced);
   let hosts_replaced = replace_names(&folders_generalized, &identity.hosts, HOST_TOKEN);
   let people_replaced = replace_names(&hosts_replaced, &identity.people, PERSON_TOKEN);
   let names_replaced = replace_names(&people_replaced, &memory.names, PERSON_TOKEN);
   let ids_replaced = replace_names(&names_replaced, &memory.ids, REDACTED);

   redact_addresses(&ids_replaced)
}

/// `Players.<name>.` is how Roblox writes a person's name in an instance path.
fn learn_players(text: &str, memory: &mut Memory) {
   let bytes = text.as_bytes();
   let mut from = 0;

   while let Some(at) = text[from..].find(PLAYERS_PATH) {
      let start = from + at;
      let name_start = start + PLAYERS_PATH.len();
      let starts_a_word = start == 0 || !bytes[start - 1].is_ascii_alphanumeric();
      let name_length = text[name_start..]
         .find(|character: char| !(character.is_alphanumeric() || character == '_'))
         .unwrap_or(text.len() - name_start);
      let name = &text[name_start..name_start + name_length];
      let continues_the_path = bytes.get(name_start + name_length) == Some(&b'.');

      if starts_a_word && continues_the_path && name != LOCAL_PLAYER {
         memory.learn(name);
      }

      from = name_start;
   }
}

fn usable_names(names: &[&str]) -> Vec<String> {
   let mut usable: Vec<String> = names
      .iter()
      .map(|name| name.trim())
      .filter(|name| name.len() >= MINIMUM_NAME_LENGTH)
      .map(str::to_string)
      .collect();

   // A longer name goes first so a short one inside it cannot leave the rest behind.
   usable.sort_by_key(|name| std::cmp::Reverse(name.len()));
   usable.dedup_by(|left, right| left.eq_ignore_ascii_case(right));

   usable
}

fn read_this_mac() -> Identity {
   let mut people: Vec<String> = Vec::new();
   let mut hosts: Vec<String> = Vec::new();
   let mut home = std::env::var("HOME").unwrap_or_default();

   // SAFETY: getpwuid returns a pointer into static storage that is read before the next call.
   unsafe {
      let entry = libc::getpwuid(libc::getuid());

      if !entry.is_null() {
         people.push(c_text((*entry).pw_name));

         // The first field of the comment is the full name. Its words are names too: a device
         // called "Pat's iPhone" reaches a log without the full name in it.
         let full_name = c_text((*entry).pw_gecos).split(',').next().unwrap_or_default().to_string();

         people.extend(name_parts(&full_name));
         people.push(full_name);

         if home.is_empty() {
            home = c_text((*entry).pw_dir);
         }
      }
   }

   if let Ok(user) = std::env::var("USER") {
      people.push(user);
   }

   let mut buffer = [0 as libc::c_char; 256];

   // SAFETY: the buffer is 256 bytes and the length passed is 255, so the name is terminated.
   let host_read = unsafe { libc::gethostname(buffer.as_mut_ptr(), buffer.len() - 1) };

   if host_read == 0 {
      let name = c_text(buffer.as_ptr());

      hosts.push(name.trim_end_matches(".local").to_string());
      hosts.push(name);
   }

   for setting in ["ComputerName", "LocalHostName"] {
      if let Some(name) = scutil_name(setting) {
         hosts.push(name);
      }
   }

   let people: Vec<&str> = people.iter().map(String::as_str).collect();
   let hosts: Vec<&str> = hosts.iter().map(String::as_str).collect();

   Identity::new(&home, &people, &hosts)
}

/// The words of a full name long enough to be told apart from ordinary words.
fn name_parts(full_name: &str) -> Vec<String> {
   full_name
      .split(|character: char| !character.is_alphanumeric())
      .filter(|word| word.chars().count() >= MINIMUM_NAME_PART_LENGTH)
      .map(str::to_string)
      .collect()
}

fn c_text(pointer: *const libc::c_char) -> String {
   if pointer.is_null() {
      return String::new();
   }

   // SAFETY: the callers pass NUL terminated strings from libc.
   unsafe { std::ffi::CStr::from_ptr(pointer) }.to_string_lossy().into_owned()
}

fn scutil_name(setting: &str) -> Option<String> {
   let output = Command::new("/usr/sbin/scutil").args(["--get", setting]).output().ok()?;
   let text = String::from_utf8_lossy(&output.stdout).trim().to_string();

   (output.status.success() && !text.is_empty()).then_some(text)
}

/// Replaces what follows a ticket, token, cookie or authorization key with REDACTED.
fn redact_secrets(text: &str) -> String {
   let lower = text.to_ascii_lowercase();
   let mut redacted = String::with_capacity(text.len());
   let mut cursor = 0;
   // Where each key next occurs; a key that is gone is looked for no more, so a long text with
   // one key in it is read once and not once for every match.
   let mut next_at: Vec<Option<Option<usize>>> = vec![None; SECRET_KEYS.len()];

   while cursor < text.len() {
      let mut earliest: Option<(usize, usize)> = None;

      for (index, (key, _)) in SECRET_KEYS.iter().enumerate() {
         let stale = match next_at[index] {
            None => true,
            Some(Some(at)) => at < cursor,
            Some(None) => false,
         };

         if stale {
            next_at[index] = Some(lower[cursor..].find(key).map(|at| cursor + at));
         }

         if let Some(Some(at)) = next_at[index] {
            if earliest.map_or(true, |(best, _)| at < best) {
               earliest = Some((at, index));
            }
         }
      }

      let Some((at, index)) = earliest else {
         redacted.push_str(&text[cursor..]);
         break;
      };
      let (key, to_line_end) = SECRET_KEYS[index];
      let value_start = at + key.len();

      redacted.push_str(&text[cursor..value_start]);

      // A ticket that is itself a JSON object holds quotes, commas and the account's fields, and a
      // quote ends no part of it.
      let opens_an_object = text[value_start..].starts_with('{');
      let ends_value = |character: char| {
         if to_line_end || opens_an_object {
            return character == '\n';
         }

         ends_unquoted_value(character)
      };
      let value_end = text[value_start..]
         .find(ends_value)
         .map_or(text.len(), |length| value_start + length);

      redacted.push_str(REDACTED);
      cursor = value_end;
   }

   redacted
}

fn ends_unquoted_value(character: char) -> bool {
   character.is_whitespace() || matches!(character, '"' | '\'' | '&' | ';' | ',' | ')' | '}' | ']')
}

/// One place a field's value was found: where the key starts and where the value begins and ends.
#[derive(Clone, Copy)]
struct FieldMatch {
   key: usize,
   key_start: usize,
   value_start: usize,
   value_end: usize,
}

/// Replaces the value of an account or hardware field: `userId=123`, `"username": "name"`,
/// `Serial Number (system): ABC`.
fn redact_fields(text: &str, memory: &mut Memory) -> String {
   let lower = text.to_ascii_lowercase();
   let mut redacted = String::with_capacity(text.len());
   let mut cursor = 0;
   // As in redact_secrets: a key is looked for again only after its last match was used up.
   let mut next_match: Vec<Option<Option<FieldMatch>>> = vec![None; FIELD_KEYS.len()];

   while cursor < text.len() {
      let mut earliest: Option<FieldMatch> = None;

      for (index, key) in FIELD_KEYS.iter().enumerate() {
         let stale = match next_match[index] {
            None => true,
            Some(Some(found)) => found.key_start < cursor,
            Some(None) => false,
         };

         if stale {
            next_match[index] = Some(first_field(text, &lower, key, index, cursor));
         }

         if let Some(Some(found)) = next_match[index] {
            if earliest.map_or(true, |best| found.key_start < best.key_start) {
               earliest = Some(found);
            }
         }
      }

      let Some(found) = earliest else {
         redacted.push_str(&text[cursor..]);
         break;
      };

      let learned = &text[found.value_start..found.value_end];

      if NAME_FIELDS.contains(&FIELD_KEYS[found.key]) {
         memory.learn(learned);
      }

      if ID_FIELDS.contains(&FIELD_KEYS[found.key]) {
         memory.learn_id(learned);
      }

      redacted.push_str(&text[cursor..found.value_start]);
      redacted.push_str(REDACTED);
      cursor = found.value_end;
   }

   redacted
}

/// The first place at or after `from` where `key` starts a word and a value follows it.
fn first_field(text: &str, lower: &str, key: &str, key_index: usize, from: usize) -> Option<FieldMatch> {
   let bytes = text.as_bytes();
   let mut search_from = from;

   while let Some(at) = lower[search_from..].find(key) {
      let key_start = search_from + at;
      let key_end = key_start + key.len();
      let starts_a_word = key_start == 0 || !bytes[key_start - 1].is_ascii_alphanumeric() || follows_percent_escape(bytes, key_start);

      if starts_a_word {
         if let Some((value_start, value_end)) = field_value(text, key_end) {
            return Some(FieldMatch {
               key: key_index,
               key_start,
               value_start,
               value_end,
            });
         }
      }

      search_from = key_end;
   }

   None
}

/// Where the value of a field begins and ends, when `key_end` is followed by a separator. Roblox
/// writes its account fields inside URLs and JSON that are written inside other JSON, so a quote
/// may be `\"` or `%22` and a separator `%3a` or `%3d`.
fn field_value(text: &str, key_end: usize) -> Option<(usize, usize)> {
   let bytes = text.as_bytes();
   let mut at = key_end;

   at = skip_spaces(bytes, at);

   // "Serial Number (system): ..." names the scope in brackets before the colon.
   if bytes.get(at) == Some(&b'(') {
      at += text[at..].find(')')? + 1;
      at = skip_spaces(bytes, at);
   }

   at += quote_length(bytes, at);
   at = skip_spaces(bytes, at);
   at += separator_length(bytes, at)?;
   at = skip_spaces(bytes, at);

   let opening = quote_length(bytes, at);

   if opening > 0 {
      let start = at + opening;
      let is_plain_quote = opening == 1;
      let end = if is_plain_quote {
         let quote = bytes[at] as char;

         text[start..].find(quote).map_or(text.len(), |length| start + length)
      } else {
         text[start..]
            .find(|character: char| matches!(character, '\\' | '"' | '\'' | '%'))
            .map_or(text.len(), |length| start + length)
      };

      return (end > start).then_some((start, end));
   }

   let end = text[at..].find(ends_field_value).map_or(text.len(), |length| at + length);

   (end > at).then_some((at, end))
}

/// An unquoted field value stops where the text around it goes on: a separator, a closing
/// bracket, an escape or the next percent-encoded character.
fn ends_field_value(character: char) -> bool {
   ends_unquoted_value(character) || matches!(character, '\\' | '%')
}

/// The length of a quote at `at`: `"`, `'`, `\"`, `\'` or `%22`; zero when there is none.
fn quote_length(bytes: &[u8], at: usize) -> usize {
   match (bytes.get(at), bytes.get(at + 1), bytes.get(at + 2)) {
      (Some(b'"' | b'\''), _, _) => 1,
      (Some(b'\\'), Some(b'"' | b'\''), _) => 2,
      (Some(b'%'), Some(b'2'), Some(b'2')) => 3,
      _ => 0,
   }
}

/// The length of `=`, `:`, `%3d` or `%3a` at `at`.
fn separator_length(bytes: &[u8], at: usize) -> Option<usize> {
   match (bytes.get(at), bytes.get(at + 1), bytes.get(at + 2)) {
      (Some(b'=' | b':'), _, _) => Some(1),
      (Some(b'%'), Some(b'3'), Some(b'd' | b'D' | b'a' | b'A')) => Some(3),
      _ => None,
   }
}

/// Whether the byte at `at` follows `%` and two hexadecimal digits, as in `%26userId=1`.
fn follows_percent_escape(bytes: &[u8], at: usize) -> bool {
   at >= 3 && bytes[at - 3] == b'%' && bytes[at - 2].is_ascii_hexdigit() && bytes[at - 1].is_ascii_hexdigit()
}

fn skip_spaces(bytes: &[u8], mut at: usize) -> usize {
   while matches!(bytes.get(at), Some(b' ' | b'\t')) {
      at += 1;
   }

   at
}

/// The home folder written as `~`, where the folder ends at a path separator or a non-name character.
fn replace_home(text: &str, home: &str) -> String {
   let has_home = home.len() > 1 && home.starts_with('/');

   if !has_home {
      return text.to_string();
   }

   let mut replaced = String::with_capacity(text.len());
   let mut cursor = 0;

   while let Some(at) = text[cursor..].find(home) {
      let start = cursor + at;
      let end = start + home.len();
      let continues_a_name = text[end..]
         .chars()
         .next()
         .is_some_and(|next| next.is_alphanumeric() || next == '_' || next == '-');

      replaced.push_str(&text[cursor..start]);
      replaced.push_str(if continues_a_name { home } else { HOME_TOKEN });
      cursor = end;
   }

   replaced.push_str(&text[cursor..]);

   replaced
}

/// Any other account's folder and any volume with a name of its own.
fn generalize_folders(text: &str) -> String {
   let users_generalized = replace_folder_names(text, "/Users/", |name| {
      if name.is_empty() || SHARED_USER_FOLDERS.contains(&name) {
         None
      } else {
         Some(USER_FOLDER_TOKEN)
      }
   });

   replace_folder_names(&users_generalized, "/Volumes/", |name| {
      if name.is_empty() || SYSTEM_VOLUMES.contains(&name) {
         None
      } else {
         Some(VOLUME_TOKEN)
      }
   })
}

fn replace_folder_names(text: &str, prefix: &str, replacement_for: impl Fn(&str) -> Option<&'static str>) -> String {
   let mut replaced = String::with_capacity(text.len());
   let mut cursor = 0;

   while let Some(at) = text[cursor..].find(prefix) {
      let name_start = cursor + at + prefix.len();
      let name_end = folder_name_end(text, name_start);
      let name = &text[name_start..name_end];

      replaced.push_str(&text[cursor..name_start]);
      replaced.push_str(replacement_for(name).unwrap_or(name));
      cursor = name_end;
   }

   replaced.push_str(&text[cursor..]);

   replaced
}

/// A folder name ends at the next `/`. Volume names hold spaces, so a name is read to the slash
/// when one comes before the line or the quote ends, and to the next space otherwise.
fn folder_name_end(text: &str, start: usize) -> usize {
   let rest = &text[start..];
   let line_end = rest.find(['\n', '"', '\'']).unwrap_or(rest.len());

   if let Some(slash) = rest[..line_end].find('/') {
      return start + slash;
   }

   let token_end = rest.find(|character: char| character.is_whitespace() || matches!(character, ':' | ',' | ';' | ')' | ']' | '}' | '"' | '\''));

   start + token_end.unwrap_or(rest.len())
}

/// Every whole-word, case-insensitive occurrence of each name becomes `token`.
fn replace_names(text: &str, names: &[String], token: &str) -> String {
   let mut current = text.to_string();

   for name in names {
      current = replace_name(&current, name, token);
   }

   current
}

fn replace_name(text: &str, name: &str, token: &str) -> String {
   let lower = text.to_ascii_lowercase();
   let needle = name.to_ascii_lowercase();
   let mut replaced = String::with_capacity(text.len());
   let mut cursor = 0;

   while let Some(at) = lower[cursor..].find(&needle) {
      let start = cursor + at;
      let end = start + needle.len();
      let before_is_word = text[..start].chars().next_back().is_some_and(|before| before.is_alphanumeric());
      let after_is_word = text[end..].chars().next().is_some_and(|after| after.is_alphanumeric());

      replaced.push_str(&text[cursor..start]);

      if before_is_word || after_is_word {
         replaced.push_str(&text[start..end]);
      } else {
         replaced.push_str(token);
      }

      cursor = end;
   }

   replaced.push_str(&text[cursor..]);

   replaced
}

/// Email addresses, IPv4 addresses and hardware (MAC) addresses.
fn redact_addresses(text: &str) -> String {
   let mut spans: Vec<(usize, usize, &'static str)> = Vec::new();

   spans.extend(email_spans(text));
   spans.extend(ipv4_spans(text));
   spans.extend(mac_spans(text));
   spans.sort_by_key(|(start, _, _)| *start);

   let mut replaced = String::with_capacity(text.len());
   let mut cursor = 0;

   for (start, end, token) in spans {
      if start < cursor {
         continue;
      }

      replaced.push_str(&text[cursor..start]);
      replaced.push_str(token);
      cursor = end;
   }

   replaced.push_str(&text[cursor..]);

   replaced
}

fn is_local_part(byte: u8) -> bool {
   byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b'%' | b'+' | b'-')
}

fn is_domain_part(byte: u8) -> bool {
   byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'-')
}

fn email_spans(text: &str) -> Vec<(usize, usize, &'static str)> {
   let bytes = text.as_bytes();
   let mut spans = Vec::new();

   for (at, _) in text.match_indices('@') {
      let mut start = at;

      while start > 0 && is_local_part(bytes[start - 1]) {
         start -= 1;
      }

      let mut end = at + 1;

      while end < bytes.len() && is_domain_part(bytes[end]) {
         end += 1;
      }

      while end > at + 1 && matches!(bytes[end - 1], b'.' | b'-') {
         end -= 1;
      }

      let domain = &text[at + 1..end];
      let has_local_part = start < at;
      let last_label = domain.rsplit('.').next().unwrap_or_default();
      let has_domain = domain.contains('.')
         && last_label.len() >= 2
         && last_label.bytes().all(|byte| byte.is_ascii_alphabetic());
      // "icon@2x.png" names a resolution, not a mailbox.
      let first_label = domain.split('.').next().unwrap_or_default();
      let is_resolution = first_label.len() >= 2
         && first_label.ends_with('x')
         && first_label[..first_label.len() - 1].bytes().all(|byte| byte.is_ascii_digit());

      // "Vibrance@Vibrance.fx" names a technique and its effect file, not a mailbox.
      let is_effect_file = last_label.eq_ignore_ascii_case("fx") || last_label.eq_ignore_ascii_case("fxh");

      if has_local_part && has_domain && !is_resolution && !is_effect_file {
         spans.push((start, end, EMAIL_TOKEN));
      }
   }

   spans
}

fn ipv4_spans(text: &str) -> Vec<(usize, usize, &'static str)> {
   let bytes = text.as_bytes();
   let mut spans = Vec::new();
   let mut at = 0;

   while at < bytes.len() {
      let begins_a_number = bytes[at].is_ascii_digit()
         && (at == 0 || !(bytes[at - 1].is_ascii_digit() || (bytes[at - 1] == b'.' && at >= 2 && bytes[at - 2].is_ascii_digit())));

      if !begins_a_number {
         at += 1;
         continue;
      }

      match read_ipv4(bytes, at) {
         Some(end) => {
            spans.push((at, end, ADDRESS_TOKEN));
            at = end;
         }
         None => {
            while at < bytes.len() && bytes[at].is_ascii_digit() {
               at += 1;
            }
         }
      }
   }

   spans
}

/// The end of a dotted quad that starts at `start`, when the digits there form one that stands alone.
fn read_ipv4(bytes: &[u8], start: usize) -> Option<usize> {
   let mut at = start;

   for group in 0..4 {
      let digits_start = at;

      while at < bytes.len() && bytes[at].is_ascii_digit() && at - digits_start < 3 {
         at += 1;
      }

      let digits = &bytes[digits_start..at];
      let value: u32 = std::str::from_utf8(digits).ok()?.parse().ok()?;

      if digits.is_empty() || value > 255 {
         return None;
      }

      if group < 3 {
         if bytes.get(at) != Some(&b'.') {
            return None;
         }

         at += 1;
      }
   }

   let continues_a_number = bytes.get(at).is_some_and(|next| next.is_ascii_digit())
      || (bytes.get(at) == Some(&b'.') && bytes.get(at + 1).is_some_and(|next| next.is_ascii_digit()));

   (!continues_a_number).then_some(at)
}

fn mac_spans(text: &str) -> Vec<(usize, usize, &'static str)> {
   const LENGTH: usize = 17;
   let bytes = text.as_bytes();
   let mut spans = Vec::new();
   let mut at = 0;

   while at + LENGTH <= bytes.len() {
      let window = &bytes[at..at + LENGTH];
      let separator = window[2];
      let shaped = matches!(separator, b':' | b'-')
         && (0..6).all(|group| {
            window[group * 3].is_ascii_hexdigit()
               && window[group * 3 + 1].is_ascii_hexdigit()
               && (group == 5 || window[group * 3 + 2] == separator)
         });
      let starts_alone = at == 0 || !(bytes[at - 1].is_ascii_hexdigit() || bytes[at - 1] == separator);
      let ends_alone = bytes
         .get(at + LENGTH)
         .map_or(true, |next| !(next.is_ascii_hexdigit() || *next == separator));

      if shaped && starts_alone && ends_alone {
         spans.push((at, at + LENGTH, HARDWARE_ADDRESS_TOKEN));
         at += LENGTH;
      } else {
         at += 1;
      }
   }

   spans
}

#[cfg(test)]
mod tests {
   use super::*;

   const CASES: &str = include_str!("../../../tests/fixtures/log-scrub-cases.txt");

   fn identity_of(settings: &[(&str, &str)]) -> Identity {
      let value = |key: &str| {
         settings
            .iter()
            .find(|(name, _)| *name == key)
            .map(|(_, value)| *value)
            .unwrap_or_default()
      };
      let split = |key: &str| -> Vec<String> {
         value(key).split('|').filter(|part| !part.is_empty()).map(str::to_string).collect()
      };
      let people = split("people");
      let hosts = split("hosts");
      let people: Vec<&str> = people.iter().map(String::as_str).collect();
      let hosts: Vec<&str> = hosts.iter().map(String::as_str).collect();

      Identity::new(value("home"), &people, &hosts)
   }

   /// The cases shared with the runtime: `key=value` lines set who the person is, and a line with
   /// a tab holds an input and what it must become.
   #[test]
   fn the_shared_cases_come_out_as_written() {
      let mut settings: Vec<(&str, &str)> = Vec::new();
      let mut checked = 0;

      for line in CASES.lines() {
         if line.is_empty() || line.starts_with('#') {
            continue;
         }

         if let Some((input, expected)) = line.split_once('\t') {
            let identity = identity_of(&settings);

            assert_eq!(scrub(input, &identity), expected, "input: {input}");
            checked += 1;
         } else if let Some((key, value)) = line.split_once('=') {
            settings.push((key, value));
         }
      }

      assert!(checked >= 40, "only {checked} cases were read");
   }

   #[test]
   fn a_name_shorter_than_three_characters_is_left_alone() {
      let identity = Identity::new("/Users/jo", &["jo"], &[]);

      assert_eq!(scrub("jo went to the zoo", &identity), "jo went to the zoo");
      assert_eq!(scrub("/Users/jo/Library", &identity), "~/Library");
   }

   #[test]
   fn the_longer_name_is_replaced_whole() {
      let identity = Identity::new("/Users/sam", &["sam", "Sam Carter"], &[]);

      assert_eq!(scrub("signed in as Sam Carter", &identity), "signed in as user");
   }

   #[test]
   fn this_macs_identity_is_read_without_failing() {
      let identity = Identity::of_this_mac();

      assert!(identity.home.is_empty() || identity.home.starts_with('/'));
   }

   fn nobody() -> Identity {
      Identity::new("/Users/zz", &[], &[])
   }

   #[test]
   fn a_name_given_in_a_field_is_replaced_wherever_it_appears() {
      let text = r#"Script 'Players.cooper77.PlayerGui.Intro', Line 3
load failed in Workspace.cooper77.Animation
{\"UserName\"%3a\"cooper77\"%2c\"DisplayName\"%3a\"Sparkle\"} then Sparkle joined, Sparkles stay, Starter too"#;
      let clean = scrub(text, &nobody());

      assert!(!clean.contains("cooper77"), "{clean}");
      assert!(clean.contains("Players.user.PlayerGui.Intro"), "{clean}");
      assert!(clean.contains("Workspace.user.Animation"), "{clean}");
      assert!(clean.contains("then user joined, Sparkles stay, Starter too"), "a whole word only: {clean}");
   }

   #[test]
   fn an_empty_field_teaches_nothing() {
      let clean = scrub(r#"{\"AlternateName\"%3anull%2c\"x\"%3a\"null\"} null is a word"#, &nobody());

      assert!(clean.ends_with("null is a word"), "{clean}");
   }

   #[test]
   fn the_local_player_is_not_a_name() {
      let clean = scrub("game.Players.LocalPlayer.Character and Players.rowan.Backpack", &nobody());

      assert!(clean.contains("Players.LocalPlayer.Character"), "{clean}");
      assert!(clean.contains("Players.user.Backpack"), "{clean}");
      assert!(!clean.contains("rowan"), "{clean}");
   }

   #[test]
   fn a_name_learned_on_one_line_is_replaced_on_the_next() {
      let identity = nobody();
      let mut memory = Memory::default();
      let first = scrub_remembering(r#"joined {\"UserName\"%3a\"harper9\"%2c\"x\"%3a1}"#, &identity, &mut memory);
      let second = scrub_remembering("load failed in Workspace.harper9.Animation", &identity, &mut memory);
      let other_stream = scrub("load failed in Workspace.harper9.Animation", &identity);

      assert!(!first.contains("harper9"), "{first}");
      assert_eq!(second, "load failed in Workspace.user.Animation");
      assert!(other_stream.contains("harper9"), "a stream that was not told keeps the name");
   }

   #[test]
   fn the_words_of_a_full_name_are_names_too() {
      assert_eq!(name_parts("Corin De Marlow Ashby"), vec!["Corin", "Marlow", "Ashby"]);
      assert!(name_parts("Pat Lee").is_empty(), "a short word is too common to hide");

      let full = "Corin De Marlow Ashby";
      let mut people = name_parts(full);

      people.push(full.to_string());

      let people: Vec<&str> = people.iter().map(String::as_str).collect();
      let identity = Identity::new("/Users/corin", &people, &[]);
      let clean = scrub("InputDevice 1: corin\u{2019}s iPhone Microphone([f56fc09a]) 48000/1/4", &identity);

      assert_eq!(clean, "InputDevice 1: user\u{2019}s iPhone Microphone([f56fc09a]) 48000/1/4");
   }

   #[test]
   fn a_ticket_that_is_a_json_object_is_removed_whole() {
      let text = r#"url Join.ashx?ticketVersion=2&ticket={\"UserId\"%3a2228760992%2c\"UserName\"%3a\"cooper77\"%2c\"GameId\"%3a\"abc\"%2c\"Signature\"%3a\"SIGNEDVALUE"#;
      let clean = scrub(text, &nobody());

      assert_eq!(clean, "url Join.ashx?ticketVersion=2&ticket=REDACTED");
   }

   #[test]
   fn the_account_in_a_ticket_is_learned_before_the_ticket_is_removed() {
      let text = "join ticket={\\\"UserId\\\"%3a2228760992%2c\\\"UserName\\\"%3a\\\"cooper77\\\"}\nfailed for 'cooper77' id 2228760992 and 22287609929";
      let clean = scrub(text, &nobody());
      let lines: Vec<&str> = clean.lines().collect();

      assert_eq!(lines[0], "join ticket=REDACTED");
      assert_eq!(lines[1], "failed for 'user' id REDACTED and 22287609929", "a longer number is another number");
   }

   #[test]
   fn the_model_name_and_appearance_id_name_the_account_too() {
      let text = "[FLog::AvatarJoinMetrics]   modelName = cooper77\n   appearanceId = 2228760992\nfailed for 'cooper77' id 2228760992";
      let clean = scrub(text, &nobody());
      let lines: Vec<&str> = clean.lines().collect();

      assert_eq!(lines[0], "[FLog::AvatarJoinMetrics]   modelName = REDACTED");
      assert_eq!(lines[1], "   appearanceId = REDACTED");
      assert_eq!(lines[2], "failed for 'user' id REDACTED");
   }

   #[test]
   fn a_short_number_in_a_field_is_not_hidden_elsewhere() {
      let clean = scrub("userId=42 and 42 items", &nobody());

      assert_eq!(clean, "userId=REDACTED and 42 items");
   }
}
