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
const SPEAKCTL = '/Users/me/.claude/speak/speakctl'
const KEYS = ['back', 'pause', 'next', 'skip', 'clear']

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
  test(`the band shows the controls on the right (${surface})`, async ($, on) => {
    const w = world(on, { value: PLAYING })
    await $.session.start({ cwd: '/', surface, isInteractive: true })
    await w.clock.advance(1000)

    const ui = await $.ui.mount({ ...BAND, surface })
    // The row fills the band and puts its children at the right edge.
    expect(await ui.drawn()).toMatchObject({
      type: 'Box',
      props: { flexDirection: 'row', width: '100%', justifyContent: 'flex-end' },
    })
    expect(await ui.find({ type: 'Text', text: '🔊 billing-api' })).toBeDefined()
    const buttons = await ui.findAll({ type: 'Button' })
    expect(buttons.map(b => b.key)).toEqual(KEYS)
    expect(buttons.map(b => b.props.label)).toEqual(['⏮', '⏯', '⏭', 'skip', 'clear'])
    expect(buttons.map(b => b.props.hotkey)).toEqual(['b', 'p', 'n', 's', 'c'])
    // The band shows no preview of the text. The status line shows it.
    expect(await ui.find({ type: 'Text', text: /queued|The tests/ })).toBeUndefined()
    expect(w.lines[w.lines.length - 1]).toMatch(/^🔊 billing-api · "The tests/)
    await ui.unmount()
  })

  test(`the band shows the paused marks (${surface})`, async ($, on) => {
    const w = world(on, { value: PAUSED })
    await $.session.start({ cwd: '/', surface, isInteractive: true })
    await w.clock.advance(1000)

    const ui = await $.ui.mount({ ...BAND, surface })
    expect(await ui.find({ type: 'Text', text: '⏸ billing-api' })).toBeDefined()
    expect((await ui.find({ key: 'pause' }))?.props.label).toBe('▶')
    await ui.unmount()
  })

  test(`a press on a button runs speakctl (${surface})`, async ($, on) => {
    const w = world(on, { value: PLAYING })
    await $.session.start({ cwd: '/', surface, isInteractive: true })
    await w.clock.advance(1000)

    const ui = await $.ui.mount({ ...BAND, surface })
    for (const key of KEYS) {
      const before = w.runs.length
      await ui.press({ key })
      const after = w.runs.slice(before)
      expect(after[0]).toEqual([SPEAKCTL, key])
      // The press reads the status again at once.
      expect(after[1]).toEqual([SPEAKCTL, 'status', '--json'])
    }
    await ui.unmount()
  })

  test(`the band cuts the repo name to fit (${surface})`, async ($, on) => {
    const w = world(on, { value: PLAYING })
    await $.session.start({ cwd: '/', surface, isInteractive: true })
    await w.clock.advance(1000)

    // The buttons take 39 cells and the gap 2. At 50 columns, the repo gets
    // 50 - 39 - 2 - 3 = 6 cells.
    const ui = await $.ui.mount({ ...BAND, props: { ...BAND.props, bodyColumns: 50 }, surface })
    expect(await ui.find({ type: 'Text', text: '🔊 billi…' })).toBeDefined()
    await ui.unmount()

    // At 44 columns, only the mark and the buttons.
    const ui2 = await $.ui.mount({ ...BAND, props: { ...BAND.props, bodyColumns: 44 }, surface })
    expect(await ui2.find({ type: 'Text', text: '🔊' })).toBeDefined()
    expect(await ui2.findAll({ type: 'Button' })).toHaveLength(5)
    await ui2.unmount()

    // At 30 columns, only the buttons.
    const ui3 = await $.ui.mount({ ...BAND, props: { ...BAND.props, bodyColumns: 30 }, surface })
    expect(await ui3.find({ type: 'Text' })).toBeUndefined()
    expect(await ui3.findAll({ type: 'Button' })).toHaveLength(5)
    expect(await ui3.drawn()).toMatchObject({ props: { justifyContent: 'flex-end' } })
    await ui3.unmount()
  })

  test(`the band shows while Claude works (${surface})`, async ($, on) => {
    const w = world(on, { value: PLAYING })
    await $.session.start({ cwd: '/', surface, isInteractive: true })
    await w.clock.advance(1000)

    const ui = await $.ui.mount({ ...BAND, props: { ...BAND.props, isWorking: true }, surface })
    expect(await ui.find({ key: 'pause' })).toBeDefined()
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

  test(`the band gives way to a survey (${surface})`, async ($, on) => {
    const w = world(on, { value: PLAYING })
    await $.session.start({ cwd: '/', surface, isInteractive: true })
    await w.clock.advance(1000)

    const ui = await $.ui.mount({ ...BAND, props: { ...BAND.props, hasSurvey: true }, surface })
    expect(await ui.find({ key: 'pause' })).toBeUndefined()
    await ui.unmount()
  })

  test(`the band shows the status before the poll ran (${surface})`, async ($, on) => {
    // No session.start: the band must read the status and start the poll.
    const status = { value: PLAYING as object }
    const w = world(on, status)

    const ui = await $.ui.mount({ ...BAND, surface })
    expect(await ui.find({ type: 'Text', text: '🔊 billing-api' })).toBeDefined()

    // The band started the poll, so a change shows without a new session.start.
    status.value = PAUSED
    await w.clock.advance(1000)
    expect(await ui.find({ type: 'Text', text: '⏸ billing-api' })).toBeDefined()
    expect(w.lines[w.lines.length - 1]).toMatch(/^⏸ billing-api · "/)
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
