// The speak controls: a cell to the right of the prompt, a status line entry,
// and the /speak-queue command. The data comes from `speakctl status --json`.
import { atom, read, update } from 'claude-code'
import type { EngineInterface, Register, Timer } from 'claude-code'

import type { SpeakBand, SpeakCell } from '../types'

// Change the shape tag when the fields of SpeakBand change.
const status = atom({ plugin: 'speak', key: 'status' } as const, null, {
  shape: 'band-1',
})

const POLL_MS = 1000
// While the queue is idle, run speakctl only on each FULL_EVERY tick.
// The other ticks only look at the queue directories.
const FULL_EVERY = 10
const TEXT_MAX = 200

type Paths = { speakctl: string; flag: string; queue: string; current: string }

// The speakctl commands that the cell can run.
const COMMANDS: readonly string[] = ['back', 'pause', 'next', 'skip', 'clear']

// The key of the Client in the cell.
const CELL_KEY = 'speak-cell'
// The width of the controls `⏮ ⏯ ⏭ skip clear` in cells, with the blanks.
// Keep it the same as CONTROLS in hooks/beside.tsx.
const CONTROLS_WIDTH = 2 + 2 + 2 + 4 + 5 + 4
// The blank cells between the head and the controls.
const HEAD_GAP = 2
// The width of the mark (🔊 or ⏸) and the blank after it.
const MARK_WIDTH = 3
// The maximum width of the repo name in the cell.
const REPO_MAX = 12
// The shortest repo name that the cell shows. If less room is free, the cell
// shows only the mark.
const REPO_MIN = 4

// The status line shows one line. Claude Code writes "⚠ speak: " before it,
// so keep the text in about 70 cells to fit a terminal of 80 columns.
const STATUS_MAX = 70

// Make a SpeakBand from the output of `speakctl status --json`.
// Return null when speech is off or the output is not valid.
export function parseStatus(stdout: string): SpeakBand | null {
  let raw: unknown
  try {
    raw = JSON.parse(stdout)
  } catch {
    return null
  }
  if (typeof raw !== 'object' || raw === null) return null
  const o = raw as Record<string, unknown>
  if (o.speech_on === false) return null
  const state =
    o.state === 'playing' || o.state === 'paused' ? o.state : 'idle'
  const cur =
    typeof o.current === 'object' && o.current !== null
      ? (o.current as Record<string, unknown>)
      : null
  const text =
    cur && typeof cur.text === 'string'
      ? cur.text.replace(/\s+/g, ' ').trim().slice(0, TEXT_MAX)
      : null
  return {
    state,
    repo: cur && typeof cur.repo === 'string' ? cur.repo : null,
    text,
    queued: Array.isArray(o.queue) ? o.queue.length : 0,
  }
}

// True when there is nothing to show.
export function isQuiet(s: SpeakBand | null): boolean {
  return s === null || (s.state === 'idle' && s.queued === 0 && !s.text)
}


// The width of one character in terminal cells: emoji, media symbols, and
// East Asian wide characters take 2. All other characters take 1.
function width(ch: string): number {
  const c = ch.codePointAt(0) ?? 0
  const isWide =
    c >= 0x1f000 ||
    (c >= 0x23e9 && c <= 0x23fa) ||
    (c >= 0x2e80 && c <= 0xa4cf) ||
    (c >= 0xac00 && c <= 0xd7a3) ||
    (c >= 0xf900 && c <= 0xfaff) ||
    (c >= 0xff00 && c <= 0xff60)
  return isWide ? 2 : 1
}

// The width of a string in terminal cells.
function cells(text: string): number {
  let n = 0
  for (const ch of text) n += width(ch)
  return n
}

// Cut the text to a maximum of `max` cells and add "…" if it was cut.
function cut(text: string, max: number): string {
  if (max <= 1) return ''
  if (cells(text) <= max) return text
  let out = ''
  let n = 0
  for (const ch of text) {
    const w = width(ch)
    if (n + w > max - 1) break
    out += ch
    n += w
  }
  return out.trimEnd() + '…'
}

// The text for the status line, or undefined to clear it. The line is
// `<mark> <repo> · "<text>…" · <n> queued`, cut to `room` cells.
export function statusLine(
  s: SpeakBand | null,
  room = STATUS_MAX,
): string | undefined {
  if (s === null || isQuiet(s)) return undefined
  const mark = s.state === 'paused' ? '⏸' : '🔊'
  const head = s.repo ? `${mark} ${s.repo}` : mark
  const tail = `${s.queued} queued`
  const fixed = `${head} · "" · ${tail}`
  const quote = s.text ? cut(s.text, room - cells(fixed)) : ''
  const line = quote
    ? `${head} · "${quote}" · ${tail}`
    : `${head} · ${tail}`
  return cut(line, room)
}

// The props of the cell for `maxColumns` free columns, or null when there is
// nothing to show or the controls do not fit. The width is fixed for a given
// `maxColumns`, so the cell does not change its size with the repo name.
export function cellProps(
  s: SpeakBand | null,
  maxColumns: number,
): SpeakCell | null {
  if (s === null || isQuiet(s)) return null
  const mark = s.state === 'paused' ? '⏸' : '🔊'
  const free = maxColumns - HEAD_GAP - CONTROLS_WIDTH - MARK_WIDTH
  const repoRoom = Math.min(REPO_MAX, free)
  if (repoRoom >= REPO_MIN) {
    const repo = s.repo ? cut(s.repo, repoRoom) : ''
    const head = repo ? `${mark} ${repo}` : mark
    return { state: s.state, head, headWidth: MARK_WIDTH + repoRoom }
  }
  const markOnly = cells(mark)
  if (maxColumns < markOnly + HEAD_GAP + CONTROLS_WIDTH) return null
  return { state: s.state, head: mark, headWidth: markOnly }
}

// The full width of a cell with these props.
export function cellWidth(p: SpeakCell): number {
  return p.headWidth + HEAD_GAP + CONTROLS_WIDTH
}

// The state of this module. Each load of the module has its own copy.
let paths: Paths | null = null
let timer: Timer | null = null
let tick = 0
let shown: string | undefined
// The clock time of the last tick of the timer. If it is old, the timer
// stopped (the engine can end an interval and not tell the module).
let lastTick = 0
// The clock time when the poll that runs now started, or 0 when no poll runs.
let busySince = 0
// True after the first status was stored in this load.
let hasStored = false
// True after the cell read the status one time without the poll.
let hasPeeked = false
let starting: Promise<void> | null = null

// After this time without a tick, start a new timer.
const STALE_MS = 5 * POLL_MS
// After this time, a poll that did not end does not block the next poll.
const BUSY_MAX_MS = 15_000

// Find the paths once. Use the speakctl symlink of the hook if it exists,
// else the script in this plugin.
async function resolvePaths($: EngineInterface): Promise<Paths> {
  if (paths) return paths
  const home = (await $.env.get('HOME')) ?? ''
  const dir =
    (await $.env.get('CLAUDE_SPEAK_DIR')) ?? `${home}/.claude/speak`
  const flag =
    (await $.env.get('CLAUDE_SPEAK_FLAG')) ?? `${home}/.claude/speak-on`
  const link = `${dir}/speakctl`
  const hasLink = await $.fs.exists(link).catch(() => false)
  const found = {
    speakctl: hasLink ? link : `${$.plugin.root}/scripts/speakctl`,
    flag,
    queue: `${dir}/queue`,
    current: `${dir}/current`,
  }
  // Keep the paths only if HOME was set. Else try again at the next call.
  if (home) paths = found
  return found
}

async function hasFiles($: EngineInterface, dir: string): Promise<boolean> {
  try {
    return (await $.fs.list(dir)).some(f => f.name.endsWith('.json'))
  } catch {
    return false
  }
}

async function store($: EngineInterface, next: SpeakBand | null) {
  hasStored = true
  await update($, status, () => next)
  const line = statusLine(next)
  if (line !== shown) {
    shown = line
    $.ui.status(line)
  }
}

// Read the status with speakctl.
async function fetchStatus($: EngineInterface): Promise<SpeakBand | null> {
  const p = await resolvePaths($)
  const { exitCode, stdout } = await $.process.run(
    [p.speakctl, 'status', '--json'],
    { timeoutMs: 5000 },
  )
  return exitCode === 0 ? parseStatus(stdout) : null
}

// Read the status with speakctl and store it.
async function refresh($: EngineInterface) {
  await store($, await fetchStatus($))
}

// One poll. Keep it cheap: when speech is off, or the queue was idle and
// its directories are empty, do not start a process.
async function poll($: EngineInterface) {
  const now = await $.clock.now()
  lastTick = now
  if (busySince !== 0 && now - busySince < BUSY_MAX_MS) return
  const mine = now
  busySince = mine
  try {
    tick += 1
    const p = await resolvePaths($)
    if (!(await $.fs.exists(p.flag).catch(() => true))) {
      await store($, null)
      return
    }
    const last = await read($, status)
    const mustRun =
      !hasStored ||
      !isQuiet(last) ||
      tick % FULL_EVERY === 1 ||
      (await hasFiles($, p.queue)) ||
      (await hasFiles($, p.current))
    if (mustRun) await refresh($)
  } catch (err) {
    // Try again at the next tick. Write the cause to the debug log.
    $.ui.log(`speak: the poll failed: ${String(err)}`, { to: 'debug' })
  } finally {
    if (busySince === mine) busySince = 0
  }
}

// Start the poll timer if it does not run, or if it stopped. Each hook that
// needs the status calls this function, so the poll starts again after a
// reload, a lost timer, or a session.start that this load did not get.
function ensurePoll($: EngineInterface): Promise<void> {
  starting ??= (async () => {
    const now = await $.clock.now()
    if (timer !== null && now - lastTick < STALE_MS) return
    timer?.cancel()
    tick = 0
    lastTick = now
    timer = $.clock.every(POLL_MS, () => void poll($))
    void poll($)
  })().finally(() => {
    starting = null
  })
  return starting
}

async function press($: EngineInterface, cmd: string) {
  const p = await resolvePaths($)
  await $.process.run([p.speakctl, cmd], { timeoutMs: 5000 })
  await refresh($)
}

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    await $.command.register({
      name: 'speak-queue',
      description: 'Show the state of the speech queue and the queued replies',
    })
    // A session.start comes at the start of the session, and after a reload
    // that changed this module. The cell also starts the poll (see below).
    if (e.isInteractive) await ensurePoll($)
    return next(e)
  })

  on('session.end', ($, e, next) => {
    // After a /clear the process continues and no session.start comes.
    // Keep the timer.
    if (e.reason === 'clear') return next(e)
    timer?.cancel()
    timer = null
    lastTick = 0
    $.ui.status(undefined)
    shown = undefined
    return next(e)
  })

  on('command.run', { command: 'speak-queue' }, async $ => {
    const p = await resolvePaths($)
    const { stdout, stderr } = await $.process.run([p.speakctl, 'status'], {
      timeoutMs: 5000,
    })
    void refresh($).catch(() => undefined)
    void ensurePoll($).catch(() => undefined)
    return { text: (stdout || stderr).trimEnd() || 'No status.' }
  })

  // A click on a control of the cell. The surface module (beside.tsx) posts
  // `{ cmd }`. The data comes from code, so accept only a known command.
  on('ui.message', async ($, e, next) => {
    if (e.element !== CELL_KEY) return next(e)
    const d = e.data as { cmd?: unknown } | null
    const cmd = typeof d?.cmd === 'string' ? d.cmd : ''
    if (COMMANDS.includes(cmd)) await press($, cmd)
    return next(e)
  })

  on('ui.render', { component: 'BesidePrompt' }, async ($, e, next) => {
    // The cell is only drawn in a session with a screen. Start the poll here
    // too: the session.start of this load can be missing or can come too early.
    void ensurePoll($).catch(() => undefined)
    let s = await read($, status)
    // Before the first poll stored a status, read the status one time here.
    // A render hook cannot write the state, so the poll stores it later.
    if (s === null && !hasStored && !hasPeeked) {
      hasPeeked = true
      s = await fetchStatus($).catch(() => null)
    }
    const props = cellProps(s, e.props.maxColumns)
    if (props === null) return next(e)
    // Only the terminal and the desktop draw a Client.
    if (e.surface !== 'terminal' && e.surface !== 'desktop') return next(e)

    const { Client } = $.ui.resolve(e)
    return (
      <Client
        key={CELL_KEY}
        module="./beside.tsx"
        props={props}
        width={cellWidth(props)}
        height={1}
      />
    )
  })
}
