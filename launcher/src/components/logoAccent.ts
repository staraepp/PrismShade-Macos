import { Color } from "three";

// The accent in the linear working space the logo's materials and shaders take.
// With colour management on, Color reads a CSS hex as sRGB and converts it.
export function accentColour(hex: string): Color {
   return new Color(hex);
}
