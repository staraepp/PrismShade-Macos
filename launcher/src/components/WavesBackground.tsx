import { useEffect, useRef } from "react";

// The drifting waves from the devs' Electron launcher, tinted by the accent.
// Drawn at a capped rate, paused while the window is hidden, and still when
// macOS asks for reduced motion or while Roblox is open, so the game keeps the GPU.

const VERTEX_SOURCE = `
attribute vec2 position;
void main() {
   gl_Position = vec4(position, 0.0, 1.0);
}
`;

const FRAGMENT_SOURCE = `
precision mediump float;
uniform vec2 uResolution;
uniform float uTime;
uniform vec3 uAccent;
uniform vec3 uBase;
uniform float uVignette;

float wave(vec2 uv, float frequency, float speed, float phase) {
   return sin(uv.x * frequency + uTime * speed + phase) * cos(uv.y * frequency * 0.7 - uTime * speed * 0.6 + phase);
}

void main() {
   vec2 uv = gl_FragCoord.xy / uResolution.xy;
   vec2 centered = (uv - 0.5) * vec2(uResolution.x / uResolution.y, 1.0);

   float field = wave(centered, 2.4, 0.18, 0.0) * 0.6;
   field += wave(centered, 4.1, 0.11, 2.1) * 0.4;
   field += wave(centered * 1.6, 6.0, 0.07, 4.4) * 0.3;

   float glow = smoothstep(0.9, -0.3, length(centered) - 0.15 * sin(uTime * 0.05));
   float intensity = pow(0.5 + 0.5 * field, 2.2) * glow;
   vec3 color = mix(uBase, uAccent, intensity * 0.36);
   color *= mix(uVignette, 1.0, smoothstep(1.1, 0.2, length(centered)));

   gl_FragColor = vec4(color, 1.0);
}
`;

const FRAME_INTERVAL_MS = 1000 / 30;
// The longest step the waves take between two drawn frames, so they carry on
// from where they stopped after a pause instead of jumping ahead.
const LONGEST_STEP_MS = 100;
// Where the waves sit when macOS asks for reduced motion.
const REDUCED_MOTION_SECONDS = 20;

const DARK_BASE: [number, number, number] = [0.059, 0.059, 0.078];
const LIGHT_BASE: [number, number, number] = [0.93, 0.94, 0.97];

function accentRgb(hex: string): [number, number, number] {
   const value = Number.parseInt(hex.slice(1), 16);

   return [((value >> 16) & 255) / 255, ((value >> 8) & 255) / 255, (value & 255) / 255];
}

function compile(gl: WebGLRenderingContext, type: number, source: string): WebGLShader | null {
   const shader = gl.createShader(type);

   if (shader === null) {
      return null;
   }

   gl.shaderSource(shader, source);
   gl.compileShader(shader);

   return gl.getShaderParameter(shader, gl.COMPILE_STATUS) ? shader : null;
}

interface Scene {
   program: WebGLProgram;
   shaders: WebGLShader[];
   buffer: WebGLBuffer;
   resolution: WebGLUniformLocation | null;
   time: WebGLUniformLocation | null;
   accent: WebGLUniformLocation | null;
   base: WebGLUniformLocation | null;
   vignette: WebGLUniformLocation | null;
}

function createScene(gl: WebGLRenderingContext): Scene | null {
   const vertex = compile(gl, gl.VERTEX_SHADER, VERTEX_SOURCE);
   const fragment = compile(gl, gl.FRAGMENT_SHADER, FRAGMENT_SOURCE);
   const program = gl.createProgram();
   const buffer = gl.createBuffer();

   if (vertex === null || fragment === null || program === null || buffer === null) {
      return null;
   }

   gl.attachShader(program, vertex);
   gl.attachShader(program, fragment);
   gl.linkProgram(program);
   gl.useProgram(program);

   gl.bindBuffer(gl.ARRAY_BUFFER, buffer);
   gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 3, -1, -1, 3]), gl.STATIC_DRAW);

   const position = gl.getAttribLocation(program, "position");
   gl.enableVertexAttribArray(position);
   gl.vertexAttribPointer(position, 2, gl.FLOAT, false, 0, 0);

   return {
      program,
      shaders: [vertex, fragment],
      buffer,
      resolution: gl.getUniformLocation(program, "uResolution"),
      time: gl.getUniformLocation(program, "uTime"),
      accent: gl.getUniformLocation(program, "uAccent"),
      base: gl.getUniformLocation(program, "uBase"),
      vignette: gl.getUniformLocation(program, "uVignette"),
   };
}

function deleteScene(gl: WebGLRenderingContext, scene: Scene) {
   gl.deleteBuffer(scene.buffer);
   gl.deleteProgram(scene.program);
   scene.shaders.forEach((shader) => gl.deleteShader(shader));
}

interface WavesBackgroundProps {
   accent: string;
   light: boolean;
   // Holds the waves where they are and stops drawing.
   still: boolean;
}

export default function WavesBackground({ accent, light, still }: WavesBackgroundProps) {
   const canvasRef = useRef<HTMLCanvasElement>(null);
   const colorsRef = useRef({ accent, light });
   const stillRef = useRef(still);
   const redrawRef = useRef<(() => void) | null>(null);

   // A canvas keeps one WebGL context for its whole life, so a color change
   // only redraws with new uniforms instead of rebuilding the context.
   useEffect(() => {
      colorsRef.current = { accent, light };
      stillRef.current = still;
      redrawRef.current?.();
   }, [accent, light, still]);

   useEffect(() => {
      const canvas = canvasRef.current;
      const gl = canvas?.getContext("webgl", { antialias: false, alpha: false }) ?? null;

      if (canvas === null || gl === null) {
         return undefined;
      }

      const reducedMotion = window.matchMedia("(prefers-reduced-motion: reduce)");
      let scene = createScene(gl);
      let frame = 0;
      let lastDraw = 0;
      let seconds = 0;

      const draw = (time: number) => {
         if (scene === null) {
            return;
         }

         const scale = window.devicePixelRatio || 1;
         const width = Math.round(canvas.clientWidth * scale);
         const height = Math.round(canvas.clientHeight * scale);
         const colors = colorsRef.current;

         if (canvas.width !== width || canvas.height !== height) {
            canvas.width = width;
            canvas.height = height;
         }

         gl.viewport(0, 0, width, height);
         gl.uniform2f(scene.resolution, width, height);
         gl.uniform1f(scene.time, time);
         gl.uniform3fv(scene.accent, accentRgb(colors.accent));
         gl.uniform3fv(scene.base, colors.light ? LIGHT_BASE : DARK_BASE);
         gl.uniform1f(scene.vignette, colors.light ? 0.94 : 0.7);
         gl.drawArrays(gl.TRIANGLES, 0, 3);
      };

      const tick = (now: number) => {
         frame = requestAnimationFrame(tick);

         if (document.hidden || now - lastDraw < FRAME_INTERVAL_MS) {
            return;
         }

         seconds += lastDraw === 0 ? 0 : Math.min(now - lastDraw, LONGEST_STEP_MS) / 1000;
         lastDraw = now;
         draw(seconds);
      };

      const restart = () => {
         cancelAnimationFrame(frame);

         if (reducedMotion.matches) {
            draw(REDUCED_MOTION_SECONDS);
         } else if (stillRef.current) {
            draw(seconds);
         } else {
            lastDraw = 0;
            frame = requestAnimationFrame(tick);
         }
      };

      // macOS can reset the GPU; the browser then restores the context
      // without the program and buffer, which are built again.
      const contextLost = (event: Event) => {
         event.preventDefault();
         cancelAnimationFrame(frame);
         scene = null;
      };

      const contextRestored = () => {
         scene = createScene(gl);
         restart();
      };

      restart();
      redrawRef.current = restart;
      reducedMotion.addEventListener("change", restart);
      window.addEventListener("resize", restart);
      canvas.addEventListener("webglcontextlost", contextLost);
      canvas.addEventListener("webglcontextrestored", contextRestored);

      return () => {
         redrawRef.current = null;
         cancelAnimationFrame(frame);
         reducedMotion.removeEventListener("change", restart);
         window.removeEventListener("resize", restart);
         canvas.removeEventListener("webglcontextlost", contextLost);
         canvas.removeEventListener("webglcontextrestored", contextRestored);

         if (scene !== null) {
            deleteScene(gl, scene);
         }
      };
   }, []);

   return <canvas ref={canvasRef} className="waves" aria-hidden />;
}
