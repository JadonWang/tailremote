import { onLanguageChange, t } from './i18n.js';

const $ = (id) => document.getElementById(id);

export const BIN_MIC = 0x20;
const MAX_QUEUED_BYTES = 32000; // one second

export function micPacket(samples) {
  const packet = new DataView(new ArrayBuffer(2 + samples.length * 2));
  packet.setUint8(0, BIN_MIC);
  for (let i = 0; i < samples.length; i++) packet.setInt16(2 + i * 2, samples[i], true);
  return packet.buffer;
}

// Sends this device's microphone to the host, where it appears as a microphone.
export function installMic({ getHost, getCurrent, showToast, video, restoreStageFocus }) {
  const button = $('micButton');
  let active = null;
  let starting = 0;

  function refresh() {
    button.hidden = !getHost()?.microphone;
    button.setAttribute('aria-pressed', String(Boolean(active)));
    button.title = active ? t('mic.stop') : t('mic.start');
  }

  // Each connection gets its own channel, so the microphone survives a reconnect.
  function channelFor(session) {
    if (session?.pc?.connectionState !== 'connected') return null;
    session.mic ||= session.pc.createDataChannel('mic', { ordered: true, maxPacketLifeTime: 400 });
    return session.mic.readyState === 'open' ? session.mic : null;
  }

  function send(samples) {
    const channel = channelFor(getCurrent());
    if (channel && channel.bufferedAmount < MAX_QUEUED_BYTES) channel.send(micPacket(samples));
  }

  function stop() {
    starting++;
    const old = active;
    active = null;
    if (old) {
      old.node.port.onmessage = null;
      for (const track of old.stream.getTracks()) track.stop();
      old.context.close().catch(() => {});
      const channel = getCurrent()?.mic;
      if (channel?.readyState === 'open') channel.send(micPacket([]));
    }
    refresh();
  }

  async function start() {
    const attempt = ++starting;
    if (getHost()?.microphone === 'needs-driver') {
      showToast(t('mic.needsDriver'), 10000);
      return;
    }
    if (!navigator.mediaDevices?.getUserMedia || !window.AudioWorkletNode) {
      showToast(window.isSecureContext ? t('mic.unsupported') : t('mic.needsHttps'), 8000);
      return;
    }
    // Safari only lets audio run when the context is created during the tap.
    const context = new AudioContext();
    let stream;
    try {
      context.resume().catch(() => {});
      stream = await navigator.mediaDevices.getUserMedia({
        audio: { channelCount: 1, echoCancellation: true, noiseSuppression: true, autoGainControl: true },
      });
      await context.audioWorklet.addModule('/mic-worklet.js');
      if (attempt !== starting) throw new DOMException('', 'AbortError');
      const node = new AudioWorkletNode(context, 'mic', { numberOfOutputs: 0 });
      node.port.onmessage = ({ data }) => send(data);
      context.createMediaStreamSource(stream).connect(node);
      stream.getAudioTracks()[0].onended = stop;
      active = { context, stream, node };
      await context.resume();
      // Opening the microphone can pause playback on iPadOS.
      if (video.paused) video.play().catch(() => {});
      showToast(t('mic.on'), 5000);
    } catch (error) {
      if (active?.context === context) stop();
      for (const track of stream?.getTracks() || []) track.stop();
      if (context.state !== 'closed') context.close().catch(() => {});
      if (error.name === 'NotAllowedError') showToast(t('mic.denied'), 8000);
      else if (error.name !== 'AbortError') showToast(t('mic.failed', { error: error.message || error.name }), 8000);
    }
    refresh();
  }

  button.onclick = async () => {
    if (active) stop();
    else {
      button.disabled = true;
      await start().finally(() => { button.disabled = false; });
    }
    restoreStageFocus(button);
  };
  document.addEventListener('visibilitychange', () => {
    if (document.visibilityState === 'visible') active?.context.resume().catch(() => {});
  });
  window.addEventListener('pagehide', stop);
  onLanguageChange(refresh);
  return { refresh };
}
