export interface Rgb {
   r: number;
   g: number;
   b: number;
}

const FALLBACK: Rgb = { r: 74, g: 96, b: 140 };
const MINIMUM_ALPHA = 128;

// The most colourful part of an icon: pixels are weighted by how saturated and how mid-bright they
// are, so a white or black backing does not decide the colour.
export function dominantColour(pixels: Uint8ClampedArray | number[]): Rgb {
   let red = 0;
   let green = 0;
   let blue = 0;
   let weight = 0;

   for (let index = 0; index + 3 < pixels.length; index += 4) {
      if (pixels[index + 3] < MINIMUM_ALPHA) {
         continue;
      }

      const r = pixels[index];
      const g = pixels[index + 1];
      const b = pixels[index + 2];
      const highest = Math.max(r, g, b);
      const lowest = Math.min(r, g, b);
      const saturation = highest === 0 ? 0 : (highest - lowest) / highest;
      const brightness = highest / 255;
      const pixelWeight = saturation * saturation * (1 - Math.abs(brightness - 0.6)) + 0.0001;

      red += r * pixelWeight;
      green += g * pixelWeight;
      blue += b * pixelWeight;
      weight += pixelWeight;
   }

   if (weight === 0) {
      return FALLBACK;
   }

   return { r: Math.round(red / weight), g: Math.round(green / weight), b: Math.round(blue / weight) };
}

export function toCss({ r, g, b }: Rgb, alpha = 1): string {
   return `rgba(${r}, ${g}, ${b}, ${alpha})`;
}

const cache = new Map<string, Promise<Rgb>>();

// Reads a picture from the page's own origin or the asset protocol, so the canvas stays clean.
export function colourOfImage(url: string): Promise<Rgb> {
   const known = cache.get(url);

   if (known) {
      return known;
   }

   const pending = new Promise<Rgb>((resolve) => {
      const image = new Image();

      image.onload = () => {
         try {
            const canvas = document.createElement("canvas");
            const size = 32;

            canvas.width = size;
            canvas.height = size;

            const context = canvas.getContext("2d", { willReadFrequently: true });

            if (context === null) {
               resolve(FALLBACK);
               return;
            }

            context.drawImage(image, 0, 0, size, size);
            resolve(dominantColour(context.getImageData(0, 0, size, size).data));
         } catch {
            resolve(FALLBACK);
         }
      };
      image.onerror = () => resolve(FALLBACK);
      image.src = url;
   });

   cache.set(url, pending);

   return pending;
}

// A stable colour for a game with no icon, from its name.
export function colourFromName(name: string): Rgb {
   let hash = 0;

   for (const character of name) {
      hash = (hash * 31 + character.charCodeAt(0)) >>> 0;
   }

   const hue = hash % 360;
   const lightness = 0.42;
   const chroma = 0.5 * (1 - Math.abs(2 * lightness - 1));
   const section = hue / 60;
   const second = chroma * (1 - Math.abs((section % 2) - 1));
   const [r, g, b] =
      section < 1
         ? [chroma, second, 0]
         : section < 2
           ? [second, chroma, 0]
           : section < 3
             ? [0, chroma, second]
             : section < 4
               ? [0, second, chroma]
               : section < 5
                 ? [second, 0, chroma]
                 : [chroma, 0, second];
   const offset = lightness - chroma / 2;

   return {
      r: Math.round((r + offset) * 255),
      g: Math.round((g + offset) * 255),
      b: Math.round((b + offset) * 255),
   };
}
