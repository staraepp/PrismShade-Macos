#pragma once

#include <cstddef>
#include <cstdint>
#include <ctime>
#include <filesystem>
#include <string>
#include <vector>

// A recording is a folder named "<name>.prismclip". The game writes the first four
// files, the launcher's audio capture the next two, and the editor the last:
//
//    clip.json    what was recorded and how; rewritten when the recording ends
//    color.mov    ProRes 4444, the presented frame, opaque, as any player shows it
//    depth.mov    ProRes 4444, the frame's depth as 16-bit codes in alpha; its frame
//                 covers color.mov's frame, usually at the depth's own size
//    frames.bin   one fixed-size record per frame of both movies, in the same order
//    audio.caf    the game's sound
//    audio.json   audio.caf's state and host-time anchors
//    look.ini     the editor's look for this clip, a ReShade preset

inline constexpr char kPSClipExtension[] = ".prismclip";
inline constexpr char kPSClipInfoFile[] = "clip.json";
inline constexpr char kPSClipColorFile[] = "color.mov";
inline constexpr char kPSClipDepthFile[] = "depth.mov";
inline constexpr char kPSClipFramesFile[] = "frames.bin";
inline constexpr char kPSClipAudioFile[] = "audio.caf";
inline constexpr char kPSClipAudioInfoFile[] = "audio.json";
inline constexpr char kPSClipLookFile[] = "look.ini";

inline constexpr int kPSClipFormatVersion = 1;

// Depth is stored as a 16-bit code of log2 of Roblox's reversed-Z depth, so every
// distance keeps the same relative precision, about 0.01%, whatever the clip planes.
// Code 0 is depth 0 or less, where nothing was drawn; codes 1 to 65535 cover depth
// from 2^-20 to 1 in steps of 20/65535 octaves, and smaller depths keep code 1.
inline constexpr float kPSClipDepthOctaves = 20.0f;

uint16_t ps_clip_depth_code(float depth);
float ps_clip_depth_from_code(uint16_t code);

// The Metal functions that pack a frame into the movies and unpack its depth again,
// shared by the recorder and prismshade-render so both use the depth code above.
extern const char *const kPSClipShaderSource;

// Where a source frame lands in a stored one: as large as fits with its shape kept,
// centred, on whole pixels; the rest stays black with nothing drawn. Each stored
// pixel covers step x step source pixels and averages taps x taps samples of them.
struct PSClipPlacement {
   uint32_t x = 0;
   uint32_t y = 0;
   uint32_t width = 0;
   uint32_t height = 0;
   float step_x = 1.0f;
   float step_y = 1.0f;
   uint32_t taps = 1;
};

PSClipPlacement ps_clip_place(uint32_t source_width, uint32_t source_height, uint32_t output_width,
                              uint32_t output_height);

// ps_clip_pack_color's constants, laid out as the shader reads them.
struct PSClipColorConstants {
   uint32_t output_width = 0;
   uint32_t output_height = 0;
   uint32_t content_x = 0;
   uint32_t content_y = 0;
   uint32_t content_width = 0;
   uint32_t content_height = 0;
   float step_x = 1.0f;
   float step_y = 1.0f;
   uint32_t taps = 1;
   uint32_t source_is_srgb = 0;  // the presented format reads back linear light
};

// ps_clip_pack_depth's constants. A stored depth pixel finds its place in the
// presented frame through the color frame's placement, then takes the one depth
// texel there, since averaging depth across an edge invents a surface.
struct PSClipDepthConstants {
   uint32_t output_width = 0;
   uint32_t output_height = 0;
   uint32_t frame_width = 0;  // the stored color frame
   uint32_t frame_height = 0;
   uint32_t content_x = 0;  // where the presented frame lies in it
   uint32_t content_y = 0;
   uint32_t content_width = 0;
   uint32_t content_height = 0;
   uint32_t depth_valid = 0;
   uint32_t padding = 0;
};

// The stored size for a presented frame: the presented size, or max_height rows
// with the shape kept when it is taller. max_height 0 keeps the size.
void ps_clip_output_size(uint32_t source_width, uint32_t source_height, uint32_t max_height,
                         uint32_t &output_width, uint32_t &output_height);

// The stored size for depth: its own size when that fits in the stored color frame,
// which keeps it exactly as effects read it in the game, and otherwise as large as
// fits with its shape kept. Unknown depth (0x0) takes the color frame's size.
void ps_clip_depth_size(uint32_t depth_width, uint32_t depth_height, uint32_t color_width,
                        uint32_t color_height, uint32_t &output_width, uint32_t &output_height);

inline constexpr uint32_t kPSClipFrameDepthValid = 1u << 0;
inline constexpr uint32_t kPSClipFrameReversedZ = 1u << 1;

struct PSClipFrame {
   uint64_t host_time_ns = 0;    // when the frame was presented, on the host clock
   uint32_t index = 0;           // position in both movies, from 0
   uint32_t dropped_before = 0;  // frames lost since the previous record
   float near_plane = 0.0f;      // the clip planes effects were given for the frame
   float far_plane = 0.0f;
   uint32_t flags = 0;
};

// frames.bin is a 16-byte header, "PSFRAMES", the format version and the record
// size, then little-endian records. Later versions may grow the record; readers
// read the fields they know from each record.
inline constexpr size_t kPSClipFramesHeaderSize = 16;
inline constexpr size_t kPSClipFrameRecordSize = 32;

std::vector<uint8_t> ps_clip_frames_header();
void ps_clip_append_frame(std::vector<uint8_t> &bytes, const PSClipFrame &frame);

struct PSClipFramesRead {
   bool valid = false;
   std::string problem;
   std::vector<PSClipFrame> frames;
   size_t trailing_bytes = 0;  // a record cut off when the recording was interrupted
};

PSClipFramesRead ps_clip_parse_frames(const std::vector<uint8_t> &bytes);

struct PSClipInfo {
   // "recording" until the recording ends, then "complete", or "failed" when an
   // error ended it. Readers treat a clip still "recording" as interrupted.
   std::string state = "recording";
   std::string stop_reason;
   std::string created;  // local time, ISO 8601 with the offset
   std::string prismshade_version;
   std::string roblox_version;
   int64_t pid = 0;
   uint32_t width = 0;  // the stored frame
   uint32_t height = 0;
   uint32_t depth_width = 0;  // the stored depth
   uint32_t depth_height = 0;
   uint32_t source_width = 0;  // the presented frame
   uint32_t source_height = 0;
   uint32_t source_pixel_format = 0;  // MTLPixelFormat of the presented frame
   uint32_t frame_rate_cap = 0;
   uint64_t start_host_time_ns = 0;
   uint64_t frames = 0;  // counts written when the recording ends
   uint64_t dropped_frames = 0;
   uint64_t duration_ns = 0;
   bool roblox_ui = true;
   bool audio = false;  // game audio was asked for
   uint32_t seed = 0;
   // Where each frame's clip planes came from. "settings" means the depth settings
   // effects were given, not planes measured from Roblox's camera.
   std::string clip_planes = "settings";
};

std::string ps_clip_info_json(const PSClipInfo &info);
bool ps_clip_parse_info(const std::string &json, PSClipInfo &info, std::string &problem);

// Writes clip.json beside a partial file renamed over it, so a reader never sees
// half of it.
bool ps_clip_write_info(const std::filesystem::path &folder, const PSClipInfo &info,
                        std::string &problem);

struct PSClip {
   bool valid = false;
   std::string problem;
   PSClipInfo info;
   std::vector<PSClipFrame> frames;
   bool interrupted = false;  // the recording never ended; frames run to the last whole one
};

PSClip ps_clip_open(const std::filesystem::path &folder);

// "Recording 2026-09-29 at 20.15.03.prismclip", the name macOS gives screen
// recordings, with the extension that marks a clip.
std::string ps_clip_folder_name(const std::tm &local_time);

// audio.json's "state": where the launcher's recording of the game's sound for a
// clip stands (ADR 0017).
enum class PSClipAudioState {
   unknown,  // no audio.json yet, or a state this build does not know
   waiting,  // Roblox has not played any sound yet
   starting,  // the tap is being made; the first time, macOS asks for permission
   recording,
   complete,  // audio.caf is closed
   unavailable,  // this Mac cannot record another app's sound
   failed,  // there is no sound from here on
};

struct PSClipAudio {
   PSClipAudioState state = PSClipAudioState::unknown;
   std::string problem;  // why there is no sound, or a caution about it
};

// audio.json's state and problem. Anything unreadable leaves the state unknown.
PSClipAudio ps_clip_parse_audio(const std::string &json);

// A sample frame of audio.caf, from 0, and when it was heard on the host clock
// frames.bin uses.
struct PSClipSoundAnchor {
   uint64_t frame = 0;
   uint64_t host_time_ns = 0;
};

// audio.json in full, for readers that place the sound.
struct PSClipSoundInfo {
   PSClipAudio report;
   double sample_rate = 0.0;
   uint32_t channels = 0;
   std::string sample_format;  // "float32"
   uint64_t frames = 0;
   std::vector<PSClipSoundAnchor> anchors;  // in the order written, frames rising
};

// Anything unreadable leaves the state unknown; anchors that are not all readable
// leave none.
PSClipSoundInfo ps_clip_parse_sound_info(const std::string &json);
