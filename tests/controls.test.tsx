import { expect, mock, test } from 'claude-code/testing'
import type { On } from 'claude-code'

const BAND = {
  plugin: 'speak',
  component: 'AbovePrompt',
  props: {
    hasSurvey: false,
    isCollapsed: false,
    isWorking: false,
    maxRows: 10,
    bodyColumns: 100,
    scroll: { offset: 0, bodyRows: 10 },
    view: {},
  },
} as const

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
  test(`the band shows the reply that plays (${surface})`, async ($, on) => {
    const w = world(on, { value: PLAYING })
    await $.session.start({ cwd: '/', surface, isInteractive: true })
    await w.clock.advance(1000)

    const ui = await $.ui.mount({ ...BAND, surface })
    const row = await ui.find({ type: 'Text', text: /billing-api/ })
    expect(row?.text).toMatch(/^🔊 billing-api · "The tests pass now\./)
    expect(row?.text).toMatch(/…" · 2 queued $/)
    expect(w.lines).toContain('🔊 billing-api · 2 queued')

    await ui.press({ key: 'pause' })
    expect(w.runs).toContainEqual(['/Users/me/.claude/speak/speakctl', 'pause'])
    await ui.unmount()
  })

  test(`the band shows the paused mark (${surface})`, async ($, on) => {
    const w = world(on, { value: PAUSED })
    await $.session.start({ cwd: '/', surface, isInteractive: true })
    await w.clock.advance(1000)

    const ui = await $.ui.mount({ ...BAND, surface })
    const row = await ui.find({ type: 'Text', text: /paused/ })
    expect(row?.text).toMatch(/^⏸ paused billing-api · "/)
    expect(w.lines).toContain('⏸ 2 queued')
    await ui.unmount()
  })

  test(`the band hides when the queue is idle (${surface})`, async ($, on) => {
    const status = { value: PLAYING as object }
    const w = world(on, status)
    await $.session.start({ cwd: '/', surface, isInteractive: true })
    await w.clock.advance(1000)
    status.value = IDLE
    await w.clock.advance(1000)

    const ui = await $.ui.mount({ ...BAND, surface })
    expect(await ui.find({ type: 'Text', text: /queued/ })).toBeUndefined()
    expect(await ui.find({ key: 'pause' })).toBeUndefined()
    expect(w.lines[w.lines.length - 1]).toBeUndefined()
    await ui.unmount()
  })

  test(`the band hides when speech is off (${surface})`, async ($, on) => {
    const w = world(on, { value: OFF })
    await $.session.start({ cwd: '/', surface, isInteractive: true })
    await w.clock.advance(1000)

    const ui = await $.ui.mount({ ...BAND, surface })
    expect(await ui.find({ key: 'pause' })).toBeUndefined()
    await ui.unmount()
  })

  test(`the band shows the status before the poll ran (${surface})`, async ($, on) => {
    // No session.start: the band must read the status and start the poll.
    const status = { value: PLAYING as object }
    const w = world(on, status)

    const ui = await $.ui.mount({ ...BAND, surface })
    const row = await ui.find({ type: 'Text', text: /billing-api/ })
    expect(row?.text).toMatch(/^🔊 billing-api · "The tests pass now\./)

    // The band started the poll, so a change shows without a new session.start.
    status.value = PAUSED
    await w.clock.advance(1000)
    const paused = await ui.find({ type: 'Text', text: /paused/ })
    expect(paused?.text).toMatch(/^⏸ paused billing-api/)
    expect(w.lines).toContain('⏸ 2 queued')
    await ui.unmount()
  })

  test(`the band starts the poll again after the timer stopped (${surface})`, async ($, on) => {
    const status = { value: IDLE as object }
    const w = world(on, status)
    await $.session.start({ cwd: '/', surface, isInteractive: true })
    await w.clock.advance(1000)
    // A session.end that is not a /clear stops the timer.
    await $.session.end({ reason: 'other', sessionId: 's', resume: { id: 's' } })

    // A reply starts to play. No timer reads it now.
    status.value = PLAYING
    await w.clock.advance(3000)

    // The band starts a new timer, and its first poll reads the reply.
    const ui = await $.ui.mount({ ...BAND, surface })
    await w.clock.settle()
    expect(await ui.find({ key: 'pause' })).toBeDefined()
    await ui.unmount()
  })

  test(`the band yields to a survey (${surface})`, async ($, on) => {
    const w = world(on, { value: PLAYING })
    await $.session.start({ cwd: '/', surface, isInteractive: true })
    await w.clock.advance(1000)

    const props = { ...BAND.props, hasSurvey: true }
    const ui = await $.ui.mount({ ...BAND, props, surface })
    expect(await ui.find({ key: 'pause' })).toBeUndefined()
    await ui.unmount()
  })
}
