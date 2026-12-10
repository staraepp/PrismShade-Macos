import {
   AddEquation,
   CustomBlending,
   HalfFloatType,
   Mesh,
   OneFactor,
   OrthographicCamera,
   PlaneGeometry,
   Scene,
   ShaderMaterial,
   WebGLRenderTarget,
   type Camera,
   type WebGLRenderer,
} from "three";

// Motion blur the way an offline renderer makes it: the scene is drawn at
// several moments while a shutter is open for part of the frame, and the draws
// are averaged. Draws add up in linear half-float colour; tone mapping and sRGB
// encoding happen once, when the average reaches the screen.

// The part of a frame the shutter stays open, like a film camera's 180 degrees.
const SHUTTER = 0.5;
const PIXELS_PER_SAMPLE = 1.5;
const MOST_SAMPLES = 8;
const FRAME_SAMPLES = 4;

const QUAD_VERTEX = `
varying vec2 vUv;
void main() {
   vUv = uv;
   gl_Position = vec4(position.xy, 0.0, 1.0);
}
`;

const ADD_FRAGMENT = `
uniform sampler2D uFrame;
uniform float uWeight;
varying vec2 vUv;
void main() {
   gl_FragColor = vec4(texture2D(uFrame, vUv).rgb * uWeight, uWeight);
}
`;

const PRESENT_FRAGMENT = `
uniform sampler2D uFrame;
varying vec2 vUv;
void main() {
   gl_FragColor = vec4(texture2D(uFrame, vUv).rgb, 1.0);
   #include <tonemapping_fragment>
   #include <colorspace_fragment>
}
`;

/** How many draws a frame needs so something that moved this far blurs without visible steps. */
export function blurSamples(travelPixels: number): number {
   const samples = Math.ceil((travelPixels * SHUTTER) / PIXELS_PER_SAMPLE);

   return Math.min(Math.max(samples, 1), MOST_SAMPLES);
}

/** Whether the renderer can draw into the half-float targets the blur adds up in. */
export function canBlur(renderer: WebGLRenderer): boolean {
   return renderer.extensions.has("EXT_color_buffer_float");
}

export default class MotionBlur {
   private readonly renderer: WebGLRenderer;
   private readonly frame = new WebGLRenderTarget(1, 1, { type: HalfFloatType, samples: FRAME_SAMPLES });
   private readonly sum = new WebGLRenderTarget(1, 1, { type: HalfFloatType, depthBuffer: false });
   private readonly quadScene = new Scene();
   private readonly quadCamera = new OrthographicCamera();
   private readonly quad: Mesh<PlaneGeometry, ShaderMaterial>;
   private readonly adding: ShaderMaterial;
   private readonly presenting: ShaderMaterial;

   constructor(renderer: WebGLRenderer) {
      this.renderer = renderer;
      this.adding = new ShaderMaterial({
         vertexShader: QUAD_VERTEX,
         fragmentShader: ADD_FRAGMENT,
         uniforms: { uFrame: { value: this.frame.texture }, uWeight: { value: 1 } },
         blending: CustomBlending,
         blendEquation: AddEquation,
         blendSrc: OneFactor,
         blendDst: OneFactor,
         depthTest: false,
         depthWrite: false,
      });
      this.presenting = new ShaderMaterial({
         vertexShader: QUAD_VERTEX,
         fragmentShader: PRESENT_FRAGMENT,
         uniforms: { uFrame: { value: this.sum.texture } },
         depthTest: false,
         depthWrite: false,
      });
      this.quad = new Mesh(new PlaneGeometry(2, 2), this.adding);
      this.quad.frustumCulled = false;
      this.quadScene.add(this.quad);
   }

   /** Sizes in device pixels, matching the canvas's drawing buffer. */
   setSize(width: number, height: number) {
      this.frame.setSize(width, height);
      this.sum.setSize(width, height);
   }

   /**
    * Draws the scene `samples` times. `place` moves the scene to each moment,
    * given as the fraction of the way from the previous frame to this one. The
    * last moment drawn is this frame's own, so the scene is left there.
    */
   render(scene: Scene, camera: Camera, samples: number, place: (fraction: number) => void) {
      const renderer = this.renderer;
      const autoClear = renderer.autoClear;

      renderer.autoClear = false;
      renderer.setRenderTarget(this.sum);
      renderer.clear();
      this.quad.material = this.adding;
      this.adding.uniforms.uWeight.value = 1 / samples;

      for (let index = 0; index < samples; index += 1) {
         const fraction = samples === 1 ? 1 : 1 - (SHUTTER * (samples - 1 - index)) / (samples - 1);

         place(fraction);
         renderer.setRenderTarget(this.frame);
         renderer.clear();
         renderer.render(scene, camera);
         renderer.setRenderTarget(this.sum);
         renderer.render(this.quadScene, this.quadCamera);
      }

      this.quad.material = this.presenting;
      renderer.setRenderTarget(null);
      renderer.render(this.quadScene, this.quadCamera);
      renderer.autoClear = autoClear;
   }

   dispose() {
      this.frame.dispose();
      this.sum.dispose();
      this.quad.geometry.dispose();
      this.adding.dispose();
      this.presenting.dispose();
   }
}
