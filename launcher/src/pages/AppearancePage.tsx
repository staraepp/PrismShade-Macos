import { Check, CircleNotch, DownloadSimple, FilmStrip, ShareFat, YoutubeLogo } from "@phosphor-icons/react";
import { useState, type FormEvent } from "react";

import {
   chooseFile,
   chooseSaveFile,
   exportLook,
   importBackgroundVideo,
   importLauncherAsset,
   lookUpYoutubeVideo,
   LOOK_EXTENSION,
   openLook,
   VIDEO_EXTENSIONS,
   type AssetKind,
   type Material,
   type VideoFile,
} from "../api";
import LookPreview from "../components/LookPreview";
import PageHeader from "../components/PageHeader";
import Segmented from "../components/Segmented";
import { SettingGroup, SettingRow } from "../components/SettingRow";
import Toggle from "../components/Toggle";
import { CURSOR_PACKS } from "../cursors";
import type { LauncherAssets } from "../look";
import { PAGE_ICONS } from "../pageIcons";
import {
   ACCENTS,
   DEFAULT_SETTINGS,
   isSameLook,
   lookFrom,
   lookOf,
   SETTINGS_UNSAVED,
   shareableLook,
   textOnAccent,
   type BackgroundChoice,
   type CursorChoice,
   type CursorSize,
   type FontChoice,
   type LauncherSettings,
   type Look,
   type LogoChoice,
   type SizeChoice,
   type ThemeChoice,
   type VideoSource,
} from "../settings";
import { useAction } from "../useAction";

interface AppearancePageProps {
   settings: LauncherSettings;
   // The last change could not be stored.
   unsaved: boolean;
   assets: LauncherAssets;
   material: Material;
   // Why the YouTube background isn't playing, when it isn't.
   youtubeProblem: string | null;
   onChange: (changes: Partial<LauncherSettings>) => void;
   onAsset: (kind: AssetKind, dataUrl: string) => void;
   onVideo: (video: VideoFile) => void;
}

const THEME_OPTIONS: { value: ThemeChoice; label: string }[] = [
   { value: "dark", label: "Dark" },
   { value: "light", label: "Light" },
   { value: "system", label: "Auto" },
];

const BACKGROUND_OPTIONS: { value: BackgroundChoice; label: string }[] = [
   { value: "aurora", label: "Aurora" },
   { value: "glass", label: "Glass" },
   { value: "waves", label: "Waves" },
   { value: "solid", label: "Solid" },
   { value: "image", label: "Picture" },
   { value: "video", label: "Video" },
];

const VIDEO_SOURCE_OPTIONS: { value: VideoSource; label: string }[] = [
   { value: "file", label: "File" },
   { value: "youtube", label: "YouTube" },
];

const FONT_OPTIONS: { value: FontChoice; label: string }[] = [
   { value: "system", label: "SF Pro" },
   { value: "jua", label: "Rounded" },
   { value: "custom", label: "Your own" },
];

const SIZE_OPTIONS: { value: SizeChoice; label: string }[] = [
   { value: "smaller", label: "Small" },
   { value: "default", label: "Default" },
   { value: "larger", label: "Large" },
];

const CURSOR_OPTIONS: { value: CursorChoice; label: string }[] = [
   { value: "system", label: "macOS pointer" },
   ...CURSOR_PACKS.map(({ id, name }) => ({ value: id as CursorChoice, label: name })),
   { value: "custom", label: "Your own picture" },
];

const CURSOR_SIZE_OPTIONS: { value: CursorSize; label: string }[] = [
   { value: "small", label: "Small" },
   { value: "medium", label: "Medium" },
   { value: "large", label: "Large" },
];

const LOGO_OPTIONS: { value: LogoChoice; label: string }[] = [
   { value: "default", label: "PrismShade" },
   { value: "custom", label: "Your own" },
];

const IMAGE_EXTENSIONS = ["png", "jpg", "jpeg", "gif", "webp"];

const GLASS_NOTES: Record<Material, string> = {
   liquidGlass: "Glass is Liquid Glass on this Mac.",
   frosted: "Glass is frosted on this Mac; Liquid Glass needs macOS 26.",
   none: "Glass isn't available here, so it looks like Solid.",
};

interface Picker {
   kind: AssetKind;
   title: string;
   extensions: string[];
}

// Choices that need a picture. A look that asks for one it didn't bring
// keeps the default instead.
const PICTURE_CHOICES: { kind: AssetKind; isUsedBy: (look: Look) => boolean; fallback: Partial<Look> }[] = [
   { kind: "background", isUsedBy: (look) => look.background === "image", fallback: { background: DEFAULT_SETTINGS.background } },
   { kind: "logo", isUsedBy: (look) => look.logo === "custom", fallback: { logo: DEFAULT_SETTINGS.logo } },
   { kind: "cursor", isUsedBy: (look) => look.cursor === "custom", fallback: { cursor: DEFAULT_SETTINGS.cursor } },
];

function fileName(path: string): string {
   return path.split("/").pop() ?? path;
}

const PICKERS: Record<AssetKind, Picker> = {
   background: { kind: "background", title: "Choose a background picture", extensions: IMAGE_EXTENSIONS },
   logo: { kind: "logo", title: "Choose a logo", extensions: IMAGE_EXTENSIONS },
   font: { kind: "font", title: "Choose a font", extensions: ["ttf", "otf", "woff", "woff2"] },
   cursor: { kind: "cursor", title: "Choose a cursor picture", extensions: ["png"] },
};

export default function AppearancePage({
   settings,
   unsaved,
   assets,
   material,
   youtubeProblem,
   onChange,
   onAsset,
   onVideo,
}: AppearancePageProps) {
   const { run, pending, error } = useAction();
   const [shared, setShared] = useState<string | null>(null);
   const [youtubeLink, setYoutubeLink] = useState("");
   const [linkProblem, setLinkProblem] = useState<string | null>(null);
   const isPresetAccent = ACCENTS.some(({ hex }) => hex === settings.accent);
   const isDefaultLook = isSameLook(settings, DEFAULT_SETTINGS);

   // Picks a file, then switches to it. Cancelling keeps the current choice.
   const pickThen = (kind: AssetKind, changes: Partial<LauncherSettings>) =>
      run(kind, async () => {
         const picker = PICKERS[kind];
         const path = await chooseFile(picker.title, picker.extensions);

         if (path === null) {
            return;
         }

         onAsset(kind, await importLauncherAsset(kind, path));
         onChange(changes);
      });

   // Choosing a custom option for the first time asks for the file.
   const chooseOrPick = (kind: AssetKind, changes: Partial<LauncherSettings>, needsFile: boolean) => {
      if (needsFile && assets[kind] === undefined) {
         void pickThen(kind, changes);
      } else {
         onChange(changes);
      }
   };

   // A video can be large, so the copy shows as it runs.
   const pickVideo = () =>
      run("video", async () => {
         const path = await chooseFile("Choose a background video", VIDEO_EXTENSIONS);

         if (path === null) {
            return;
         }

         onVideo(await importBackgroundVideo(path));
         onChange({ background: "video", video: "file" });
      });

   // YouTube is asked first, so a video that can't play outside YouTube is
   // refused here instead of leaving the background empty.
   const useYoutubeLink = (event: FormEvent) => {
      event.preventDefault();
      setLinkProblem(null);

      void run("youtube", async () => {
         try {
            const video = await lookUpYoutubeVideo(youtubeLink);

            onChange({
               background: "video",
               video: "youtube",
               youtubeId: video.id,
               youtubeStart: video.start,
               youtubeTitle: video.title,
            });
            setYoutubeLink("");
         } catch (reason) {
            setLinkProblem(String(reason));
         }
      });
   };

   const hasVideoFile = assets.videoFile !== undefined;
   const hasYoutube = settings.youtubeId !== "";
   const videoDescription =
      settings.video === "file"
         ? hasVideoFile
            ? "Your video from this Mac. It pauses while Roblox runs."
            : "An MP4, MOV, M4V or WebM video of up to 1 GB."
         : hasYoutube
           ? `${settings.youtubeTitle || "A YouTube video"}. It pauses while Roblox runs.`
           : "Paste a link to a YouTube video. It plays over the internet.";

   const changeButton = (kind: AssetKind, changes: Partial<LauncherSettings>) => (
      <button type="button" className="button button-small" disabled={pending !== null} onClick={() => void pickThen(kind, changes)}>
         Change
      </button>
   );

   const resetLook = () => onChange(lookOf(DEFAULT_SETTINGS));

   const shareLook = () =>
      run("share", async () => {
         const path = await chooseSaveFile("Share this look", `My look.${LOOK_EXTENSION}`, [LOOK_EXTENSION]);

         if (path === null) {
            return;
         }

         const fontNote = settings.font === "custom" ? " Your own font stays on this Mac." : "";
         const videoNote =
            settings.background === "video" && settings.video === "file" ? " Your own video stays on this Mac." : "";

         await exportLook(path, shareableLook(settings));
         setShared(`Saved ${fileName(path)}. Anyone with PrismShade can open it here with Open a look.${fontNote}${videoNote}`);
      });

   const openSharedLook = () =>
      run("open", async () => {
         const path = await chooseFile("Open a look", [LOOK_EXTENSION]);

         if (path === null) {
            return;
         }

         const opened = await openLook(path);
         const look = lookFrom(opened.look);
         const withoutPictures = PICTURE_CHOICES.filter(
            ({ kind, isUsedBy }) => isUsedBy(look) && opened.assets[kind] === undefined,
         ).map(({ fallback }) => fallback);

         for (const [kind, dataUrl] of Object.entries(opened.assets)) {
            onAsset(kind as AssetKind, dataUrl);
         }

         onChange(Object.assign({}, look, ...withoutPictures));
         setShared(null);
      });

   return (
      <div className="page page-wide">
         <PageHeader
            icon={PAGE_ICONS.appearance}
            eyebrow="Launcher"
            title="Customize the launcher"
            description="These change only this window. The overlay in game has its own themes."
            actions={
               <>
                  <button type="button" className="button" disabled={pending !== null} onClick={() => void openSharedLook()}>
                     <DownloadSimple size={15} aria-hidden />
                     Open a look
                  </button>
                  <button type="button" className="button" disabled={pending !== null} onClick={() => void shareLook()}>
                     <ShareFat size={15} aria-hidden />
                     Share
                  </button>
                  <button type="button" className="button" disabled={isDefaultLook} onClick={resetLook}>
                     Reset
                  </button>
               </>
            }
         />

         {unsaved && (
            <p className="action-error" role="alert">
               {SETTINGS_UNSAVED}
            </p>
         )}
         {error && <p className="action-error">{error}</p>}
         {shared && <p className="notice">{shared}</p>}

         <div className="columns">
            <div>
               <SettingGroup title="Look">
                  <SettingRow
                     title="Theme"
                     control={
                        <Segmented label="Theme" value={settings.theme} options={THEME_OPTIONS} onChange={(theme) => onChange({ theme })} />
                     }
                  />
                  <SettingRow
                     title="Accent"
                     control={
                        <div className="swatches" role="radiogroup" aria-label="Accent colour">
                           {ACCENTS.map(({ name, hex }) => {
                              const isSelected = hex === settings.accent;

                              return (
                                 <button
                                    key={hex}
                                    type="button"
                                    role="radio"
                                    aria-checked={isSelected}
                                    aria-label={name}
                                    title={name}
                                    className="swatch"
                                    style={{ background: hex, color: textOnAccent(hex) }}
                                    onClick={() => onChange({ accent: hex })}
                                 >
                                    {isSelected && <Check size={13} weight="bold" aria-hidden />}
                                 </button>
                              );
                           })}

                           <label
                              className={isPresetAccent ? "swatch swatch-custom" : "swatch swatch-custom is-selected"}
                              title="Any colour"
                           >
                              <input
                                 type="color"
                                 aria-label="Any accent colour"
                                 value={settings.accent}
                                 onChange={(event) => onChange({ accent: event.target.value })}
                              />
                           </label>
                        </div>
                     }
                  />
                  <div className="setting-row setting-row-stacked">
                     <div className="setting-row-text">
                        <span className="setting-row-title">Background</span>
                     </div>
                     <Segmented
                        label="Background"
                        value={settings.background}
                        options={BACKGROUND_OPTIONS}
                        onChange={(background) => chooseOrPick("background", { background }, background === "image")}
                     />
                  </div>
                  {settings.background === "image" && assets.background && (
                     <SettingRow
                        title="Picture"
                        control={
                           <>
                              <img className="asset-thumb" src={assets.background} alt="" />
                              {changeButton("background", { background: "image" })}
                           </>
                        }
                     />
                  )}
               </SettingGroup>

               <LookPreview settings={settings} assets={assets} />
               <p className="footnote">{GLASS_NOTES[material]} Aurora and Waves drift slowly in your accent colour and stand still while Roblox runs.</p>
            </div>

            <div>
               <SettingGroup title="Text">
                  <SettingRow
                     title="Font"
                     control={
                        <>
                           {settings.font === "custom" && assets.font && changeButton("font", { font: "custom" })}
                           <Segmented
                              label="Font"
                              value={settings.font}
                              options={FONT_OPTIONS}
                              onChange={(font) => chooseOrPick("font", { font }, font === "custom")}
                           />
                        </>
                     }
                  />
                  <SettingRow
                     title="Size"
                     control={<Segmented label="Size" value={settings.size} options={SIZE_OPTIONS} onChange={(size) => onChange({ size })} />}
                  />
               </SettingGroup>

               {settings.background === "video" && (
                  <SettingGroup title="Background video">
                     <div className="setting-row setting-row-stacked">
                        <div className="video-heading">
                           <div className="setting-row-text">
                              <span className="setting-row-title">Video</span>
                              <span className="setting-row-description video-description" title={videoDescription}>
                                 {videoDescription}
                              </span>
                           </div>
                           <Segmented
                              label="Video source"
                              value={settings.video}
                              options={VIDEO_SOURCE_OPTIONS}
                              onChange={(video) => onChange({ video })}
                           />
                        </div>
                        {settings.video === "file" ? (
                           <div className="video-source">
                              <button type="button" className="button" disabled={pending !== null} onClick={() => void pickVideo()}>
                                 {pending === "video" ? (
                                    <CircleNotch className="spin" size={15} weight="bold" aria-hidden />
                                 ) : (
                                    <FilmStrip size={15} aria-hidden />
                                 )}
                                 {pending === "video" ? "Copying" : hasVideoFile ? "Choose another file" : "Choose a file"}
                              </button>
                           </div>
                        ) : (
                           <form className="import-link" noValidate onSubmit={useYoutubeLink}>
                              <input
                                 className="text-field"
                                 type="text"
                                 inputMode="url"
                                 placeholder="https://www.youtube.com/watch?v=…"
                                 aria-label="YouTube link"
                                 aria-invalid={linkProblem !== null}
                                 aria-describedby={linkProblem !== null ? "youtube-link-problem" : undefined}
                                 spellCheck={false}
                                 autoCapitalize="off"
                                 autoCorrect="off"
                                 value={youtubeLink}
                                 disabled={pending === "youtube"}
                                 onChange={(event) => {
                                    setYoutubeLink(event.target.value);
                                    setLinkProblem(null);
                                 }}
                              />
                              <button
                                 type="submit"
                                 className="button button-primary"
                                 disabled={pending !== null || youtubeLink.trim() === ""}
                              >
                                 {pending === "youtube" ? (
                                    <CircleNotch className="spin" size={15} weight="bold" aria-hidden />
                                 ) : (
                                    <YoutubeLogo size={15} aria-hidden />
                                 )}
                                 {pending === "youtube" ? "Checking" : "Use"}
                              </button>
                           </form>
                        )}
                        {settings.video === "youtube" && linkProblem !== null && (
                           <p id="youtube-link-problem" className="action-error" role="alert">
                              {linkProblem}
                           </p>
                        )}
                        {settings.video === "youtube" && linkProblem === null && youtubeProblem !== null && (
                           <p id="youtube-player-problem" className="action-error" role="status">
                              {youtubeProblem}
                           </p>
                        )}
                     </div>
                     <SettingRow
                        title="Sound"
                        description="Off, the video plays muted."
                        control={
                           <Toggle label="Sound" checked={settings.videoSound} onChange={(videoSound) => onChange({ videoSound })} />
                        }
                     />
                  </SettingGroup>
               )}

               <SettingGroup title="Pointer and logo">
                  <SettingRow
                     title="Pointer"
                     control={
                        <>
                           {settings.cursor === "custom" && assets.cursor && changeButton("cursor", { cursor: "custom" })}
                           <select
                              className="select"
                              aria-label="Pointer"
                              value={settings.cursor}
                              onChange={(event) => {
                                 const cursor = event.target.value as CursorChoice;

                                 chooseOrPick("cursor", { cursor }, cursor === "custom");
                              }}
                           >
                              {CURSOR_OPTIONS.map((option) => (
                                 <option key={option.value} value={option.value}>
                                    {option.label}
                                 </option>
                              ))}
                           </select>
                        </>
                     }
                  />
                  {settings.cursor !== "system" && (
                     <SettingRow
                        title="Pointer size"
                        control={
                           <Segmented
                              label="Pointer size"
                              value={settings.cursorSize}
                              options={CURSOR_SIZE_OPTIONS}
                              onChange={(cursorSize) => onChange({ cursorSize })}
                           />
                        }
                     />
                  )}
                  <SettingRow
                     title="Logo"
                     control={
                        <>
                           {settings.logo === "custom" && assets.logo && changeButton("logo", { logo: "custom" })}
                           <Segmented
                              label="Logo"
                              value={settings.logo}
                              options={LOGO_OPTIONS}
                              onChange={(logo) => chooseOrPick("logo", { logo }, logo === "custom")}
                           />
                        </>
                     }
                  />
               </SettingGroup>
            </div>
         </div>
      </div>
   );
}
