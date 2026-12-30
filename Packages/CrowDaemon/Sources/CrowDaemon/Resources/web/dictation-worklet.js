'use strict';
// Runs on the audio thread (dictation.js loads it). Turns what the microphone
// hears into the samples crowd takes, mono 16-bit at 16 kHz, and posts them a
// fifth of a second at a time. Its own output stays silent.
const RATE = 16000;  // SpeechToText.sampleRate
const POST = RATE / 5;

class DictationSamples extends AudioWorkletProcessor {
  constructor() {
    super();
    this.out = new Int16Array(POST);
    this.filled = 0;
    // The input samples since the last output one, averaged into the next.
    this.sum = 0;
    this.count = 0;
    this.phase = 0;
  }

  process(inputs) {
    const channels = inputs[0];
    if (!channels.length) return true;
    for (let i = 0; i < channels[0].length; i++) {
      let sample = 0;
      for (const channel of channels) sample += channel[i];
      this.sum += sample / channels.length;
      this.count++;
      this.phase += RATE;
      // More than once only for a microphone slower than 16 kHz.
      while (this.phase >= sampleRate) {
        this.phase -= sampleRate;
        this.push(this.sum / this.count);
        if (this.phase < sampleRate) this.sum = this.count = 0;
      }
    }
    return true;
  }

  push(value) {
    this.out[this.filled++] = Math.max(-1, Math.min(1, value)) * 32767;
    if (this.filled < POST) return;
    this.port.postMessage(this.out.buffer, [this.out.buffer]);
    this.out = new Int16Array(POST);
    this.filled = 0;
  }
}

registerProcessor('dictation-samples', DictationSamples);
