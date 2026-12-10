// Taps one process's sound with a Core Audio process tap, read through a
// private aggregate device that holds the tap alone, so no microphone or other
// device is ever read. The tap functions are looked up when first used: they
// exist from macOS 14.2, and linking them would stop the launcher opening on
// 14.0 and 14.1, which it supports.

use std::ffi::{c_void, CStr};
use std::mem::size_of;
use std::ptr::NonNull;
use std::sync::{Arc, Mutex};

use block2::RcBlock;
use dispatch2::{DispatchQueue, DispatchRetained};
use objc2::rc::Retained;
use objc2::runtime::AnyObject;
use objc2::{AnyThread, Message};
use objc2_core_audio::{
   kAudioAggregateDeviceIsPrivateKey, kAudioAggregateDeviceIsStackedKey, kAudioAggregateDeviceNameKey,
   kAudioAggregateDeviceTapAutoStartKey, kAudioAggregateDeviceTapListKey, kAudioAggregateDeviceUIDKey,
   kAudioHardwarePropertyTranslatePIDToProcessObject, kAudioObjectPropertyElementMain,
   kAudioObjectPropertyScopeGlobal, kAudioObjectSystemObject, kAudioObjectUnknown,
   kAudioSubTapDriftCompensationKey, kAudioSubTapUIDKey, kAudioTapPropertyFormat,
   AudioDeviceCreateIOProcIDWithBlock, AudioDeviceDestroyIOProcID, AudioDeviceIOBlock, AudioDeviceIOProcID,
   AudioDeviceStart, AudioDeviceStop, AudioHardwareCreateAggregateDevice,
   AudioHardwareDestroyAggregateDevice, AudioObjectGetPropertyData, AudioObjectID,
   AudioObjectPropertyAddress, AudioObjectPropertySelector, CATapDescription, CATapMuteBehavior,
};
use objc2_core_audio_types::{
   kAudioFormatFlagIsFloat, kAudioFormatLinearPCM, AudioBuffer, AudioBufferList, AudioStreamBasicDescription,
   AudioTimeStamp, AudioTimeStampFlags,
};
use objc2_core_foundation::CFDictionary;
use objc2_foundation::{NSArray, NSDictionary, NSNumber, NSString, NSUUID};

use crate::recording_audio::host_ticks_to_ns;

const TAP_NAME: &str = "PrismShade recording";
// What AudioDeviceStart returned when nobody answered macOS's question
// whether the app may record other apps' sound: MACH_RCV_TIMED_OUT.
const MACH_RECEIVE_TIMED_OUT: i32 = 0x1000_4003;
const NOT_ALLOWED: &str =
   "macOS did not allow recording Roblox's sound; PrismShade can be allowed to record \
   other apps' sound in System Settings, Privacy & Security";
const QUEUE_LABEL: &str = "io.github.prism-shader.prismshade.recording-audio";
const UNSUPPORTED: &str = "game sound needs macOS 14.2 or later";

type CreateProcessTap = unsafe extern "C-unwind" fn(*const CATapDescription, *mut AudioObjectID) -> i32;
type DestroyProcessTap = unsafe extern "C-unwind" fn(AudioObjectID) -> i32;

#[derive(Clone, Copy)]
struct TapFunctions {
   create: CreateProcessTap,
   destroy: DestroyProcessTap,
}

/// One buffer of sound as it arrives: interleaved samples in the tap's format,
/// the device's sample time of the first frame, and when that frame was heard
/// on the host clock.
pub struct AudioChunk<'a> {
   pub format: TapFormat,
   pub samples: &'a [f32],
   pub frames: u64,
   pub sample_time: f64,
   pub host_time_ns: u64,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct TapFormat {
   pub sample_rate: f64,
   pub channels: u32,
}

#[derive(Debug, PartialEq)]
pub enum TapError {
   /// This Mac cannot tap another process's sound.
   Unsupported(String),
   /// The process has not played any sound yet, so there is nothing to tap.
   NoSoundYet,
   Failed(String),
}

/// Whether `pid` has opened its sound, so a tap would have something to read.
/// Asks macOS nothing that needs permission.
pub fn process_has_sound(pid: u32) -> Result<bool, TapError> {
   if tap_functions().is_none() {
      return Err(TapError::Unsupported(UNSUPPORTED.into()));
   }

   match process_object(pid) {
      Ok(_) => Ok(true),
      Err(TapError::NoSoundYet) => Ok(false),
      Err(error) => Err(error),
   }
}

fn tap_functions() -> Option<TapFunctions> {
   // SAFETY: dlsym looks names up in the images already loaded, CoreAudio among them.
   let (create, destroy) = unsafe {
      (
         libc::dlsym(libc::RTLD_DEFAULT, c"AudioHardwareCreateProcessTap".as_ptr()),
         libc::dlsym(libc::RTLD_DEFAULT, c"AudioHardwareDestroyProcessTap".as_ptr()),
      )
   };

   if create.is_null() || destroy.is_null() {
      return None;
   }

   // SAFETY: both symbols have these signatures in the macOS 14.2 SDK's AudioHardwareTapping.h.
   unsafe {
      Some(TapFunctions {
         create: std::mem::transmute::<*mut c_void, CreateProcessTap>(create),
         destroy: std::mem::transmute::<*mut c_void, DestroyProcessTap>(destroy),
      })
   }
}

/// Core Audio's status codes are often four characters.
pub fn status_text(status: i32) -> String {
   let bytes = status.to_be_bytes();
   let readable = bytes.iter().all(|byte| byte.is_ascii_graphic() || *byte == b' ');

   if readable {
      format!("'{}' ({status})", String::from_utf8_lossy(&bytes))
   } else {
      status.to_string()
   }
}

/// Interleaves whole frames from buffers that each hold some channels of every
/// frame, as Core Audio delivers interleaved or one-channel buffers, and
/// returns the frames written.
pub fn interleave_into(out: &mut Vec<f32>, buffers: &[(&[f32], usize)]) -> usize {
   let frames = buffers
      .iter()
      .map(|(samples, channels)| samples.len() / (*channels).max(1))
      .min()
      .unwrap_or(0);

   out.clear();

   for frame in 0..frames {
      for (samples, channels) in buffers {
         out.extend_from_slice(&samples[frame * channels..(frame + 1) * channels]);
      }
   }

   frames
}

struct Receiver {
   format: TapFormat,
   deliver: Box<dyn FnMut(&AudioChunk) + Send>,
   samples: Vec<f32>,
   timebase: (u32, u32),
}

impl Receiver {
   /// # Safety
   /// `input` must be the buffer list Core Audio passed to the IO block.
   unsafe fn receive(&mut self, input: &AudioBufferList, time: &AudioTimeStamp) {
      let count = input.mNumberBuffers as usize;
      // SAFETY: an AudioBufferList holds mNumberBuffers buffers from mBuffers on.
      let buffers: &[AudioBuffer] = unsafe { std::slice::from_raw_parts(input.mBuffers.as_ptr(), count) };
      let slices: Vec<(&[f32], usize)> = buffers
         .iter()
         .filter(|buffer| !buffer.mData.is_null() && buffer.mNumberChannels > 0)
         .map(|buffer| {
            let samples = buffer.mDataByteSize as usize / size_of::<f32>();
            // SAFETY: the tap's format is 32-bit float, checked before the device started.
            let slice = unsafe { std::slice::from_raw_parts(buffer.mData as *const f32, samples) };
            (slice, buffer.mNumberChannels as usize)
         })
         .collect();

      let frames = interleave_into(&mut self.samples, &slices);

      if frames == 0 {
         return;
      }

      let host_time_valid = time.mFlags.contains(AudioTimeStampFlags::HostTimeValid);
      let ticks = if host_time_valid {
         time.mHostTime
      } else {
         // SAFETY: mach_absolute_time has no preconditions.
         unsafe { mach_absolute_time() }
      };

      (self.deliver)(&AudioChunk {
         format: self.format,
         samples: &self.samples,
         frames: frames as u64,
         sample_time: time.mSampleTime,
         host_time_ns: host_ticks_to_ns(ticks, self.timebase.0, self.timebase.1),
      });
   }
}

type IoClosure = dyn Fn(
   NonNull<AudioTimeStamp>,
   NonNull<AudioBufferList>,
   NonNull<AudioTimeStamp>,
   NonNull<AudioBufferList>,
   NonNull<AudioTimeStamp>,
);

/// The IO block, kept until the device no longer calls it.
struct IoBlock {
   _block: RcBlock<IoClosure>,
}

// SAFETY: the block's closure holds only an Arc<Mutex<Receiver>>, which is Send,
// and a heap block may be released on any thread.
unsafe impl Send for IoBlock {}

/// A running tap. Dropping it stops the sound and removes the tap and its device.
pub struct ProcessTap {
   functions: TapFunctions,
   tap: AudioObjectID,
   aggregate: AudioObjectID,
   io_proc: AudioDeviceIOProcID,
   started: bool,
   queue: Option<DispatchRetained<DispatchQueue>>,
   block: Option<IoBlock>,
   format: TapFormat,
}

impl ProcessTap {
   /// Taps `pid`'s sound. `deliver` runs on a queue of the tap's own for every
   /// buffer, until the tap is dropped.
   pub fn start(pid: u32, deliver: impl FnMut(&AudioChunk) + Send + 'static) -> Result<ProcessTap, TapError> {
      let functions = tap_functions().ok_or_else(|| TapError::Unsupported(UNSUPPORTED.into()))?;
      let process = process_object(pid)?;

      let mut tap = ProcessTap {
         functions,
         tap: kAudioObjectUnknown,
         aggregate: kAudioObjectUnknown,
         io_proc: None,
         started: false,
         queue: None,
         block: None,
         format: TapFormat {
            sample_rate: 0.0,
            channels: 0,
         },
      };

      let description = tap_description(process);
      // SAFETY: the description is a live CATapDescription and tap.tap a valid out pointer.
      let status = unsafe { (functions.create)(Retained::as_ptr(&description), &mut tap.tap) };

      if status != 0 || tap.tap == kAudioObjectUnknown {
         return Err(TapError::Failed(format!(
            "the sound tap could not be made: {}",
            status_text(status)
         )));
      }

      let format = read_property::<AudioStreamBasicDescription>(tap.tap, kAudioTapPropertyFormat).map_err(
         |status| {
            TapError::Failed(format!(
               "the tap's format could not be read: {}",
               status_text(status)
            ))
         },
      )?;
      let is_float = format.mFormatID == kAudioFormatLinearPCM
         && format.mFormatFlags & kAudioFormatFlagIsFloat != 0
         && format.mBitsPerChannel == 32;

      if !is_float || format.mChannelsPerFrame == 0 {
         return Err(TapError::Failed(format!(
            "the tap delivers {} channels of {} bits in format {}, not 32-bit float",
            format.mChannelsPerFrame,
            format.mBitsPerChannel,
            status_text(format.mFormatID as i32)
         )));
      }

      tap.format = TapFormat {
         sample_rate: format.mSampleRate,
         channels: format.mChannelsPerFrame,
      };

      // SAFETY: the description's UUID is set when it is made, and the tap's UID is that UUID.
      let tap_uid = unsafe { description.UUID().UUIDString() };
      let aggregate_description = aggregate_description(&tap_uid);
      // SAFETY: NSDictionary is toll-free bridged with CFDictionary.
      let dictionary = unsafe { &*Retained::as_ptr(&aggregate_description).cast::<CFDictionary>() };
      // SAFETY: the dictionary describes an aggregate device, as the header documents.
      let status =
         unsafe { AudioHardwareCreateAggregateDevice(dictionary, NonNull::from(&mut tap.aggregate)) };

      if status != 0 {
         return Err(TapError::Failed(format!(
            "the device that reads the tap could not be made: {}",
            status_text(status)
         )));
      }

      let receiver = Arc::new(Mutex::new(Receiver {
         format: tap.format,
         deliver: Box::new(deliver),
         samples: Vec::new(),
         timebase: timebase(),
      }));
      let block_receiver = Arc::clone(&receiver);
      let block: RcBlock<IoClosure> = RcBlock::new(
         move |_now: NonNull<AudioTimeStamp>,
               input: NonNull<AudioBufferList>,
               input_time: NonNull<AudioTimeStamp>,
               _output: NonNull<AudioBufferList>,
               _output_time: NonNull<AudioTimeStamp>| {
            let Ok(mut receiver) = block_receiver.lock() else {
               return;
            };

            // SAFETY: Core Audio passes valid pointers for the duration of the call.
            unsafe { receiver.receive(input.as_ref(), input_time.as_ref()) };
         },
      );
      let queue = DispatchQueue::new(QUEUE_LABEL, None);
      let block_pointer: AudioDeviceIOBlock = RcBlock::as_ptr(&block);

      // SAFETY: the block and the queue outlive the IO proc; drop destroys it first.
      let status = unsafe {
         AudioDeviceCreateIOProcIDWithBlock(
            NonNull::from(&mut tap.io_proc),
            tap.aggregate,
            Some(&queue),
            block_pointer,
         )
      };

      tap.block = Some(IoBlock { _block: block });
      tap.queue = Some(queue);

      if status != 0 {
         return Err(TapError::Failed(format!(
            "the sound could not be read: {}",
            status_text(status)
         )));
      }

      // Waits while macOS asks whether the launcher may record other apps' sound.
      // SAFETY: the aggregate device and its IO proc exist.
      let status = unsafe { AudioDeviceStart(tap.aggregate, tap.io_proc) };

      if status == MACH_RECEIVE_TIMED_OUT {
         return Err(TapError::Failed(NOT_ALLOWED.into()));
      }

      if status != 0 {
         return Err(TapError::Failed(format!(
            "the sound did not start: {}",
            status_text(status)
         )));
      }

      tap.started = true;
      Ok(tap)
   }

   pub fn format(&self) -> TapFormat {
      self.format
   }
}

impl Drop for ProcessTap {
   fn drop(&mut self) {
      // SAFETY: each object is destroyed once, in the reverse order it was made.
      unsafe {
         if self.started {
            AudioDeviceStop(self.aggregate, self.io_proc);
         }

         // A buffer already handed to the queue finishes before its receiver goes.
         if let Some(queue) = &self.queue {
            queue.exec_sync(|| {});
         }

         if self.io_proc.is_some() {
            AudioDeviceDestroyIOProcID(self.aggregate, self.io_proc);
         }

         if self.aggregate != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(self.aggregate);
         }

         if self.tap != kAudioObjectUnknown {
            (self.functions.destroy)(self.tap);
         }
      }

      self.block = None;
   }
}

fn process_object(pid: u32) -> Result<AudioObjectID, TapError> {
   let address = AudioObjectPropertyAddress {
      mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain,
   };
   let qualifier = pid as libc::pid_t;
   let mut object: AudioObjectID = kAudioObjectUnknown;
   let mut size = size_of::<AudioObjectID>() as u32;

   // SAFETY: the qualifier is a pid_t and the data an AudioObjectID, as the header documents.
   let status = unsafe {
      AudioObjectGetPropertyData(
         kAudioObjectSystemObject as AudioObjectID,
         NonNull::from(&address),
         size_of::<libc::pid_t>() as u32,
         (&qualifier as *const libc::pid_t).cast(),
         NonNull::from(&mut size),
         NonNull::from(&mut object).cast(),
      )
   };

   if status != 0 {
      return Err(TapError::Failed(format!(
         "Roblox's sound could not be found: {}",
         status_text(status)
      )));
   }

   // An unknown object is not an error: the process has not opened its sound yet.
   if object == kAudioObjectUnknown {
      return Err(TapError::NoSoundYet);
   }

   Ok(object)
}

fn read_property<T: Copy>(object: AudioObjectID, selector: AudioObjectPropertySelector) -> Result<T, i32> {
   let address = AudioObjectPropertyAddress {
      mSelector: selector,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain,
   };
   let mut value = std::mem::MaybeUninit::<T>::zeroed();
   let mut size = size_of::<T>() as u32;

   // SAFETY: the caller names a property whose data is a T.
   let status = unsafe {
      AudioObjectGetPropertyData(
         object,
         NonNull::from(&address),
         0,
         std::ptr::null(),
         NonNull::from(&mut size),
         NonNull::new_unchecked(value.as_mut_ptr().cast()),
      )
   };

   if status != 0 {
      return Err(status);
   }

   // SAFETY: zeroed memory is a valid T for the plain structs read here, and Core Audio filled it.
   Ok(unsafe { value.assume_init() })
}

fn tap_description(process: AudioObjectID) -> Retained<CATapDescription> {
   let processes = NSArray::from_retained_slice(&[NSNumber::new_u32(process)]);

   // SAFETY: a stereo mixdown of processes is documented to take an array of process objects.
   unsafe {
      let description = CATapDescription::initStereoMixdownOfProcesses(CATapDescription::alloc(), &processes);
      description.setName(&NSString::from_str(TAP_NAME));
      description.setPrivate(true);
      description.setMuteBehavior(CATapMuteBehavior::Unmuted);
      description
   }
}

fn key(name: &CStr) -> Retained<NSString> {
   NSString::from_str(&name.to_string_lossy())
}

fn object<T: Message>(value: Retained<T>) -> Retained<AnyObject> {
   // SAFETY: every Objective-C object is an AnyObject.
   unsafe { Retained::cast_unchecked(value) }
}

/// A private device holding the tap alone. It starts at once rather than
/// waiting for the process's first sound, so its time runs from the start.
fn aggregate_description(tap_uid: &NSString) -> Retained<NSDictionary<NSString, AnyObject>> {
   let tap = NSDictionary::<NSString, AnyObject>::from_retained_objects(
      &[&*key(kAudioSubTapUIDKey), &*key(kAudioSubTapDriftCompensationKey)],
      &[object(tap_uid.retain()), object(NSNumber::new_bool(true))],
   );
   let taps = NSArray::from_retained_slice(&[tap]);

   NSDictionary::<NSString, AnyObject>::from_retained_objects(
      &[
         &*key(kAudioAggregateDeviceNameKey),
         &*key(kAudioAggregateDeviceUIDKey),
         &*key(kAudioAggregateDeviceIsPrivateKey),
         &*key(kAudioAggregateDeviceIsStackedKey),
         &*key(kAudioAggregateDeviceTapAutoStartKey),
         &*key(kAudioAggregateDeviceTapListKey),
      ],
      &[
         object(NSString::from_str(TAP_NAME)),
         object(NSUUID::new().UUIDString()),
         object(NSNumber::new_bool(true)),
         object(NSNumber::new_bool(false)),
         object(NSNumber::new_bool(false)),
         object(taps),
      ],
   )
}

#[repr(C)]
struct MachTimebaseInfo {
   numer: u32,
   denom: u32,
}

extern "C" {
   fn mach_absolute_time() -> u64;
   fn mach_timebase_info(info: *mut MachTimebaseInfo) -> libc::c_int;
}

fn timebase() -> (u32, u32) {
   let mut info = MachTimebaseInfo { numer: 1, denom: 1 };

   // SAFETY: mach_timebase_info fills the struct it is given.
   unsafe { mach_timebase_info(&mut info) };
   (info.numer, info.denom.max(1))
}

#[cfg(test)]
mod tests {
   use super::*;

   #[test]
   fn one_interleaved_buffer_is_copied_as_it_is() {
      let mut out = Vec::new();
      let frames = interleave_into(&mut out, &[(&[0.1, 0.2, 0.3, 0.4, 0.5, 0.6], 2)]);

      assert_eq!(frames, 3);
      assert_eq!(out, vec![0.1, 0.2, 0.3, 0.4, 0.5, 0.6]);
   }

   #[test]
   fn one_buffer_a_channel_is_interleaved() {
      let mut out = vec![9.0];
      let frames = interleave_into(&mut out, &[(&[0.1, 0.3, 0.5], 1), (&[0.2, 0.4, 0.6], 1)]);

      assert_eq!(frames, 3);
      assert_eq!(out, vec![0.1, 0.2, 0.3, 0.4, 0.5, 0.6]);
   }

   #[test]
   fn only_frames_every_buffer_holds_are_kept() {
      let mut out = Vec::new();
      let frames = interleave_into(&mut out, &[(&[0.1, 0.3, 0.5], 1), (&[0.2, 0.4], 1)]);

      assert_eq!(frames, 2);
      assert_eq!(out, vec![0.1, 0.2, 0.3, 0.4]);
      assert_eq!(interleave_into(&mut out, &[]), 0);
      assert!(out.is_empty());
   }

   #[test]
   fn status_codes_read_as_their_four_characters() {
      assert_eq!(status_text(0x21_6f_62_6a), "'!obj' (560947818)");
      assert_eq!(status_text(-50), "-50");
   }

   #[test]
   fn this_mac_can_tap_sound() {
      assert!(
         tap_functions().is_some(),
         "macOS 14.2 or later has the tap functions"
      );
   }

   // Plays a soft 440 Hz tone with afplay and taps it for two seconds. macOS asks once
   // whether the app running the test may record other apps' sound; until it is
   // allowed, the tap hears silence. Run with `cargo test -- --ignored tap_hears`.
   #[test]
   #[ignore]
   fn tap_hears_a_playing_process() {
      let folder = std::env::temp_dir().join(format!("prismshade-tap-{}", std::process::id()));
      let _ = std::fs::remove_dir_all(&folder);
      std::fs::create_dir_all(&folder).unwrap();

      let tone = folder.join("tone.caf");
      let mut writer = crate::caf::CafWriter::create(&tone, 48000.0, 1).unwrap();
      let samples: Vec<f32> = (0..48000 * 3)
         .map(|frame| (2.0 * std::f32::consts::PI * 440.0 * frame as f32 / 48000.0).sin() * 0.05)
         .collect();
      writer.write_interleaved(&samples).unwrap();
      writer.finish().unwrap();

      let mut player = std::process::Command::new("/usr/bin/afplay")
         .arg(&tone)
         .spawn()
         .unwrap();
      std::thread::sleep(std::time::Duration::from_millis(700));

      let heard = Arc::new(Mutex::new((Vec::<f32>::new(), Vec::<(f64, u64)>::new())));
      let sink = Arc::clone(&heard);
      let tap = ProcessTap::start(player.id(), move |chunk: &AudioChunk| {
         let mut heard = sink.lock().unwrap();
         heard.0.extend_from_slice(chunk.samples);
         heard.1.push((chunk.sample_time, chunk.host_time_ns));
      });

      let tap = match tap {
         Ok(tap) => tap,
         Err(error) => {
            let _ = player.kill();
            let _ = player.wait();
            panic!("the tap did not start: {error:?}");
         }
      };
      let format = tap.format();

      std::thread::sleep(std::time::Duration::from_secs(2));
      drop(tap);
      let _ = player.kill();
      let _ = player.wait();

      let heard = heard.lock().unwrap();
      let channels = format.channels as usize;
      let frames = heard.0.len() / channels;
      let left: Vec<f32> = heard.0.iter().step_by(channels).copied().collect();
      let peak = left.iter().fold(0.0f32, |peak, sample| peak.max(sample.abs()));
      let rising = left
         .windows(2)
         .filter(|pair| pair[0] < 0.0 && pair[1] >= 0.0)
         .count();
      let seconds = frames as f64 / format.sample_rate;

      println!(
         "format {format:?}, {frames} frames in {} buffers, {seconds:.3} s, peak {peak:.3}, {:.1} Hz",
         heard.1.len(),
         rising as f64 / seconds
      );

      assert!(
         (1.5..2.5).contains(&seconds),
         "about two seconds of frames arrived"
      );
      assert!(
         peak > 0.02,
         "the tap heard the tone; silence means macOS has not allowed the recording"
      );
      assert!(
         ((rising as f64 / seconds) - 440.0).abs() < 10.0,
         "the tone keeps its pitch"
      );
   }
}
