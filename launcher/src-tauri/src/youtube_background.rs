// A YouTube video behind the launcher. YouTube's embedded player needs an HTTP
// Referer and refuses the page the launcher is served from (tauri://localhost,
// "error 153"), so the player lives in a second web view of its own under the
// launcher's page, loaded from a string with an https base URL, as YouTube's
// own iOS player helper does. That view is never clicked: the launcher's page
// covers it. Only the video's ID goes to YouTube before it plays: the check
// that YouTube has it and allows it to be embedded.

use std::process::Command;
use std::sync::mpsc;
use std::sync::Mutex;
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::Value;
use tauri::{Url, WebviewWindow};

const CURL: &str = "/usr/bin/curl";
const REQUEST_SECONDS: &str = "10";
// A day; YouTube's longest videos are shorter.
const LATEST_START_SECONDS: u32 = 86_400;
// The page the player is loaded as. Nothing is fetched from it; it names
// PrismShade to YouTube as the embedding site.
const PLAYER_BASE_URL: &str = "https://prism-shader.github.io/prismshade/";
// The player page puts what stops it into its own title, which the launcher
// reads back; nothing else can see inside that view.
const PROBLEM_TITLE_PREFIX: &str = "prism-problem:";
const START_TIMEOUT_SECONDS: u32 = 25;
const PLAYER_ANSWER_SECONDS: u64 = 2;

static LAST_PROBLEM: Mutex<Option<String>> = Mutex::new(None);

#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct YoutubeVideo {
   pub id: String,
   pub start: u32,
   pub title: String,
}

/// What the player should show, as the interface asks for it.
#[derive(Clone, Debug, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PlayerState {
   pub id: String,
   pub start: u32,
   pub playing: bool,
   pub sound: bool,
}

fn is_video_id(text: &str) -> bool {
   let has_length = text.len() == 11;

   has_length
      && text
         .bytes()
         .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_')
}

// "90", "90s", "1m30s" or "1h2m3s", as YouTube writes a start time.
fn seconds_in(text: &str) -> Option<u32> {
   if let Ok(seconds) = text.parse::<u32>() {
      return Some(seconds);
   }

   let mut total: u32 = 0;
   let mut number = String::new();

   for character in text.chars() {
      if character.is_ascii_digit() {
         number.push(character);
         continue;
      }

      let unit = match character {
         'h' => 3600,
         'm' => 60,
         's' => 1,
         _ => return None,
      };
      let value: u32 = number.parse().ok()?;

      total = total.checked_add(value.checked_mul(unit)?)?;
      number.clear();
   }

   number.is_empty().then_some(total)
}

fn start_in(url: &Url) -> u32 {
   let from_query = url
      .query_pairs()
      .find(|(key, _)| key == "t" || key == "start")
      .and_then(|(_, value)| seconds_in(&value));
   let from_fragment = url
      .fragment()
      .and_then(|fragment| fragment.strip_prefix("t="))
      .and_then(seconds_in);

   from_query.or(from_fragment).unwrap_or(0).min(LATEST_START_SECONDS)
}

fn is_youtube_host(host: &str) -> bool {
   let host = host.strip_prefix("www.").unwrap_or(host);

   matches!(
      host,
      "youtube.com" | "m.youtube.com" | "music.youtube.com" | "youtube-nocookie.com"
   )
}

/// The video a pasted link, or a bare video ID, points at, and where it starts.
pub fn parse_link(text: &str) -> Result<(String, u32), String> {
   let text = text.trim();
   let not_a_video = || "Paste a link to a YouTube video, such as youtube.com/watch?v=… or youtu.be/….".to_string();

   if is_video_id(text) {
      return Ok((text.to_string(), 0));
   }

   let with_scheme = if text.contains("://") {
      text.to_string()
   } else {
      format!("https://{text}")
   };
   let url = Url::parse(&with_scheme).map_err(|_| not_a_video())?;
   let host = url.host_str().unwrap_or_default().to_ascii_lowercase();
   let segments: Vec<&str> = url.path_segments().map(|parts| parts.collect()).unwrap_or_default();

   let id = if host == "youtu.be" || host == "www.youtu.be" {
      segments.first().map(|segment| segment.to_string())
   } else if is_youtube_host(&host) {
      match segments.as_slice() {
         ["watch", ..] => url
            .query_pairs()
            .find(|(key, _)| key == "v")
            .map(|(_, value)| value.into_owned()),
         ["embed" | "shorts" | "live" | "v", id, ..] => Some(id.to_string()),
         ["playlist", ..] => return Err("Paste a link to one video rather than a playlist.".to_string()),
         _ => None,
      }
   } else {
      None
   };

   match id {
      Some(id) if is_video_id(&id) => Ok((id, start_in(&url))),
      _ => Err(not_a_video()),
   }
}

// YouTube's oEmbed answers 401 or 403 for videos whose owner turned embedding
// off, and 400 or 404 for private, removed or unknown ones.
fn title_from_oembed(status: u16, body: &[u8]) -> Result<String, String> {
   match status {
      200 => {
         let answer: Value = serde_json::from_slice(body).map_err(|_| "YouTube's answer couldn't be read.".to_string())?;

         Ok(answer["title"].as_str().unwrap_or_default().trim().to_string())
      }
      401 | 403 => Err("This video's owner doesn't allow it to play outside YouTube.".to_string()),
      400 | 404 => Err("YouTube can't find that video. It may be private or removed.".to_string()),
      _ => Err(format!("YouTube answered with an error ({status}). Try again later.")),
   }
}

// What curl's exit code says about why YouTube wasn't reached. The secure
// connection codes are what a proxy or security tool that inspects HTTPS
// traffic produces.
fn curl_failure_message(exit_code: Option<i32>) -> String {
   match exit_code {
      Some(6) => "This Mac couldn't find youtube.com. Check the internet connection, and whether a VPN, DNS filter or content blocker is stopping it.".to_string(),
      Some(7) => "This Mac couldn't connect to YouTube. A VPN, firewall or proxy may be blocking it.".to_string(),
      Some(28) => "YouTube took too long to answer. Check the internet connection and try again.".to_string(),
      Some(35 | 51 | 60 | 77 | 83) => "A secure connection to YouTube couldn't be made. A proxy or security tool that inspects HTTPS traffic can cause this.".to_string(),
      Some(code) => format!("YouTube couldn't be reached (curl error {code}). Check the internet connection and try again."),
      None => "The check was stopped before YouTube answered. Try again.".to_string(),
   }
}

fn fetch_title(id: &str) -> Result<String, String> {
   let url = format!("https://www.youtube.com/oembed?format=json&url=https://www.youtube.com/watch%3Fv%3D{id}");
   let output = Command::new(CURL)
      .args(["--silent", "--max-time", REQUEST_SECONDS, "--write-out", "\n%{http_code}", &url])
      .output()
      .map_err(|error| format!("This Mac couldn't run the check ({error})."))?;

   if !output.status.success() {
      return Err(curl_failure_message(output.status.code()));
   }

   let text = &output.stdout;
   let split = text.iter().rposition(|&byte| byte == b'\n').unwrap_or(0);
   let status = String::from_utf8_lossy(&text[split..]).trim().parse::<u16>().unwrap_or(0);

   title_from_oembed(status, &text[..split])
}

/// Checks a pasted link with YouTube and returns the video it plays.
pub fn look_up(link: &str) -> Result<YoutubeVideo, String> {
   let (id, start) = parse_link(link)?;
   let title = fetch_title(&id).inspect_err(|reason| remember_problem(Some(reason.clone())))?;

   remember_problem(None);

   Ok(YoutubeVideo { id, start, title })
}

/// The last thing that stopped YouTube from working, for the diagnostics
/// report; empty once a link was accepted or the player is playing.
pub fn last_problem() -> Option<String> {
   LAST_PROBLEM.lock().ok().and_then(|problem| problem.clone())
}

fn remember_problem(problem: Option<String>) {
   if let Ok(mut last) = LAST_PROBLEM.lock() {
      *last = problem;
   }
}

fn problem_in_title(title: &str) -> Option<&str> {
   title
      .strip_prefix(PROBLEM_TITLE_PREFIX)
      .filter(|problem| !problem.is_empty())
}

// The player's error numbers are YouTube's IFrame API codes; "api" and "start"
// are the page's own: the player script never loaded, or the video never began.
fn describe_player_problem(problem: &str) -> String {
   match problem {
      "2" => "YouTube rejected the player's settings (error 2).".to_string(),
      "5" => "YouTube's player stopped with an error inside this window (error 5).".to_string(),
      "100" => "YouTube can't find this video. It may be private or removed.".to_string(),
      "101" | "150" => "This video's owner doesn't allow it to play outside YouTube.".to_string(),
      "152" => "YouTube won't play this video outside youtube.com (error 152).".to_string(),
      "153" => "YouTube refused to play inside PrismShade (error 153). A VPN, proxy or content blocker that hides where the request comes from can cause this.".to_string(),
      "api" => "The YouTube player couldn't be loaded from youtube.com. A content blocker, proxy, VPN or DNS filter may be blocking it.".to_string(),
      "start" => format!("The video didn't start after {START_TIMEOUT_SECONDS} seconds. YouTube may be slow or blocked on this network."),
      code if code.len() <= 6 && code.bytes().all(|byte| byte.is_ascii_digit()) => {
         format!("YouTube's player reported an error (error {code}).")
      }
      _ => "YouTube's player reported an error it didn't name.".to_string(),
   }
}

// The player page. Its values are checked before they are written in: the ID
// is 11 letters, digits, dashes or underscores, and the rest are numbers.
fn player_html(state: &PlayerState) -> String {
   let PlayerState {
      id,
      start,
      playing,
      sound,
   } = state;

   let start_timeout_ms = START_TIMEOUT_SECONDS * 1000;

   format!(
      r#"<!doctype html>
<html>
<head>
<meta charset="utf-8">
<meta name="referrer" content="strict-origin-when-cross-origin">
<style>
html, body {{ margin: 0; height: 100%; overflow: hidden; background: transparent; }}
#player {{ position: fixed; left: 50%; top: 50%; width: max(100vw, 177.78vh); height: max(100vh, 56.25vw);
   transform: translate(-50%, -50%); border: 0; opacity: 0; transition: opacity 0.6s; pointer-events: none; }}
body.shown #player {{ opacity: 1; }}
</style>
</head>
<body aria-hidden="true">
<div id="player"></div>
<script>
const START = {start};
let player = null;
let wanted = {{ playing: {playing}, sound: {sound} }};

function report(problem) {{
   document.title = "{PROBLEM_TITLE_PREFIX}" + problem;
}}

setTimeout(() => {{
   if (wanted.playing && !document.body.classList.contains("shown")) {{
      report("start");
   }}
}}, {start_timeout_ms});

function apply() {{
   if (player === null) {{
      return;
   }}

   if (wanted.playing && wanted.sound) {{
      player.unMute();
      player.setVolume(100);
   }} else {{
      player.mute();
   }}

   if (wanted.playing) {{
      player.playVideo();
   }} else {{
      player.pauseVideo();
   }}
}}

window.prismBackground = (playing, sound) => {{
   wanted = {{ playing, sound }};
   apply();
}};

window.onYouTubeIframeAPIReady = () => {{
   new YT.Player("player", {{
      videoId: "{id}",
      host: "https://www.youtube-nocookie.com",
      playerVars: {{ autoplay: 1, mute: 1, controls: 0, disablekb: 1, fs: 0, iv_load_policy: 3, playsinline: 1, rel: 0, start: START }},
      events: {{
         onReady: (event) => {{
            player = event.target;
            apply();
         }},
         onStateChange: (event) => {{
            if (event.data === YT.PlayerState.PLAYING) {{
               document.body.classList.add("shown");
               document.title = "";
            }}

            if (event.data === YT.PlayerState.ENDED) {{
               player.seekTo(START, true);
               apply();
            }}
         }},
         onError: (event) => {{
            document.body.classList.remove("shown");
            document.body.dataset.error = String(event.data);
            report(String(event.data));
         }},
      }},
   }});
}};
</script>
<script src="https://www.youtube.com/iframe_api" onerror="report('api')"></script>
</body>
</html>
"#
   )
}

fn is_safe(state: &PlayerState) -> bool {
   is_video_id(&state.id) && state.start <= LATEST_START_SECONDS
}

/// Shows, updates or removes the player under the launcher's page.
pub fn set_player(window: &WebviewWindow, state: Option<PlayerState>) -> Result<(), String> {
   if state.as_ref().is_some_and(|state| !is_safe(state)) {
      return Err("That isn't a YouTube video ID.".to_string());
   }

   window
      .with_webview(move |webview| native::set_player(webview.inner(), state))
      .map_err(|error| error.to_string())
}

/// Why the player under the launcher isn't playing, in words, when it can say.
pub fn player_problem(window: &WebviewWindow) -> Result<Option<String>, String> {
   let (sender, receiver) = mpsc::channel();

   window
      .with_webview(move |_| {
         let _ = sender.send(native::player_title());
      })
      .map_err(|error| error.to_string())?;

   let title = receiver
      .recv_timeout(Duration::from_secs(PLAYER_ANSWER_SECONDS))
      .map_err(|_| "The player didn't answer.".to_string())?;

   // No player means nothing to report; the last problem stays for the diagnostics.
   let Some(title) = title else {
      return Ok(None);
   };

   let problem = problem_in_title(&title).map(describe_player_problem);

   remember_problem(problem.clone());

   Ok(problem)
}

mod native {
   use std::cell::RefCell;
   use std::ffi::c_void;

   use objc2::rc::Retained;
   use objc2::runtime::AnyObject;
   use objc2::{MainThreadMarker, MainThreadOnly};
   use objc2_app_kit::{NSAutoresizingMaskOptions, NSView, NSWindowOrderingMode};
   use objc2_foundation::{ns_string, NSNumber, NSObject, NSObjectNSKeyValueCoding, NSString, NSURL};
   use objc2_web_kit::{WKAudiovisualMediaTypes, WKWebView, WKWebViewConfiguration, WKWebsiteDataStore};

   use super::{player_html, PlayerState, PLAYER_BASE_URL};

   struct Player {
      view: Retained<WKWebView>,
      id: String,
      start: u32,
   }

   thread_local! {
      static PLAYER: RefCell<Option<Player>> = const { RefCell::new(None) };
   }

   fn load(view: &WKWebView, state: &PlayerState) {
      let base = NSURL::URLWithString(&NSString::from_str(PLAYER_BASE_URL));

      // SAFETY: a main-thread WKWebView method with a string and an optional URL.
      unsafe {
         view.loadHTMLString_baseURL(&NSString::from_str(&player_html(state)), base.as_deref());
      }
   }

   fn create(main_thread: MainThreadMarker, launcher: &NSView, state: &PlayerState) -> Option<Retained<WKWebView>> {
      // SAFETY: WebKit configuration and view calls, made on the main thread
      // with values WebKit documents; the view goes into the launcher's own
      // view hierarchy, under the launcher's page.
      unsafe {
         let parent = launcher.superview()?;

         let configuration = WKWebViewConfiguration::new(main_thread);
         configuration.setMediaTypesRequiringUserActionForPlayback(WKAudiovisualMediaTypes::None);
         configuration.setWebsiteDataStore(&WKWebsiteDataStore::nonPersistentDataStore(main_thread));

         let view = WKWebView::initWithFrame_configuration(WKWebView::alloc(main_thread), launcher.frame(), &configuration);
         // Transparent until the video shows, as the launcher's own page is.
         let draws_background = NSNumber::new_bool(false);
         let value: &AnyObject = &draws_background;
         let object: &NSObject = &view;
         object.setValue_forKey(Some(value), ns_string!("drawsBackground"));
         view.setAutoresizingMask(
            NSAutoresizingMaskOptions::ViewWidthSizable | NSAutoresizingMaskOptions::ViewHeightSizable,
         );
         parent.addSubview_positioned_relativeTo(&view, NSWindowOrderingMode::Below, Some(launcher));
         load(&view, state);

         Some(view)
      }
   }

   /// The player page's title, or nothing when no player is under the launcher.
   pub fn player_title() -> Option<String> {
      PLAYER.with_borrow(|player| {
         let shown = player.as_ref()?;

         // SAFETY: a main-thread WKWebView property read.
         let title = unsafe { shown.view.title() };

         Some(title.map(|title| title.to_string()).unwrap_or_default())
      })
   }

   pub fn set_player(launcher_view: *mut c_void, state: Option<PlayerState>) {
      let Some(main_thread) = MainThreadMarker::new() else {
         return;
      };

      if launcher_view.is_null() {
         return;
      }

      // SAFETY: Tauri hands over its live WKWebView, an NSView, on the main thread.
      let launcher: &NSView = unsafe { &*launcher_view.cast::<NSView>() };

      PLAYER.with_borrow_mut(|player| {
         let Some(state) = state else {
            if let Some(shown) = player.take() {
               shown.view.removeFromSuperview();
            }

            return;
         };

         let same_video = player
            .as_ref()
            .is_some_and(|shown| shown.id == state.id && shown.start == state.start);

         match player {
            // SAFETY: main-thread WKWebView calls; the script only calls the
            // page's own function with two booleans.
            Some(shown) if same_video && !unsafe { shown.view.isLoading() } => unsafe {
               let script = format!(
                  "window.prismBackground && window.prismBackground({}, {})",
                  state.playing, state.sound
               );
               shown.view.evaluateJavaScript_completionHandler(&NSString::from_str(&script), None);
            },
            // A page still loading may not have its function yet, so it loads
            // again with the new state written in.
            Some(shown) => {
               load(&shown.view, &state);
               shown.id = state.id.clone();
               shown.start = state.start;
            }
            None => {
               if let Some(view) = create(main_thread, launcher, &state) {
                  *player = Some(Player {
                     view,
                     id: state.id.clone(),
                     start: state.start,
                  });
               }
            }
         }
      });
   }
}

#[cfg(test)]
mod tests {
   use super::*;

   #[test]
   fn links_in_every_form_give_the_video_and_its_start() {
      let cases = [
         ("https://www.youtube.com/watch?v=dQw4w9WgXcQ", ("dQw4w9WgXcQ", 0)),
         ("youtube.com/watch?v=dQw4w9WgXcQ&t=90s", ("dQw4w9WgXcQ", 90)),
         ("https://m.youtube.com/watch?feature=share&v=dQw4w9WgXcQ", ("dQw4w9WgXcQ", 0)),
         ("https://music.youtube.com/watch?v=dQw4w9WgXcQ&list=RD", ("dQw4w9WgXcQ", 0)),
         ("https://youtu.be/dQw4w9WgXcQ?si=abc&t=1m5s", ("dQw4w9WgXcQ", 65)),
         ("https://www.youtube.com/embed/dQw4w9WgXcQ?start=12", ("dQw4w9WgXcQ", 12)),
         ("https://www.youtube-nocookie.com/embed/dQw4w9WgXcQ", ("dQw4w9WgXcQ", 0)),
         ("https://youtube.com/shorts/dQw4w9WgXcQ", ("dQw4w9WgXcQ", 0)),
         ("https://www.youtube.com/live/dQw4w9WgXcQ?t=1h2m3s", ("dQw4w9WgXcQ", 3723)),
         ("https://www.youtube.com/watch?v=dQw4w9WgXcQ#t=30", ("dQw4w9WgXcQ", 30)),
         ("  dQw4w9WgXcQ  ", ("dQw4w9WgXcQ", 0)),
      ];

      for (link, (id, start)) in cases {
         assert_eq!(parse_link(link), Ok((id.to_string(), start)), "{link}");
      }
   }

   #[test]
   fn links_that_are_not_one_video_are_refused() {
      for link in [
         "",
         "https://vimeo.com/123456",
         "https://www.youtube.com/@channel",
         "https://www.youtube.com/watch?v=short",
         "https://www.youtube.com/watch?v=dQw4w9WgXcQ\"><script>",
         "https://youtube.com.evil.example/watch?v=dQw4w9WgXcQ",
         "javascript:alert(1)",
      ] {
         assert!(parse_link(link).is_err(), "{link}");
      }

      assert!(parse_link("https://www.youtube.com/playlist?list=PL123")
         .unwrap_err()
         .contains("playlist"));
   }

   #[test]
   fn start_times_are_read_as_youtube_writes_them() {
      assert_eq!(seconds_in("90"), Some(90));
      assert_eq!(seconds_in("2m"), Some(120));
      assert_eq!(seconds_in("1h0m1s"), Some(3601));
      assert_eq!(seconds_in("12x"), None);
      assert_eq!(seconds_in("5m3"), None);
      assert_eq!(
         parse_link("https://youtu.be/dQw4w9WgXcQ?t=999999"),
         Ok(("dQw4w9WgXcQ".to_string(), LATEST_START_SECONDS))
      );
   }

   #[test]
   fn youtube_answers_become_a_title_or_a_reason() {
      assert_eq!(
         title_from_oembed(200, br#"{"title":" Lo-fi loop ","author_name":"x"}"#),
         Ok("Lo-fi loop".to_string())
      );
      assert!(title_from_oembed(401, b"Unauthorized").unwrap_err().contains("doesn't allow"));
      assert!(title_from_oembed(404, b"Not Found").unwrap_err().contains("can't find"));
      assert!(title_from_oembed(500, b"").unwrap_err().contains("500"));
   }

   #[test]
   fn a_failed_check_says_what_stopped_it() {
      assert!(curl_failure_message(Some(6)).contains("find youtube.com"));
      assert!(curl_failure_message(Some(7)).contains("connect"));
      assert!(curl_failure_message(Some(28)).contains("too long"));

      for code in [35, 51, 60, 77, 83] {
         assert!(curl_failure_message(Some(code)).contains("secure connection"), "curl error {code}");
      }

      assert!(curl_failure_message(Some(56)).contains("curl error 56"));
      assert!(curl_failure_message(None).contains("stopped"));
   }

   #[test]
   fn only_checked_values_reach_the_player_page() {
      let state = PlayerState {
         id: "dQw4w9WgXcQ".to_string(),
         start: 30,
         playing: true,
         sound: false,
      };
      let html = player_html(&state);

      assert!(html.contains(r#"videoId: "dQw4w9WgXcQ""#));
      assert!(html.contains("const START = 30;"));
      assert!(html.contains("playing: true, sound: false"));
      assert!(is_safe(&state));
      assert!(!is_safe(&PlayerState {
         id: "\"};alert(1)//".to_string(),
         ..state.clone()
      }));
      assert!(!is_safe(&PlayerState {
         start: LATEST_START_SECONDS + 1,
         ..state
      }));
   }

   #[test]
   fn the_player_page_reports_what_stops_it() {
      let html = player_html(&PlayerState {
         id: "dQw4w9WgXcQ".to_string(),
         start: 0,
         playing: true,
         sound: false,
      });

      assert!(html.contains(r#"document.title = "prism-problem:" + problem;"#));
      assert!(html.contains("report(String(event.data));"));
      assert!(html.contains(r#"onerror="report('api')""#));
      assert!(html.contains("wanted.playing && !document.body.classList.contains(\"shown\")"));
      assert!(html.contains(r#"document.title = "";"#));
   }

   #[test]
   fn a_page_title_becomes_a_reason_in_words() {
      assert_eq!(problem_in_title("prism-problem:153"), Some("153"));
      assert_eq!(problem_in_title("prism-problem:api"), Some("api"));
      assert_eq!(problem_in_title("prism-problem:"), None);
      assert_eq!(problem_in_title(""), None);
      assert_eq!(problem_in_title("YouTube"), None);

      assert!(describe_player_problem("153").contains("error 153"));
      assert!(describe_player_problem("150").contains("doesn't allow"));
      assert!(describe_player_problem("101").contains("doesn't allow"));
      assert!(describe_player_problem("100").contains("can't find"));
      assert!(describe_player_problem("api").contains("youtube.com"));
      assert!(describe_player_problem("start").contains("25 seconds"));
      assert!(describe_player_problem("7").contains("error 7"));
      assert!(!describe_player_problem("<script>").contains("<script>"));
   }

   #[test]
   fn the_last_problem_is_kept_for_the_diagnostics_report() {
      remember_problem(Some("The video didn't start.".to_string()));
      assert_eq!(last_problem(), Some("The video didn't start.".to_string()));

      remember_problem(None);
      assert_eq!(last_problem(), None);
   }

   #[test]
   #[ignore = "asks YouTube over the network"]
   fn a_real_video_is_looked_up() {
      let video = look_up("https://www.youtube.com/watch?v=jNQXAC9IVRw").unwrap();

      assert_eq!(video.id, "jNQXAC9IVRw");
      assert!(!video.title.is_empty());
   }
}
