import { useEffect, useRef } from "react";

import { useBackgroundPlaying } from "../useBackgroundPlaying";

// A picked video file behind the window, looping. It plays only while the
// window shows and Roblox isn't running, so the game keeps the GPU, and holds
// its frame when macOS asks for reduced motion. Sound is off unless asked for.

interface VideoBackgroundProps {
   src: string;
   sound: boolean;
   // Holds the video where it is.
   still: boolean;
}

export default function VideoBackground({ src, sound, still }: VideoBackgroundProps) {
   const videoRef = useRef<HTMLVideoElement>(null);
   const playing = useBackgroundPlaying(still);

   useEffect(() => {
      const video = videoRef.current;

      if (video === null) {
         return;
      }

      video.muted = !sound || !playing;

      if (!playing) {
         video.pause();
         return;
      }

      // WebKit refuses sound it wasn't allowed to start; the video then plays
      // muted rather than not at all.
      video.play().catch(() => {
         video.muted = true;
         void video.play().catch(() => undefined);
      });
   }, [playing, sound, src]);

   return (
      <div className="video-background" aria-hidden>
         <video
            ref={videoRef}
            src={src}
            loop
            muted
            playsInline
            preload="auto"
            disablePictureInPicture
            disableRemotePlayback
         />
      </div>
   );
}
