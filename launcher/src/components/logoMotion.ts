// How the Home banner's 3D logo moves. The logo only ever turns and slides as
// one piece, so its layers never pass through each other. Every movement
// follows a critically damped spring or a wave, so changes of state blend
// into what is already moving instead of cutting to a new animation.

const TURN = Math.PI * 2;

// How quickly each spring closes on its target, in radians per second.
const SPIN_RESPONSE = 4;
const LEAN_RESPONSE = 6;
const SLIDE_RESPONSE = 3.5;

const WORKING_TURN_SECONDS = 2.6;
const SWAY = { yaw: 0.12, pitch: 0.035, float: 0.05 };
const SWAY_PERIOD_SECONDS = { yaw: 11, pitch: 7.7, float: 6.3 };
const HOVER_LEAN = { yaw: -0.22, pitch: 0.06 };
const INTRO = { spin: -Math.PI, slide: 1.4 };
const SHAKE = { angle: 0.14, cycles: 2.5, seconds: 1.1 };
const RESTING_TOLERANCE = 1e-3;

/** Offsets from the logo's resting place: radians for turns, scene units for slides. */
export interface LogoPose {
   yaw: number;
   pitch: number;
   x: number;
   y: number;
}

interface Spring {
   value: number;
   velocity: number;
}

// Solved exactly over the step, so a long frame never makes the spring overshoot.
function follow(spring: Spring, target: number, response: number, seconds: number) {
   const offset = spring.value - target;
   const slope = spring.velocity + response * offset;
   const decay = Math.exp(-response * seconds);

   spring.value = target + (offset + slope * seconds) * decay;
   spring.velocity = (spring.velocity - response * slope * seconds) * decay;
}

function isResting(spring: Spring, target: number): boolean {
   return Math.abs(spring.value - target) < RESTING_TOLERANCE && Math.abs(spring.velocity) < RESTING_TOLERANCE;
}

export class LogoMotion {
   private clock = 0;
   private spin: Spring = { value: 0, velocity: 0 };
   private spinTarget = 0;
   private slide: Spring = { value: 0, velocity: 0 };
   private leanYaw: Spring = { value: 0, velocity: 0 };
   private leanPitch: Spring = { value: 0, velocity: 0 };
   private isWorking = false;
   private isHovered = false;
   private shakeStart: number | null = null;

   /** Time the logo has spent moving; it stops while the stage holds. */
   get seconds(): number {
      return this.clock;
   }

   /** Puts the logo half a turn back and off to the side, to turn and slide into place. */
   introduce() {
      this.spin = { value: this.spinTarget + INTRO.spin, velocity: 0 };
      this.slide = { value: INTRO.slide, velocity: 0 };
   }

   setWorking(isWorking: boolean) {
      if (isWorking === this.isWorking) {
         return;
      }

      this.isWorking = isWorking;

      if (!isWorking) {
         // Far enough ahead that the spin slows into it without turning back.
         const stoppingDistance = Math.max(this.spin.velocity, 0) / SPIN_RESPONSE;

         this.spinTarget = Math.ceil((this.spin.value + stoppingDistance) / TURN) * TURN;
      }
   }

   setHovered(isHovered: boolean) {
      this.isHovered = isHovered;
   }

   /** One whole turn. Returns false while the logo is already turning. */
   turn(): boolean {
      const isTurning = this.isWorking || Math.abs(this.spinTarget - this.spin.value) > TURN / 4;

      if (isTurning) {
         return false;
      }

      this.spinTarget += TURN;
      return true;
   }

   shake() {
      this.shakeStart = this.clock;
   }

   /** Whether only the idle sway is left moving. */
   isSettled(): boolean {
      const isShaking = this.shakeStart !== null;
      const areSpringsResting =
         isResting(this.spin, this.spinTarget) &&
         isResting(this.slide, 0) &&
         isResting(this.leanYaw, this.isHovered ? HOVER_LEAN.yaw : 0) &&
         isResting(this.leanPitch, this.isHovered ? HOVER_LEAN.pitch : 0);

      return !this.isWorking && !isShaking && areSpringsResting;
   }

   step(seconds: number) {
      this.clock += seconds;

      if (this.isWorking) {
         this.spinTarget += (TURN / WORKING_TURN_SECONDS) * seconds;
      }

      follow(this.spin, this.spinTarget, SPIN_RESPONSE, seconds);
      follow(this.slide, 0, SLIDE_RESPONSE, seconds);
      follow(this.leanYaw, this.isHovered ? HOVER_LEAN.yaw : 0, LEAN_RESPONSE, seconds);
      follow(this.leanPitch, this.isHovered ? HOVER_LEAN.pitch : 0, LEAN_RESPONSE, seconds);

      const isShakeOver = this.shakeStart !== null && this.clock - this.shakeStart >= SHAKE.seconds;

      if (isShakeOver) {
         this.shakeStart = null;
      }
   }

   pose(): LogoPose {
      const wave = (periodSeconds: number) => Math.sin((TURN * this.clock) / periodSeconds);

      return {
         yaw: this.spin.value + this.leanYaw.value + this.shakeAngle() + SWAY.yaw * wave(SWAY_PERIOD_SECONDS.yaw),
         pitch: this.leanPitch.value + SWAY.pitch * wave(SWAY_PERIOD_SECONDS.pitch),
         x: this.slide.value,
         y: SWAY.float * wave(SWAY_PERIOD_SECONDS.float),
      };
   }

   private shakeAngle(): number {
      if (this.shakeStart === null) {
         return 0;
      }

      const progress = Math.min((this.clock - this.shakeStart) / SHAKE.seconds, 1);
      // Peaks at 1 a third of the way in and is flat at both ends, so the shake
      // starts and stops without a jolt.
      const envelope = 6.75 * progress * (1 - progress) ** 2;

      return SHAKE.angle * envelope * Math.sin(TURN * SHAKE.cycles * progress);
   }
}
