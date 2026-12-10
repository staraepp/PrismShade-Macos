use std::fs::File;
use std::io::Read;
use std::path::Path;

// Mach-O and universal ("fat") file headers, from <mach-o/loader.h> and
// <mach-o/fat.h>. Thin headers are in the file's byte order, which is little
// endian on every Mac PrismShade supports; fat headers are always big endian.
const MH_MAGIC: u32 = 0xfeed_face;
const MH_MAGIC_64: u32 = 0xfeed_facf;
const FAT_MAGIC: u32 = 0xcafe_babe;
const FAT_MAGIC_64: u32 = 0xcafe_babf;
const FAT_ARCH_SIZE: usize = 20;
const FAT_ARCH_64_SIZE: usize = 32;

const CPU_TYPE_X86: u32 = 7;
const CPU_TYPE_ARM: u32 = 12;
const CPU_ARCH_ABI64: u32 = 0x0100_0000;
const CPU_TYPE_X86_64: u32 = CPU_TYPE_X86 | CPU_ARCH_ABI64;
const CPU_TYPE_ARM64: u32 = CPU_TYPE_ARM | CPU_ARCH_ABI64;
const CPU_SUBTYPE_ARM64E: u32 = 2;
const CPU_SUBTYPE_MASK: u32 = 0x00ff_ffff;

// Java class files share the fat magic number; their next field is a version
// far above any real count of architectures.
const MAXIMUM_FAT_ARCHITECTURES: usize = 16;
const HEADER_BYTES: u64 = 4096;

fn architecture_name(cpu_type: u32, cpu_subtype: u32) -> String {
   match cpu_type {
      CPU_TYPE_ARM64 if cpu_subtype & CPU_SUBTYPE_MASK == CPU_SUBTYPE_ARM64E => "arm64e".to_string(),
      CPU_TYPE_ARM64 => "arm64".to_string(),
      CPU_TYPE_X86_64 => "x86_64".to_string(),
      CPU_TYPE_X86 => "i386".to_string(),
      _ => format!("cpu type {cpu_type:#x}"),
   }
}

fn big_endian(bytes: &[u8], offset: usize) -> Option<u32> {
   Some(u32::from_be_bytes(
      bytes.get(offset..offset + 4)?.try_into().ok()?,
   ))
}

fn little_endian(bytes: &[u8], offset: usize) -> Option<u32> {
   Some(u32::from_le_bytes(
      bytes.get(offset..offset + 4)?.try_into().ok()?,
   ))
}

/// The CPU architectures a Mach-O header has code for, such as "arm64" or
/// "x86_64". Empty when the bytes are not a Mach-O file.
pub fn parse(bytes: &[u8]) -> Vec<String> {
   let Some(fat_magic) = big_endian(bytes, 0) else {
      return Vec::new();
   };

   let entry_size = match fat_magic {
      FAT_MAGIC => FAT_ARCH_SIZE,
      FAT_MAGIC_64 => FAT_ARCH_64_SIZE,
      _ => {
         let thin_magic = little_endian(bytes, 0).unwrap_or_default();
         let is_thin = thin_magic == MH_MAGIC || thin_magic == MH_MAGIC_64;

         return match (is_thin, little_endian(bytes, 4), little_endian(bytes, 8)) {
            (true, Some(cpu_type), Some(cpu_subtype)) => vec![architecture_name(cpu_type, cpu_subtype)],
            _ => Vec::new(),
         };
      }
   };

   let count = big_endian(bytes, 4).unwrap_or_default() as usize;

   if count == 0 || count > MAXIMUM_FAT_ARCHITECTURES {
      return Vec::new();
   }

   (0..count)
      .filter_map(|index| {
         let entry = 8 + index * entry_size;

         Some(architecture_name(
            big_endian(bytes, entry)?,
            big_endian(bytes, entry + 4)?,
         ))
      })
      .collect()
}

pub fn architectures(path: &Path) -> Vec<String> {
   let mut header = Vec::new();
   let read = File::open(path).and_then(|file| file.take(HEADER_BYTES).read_to_end(&mut header));

   match read {
      Ok(_) => parse(&header),
      Err(_) => Vec::new(),
   }
}

// arm64 and arm64e count as one family: whether an arm64e process takes an
// arm64 library is left to dyld rather than refused here.
fn family(architecture: &str) -> &str {
   match architecture {
      "arm64e" => "arm64",
      other => other,
   }
}

/// Whether a process built for `process` can load a library built for
/// `library`. Unknown architectures on either side never block a launch.
pub fn can_load(process: &[String], library: &[String]) -> bool {
   if process.is_empty() || library.is_empty() {
      return true;
   }

   process
      .iter()
      .any(|wanted| library.iter().any(|offered| family(wanted) == family(offered)))
}

#[cfg(test)]
mod tests {
   use super::*;

   fn thin(cpu_type: u32, cpu_subtype: u32) -> Vec<u8> {
      [MH_MAGIC_64, cpu_type, cpu_subtype, 6]
         .iter()
         .flat_map(|value| value.to_le_bytes())
         .collect()
   }

   fn fat(entries: &[(u32, u32)]) -> Vec<u8> {
      let mut bytes = Vec::new();
      bytes.extend(FAT_MAGIC.to_be_bytes());
      bytes.extend((entries.len() as u32).to_be_bytes());

      for (cpu_type, cpu_subtype) in entries {
         for value in [*cpu_type, *cpu_subtype, 16384, 4096, 14] {
            bytes.extend(value.to_be_bytes());
         }
      }

      bytes
   }

   fn names(list: &[&str]) -> Vec<String> {
      list.iter().map(|name| name.to_string()).collect()
   }

   #[test]
   fn thin_and_universal_headers_name_their_architectures() {
      assert_eq!(parse(&thin(CPU_TYPE_ARM64, 0)), names(&["arm64"]));
      assert_eq!(parse(&thin(CPU_TYPE_X86_64, 3)), names(&["x86_64"]));
      assert_eq!(parse(&thin(CPU_TYPE_ARM64, 0x8000_0002)), names(&["arm64e"]));
      assert_eq!(
         parse(&fat(&[(CPU_TYPE_X86_64, 3), (CPU_TYPE_ARM64, 0)])),
         names(&["x86_64", "arm64"])
      );
   }

   #[test]
   fn other_files_have_no_architectures() {
      let java_class = [0xca, 0xfe, 0xba, 0xbe, 0x00, 0x00, 0x00, 0x41];

      assert!(parse(b"#!/bin/bash\n").is_empty());
      assert!(parse(&java_class).is_empty());
      assert!(parse(&[0xcf, 0xfa]).is_empty());
   }

   #[test]
   fn an_intel_only_roblox_cannot_load_an_apple_silicon_runtime() {
      assert!(!can_load(&names(&["x86_64"]), &names(&["arm64"])));
      assert!(can_load(&names(&["x86_64", "arm64"]), &names(&["arm64"])));
      assert!(can_load(&names(&["arm64e"]), &names(&["arm64"])));
      assert!(can_load(&[], &names(&["arm64"])));
   }
}
