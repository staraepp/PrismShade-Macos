import { useEffect, useRef, useState } from "react";
import {
   ACESFilmicToneMapping,
   Color,
   DoubleSide,
   Group,
   Mesh,
   MeshPhysicalMaterial,
   PerspectiveCamera,
   PlaneGeometry,
   PMREMGenerator,
   Raycaster,
   Scene,
   ShaderMaterial,
   SRGBColorSpace,
   TextureLoader,
   Vector2,
   WebGLRenderer,
   type Object3D,
   type Texture,
} from "three";
import { RoomEnvironment } from "three/examples/jsm/environments/RoomEnvironment.js";
import { GLTFLoader } from "three/examples/jsm/loaders/GLTFLoader.js";

import appIcon from "../../src-tauri/icons/128x128@2x.png";
import logoModel from "../assets/3d/logo.glb?url";
import { accentColour } from "./logoAccent";
import { LogoMotion, type LogoPose } from "./logoMotion";
import MotionBlur, { blurSamples, canBlur } from "./motionBlur";

// The PrismShade logo in 3D on the right of the Home banner, modelled in
// Blender (launcher/branding/logo-3d.py) and moved here as one piece
// (logoMotion.ts). It slides and turns in when Home opens, sways slowly while
// idle, leans towards Play while the pointer is on it, turns steadily while
// Play works and slows to rest when it ends, shakes its head when something
// needs fixing, and turns once when clicked. Fast movement is motion blurred.
// Reflections sweep across it and its core glow breathes. It holds its last
// frame while the window is hidden, while Roblox runs, and when macOS asks for
// reduced motion.

export type LogoMood = "idle" | "working" | "playing" | "failed";

const FRAME_INTERVAL_MS = 1000 / 60;
const REFLECTION_SWEEP = 0.35;
const GLOW_BREATH = 0.12;
const GLOW_BREATH_SECONDS = 7;
const BACKDROP_DISTANCE = 6;
const CAMERA_DISTANCE = 9;
const LOGO_SCALE = 0.72;
// How far the logo's centre sits from the banner's right edge.
const LOGO_INSET = 3.1;
const LOGO_MINIMUM_X = 1.8;
const POINTER_TILT = 0.16;
// A three-quarter view, turned towards the banner's text, so the depth reads.
const RESTING_YAW = -0.3;
const RESTING_PITCH = 0.1;
const CUSTOM_LOGO_SIZE = 3.2;
// Roughly how far the logo's corners sit from its centre, in scene units, to
// turn an angle into distance travelled for the motion blur.
const LOGO_RADIUS = 1.3;

interface LogoStageProps {
   accent: string;
   logo: string | null;
   mood: LogoMood;
   playHovered: boolean;
   paused: boolean;
}

interface StageControls {
   setAccent: (hex: string) => void;
   setLogo: (source: string | null) => void;
   setMood: (mood: LogoMood) => void;
   setPlayHovered: (hovered: boolean) => void;
}

const BACKDROP_VERTEX = `
varying vec2 vUv;
void main() {
   vUv = uv;
   gl_Position = projectionMatrix * modelViewMatrix * vec4(position, 1.0);
}
`;

// Near-black, lifted by a soft accent glow behind the logo, two slow ribbons of accent light that
// drift behind it, and fine film grain. The grain changes every frame, so it stands still with the
// rest of the scene when the stage is held.
const BACKDROP_FRAGMENT = `
uniform vec3 uAccent;
uniform float uAspect;
uniform float uTime;
varying vec2 vUv;

float hash(vec2 point) {
   vec3 mixed = fract(vec3(point.xyx) * 0.1031);
   mixed += dot(mixed, mixed.yzx + 33.33);
   return fract((mixed.x + mixed.y) * mixed.z);
}

float ribbon(vec2 uv, float speed, float offset, float width, float height) {
   float wave = sin(uv.x * 2.6 + uTime * speed + offset) * 0.13 + sin(uv.x * 5.4 - uTime * speed * 0.7 + offset * 2.0) * 0.045;
   return smoothstep(width, 0.0, abs(uv.y - height - wave));
}

void main() {
   vec2 centered = vec2((vUv.x - 0.76) * uAspect, vUv.y - 0.5);
   float glow = exp(-dot(centered, centered) * 2.2);
   vec2 fromCorner = vec2(vUv.x * uAspect, 1.0 - vUv.y);
   float corner = exp(-dot(fromCorner, fromCorner) * 3.0);
   vec2 uv = vec2(vUv.x * uAspect, vUv.y);
   float lightRight = smoothstep(0.3, 0.9, vUv.x);
   float ribbons = (ribbon(uv, 0.22, 0.0, 0.3, 0.6) * 0.55 + ribbon(uv, 0.15, 2.4, 0.46, 0.4) * 0.4) * lightRight;
   vec3 base = mix(vec3(0.006, 0.007, 0.012), vec3(0.012, 0.015, 0.026), vUv.y);
   vec3 colour = base + uAccent * glow * 0.32 + uAccent * ribbons * 0.2 + vec3(0.02) * corner;
   colour += (hash(gl_FragCoord.xy + fract(uTime * 3.7) * 71.0) - 0.5) * 0.012;
   gl_FragColor = vec4(max(colour, 0.0), 1.0);
   #include <tonemapping_fragment>
   #include <colorspace_fragment>
}
`;

function mixPoses(from: LogoPose, to: LogoPose, fraction: number): LogoPose {
   const mix = (start: number, end: number) => start + (end - start) * fraction;

   return { yaw: mix(from.yaw, to.yaw), pitch: mix(from.pitch, to.pitch), x: mix(from.x, to.x), y: mix(from.y, to.y) };
}

// Roughly how far the logo's outline moved between two poses, in scene units.
function poseTravel(from: LogoPose, to: LogoPose): number {
   const turned = Math.abs(to.yaw - from.yaw) + Math.abs(to.pitch - from.pitch);

   return turned * LOGO_RADIUS + Math.hypot(to.x - from.x, to.y - from.y);
}

export default function LogoStage({ accent, logo, mood, playHovered, paused }: LogoStageProps) {
   const hostRef = useRef<HTMLDivElement>(null);
   const pausedRef = useRef(paused);
   const controlsRef = useRef<StageControls | null>(null);
   const initialRef = useRef({ accent, logo, mood, playHovered });
   const [failed, setFailed] = useState(false);

   pausedRef.current = paused;

   useEffect(() => controlsRef.current?.setAccent(accent), [accent]);
   useEffect(() => controlsRef.current?.setLogo(logo), [logo]);
   useEffect(() => controlsRef.current?.setMood(mood), [mood]);
   useEffect(() => controlsRef.current?.setPlayHovered(playHovered), [playHovered]);

   useEffect(() => {
      const host = hostRef.current;
      const banner = host?.parentElement;

      if (!host || !banner) {
         return undefined;
      }

      let renderer: WebGLRenderer;

      try {
         renderer = new WebGLRenderer({ antialias: true, alpha: false, powerPreference: "low-power" });
      } catch {
         setFailed(true);
         return undefined;
      }

      renderer.setPixelRatio(Math.min(window.devicePixelRatio || 1, 2));
      renderer.toneMapping = ACESFilmicToneMapping;
      renderer.outputColorSpace = SRGBColorSpace;
      host.append(renderer.domElement);

      const scene = new Scene();
      const pmrem = new PMREMGenerator(renderer);
      const room = new RoomEnvironment();
      const environment = pmrem.fromScene(room, 0.02).texture;
      scene.environment = environment;
      room.dispose();

      const camera = new PerspectiveCamera(26, 1, 0.1, 100);
      camera.position.set(0, 0, CAMERA_DISTANCE);

      const backdropMaterial = new ShaderMaterial({
         vertexShader: BACKDROP_VERTEX,
         fragmentShader: BACKDROP_FRAGMENT,
         uniforms: {
            uAccent: { value: accentColour(initialRef.current.accent) },
            uAspect: { value: 1 },
            uTime: { value: 0 },
         },
      });
      const backdrop = new Mesh(new PlaneGeometry(1, 1), backdropMaterial);
      backdrop.position.z = -BACKDROP_DISTANCE;
      scene.add(backdrop);

      // All movement turns and slides this holder; the model never moves inside
      // it, so its layers stay together.
      const holder = new Group();
      holder.scale.setScalar(LOGO_SCALE);
      scene.add(holder);

      const disposables: { dispose: () => void }[] = [backdrop.geometry, backdropMaterial, environment, pmrem];
      const raycaster = new Raycaster();
      const pointer = new Vector2();
      const tilt = new Vector2();
      const tiltTarget = new Vector2();
      const reducedMotion = window.matchMedia("(prefers-reduced-motion: reduce)");

      const motion = new LogoMotion();
      const blur = canBlur(renderer) ? new MotionBlur(renderer) : null;
      const bufferSize = new Vector2();

      let mood = initialRef.current.mood;
      let logoRoot: Object3D | null = null;
      let brandParts: Object3D[] = [];
      let coreMaterial: MeshPhysicalMaterial | null = null;
      let coreGlow = 1;
      let customCard: Mesh<PlaneGeometry, MeshPhysicalMaterial> | null = null;
      let customTexture: Texture | null = null;
      let restingX = LOGO_MINIMUM_X;
      let pixelsPerUnit = 1;
      let shownPose: LogoPose | null = null;
      let isDisposed = false;
      let frame = 0;
      let lastDraw = 0;
      let lastTime = performance.now();

      motion.setWorking(mood === "working");
      motion.setHovered(initialRef.current.playHovered);

      if (blur) {
         disposables.push(blur);
      }

      const tint = (hex: string) => {
         backdropMaterial.uniforms.uAccent.value = accentColour(hex);
         coreMaterial?.emissive.copy(accentColour(hex)).lerp(new Color(1, 1, 1), 0.45);
      };

      const stagePose = (): LogoPose => {
         const offsets = motion.pose();

         return {
            yaw: RESTING_YAW + offsets.yaw + tilt.x * POINTER_TILT,
            pitch: RESTING_PITCH + offsets.pitch - tilt.y * POINTER_TILT,
            x: restingX + offsets.x,
            y: offsets.y,
         };
      };

      const place = (pose: LogoPose) => {
         holder.rotation.set(pose.pitch, pose.yaw, 0);
         holder.position.set(pose.x, pose.y, 0);
      };

      // A frame that follows the one before is blurred along the way between
      // them; a redraw after a resize or a pause is drawn sharp.
      const draw = (now: number, followsLastFrame: boolean) => {
         const delta = Math.min((now - lastTime) / 1000, 0.1);
         lastTime = now;

         motion.step(delta);
         tilt.lerp(tiltTarget, Math.min(delta * 6, 1));
         scene.environmentRotation.y = motion.seconds * REFLECTION_SWEEP;
         backdropMaterial.uniforms.uTime.value = motion.seconds;

         if (coreMaterial) {
            const breath = Math.sin((2 * Math.PI * motion.seconds) / GLOW_BREATH_SECONDS);

            coreMaterial.emissiveIntensity = coreGlow * (1 + GLOW_BREATH * breath);
         }

         const pose = stagePose();
         const previous = followsLastFrame && shownPose !== null ? shownPose : pose;

         if (blur) {
            const samples = blurSamples(poseTravel(previous, pose) * pixelsPerUnit);

            blur.render(scene, camera, samples, (fraction) => place(mixPoses(previous, pose, fraction)));
         } else {
            place(pose);
            renderer.render(scene, camera);
         }

         shownPose = pose;
      };

      const redraw = () => draw(performance.now(), false);

      const resize = () => {
         const width = Math.max(host.clientWidth, 1);
         const height = Math.max(host.clientHeight, 1);
         const aspect = width / height;
         const halfHeight = Math.tan((camera.fov * Math.PI) / 360) * CAMERA_DISTANCE;
         const backdropHeight = 2 * Math.tan((camera.fov * Math.PI) / 360) * (CAMERA_DISTANCE + BACKDROP_DISTANCE);

         renderer.setSize(width, height, false);
         renderer.getDrawingBufferSize(bufferSize);
         blur?.setSize(bufferSize.x, bufferSize.y);
         pixelsPerUnit = bufferSize.y / (2 * halfHeight);
         camera.aspect = aspect;
         camera.updateProjectionMatrix();
         backdrop.scale.set(backdropHeight * aspect * 1.02, backdropHeight * 1.02, 1);
         backdropMaterial.uniforms.uAspect.value = aspect;
         restingX = Math.max(halfHeight * aspect - LOGO_INSET, LOGO_MINIMUM_X);
      };

      const showLogo = (source: string | null) => {
         if (!logoRoot) {
            return;
         }

         for (const part of brandParts) {
            part.visible = source === null;
         }

         if (source === null) {
            if (customCard) {
               customCard.visible = false;
            }

            redraw();
            return;
         }

         new TextureLoader().load(source, (texture) => {
            if (isDisposed || !logoRoot) {
               texture.dispose();
               return;
            }

            const image = texture.image as { width: number; height: number };
            const longest = Math.max(image.width, image.height, 1);

            texture.colorSpace = SRGBColorSpace;
            customTexture?.dispose();
            customTexture = texture;

            if (!customCard) {
               const cardMaterial = new MeshPhysicalMaterial({
                  alphaTest: 0.5,
                  side: DoubleSide,
                  roughness: 0.35,
                  clearcoat: 1,
                  clearcoatRoughness: 0.08,
               });
               customCard = new Mesh(new PlaneGeometry(1, 1), cardMaterial);
               disposables.push(customCard.geometry, cardMaterial);
               logoRoot.add(customCard);
            }

            customCard.material.map = texture;
            customCard.material.needsUpdate = true;
            customCard.scale.set((CUSTOM_LOGO_SIZE * image.width) / longest, (CUSTOM_LOGO_SIZE * image.height) / longest, 1);
            customCard.visible = true;
            redraw();
         });
      };

      new GLTFLoader().load(
         logoModel,
         (gltf) => {
            if (isDisposed) {
               return;
            }

            const model = gltf.scene;
            logoRoot = model.getObjectByName("Logo") ?? model;
            brandParts = ["Base", "MarkHolder"].flatMap((name) => model.getObjectByName(name) ?? []);

            model.traverse((item) => {
               const mesh = item as Mesh;

               if (!mesh.isMesh) {
                  return;
               }

               const material = mesh.material as MeshPhysicalMaterial;
               disposables.push(mesh.geometry, material);

               if (material.name === "Glass") {
                  // Thin in glTF; a little thickness lets the glass bend the base behind it.
                  material.thickness = 0.35;
               }

               // three.js glass refracts every opaque object, even ones in front of it,
               // which would blur a ghost of the rim and core into the tile. Drawn with
               // the transparent pass instead, they come after the glass and stay sharp.
               if (material.name === "Rim" || material.name === "Core") {
                  material.transparent = true;
               }

               if (material.name === "Core") {
                  coreMaterial = material;
                  coreGlow = material.emissiveIntensity;
               }
            });

            // Before the first draw of the model, so it never shows at rest first.
            // Under reduced motion that first frame is held, so it stays at rest.
            if (!reducedMotion.matches) {
               motion.introduce();
            }

            holder.add(model);
            tint(initialRef.current.accent);
            showLogo(initialRef.current.logo);
            redraw();
         },
         undefined,
         () => setFailed(true),
      );

      controlsRef.current = {
         setAccent: (hex) => {
            tint(hex);
            redraw();
         },
         setLogo: showLogo,
         setMood: (next) => {
            const previous = mood;
            mood = next;

            if (next === previous) {
               return;
            }

            motion.setWorking(next === "working");

            if (next === "failed") {
               motion.shake();
            }
         },
         setPlayHovered: (hovered) => motion.setHovered(hovered),
      };

      const onPointerMove = (event: PointerEvent) => {
         const bounds = host.getBoundingClientRect();

         pointer.set(((event.clientX - bounds.left) / bounds.width) * 2 - 1, -((event.clientY - bounds.top) / bounds.height) * 2 + 1);
         tiltTarget.copy(pointer);
      };

      const onPointerLeave = () => tiltTarget.set(0, 0);

      const onClick = (event: MouseEvent) => {
         const isOnControl = (event.target as HTMLElement).closest("button, a, input, select") !== null;

         if (isOnControl || !logoRoot) {
            return;
         }

         onPointerMove(event as PointerEvent);
         raycaster.setFromCamera(pointer, camera);

         if (raycaster.intersectObject(logoRoot, true).some((hit) => hit.object.visible)) {
            motion.turn();
         }
      };

      banner.addEventListener("pointermove", onPointerMove);
      banner.addEventListener("pointerleave", onPointerLeave);
      banner.addEventListener("click", onClick);

      const tick = (now: number) => {
         frame = requestAnimationFrame(tick);

         const isHeld = document.hidden || reducedMotion.matches || (pausedRef.current && motion.isSettled());

         if (isHeld) {
            lastTime = now;
            return;
         }

         if (now - lastDraw < FRAME_INTERVAL_MS - 1) {
            return;
         }

         const followsLastFrame = now - lastDraw < FRAME_INTERVAL_MS * 3;

         lastDraw = now;
         draw(now, followsLastFrame);
      };

      const observer = new ResizeObserver(() => {
         resize();
         redraw();
      });

      resize();
      redraw();
      observer.observe(host);
      frame = requestAnimationFrame(tick);

      return () => {
         isDisposed = true;
         cancelAnimationFrame(frame);
         observer.disconnect();
         banner.removeEventListener("pointermove", onPointerMove);
         banner.removeEventListener("pointerleave", onPointerLeave);
         banner.removeEventListener("click", onClick);
         controlsRef.current = null;

         for (const item of disposables) {
            item.dispose();
         }

         customTexture?.dispose();
         scene.environment = null;
         renderer.dispose();
         renderer.forceContextLoss();
         renderer.domElement.remove();
      };
      // Later prop changes reach the scene through controlsRef, so it is built once.
   }, []);

   return (
      <div ref={hostRef} className="logo-stage" aria-hidden>
         {failed && <img className="logo-stage-fallback" src={logo ?? appIcon} alt="" width={120} height={120} />}
      </div>
   );
}
