import assert from 'node:assert/strict';
import test from 'node:test';
import { micPacket } from '../web/mic.js';

test('microphone packets are an opcode, a zero and little-endian samples', () => {
  assert.deepEqual([...new Uint8Array(micPacket([1, -2]))], [0x20, 0, 1, 0, 0xfe, 0xff]);
  assert.equal(micPacket([]).byteLength, 2);
});

let Processor;
let frames; // the module registers once
async function resample(rate, hz) {
  frames = [];
  globalThis.sampleRate = rate;
  globalThis.AudioWorkletProcessor = class { port = { postMessage: (f) => frames.push(...f) }; };
  globalThis.registerProcessor = (_, c) => { Processor = c; };
  await import('../web/mic-worklet.js');
  const node = new Processor();
  for (let n = 0; n < rate; n += 128) {
    node.process([[Float32Array.from({ length: 128 }, (_, i) => 0.5 * Math.sin((2 * Math.PI * hz * (n + i)) / rate))]]);
  }
  return frames;
}

for (const rate of [48000, 44100, 24000, 16000]) {
  test(`speech at ${rate} Hz becomes 16 kHz without distortion`, async () => {
    const out = await resample(rate, 1000);
    assert.ok(Math.abs(out.length - 16000) <= 400, String(out.length));
    let re = 0, im = 0, power = 0;
    const part = out.slice(1600, 14400);
    part.forEach((v, i) => { re += v * Math.cos((2 * Math.PI * i) / 16); im += v * Math.sin((2 * Math.PI * i) / 16); power += v * v; });
    const tone = (2 * (re * re + im * im)) / part.length;
    assert.ok(tone / power > 0.9999, String(tone / power));
    assert.ok(Math.abs(Math.sqrt((2 * power) / part.length) / 16383 - 1) < 0.02);
  });
}

test('sound above 8 kHz is filtered out instead of folding back', async () => {
  const out = (await resample(48000, 11000)).slice(1600);
  assert.ok(Math.max(...out.map(Math.abs)) < 60, String(Math.max(...out.map(Math.abs))));
});
