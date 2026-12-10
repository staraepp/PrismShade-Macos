import { useEffect } from "react";

import { setYoutubeBackground, youtubePlayerProblem } from "../api";
import { useBackgroundPlaying } from "../useBackgroundPlaying";

// A YouTube video behind the window. The player is a view of its own under
// this page (YouTube refuses to play inside it), so this only tells it what
// to show, takes it away when the background changes, and asks it now and
// then why it isn't playing, since nothing else can see inside it.

const PROBLEM_CHECK_MS = 3000;

interface YoutubeBackgroundProps {
   id: string;
   start: number;
   sound: boolean;
   // Holds the video where it is.
   still: boolean;
   // Why the video isn't playing, or null once it is.
   onProblem: (problem: string | null) => void;
}

export default function YoutubeBackground({ id, start, sound, still, onProblem }: YoutubeBackgroundProps) {
   const playing = useBackgroundPlaying(still);

   useEffect(() => {
      void setYoutubeBackground({ id, start, playing, sound }).catch(() => undefined);
   }, [id, start, playing, sound]);

   useEffect(() => () => void setYoutubeBackground(null).catch(() => undefined), []);

   useEffect(() => {
      let current = true;
      const timer = window.setInterval(() => {
         void youtubePlayerProblem()
            .then((problem) => current && onProblem(problem))
            .catch(() => undefined);
      }, PROBLEM_CHECK_MS);

      return () => {
         current = false;
         window.clearInterval(timer);
         onProblem(null);
      };
   }, [id, start, onProblem]);

   return null;
}
