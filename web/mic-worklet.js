// Turns the microphone into 20 ms packets of 16 kHz mono 16-bit samples for the host.
const OUT_RATE = 16000;
const FRAME = 320;
const HALF = 24; // filter half width, in input samples at 48 kHz
const PHASES = 64;

class MicProcessor extends AudioWorkletProcessor {
  constructor() {
    super();
    this.step = sampleRate / OUT_RATE;
    this.half = Math.ceil(HALF * Math.max(1, this.step / 3));
    const cutoff = Math.min(0.5, 0.45 / this.step); // cycles per input sample
    this.kernels = Array.from({ length: PHASES }, (_, phase) => {
      const taps = new Float32Array(this.half * 2);
      let sum = 0;
      for (let i = 0; i < taps.length; i++) {
        const x = i - this.half + 1 - phase / PHASES;
        const window = Math.abs(x) >= this.half ? 0 : 0.5 + 0.5 * Math.cos((Math.PI * x) / this.half);
        taps[i] = window * (x === 0 ? 2 * cutoff : Math.sin(2 * Math.PI * cutoff * x) / (Math.PI * x));
        sum += taps[i];
      }
      return taps.map((v) => v / sum);
    });
    this.history = new Float32Array(this.half * 2 + 1024);
    this.filled = this.half * 2;
    this.position = this.half - 1;
    this.frame = new Int16Array(FRAME);
    this.count = 0;
  }

  process([input]) {
    const samples = input[0];
    if (!samples) return true;
    if (this.filled + samples.length > this.history.length) {
      const bigger = new Float32Array(this.filled + samples.length);
      bigger.set(this.history);
      this.history = bigger;
    }
    this.history.set(samples, this.filled);
    this.filled += samples.length;
    while (this.position + this.half + 1 < this.filled) {
      const base = Math.floor(this.position);
      const taps = this.kernels[Math.floor((this.position - base) * PHASES)];
      const start = base - this.half + 1;
      let value = 0;
      for (let i = 0; i < taps.length; i++) value += taps[i] * this.history[start + i];
      this.frame[this.count++] = Math.max(-32768, Math.min(32767, Math.round(value * 32767)));
      if (this.count === FRAME) {
        this.port.postMessage(this.frame.slice());
        this.count = 0;
      }
      this.position += this.step;
    }
    const drop = Math.floor(this.position) - this.half + 1;
    if (drop > 0) {
      this.history.copyWithin(0, drop, this.filled);
      this.filled -= drop;
      this.position -= drop;
    }
    return true;
  }
}

registerProcessor('mic', MicProcessor);
