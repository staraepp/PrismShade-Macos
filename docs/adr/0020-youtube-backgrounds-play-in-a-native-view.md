# ADR 0020: YouTube backgrounds play in a native view under the launcher

Status: accepted

Date: 2026-09-30

## Context

On 2026-09-30 the devs asked for a video background in the launcher that accepts video
files and YouTube videos. Files play in the launcher's own page (`docs/ARCHITECTURE.md`).
YouTube needs a choice, because every way to show a YouTube video behind the window
conflicts with something:

- YouTube's [Required Minimum Functionality](https://developers.google.com/youtube/terms/required-minimum-functionality)
  for the embedded player says: "You must not display overlays, frames, or other visual
  elements in front of any part of a YouTube embedded player". A background has the whole
  launcher in front of it.
- Downloading the video instead, for example with a bundled yt-dlp, breaks YouTube's terms
  of service, and the tool would need updating whenever YouTube changes.
- YouTube's embedded player needs an HTTP `Referer` naming the embedding site ("API Clients
  that use the YouTube embedded player ... must provide identification through the HTTP
  Referer request header"). The launcher's page is served from `tauri://localhost`, which
  gives none, so YouTube refuses the embed with error 153 in built apps while it plays in
  development over `http://localhost` ([tauri#14422](https://github.com/tauri-apps/tauri/issues/14422)).

The devs were shown these conflicts and chose to embed YouTube's player anyway, muted by
default with a Sound switch.

## Decision

The YouTube player runs in a second `WKWebView` that the launcher places under its own
page in the window's view hierarchy (`launcher/src-tauri/src/youtube_background.rs`). That
view loads a small page from a string with the base URL
`https://prism-shader.github.io/prismshade/`, as YouTube's own iOS player helper loads its
page with an https base URL. Nothing is fetched from that address; it names PrismShade as
the embedding site in the `Referer`. The page loads YouTube's IFrame Player API and plays
the video from `youtube-nocookie.com`, muted, without controls, looping from its start
time, in a non-persistent website data store, hidden from assistive technology.

- The launcher's page covers the player, so it is never clicked; the page draws the tint.
- The interface tells the view what to show through one command. Play, pause and sound
  changes run a script in the loaded page; a new video, or a change while the page still
  loads, loads the page again with the new values written in. The video ID is checked to
  be 11 letters, digits, dashes or underscores, and the start time a number up to a day,
  before either is written into the page.
- Before a link is used, YouTube's oEmbed endpoint is asked for the video with only its ID.
  It answers 401 or 403 when the owner turned embedding off and 400 or 404 for private,
  removed or unknown videos, so those are refused in Appearance with the reason instead of
  leaving an empty background.
- Like the waves, the 3D logo and a video file, the player pauses while Roblox runs, while
  the window is hidden and under Reduce motion.

## Consequences

- The embed does not follow YouTube's no-overlay rule. YouTube may limit or stop playback
  for the embedding site, and a later change on YouTube's side can break it; a file
  background is unaffected.
- The player needs the internet and shows YouTube's own title, captions, logo and, at
  times, ads; they cannot be turned off from outside the player.
- A failure after the check (an age-restricted or region-locked video, no connection)
  leaves the player hidden, so the window shows Glass under the tint. Appearance does not
  report it yet.
- Shared looks carry the YouTube video when it is the background.

## Verification

On 2026-09-30 (M2 Pro, macOS 27):

- The player page the launcher writes, loaded into a `WKWebView` configured as the
  launcher configures it (never shown) with the https base URL, reached YouTube's player
  with no error, and after the page's play command played (state 1, 4.2 s in 8 s). The same
  page loaded with no base URL got error 153 and never played.
- oEmbed answered with the title for a public video and 404 for an unknown ID.
- In a built launcher (debug build under another bundle ID), a video file background
  played from the asset protocol (1280 pixels wide, fully loaded, no error) and paused
  when Roblox started.

Not verified: the YouTube view inside a built launcher window (its place under the page,
the tint over it, resizing with the window), sound, ads, and macOS 14 and 15.
