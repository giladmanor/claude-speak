import { expect, mock, test } from 'claude-code/testing'
import type { On } from 'claude-code'

const CELL = {
  plugin: 'speak',
  component: 'BesidePrompt',
  props: {
    maxColumns: 60,
    floatRows: 10,
    floatColumns: 100,
    isWorking: false,
    view: {},
  },
} as const
const SPEAKCTL = '/Users/me/.claude/speak/speakctl'

// The column of each control in the cell, with the full head (15 cells):
// `🔊 billing-api    ⏮ ⏯ ⏭ skip clear`.
const AT = { back: 17, pause: 20, next: 23, skip: 26, clear: 31 }

const PLAYING = {
  state: 'playing',
  speech_on: true,
  worker: true,
  current: {
    repo: 'billing-api',
    text: 'The tests pass now. I changed the parser so that it reads the new date format and I added three tests for it.',
  },
  queue: [{ repo: 'web' }, { repo: 'web' }],
  history_count: 3,
}
const PAUSED = { ...PLAYING, state: 'paused' }
const IDLE = { ...PLAYING, state: 'idle', current: null, queue: [] }
const OFF = { ...PLAYING, speech_on: false }

// Make the world under the plugin: a home, a clock, the files, and speakctl.
// `status` is the object that `speakctl status --json` gives.
function world(on: On, status: { value: object }) {
  const runs: string[][] = []
  const lines: (string | undefined)[] = []
  mock.env(on, { HOME: '/Users/me' })
  const clock = mock.clock(on)
  on('fs.exists', () => ({ value: true }))
  on('fs.list', () => ({ value: [] }))
  on('command.register', () => ({ value: { command: 'speak-queue' } }))
  on('session.start', (_, e) => ({ cwd: e.cwd }))
  on('session.end', (_, e) => ({ sessionId: e.sessionId }))
  on('ui.status', (_, e) => {
    lines.push(e.text)
    return { value: undefined }
  })
  on('process.run', (_, e) => {
    runs.push([...e.argv])
    const isStatus = e.argv[1] === 'status'
    return {
      value: {
        exitCode: 0,
        stdout: isStatus ? JSON.stringify(status.value) : '',
        stderr: '',
        isStdoutTruncated: false,
        isStderrTruncated: false,
      },
    }
  })
  return { clock, runs, lines }
}

for (const surface of ['terminal', 'desktop'] as const) {
  test(`the cell shows the reply that plays (${surface})`, async ($, on) => {
    const w = world(on, { value: PLAYING })
    await $.session.start({ cwd: '/', surface, isInteractive: true })
    await w.clock.advance(1000)

    const ui = await $.ui.mount({ ...CELL, surface })
    const scope = { in: 'speak-cell' }
    expect(await ui.find({ type: 'Text', text: '🔊 billing-api', ...scope })).toBeDefined()
    expect(await ui.find({ type: 'Text', text: '⏯', ...scope })).toBeDefined()
    expect(await ui.find({ type: 'Text', text: 'skip', ...scope })).toBeDefined()
    expect(await ui.find({ type: 'Text', text: 'clear', ...scope })).toBeDefined()
    await ui.unmount()
  })

  test(`the cell shows the paused marks (${surface})`, async ($, on) => {
    const w = world(on, { value: PAUSED })
    await $.session.start({ cwd: '/', surface, isInteractive: true })
    await w.clock.advance(1000)

    const ui = await $.ui.mount({ ...CELL, surface })
    const scope = { in: 'speak-cell' }
    expect(await ui.find({ type: 'Text', text: '⏸ billing-api', ...scope })).toBeDefined()
    expect(await ui.find({ type: 'Text', text: '▶', ...scope })).toBeDefined()
    expect(await ui.find({ type: 'Text', text: '⏯', ...scope })).toBeUndefined()
    await ui.unmount()
  })

  test(`a click on a control runs speakctl (${surface})`, async ($, on) => {
    const w = world(on, { value: PLAYING })
    await $.session.start({ cwd: '/', surface, isInteractive: true })
    await w.clock.advance(1000)

    const ui = await $.ui.mount({ ...CELL, surface })
    for (const [cmd, x] of Object.entries(AT)) {
      const before = w.runs.length
      await ui.pointer({ type: 'down', x, y: 0, button: 'left' })
      const after = w.runs.slice(before)
      expect(after[0]).toEqual([SPEAKCTL, cmd])
      // The press reads the status again at once.
      expect(after[1]).toEqual([SPEAKCTL, 'status', '--json'])
    }
    // A click on the head or on a blank cell runs nothing.
    const before = w.runs.length
    await ui.pointer({ type: 'down', x: 3, y: 0, button: 'left' })
    await ui.pointer({ type: 'down', x: 19, y: 0, button: 'left' })
    expect(w.runs.length).toBe(before)
    await ui.unmount()
  })

  test(`the cell accepts only known commands (${surface})`, async ($, on) => {
    const w = world(on, { value: PLAYING })
    await $.session.start({ cwd: '/', surface, isInteractive: true })
    await w.clock.advance(1000)

    const ui = await $.ui.mount({ ...CELL, surface })
    const before = w.runs.length
    await ui.post({ cmd: 'rm' })
    await ui.post({ nothing: true })
    expect(w.runs.length).toBe(before)
    await ui.post({ cmd: 'skip' })
    expect(w.runs[before]).toEqual([SPEAKCTL, 'skip'])
    await ui.unmount()
  })

  test(`the pointer highlights a control (${surface})`, async ($, on) => {
    const w = world(on, { value: PLAYING })
    await $.session.start({ cwd: '/', surface, isInteractive: true })
    await w.clock.advance(1000)

    const ui = await $.ui.mount({ ...CELL, surface })
    await ui.pointer({ type: 'move', x: AT.skip + 1, y: 0 })
    const skip = await ui.find({ type: 'Text', text: 'skip', in: 'speak-cell' })
    expect(skip?.props).toMatchObject({ inverse: true })
    await ui.pointer({ type: 'leave', x: AT.skip + 1, y: 0 })
    const after = await ui.find({ type: 'Text', text: 'skip', in: 'speak-cell' })
    expect(after?.props).toMatchObject({ inverse: false })
    await ui.unmount()
  })

  test(`the cell cuts the repo name to fit (${surface})`, async ($, on) => {
    const w = world(on, { value: PLAYING })
    await $.session.start({ cwd: '/', surface, isInteractive: true })
    await w.clock.advance(1000)

    // 30 columns: the repo gets 30 - 2 - 19 - 3 = 6 cells.
    const props = { ...CELL.props, maxColumns: 30 }
    const ui = await $.ui.mount({ ...CELL, props, surface })
    expect(await ui.find({ type: 'Text', text: '🔊 billi…', in: 'speak-cell' })).toBeDefined()
    await ui.unmount()

    // 24 columns: only the mark and the controls.
    const narrow = { ...CELL.props, maxColumns: 24 }
    const ui2 = await $.ui.mount({ ...CELL, props: narrow, surface })
    expect(await ui2.find({ type: 'Text', text: '🔊', in: 'speak-cell' })).toBeDefined()
    expect(await ui2.find({ type: 'Text', text: 'clear', in: 'speak-cell' })).toBeDefined()
    await ui2.unmount()

    // 20 columns: the controls do not fit, so the cell passes.
    const tiny = { ...CELL.props, maxColumns: 20 }
    const ui3 = await $.ui.mount({ ...CELL, props: tiny, surface })
    expect(await ui3.find({ type: 'Client' })).toBeUndefined()
    expect(await ui3.keepsBeneath()).toBe(true)
    await ui3.unmount()
  })

  test(`the cell shows while Claude works (${surface})`, async ($, on) => {
    const w = world(on, { value: PLAYING })
    await $.session.start({ cwd: '/', surface, isInteractive: true })
    await w.clock.advance(1000)

    const props = { ...CELL.props, isWorking: true }
    const ui = await $.ui.mount({ ...CELL, props, surface })
    expect(await ui.find({ type: 'Client' })).toBeDefined()
    await ui.unmount()
  })

  test(`the cell hides when the queue is idle (${surface})`, async ($, on) => {
    const status = { value: PLAYING as object }
    const w = world(on, status)
    await $.session.start({ cwd: '/', surface, isInteractive: true })
    await w.clock.advance(1000)
    status.value = IDLE
    await w.clock.advance(1000)

    const ui = await $.ui.mount({ ...CELL, surface })
    expect(await ui.find({ type: 'Client' })).toBeUndefined()
    expect(w.lines[w.lines.length - 1]).toBeUndefined()
    await ui.unmount()
  })

  test(`the cell hides when speech is off (${surface})`, async ($, on) => {
    const w = world(on, { value: OFF })
    await $.session.start({ cwd: '/', surface, isInteractive: true })
    await w.clock.advance(1000)

    const ui = await $.ui.mount({ ...CELL, surface })
    expect(await ui.find({ type: 'Client' })).toBeUndefined()
    await ui.unmount()
  })

  test(`the cell shows the status before the poll ran (${surface})`, async ($, on) => {
    // No session.start: the cell must read the status and start the poll.
    const status = { value: PLAYING as object }
    const w = world(on, status)

    const ui = await $.ui.mount({ ...CELL, surface })
    expect(await ui.find({ type: 'Text', text: '🔊 billing-api', in: 'speak-cell' })).toBeDefined()

    // The cell started the poll, so a change shows without a new session.start.
    status.value = PAUSED
    await w.clock.advance(1000)
    expect(await ui.find({ type: 'Text', text: '⏸ billing-api', in: 'speak-cell' })).toBeDefined()
    expect(w.lines[w.lines.length - 1]).toMatch(/^⏸ billing-api · "/)
    await ui.unmount()
  })

  test(`the cell starts the poll again after the timer stopped (${surface})`, async ($, on) => {
    const status = { value: IDLE as object }
    const w = world(on, status)
    await $.session.start({ cwd: '/', surface, isInteractive: true })
    await w.clock.advance(1000)
    // A session.end that is not a /clear stops the timer.
    await $.session.end({ reason: 'other', sessionId: 's', resume: { id: 's' } })

    // A reply starts to play. No timer reads it now.
    status.value = PLAYING
    await w.clock.advance(3000)

    // The cell starts a new timer, and its first poll reads the reply.
    const ui = await $.ui.mount({ ...CELL, surface })
    await w.clock.settle()
    expect(await ui.find({ type: 'Client' })).toBeDefined()
    await ui.unmount()
  })
}

test('the status line shows the text of the reply', async ($, on) => {
  const w = world(on, { value: PLAYING })
  await $.session.start({ cwd: '/', surface: 'terminal', isInteractive: true })
  await w.clock.advance(1000)
  const line = w.lines[w.lines.length - 1] ?? ''
  expect(line).toMatch(/^🔊 billing-api · "The tests pass now\. I changed/)
  expect(line).toMatch(/…" · 2 queued$/)
  // One line of about 70 cells (Claude Code adds "⚠ speak: " before it).
  expect([...line].length).toBeLessThanOrEqual(70)
})

test('the status line shows the paused mark', async ($, on) => {
  const w = world(on, { value: PAUSED })
  await $.session.start({ cwd: '/', surface: 'terminal', isInteractive: true })
  await w.clock.advance(1000)
  expect(w.lines[w.lines.length - 1]).toMatch(/^⏸ billing-api · "The tests/)
})

test('the status line clears when speech is off', async ($, on) => {
  const w = world(on, { value: OFF })
  await $.session.start({ cwd: '/', surface: 'terminal', isInteractive: true })
  await w.clock.advance(1000)
  expect(w.lines[w.lines.length - 1]).toBeUndefined()
})
