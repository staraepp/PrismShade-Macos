// A Core Audio Format file of 32-bit float samples, written as sound arrives.
// The data chunk is the last chunk and says its size is unknown until the file
// is finished, which CAF allows, so a file cut off by a crash still plays up
// to its last whole frame.

use std::fs::{File, OpenOptions};
use std::io::{self, BufWriter, Read, Seek, SeekFrom, Write};
use std::path::Path;

const FLOAT_LITTLE_ENDIAN: u32 = 0b11;
const BYTES_PER_SAMPLE: u32 = 4;
const DATA_SIZE_OFFSET: u64 = 56;
const EDIT_COUNT_BYTES: u64 = 4;
const FILE_HEADER_BYTES: usize = 8;
const CHUNK_HEADER_BYTES: usize = 12;
const DESCRIPTION_BYTES: usize = 32;
const UNKNOWN_SIZE: u64 = u64::MAX;
// The renderer reads this much of a file to find its sound.
const HEAD_BYTES: u64 = 4096;

pub struct CafWriter {
   file: BufWriter<File>,
   channels: u32,
   frames: u64,
}

impl CafWriter {
   /// Starts a new file. A file already at `path` is refused rather than started
   /// over, so sound recorded earlier is never lost.
   pub fn create(path: &Path, sample_rate: f64, channels: u32) -> io::Result<CafWriter> {
      let created = OpenOptions::new().write(true).create_new(true).open(path)?;
      let mut file = BufWriter::new(created);

      file.write_all(b"caff")?;
      file.write_all(&1u16.to_be_bytes())?;
      file.write_all(&0u16.to_be_bytes())?;

      file.write_all(b"desc")?;
      file.write_all(&32i64.to_be_bytes())?;
      file.write_all(&sample_rate.to_be_bytes())?;
      file.write_all(b"lpcm")?;
      file.write_all(&FLOAT_LITTLE_ENDIAN.to_be_bytes())?;
      file.write_all(&(channels * BYTES_PER_SAMPLE).to_be_bytes())?;
      file.write_all(&1u32.to_be_bytes())?;
      file.write_all(&channels.to_be_bytes())?;
      file.write_all(&(BYTES_PER_SAMPLE * 8).to_be_bytes())?;

      file.write_all(b"data")?;
      file.write_all(&(-1i64).to_be_bytes())?;
      file.write_all(&0u32.to_be_bytes())?;

      Ok(CafWriter {
         file,
         channels,
         frames: 0,
      })
   }

   /// Appends whole frames of interleaved samples.
   pub fn write_interleaved(&mut self, samples: &[f32]) -> io::Result<()> {
      let whole_frames = samples.len() % self.channels as usize == 0;

      if !whole_frames {
         return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "samples do not fill whole frames",
         ));
      }

      for sample in samples {
         self.file.write_all(&sample.to_le_bytes())?;
      }

      self.frames += (samples.len() / self.channels as usize) as u64;
      Ok(())
   }

   pub fn frames(&self) -> u64 {
      self.frames
   }

   /// Writes the data chunk's size and returns the frames written.
   pub fn finish(mut self) -> io::Result<u64> {
      let sample_bytes = self.frames * u64::from(self.channels * BYTES_PER_SAMPLE);
      let data_size = (EDIT_COUNT_BYTES + sample_bytes) as i64;

      self.file.flush()?;

      let file = self.file.get_mut();
      file.seek(SeekFrom::Start(DATA_SIZE_OFFSET))?;
      file.write_all(&data_size.to_be_bytes())?;
      file.sync_all()?;

      Ok(self.frames)
   }
}

/// Whole frames of sound in a file the launcher wrote, read as the clip renderer
/// reads it (`PSClipSound.cpp`): interleaved 32-bit float samples, and a data
/// size left unknown, as by a crash, counts to the end of the file. None when the
/// renderer would play nothing.
pub fn playable_frames(path: &Path) -> Option<u64> {
   let file = File::open(path).ok()?;
   let file_size = file.metadata().ok()?.len();
   let mut head = Vec::new();

   file.take(HEAD_BYTES).read_to_end(&mut head).ok()?;

   if head.len() < FILE_HEADER_BYTES || &head[..4] != b"caff" {
      return None;
   }

   let mut description: Option<&[u8]> = None;
   let mut offset = FILE_HEADER_BYTES;

   while offset + CHUNK_HEADER_BYTES <= head.len() {
      let tag = &head[offset..offset + 4];
      let size = big_endian_u64(&head[offset + 4..]);
      let body = offset + CHUNK_HEADER_BYTES;

      if tag == b"desc" {
         let whole = size >= DESCRIPTION_BYTES as u64 && body + DESCRIPTION_BYTES <= head.len();

         if !whole {
            return None;
         }

         description = Some(&head[body..body + DESCRIPTION_BYTES]);
      } else if tag == b"data" {
         let channels = float_frame_channels(description?)?;
         let data_offset = body as u64 + EDIT_COUNT_BYTES;
         let present = file_size.saturating_sub(data_offset);
         let declared = if size != UNKNOWN_SIZE && size >= EDIT_COUNT_BYTES {
            size - EDIT_COUNT_BYTES
         } else {
            present
         };
         let frames = declared.min(present) / (u64::from(channels) * u64::from(BYTES_PER_SAMPLE));

         return (frames > 0).then_some(frames);
      }

      if size == UNKNOWN_SIZE || size > file_size {
         return None;
      }

      offset = body.checked_add(usize::try_from(size).ok()?)?;
   }

   None
}

// The channels of a description of interleaved little-endian 32-bit float
// samples a frame a packet, the only kind the renderer plays.
fn float_frame_channels(description: &[u8]) -> Option<u32> {
   let sample_rate = f64::from_bits(big_endian_u64(description));
   let linear_pcm = &description[8..12] == b"lpcm";
   let format_flags = big_endian_u32(&description[12..]);
   let bytes_per_packet = big_endian_u32(&description[16..]);
   let frames_per_packet = big_endian_u32(&description[20..]);
   let channels = big_endian_u32(&description[24..]);
   let bits = big_endian_u32(&description[28..]);
   let float_samples = linear_pcm
      && format_flags & FLOAT_LITTLE_ENDIAN == FLOAT_LITTLE_ENDIAN
      && bits == BYTES_PER_SAMPLE * 8
      && frames_per_packet == 1;
   let whole_frames =
      channels > 0 && u64::from(bytes_per_packet) == u64::from(channels) * u64::from(BYTES_PER_SAMPLE);
   let usable_rate = sample_rate.is_finite() && sample_rate > 0.0;

   (float_samples && whole_frames && usable_rate).then_some(channels)
}

fn big_endian_u64(bytes: &[u8]) -> u64 {
   u64::from_be_bytes([
      bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
   ])
}

fn big_endian_u32(bytes: &[u8]) -> u32 {
   u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]])
}

#[cfg(test)]
mod tests {
   use super::*;

   fn scratch(name: &str) -> std::path::PathBuf {
      let folder = std::env::temp_dir().join(format!("prismshade-caf-{}-{name}", std::process::id()));
      let _ = std::fs::remove_dir_all(&folder);
      std::fs::create_dir_all(&folder).unwrap();
      folder.join("audio.caf")
   }

   fn big_endian_u32(bytes: &[u8], at: usize) -> u32 {
      u32::from_be_bytes(bytes[at..at + 4].try_into().unwrap())
   }

   fn big_endian_i64(bytes: &[u8], at: usize) -> i64 {
      i64::from_be_bytes(bytes[at..at + 8].try_into().unwrap())
   }

   #[test]
   fn a_new_file_describes_float_samples_and_leaves_the_data_size_open() {
      let path = scratch("header");
      let writer = CafWriter::create(&path, 48000.0, 2).unwrap();
      drop(writer);

      let bytes = std::fs::read(&path).unwrap();

      assert_eq!(bytes.len(), 68);
      assert_eq!(&bytes[0..8], b"caff\x00\x01\x00\x00");
      assert_eq!(&bytes[8..12], b"desc");
      assert_eq!(big_endian_i64(&bytes, 12), 32);
      assert_eq!(f64::from_be_bytes(bytes[20..28].try_into().unwrap()), 48000.0);
      assert_eq!(&bytes[28..32], b"lpcm");
      assert_eq!(big_endian_u32(&bytes, 32), 3, "float, little-endian samples");
      assert_eq!(big_endian_u32(&bytes, 36), 8, "bytes a packet");
      assert_eq!(big_endian_u32(&bytes, 40), 1, "frames a packet");
      assert_eq!(big_endian_u32(&bytes, 44), 2, "channels");
      assert_eq!(big_endian_u32(&bytes, 48), 32, "bits a channel");
      assert_eq!(&bytes[52..56], b"data");
      assert_eq!(big_endian_i64(&bytes, 56), -1, "size unknown until finished");
      assert_eq!(big_endian_u32(&bytes, 64), 0, "edit count");
   }

   #[test]
   fn finishing_writes_the_samples_and_the_data_size() {
      let path = scratch("finish");
      let mut writer = CafWriter::create(&path, 44100.0, 2).unwrap();

      writer.write_interleaved(&[0.25, -0.5, 1.0, -1.0]).unwrap();
      writer.write_interleaved(&[0.125, 0.0]).unwrap();
      assert_eq!(writer.frames(), 3);

      let frames = writer.finish().unwrap();
      let bytes = std::fs::read(&path).unwrap();

      assert_eq!(frames, 3);
      assert_eq!(bytes.len(), 68 + 3 * 2 * 4);
      assert_eq!(
         big_endian_i64(&bytes, 56),
         4 + 3 * 2 * 4,
         "the edit count and the samples"
      );

      let samples: Vec<f32> = bytes[68..]
         .chunks(4)
         .map(|sample| f32::from_le_bytes(sample.try_into().unwrap()))
         .collect();
      assert_eq!(samples, vec![0.25, -0.5, 1.0, -1.0, 0.125, 0.0]);
   }

   #[test]
   fn samples_written_before_a_crash_stay_readable() {
      let path = scratch("crash");
      let mut writer = CafWriter::create(&path, 48000.0, 1).unwrap();

      writer.write_interleaved(&[0.5, 0.75]).unwrap();
      drop(writer);

      let bytes = std::fs::read(&path).unwrap();

      assert_eq!(big_endian_i64(&bytes, 56), -1);
      assert_eq!(
         bytes.len(),
         68 + 2 * 4,
         "dropping the writer flushes what it holds"
      );
   }

   #[test]
   fn a_file_already_there_is_never_started_over() {
      let path = scratch("existing");
      let mut writer = CafWriter::create(&path, 48000.0, 1).unwrap();

      writer.write_interleaved(&[0.5, 0.75]).unwrap();
      drop(writer);

      let earlier = std::fs::read(&path).unwrap();
      let refused = CafWriter::create(&path, 48000.0, 1);

      assert_eq!(
         refused.err().map(|error| error.kind()),
         Some(io::ErrorKind::AlreadyExists)
      );
      assert_eq!(std::fs::read(&path).unwrap(), earlier);
   }

   #[test]
   fn a_partial_frame_is_refused() {
      let path = scratch("partial");
      let mut writer = CafWriter::create(&path, 48000.0, 2).unwrap();

      assert!(writer.write_interleaved(&[0.5, 0.25, 0.125]).is_err());
      assert_eq!(writer.frames(), 0);
   }

   #[test]
   fn a_cut_off_file_plays_its_whole_frames() {
      let path = scratch("playable-cut-off");
      let mut writer = CafWriter::create(&path, 48000.0, 2).unwrap();

      writer.write_interleaved(&[0.5; 6]).unwrap();
      drop(writer);
      append(&path, &[0u8; 4]);

      assert_eq!(playable_frames(&path), Some(3));
   }

   #[test]
   fn a_finished_file_plays_the_frames_it_declares() {
      let path = scratch("playable-finished");
      let mut writer = CafWriter::create(&path, 48000.0, 2).unwrap();

      writer.write_interleaved(&[0.5; 6]).unwrap();
      writer.finish().unwrap();
      append(&path, &[0u8; 8]);

      assert_eq!(playable_frames(&path), Some(3));
   }

   #[test]
   fn files_without_float_frames_play_nothing() {
      let empty = scratch("playable-empty");
      let sixteen_bit = scratch("playable-16-bit");
      let foreign = scratch("playable-foreign");

      drop(CafWriter::create(&empty, 48000.0, 2).unwrap());

      let mut writer = CafWriter::create(&sixteen_bit, 48000.0, 2).unwrap();
      writer.write_interleaved(&[0.5; 6]).unwrap();
      drop(writer);

      let mut bytes = std::fs::read(&sixteen_bit).unwrap();
      bytes[48..52].copy_from_slice(&16u32.to_be_bytes());
      std::fs::write(&sixteen_bit, bytes).unwrap();
      std::fs::write(&foreign, b"RIFF\0\0\0\0WAVEfmt ").unwrap();

      assert_eq!(playable_frames(&empty), None);
      assert_eq!(playable_frames(&sixteen_bit), None);
      assert_eq!(playable_frames(&foreign), None);
      assert_eq!(playable_frames(&empty.with_file_name("missing.caf")), None);
   }

   fn append(path: &Path, bytes: &[u8]) {
      let mut file = OpenOptions::new().append(true).open(path).unwrap();

      file.write_all(bytes).unwrap();
   }
}
