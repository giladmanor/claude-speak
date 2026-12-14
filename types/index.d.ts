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

// The props of the cell to the right of the prompt (hooks/beside.tsx).
export type SpeakCell = {
  // The state of the worker. The cell shows ▶ in place of ⏯ while paused.
  state: 'playing' | 'paused' | 'idle'
  // The mark and the repo, already cut to fit `headWidth` cells.
  head: string
  // The fixed width of the head in cells.
  headWidth: number
}

declare module 'claude-code' {
  interface PluginState {
    speak: { status: Shaped<SpeakBand | null> }
  }
}
