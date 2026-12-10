import { Play } from "@phosphor-icons/react";

import appIcon from "../../src-tauri/icons/128x128@2x.png";
import { youtubeThumbnail } from "../api";
import { cursorPack } from "../cursors";
import { hasBackgroundVideo, type LauncherAssets } from "../look";
import type { LauncherSettings } from "../settings";

interface LookPreviewProps {
   settings: LauncherSettings;
   assets: LauncherAssets;
}

// A small drawing of the launcher that follows the Appearance choices, so
// each change shows before the devs look around the real window.
export default function LookPreview({ settings, assets }: LookPreviewProps) {
   const pack = cursorPack(settings.cursor);
   const pointer = settings.cursor === "custom" ? assets.cursor : pack?.preview;
   const logo = settings.logo === "custom" && assets.logo ? assets.logo : appIcon;
   const hasPicture = settings.background === "image" && assets.background !== undefined;
   const hasVideo = settings.background === "video" && hasBackgroundVideo(settings, assets);
   const isMissingChoice = (settings.background === "image" && !hasPicture) || (settings.background === "video" && !hasVideo);
   const background = isMissingChoice ? "glass" : settings.background;
   const videoFile = hasVideo && settings.video === "file" ? assets.videoFile : undefined;
   const youtubeId = hasVideo && settings.video === "youtube" ? settings.youtubeId : undefined;

   return (
      <section className="look-preview" aria-label="Preview">
         <div className={`mini-window mini-${background}`}>
            {videoFile !== undefined && (
               <span className="mini-video-media" aria-hidden>
                  <video src={videoFile} muted preload="metadata" />
               </span>
            )}
            {youtubeId !== undefined && (
               <span className="mini-video-media" aria-hidden>
                  <img src={youtubeThumbnail(youtubeId)} alt="" />
               </span>
            )}
            <div className="mini-sidebar">
               <span className="mini-brand">
                  <img src={logo} alt="" width={16} height={16} />
                  PrismShade
               </span>
               <span className="mini-row is-active">Home</span>
               <span className="mini-row">Presets</span>
               <span className="mini-row">Cursor</span>
               <span className="mini-row">Font</span>
            </div>

            <div className="mini-content">
               <div className="mini-banner">
                  <span className="mini-title">Ready to play</span>
                  <span className="mini-play">
                     <Play size={9} weight="fill" aria-hidden />
                     Play
                  </span>
               </div>
               <div className="mini-tiles">
                  <span />
                  <span />
                  <span />
               </div>
            </div>

            {pointer && <img className="mini-pointer" src={pointer} alt="" width={40} height={40} />}
         </div>
      </section>
   );
}
