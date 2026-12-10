// Line-level reads and edits of ReShade's INI files. An edit changes one key
// and keeps everything else as written: other keys, comments, order and line
// endings, so the runtime and ReShade read the file exactly as before.

pub const CONFIG_NAME: &str = "ReShade.ini";
pub const GENERAL_SECTION: &str = "GENERAL";
// Windows editors often start UTF-8 files with one; the runtime skips it.
const BYTE_ORDER_MARK: char = '\u{feff}';

pub fn without_byte_order_mark(text: &str) -> &str {
   text.strip_prefix(BYTE_ORDER_MARK).unwrap_or(text)
}

pub fn section_name(line: &str) -> Option<&str> {
   let inner = line.strip_prefix('[')?;
   let end = inner.find(']')?;

   Some(inner[..end].trim())
}

pub fn value_of<'a>(line: &'a str, key: &str) -> Option<&'a str> {
   let (name, value) = line.split_once('=')?;

   (name.trim() == key).then(|| value.trim())
}

/// The value of `key` in `[GENERAL]`, as written.
pub fn general_value(config: &str, key: &str) -> Option<String> {
   let mut section = String::new();

   for line in without_byte_order_mark(config).lines() {
      let line = line.trim();

      if let Some(name) = section_name(line) {
         section = name.to_string();
         continue;
      }

      if section != GENERAL_SECTION {
         continue;
      }

      if let Some(value) = value_of(line, key) {
         return Some(value.to_string());
      }
   }

   None
}

/// A list value split as ReShade splits it: a single `,` separates values
/// and `,,` stands for a comma inside one.
pub fn split_list(value: &str) -> Vec<String> {
   let mut values = vec![String::new()];
   let mut characters = value.chars().peekable();

   while let Some(character) = characters.next() {
      let is_escaped_comma = character == ',' && characters.peek() == Some(&',');

      if is_escaped_comma {
         characters.next();
      } else if character == ',' {
         values.push(String::new());
         continue;
      }

      if let Some(current) = values.last_mut() {
         current.push(character);
      }
   }

   values
}

/// `config` with `key` in `[GENERAL]` set to `value`, which is written as
/// given. The key is added at the top of `[GENERAL]` when it is missing, and
/// `[GENERAL]` at the top of the file when that is missing too.
pub fn with_general_value(config: &str, key: &str, value: &str) -> String {
   let newline = if config.contains("\r\n") { "\r\n" } else { "\n" };
   let assignment = format!("{key}={value}");
   let has_byte_order_mark = config.starts_with(BYTE_ORDER_MARK);
   let mut lines: Vec<String> = without_byte_order_mark(config)
      .lines()
      .map(str::to_string)
      .collect();
   let mut section = String::new();
   let mut general_header = None;
   let mut existing = None;

   for (index, line) in lines.iter().enumerate() {
      let trimmed = line.trim();

      if let Some(name) = section_name(trimmed) {
         section = name.to_string();

         if section == GENERAL_SECTION && general_header.is_none() {
            general_header = Some(index);
         }

         continue;
      }

      if section == GENERAL_SECTION && value_of(trimmed, key).is_some() {
         existing = Some(index);
         break;
      }
   }

   match (existing, general_header) {
      (Some(index), _) => lines[index] = assignment,
      (None, Some(header)) => lines.insert(header + 1, assignment),
      (None, None) => {
         lines.insert(0, format!("[{GENERAL_SECTION}]"));
         lines.insert(1, assignment);
         lines.insert(2, String::new());
      }
   }

   // The mark stays at the start of the file, before anything added there.
   let mut text = if has_byte_order_mark {
      BYTE_ORDER_MARK.to_string()
   } else {
      String::new()
   };

   text.push_str(&lines.join(newline));
   text.push_str(newline);
   text
}

#[cfg(test)]
mod tests {
   use super::*;

   #[test]
   fn reads_values_only_from_general() {
      let config = "[PRISMSHADE]\nPresetPath=/wrong.ini\n\n[GENERAL]\nPresetPath=/right.ini\n";

      assert_eq!(general_value(config, "PresetPath").as_deref(), Some("/right.ini"));
      assert_eq!(general_value(config, "EffectSearchPaths"), None);
   }

   #[test]
   fn splits_lists_like_reshade() {
      assert_eq!(split_list("a,b"), vec!["a", "b"]);
      assert_eq!(split_list("/x,,y/**,z"), vec!["/x,y/**", "z"]);
      assert_eq!(split_list("a,,,b"), vec!["a,", "b"]);
      assert_eq!(split_list(""), vec![""]);
   }

   #[test]
   fn reads_and_keeps_a_byte_order_mark() {
      let config = "\u{feff}[GENERAL]\nPresetPath=/a.ini\n";
      let without_general = "\u{feff}[PRISMSHADE]\nApplyEffectsAfterUI=1\n";

      assert_eq!(general_value(config, "PresetPath").as_deref(), Some("/a.ini"));
      assert_eq!(
         with_general_value(config, "PresetPath", "/b.ini"),
         "\u{feff}[GENERAL]\nPresetPath=/b.ini\n"
      );
      assert_eq!(
         with_general_value(without_general, "PresetPath", "/b.ini"),
         "\u{feff}[GENERAL]\nPresetPath=/b.ini\n\n[PRISMSHADE]\nApplyEffectsAfterUI=1\n"
      );
   }

   #[test]
   fn replaces_one_line_and_keeps_line_endings() {
      let config = "[GENERAL]\r\nEffectSearchPaths=.\\a\\**\r\nPresetPath=.\\old.ini\r\n";

      assert_eq!(
         with_general_value(config, "EffectSearchPaths", "/b/**"),
         "[GENERAL]\r\nEffectSearchPaths=/b/**\r\nPresetPath=.\\old.ini\r\n"
      );
   }
}
