// The state contract of the speak controls (hooks/register.tsx).

// One snapshot of the speech queue, made from `speakctl status --json`.
export type SpeakBand = {
  // The state of the worker.
  state: 'playing' | 'paused' | 'idle'
  // The repo of the current reply, or null if no reply plays.
  repo: string | null
  // The start of the text of the current reply (a maximum of 200 characters).
  text: string | null
  // The number of replies in the queue.
  queued: number
}

declare module 'claude-code' {
  interface PluginState {
    speak: { status: Shaped<SpeakBand | null> }
  }
}
