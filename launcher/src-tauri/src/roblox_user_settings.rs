use std::fs;
use std::path::{Path, PathBuf};

// Roblox keeps what its in-game settings menu saves in
// `~/Library/Roblox/GlobalBasicSettings_<version>.xml`, one element per
// property inside the UserGameSettings item. Only single values are edited
// here, in place, so everything else in the file stays as Roblox wrote it.

const SETTINGS_PREFIX: &str = "GlobalBasicSettings_";
const STUDIO_SUFFIX: &str = "_Studio.xml";
const ITEM_START: &str = "<Item class=\"UserGameSettings\"";
const PROPERTIES_END: &str = "</Properties>";

/// One property of Roblox's saved settings and the value PrismShade gives it.
#[derive(Clone, Debug, PartialEq)]
pub struct Property {
   pub kind: &'static str,
   pub name: &'static str,
   pub value: String,
}

/// The player's settings file, the newest version when Roblox left several.
/// None until Roblox has saved its settings once.
pub fn settings_file(data: &Path) -> Option<PathBuf> {
   let entries = fs::read_dir(data).ok()?;
   let mut newest: Option<(u32, PathBuf)> = None;

   for entry in entries.flatten() {
      let name = entry.file_name().to_string_lossy().into_owned();

      if let Some(version) = settings_version(&name) {
         let is_newer = newest.as_ref().map_or(true, |(best, _)| version > *best);

         if is_newer {
            newest = Some((version, entry.path()));
         }
      }
   }

   newest.map(|(_, path)| path)
}

/// Whether a path names a player settings file, as `settings_file` finds.
pub fn is_settings_path(path: &Path) -> bool {
   path.file_name()
      .and_then(|name| name.to_str())
      .and_then(settings_version)
      .is_some()
}

/// The version in a player settings file name, such as 13 in
/// `GlobalBasicSettings_13.xml`. Studio's settings have none.
fn settings_version(name: &str) -> Option<u32> {
   name.strip_prefix(SETTINGS_PREFIX)
      .filter(|_| !name.ends_with(STUDIO_SUFFIX))
      .and_then(|rest| rest.strip_suffix(".xml"))
      .and_then(|number| number.parse::<u32>().ok())
}

/// Where the UserGameSettings properties sit in the file.
fn properties_range(text: &str) -> Option<(usize, usize)> {
   let item = text.find(ITEM_START)?;
   let end = item + text[item..].find(PROPERTIES_END)?;

   Some((item, end))
}

/// The byte range of a property's value, between its tags.
fn value_range(text: &str, kind: &str, name: &str) -> Option<(usize, usize)> {
   let (start, end) = properties_range(text)?;
   let opening = format!("<{kind} name=\"{name}\">");
   let closing = format!("</{kind}>");
   let value_start = start + text[start..end].find(&opening)? + opening.len();
   let value_end = value_start + text[value_start..end].find(&closing)?;

   Some((value_start, value_end))
}

/// Whether `text` holds Roblox's UserGameSettings properties.
pub fn is_settings_text(text: &str) -> bool {
   properties_range(text).is_some()
}

pub fn read_value(text: &str, kind: &str, name: &str) -> Option<String> {
   value_range(text, kind, name).map(|(start, end)| text[start..end].to_string())
}

/// The file with one property set to `value`, added when Roblox never saved
/// it, or removed when `value` is None. None when the file is not shaped like
/// Roblox's settings.
pub fn with_value(text: &str, kind: &str, name: &str, value: Option<&str>) -> Option<String> {
   let (_, properties_end) = properties_range(text)?;

   match (value_range(text, kind, name), value) {
      (Some((start, end)), Some(value)) => Some(format!("{}{value}{}", &text[..start], &text[end..])),
      (Some((start, end)), None) => {
         let opening = format!("<{kind} name=\"{name}\">");
         let closing = format!("</{kind}>");
         let element_start = start - opening.len();
         let element_end = end + closing.len();
         let line_start = text[..element_start].rfind('\n').map_or(element_start, |index| index + 1);
         let is_own_line = text[line_start..element_start].trim().is_empty() && text[element_end..].starts_with('\n');
         let (cut_start, cut_end) = if is_own_line {
            (line_start, element_end + 1)
         } else {
            (element_start, element_end)
         };

         Some(format!("{}{}", &text[..cut_start], &text[cut_end..]))
      }
      (None, Some(value)) => {
         let line_start = text[..properties_end].rfind('\n').map_or(properties_end, |index| index + 1);
         let indent = &text[line_start..properties_end];
         let element = format!("\t<{kind} name=\"{name}\">{value}</{kind}>\n{indent}");

         Some(format!("{}{element}{}", &text[..properties_end], &text[properties_end..]))
      }
      (None, None) => Some(text.to_string()),
   }
}

/// Properties Roblox rewrites from `name` when it saves. Its menu has one
/// camera sensitivity slider, so a session started with a mouse sensitivity
/// saves that value as the gamepad and the first and third person values too
/// (seen on Roblox 0.740 for Mac).
pub fn copies_of(name: &str) -> &'static [(&'static str, &'static str)] {
   match name {
      "MouseSensitivity" => &[
         ("float", "GamepadCameraSensitivity"),
         ("Vector2", "MouseSensitivityFirstPerson"),
         ("Vector2", "MouseSensitivityThirdPerson"),
      ],
      _ => &[],
   }
}

/// Roblox rewrites floats with more digits than it read (0.3 comes back as
/// 0.300000012), so floats compare by value and everything else by text.
pub fn values_match(kind: &str, left: &str, right: &str) -> bool {
   if kind == "float" {
      let parsed = (left.trim().parse::<f32>(), right.trim().parse::<f32>());

      if let (Ok(left), Ok(right)) = parsed {
         return (left - right).abs() <= 1.0e-6 * left.abs().max(1.0);
      }
   }

   left.trim() == right.trim()
}

#[cfg(test)]
mod tests {
   use super::*;

   const SAMPLE: &str = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n\
<roblox version=\"4\">\n\
\t<External>null</External>\n\
\t<Item class=\"UserGameSettings\" referent=\"RBX1\">\n\
\t\t<Properties>\n\
\t\t\t<int name=\"FramerateCap\">240</int>\n\
\t\t\t<bool name=\"Fullscreen\">true</bool>\n\
\t\t\t<float name=\"MasterVolume\">0.100000001</float>\n\
\t\t\t<Vector2 name=\"MouseSensitivityFirstPerson\">\n\
\t\t\t\t<X>1</X>\n\
\t\t\t\t<Y>1</Y>\n\
\t\t\t</Vector2>\n\
\t\t</Properties>\n\
\t</Item>\n\
</roblox>\n";

   #[test]
   fn values_are_read_and_replaced_in_place() {
      assert_eq!(read_value(SAMPLE, "int", "FramerateCap").as_deref(), Some("240"));
      assert_eq!(read_value(SAMPLE, "bool", "Fullscreen").as_deref(), Some("true"));
      assert_eq!(read_value(SAMPLE, "bool", "FramerateCap"), None);

      let changed = with_value(SAMPLE, "int", "FramerateCap", Some("60")).unwrap();

      assert_eq!(read_value(&changed, "int", "FramerateCap").as_deref(), Some("60"));
      assert_eq!(changed.replace(">60<", ">240<"), SAMPLE);
   }

   #[test]
   fn a_missing_property_is_added_and_removed_again() {
      let added = with_value(SAMPLE, "bool", "PerformanceStatsVisible", Some("true")).unwrap();

      assert_eq!(read_value(&added, "bool", "PerformanceStatsVisible").as_deref(), Some("true"));
      assert!(added.contains("\t\t\t<bool name=\"PerformanceStatsVisible\">true</bool>\n\t\t</Properties>"));

      let removed = with_value(&added, "bool", "PerformanceStatsVisible", None).unwrap();

      assert_eq!(removed, SAMPLE);
   }

   #[test]
   fn only_the_user_settings_item_is_edited() {
      let other = SAMPLE.replace(
         "\t<External>null</External>\n",
         "\t<Item class=\"Other\">\n\t\t<Properties>\n\t\t\t<int name=\"FramerateCap\">5</int>\n\t\t</Properties>\n\t</Item>\n",
      );

      assert_eq!(read_value(&other, "int", "FramerateCap").as_deref(), Some("240"));
      assert!(is_settings_text(SAMPLE));
      assert!(!is_settings_text("<roblox></roblox>"));
      assert!(with_value("<roblox></roblox>", "int", "FramerateCap", Some("60")).is_none());
   }

   #[test]
   fn floats_match_by_value() {
      assert!(values_match("float", "0.300000012", "0.3"));
      assert!(!values_match("float", "0.4", "0.3"));
      assert!(values_match("bool", "true", " true"));
      assert!(!values_match("int", "60", "60.0"));
   }

   #[test]
   fn the_newest_player_settings_file_is_used() {
      let folder = std::env::temp_dir().join(format!("prismshade-user-settings-{}", std::process::id()));
      let _ = fs::remove_dir_all(&folder);
      fs::create_dir_all(&folder).unwrap();

      assert_eq!(settings_file(&folder), None);

      for name in ["GlobalBasicSettings_12.xml", "GlobalBasicSettings_13.xml", "GlobalBasicSettings_14_Studio.xml"] {
         fs::write(folder.join(name), SAMPLE).unwrap();
      }

      assert_eq!(settings_file(&folder), Some(folder.join("GlobalBasicSettings_13.xml")));
      let _ = fs::remove_dir_all(&folder);
   }
}
