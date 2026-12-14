// The surface module of the speak cell to the right of the prompt.
// It draws `<mark> <repo>  ⏮ ⏯ ⏭ skip clear` and sends a click on a control
// to the hooks module (hooks/register.tsx) as a `ui.message` post.
import type { ClientModule } from 'claude-code'

import type { SpeakCell } from '../types'

// Each control has a fixed width in cells, so the hit areas do not depend on
// how a terminal draws the media symbols. One blank cell is between controls.
// Keep these values the same as CONTROLS_WIDTH in hooks/register.tsx.
const CONTROLS = [
  { cmd: 'back', width: 2 },
  { cmd: 'pause', width: 2 },
  { cmd: 'next', width: 2 },
  { cmd: 'skip', width: 4 },
  { cmd: 'clear', width: 5 },
] as const
const GAP = 1
// The blank cells between the head (mark and repo) and the controls.
const HEAD_GAP = 2

// The label of each control. The pause control shows ▶ while paused.
function label(cmd: string, isPaused: boolean): string {
  switch (cmd) {
    case 'back':
      return '⏮'
    case 'pause':
      return isPaused ? '▶' : '⏯'
    case 'next':
      return '⏭'
    default:
      return cmd
  }
}

// The control at column x of the region, or undefined.
function hit(x: number, headWidth: number): string | undefined {
  let start = headWidth + HEAD_GAP
  for (const c of CONTROLS) {
    if (x >= start && x < start + c.width) return c.cmd
    start += c.width + GAP
  }
  return undefined
}

// The local state: the control under the pointer.
type Local = { hover: string | undefined }

const SpeakCellView: ClientModule<SpeakCell, Local> = (props, surface) => {
  const { Box, Text } = surface.elements
  // Set the listener on each call (a new call replaces the old listener),
  // so that it always reads the current props.
  surface.onPointer(e => {
    const cmd = hit(e.x, props.headWidth)
    if (e.type === 'down' && e.button === 'left') {
      if (cmd) surface.post({ cmd })
      return
    }
    const hover = e.type === 'leave' ? undefined : cmd
    if (surface.state?.hover !== hover) surface.setState({ hover })
  })
  const hover = surface.state?.hover
  const isPaused = props.state === 'paused'
  return (
    <Box flexDirection="row">
      <Box width={props.headWidth} marginRight={HEAD_GAP} flexShrink={0}>
        <Text wrap="truncate-end">{props.head}</Text>
      </Box>
      {CONTROLS.map((c, i) => (
        <Box
          key={c.cmd}
          width={c.width}
          marginRight={i < CONTROLS.length - 1 ? GAP : 0}
          flexShrink={0}
        >
          <Text inverse={hover === c.cmd} bold={hover === c.cmd}>
            {label(c.cmd, isPaused)}
          </Text>
        </Box>
      ))}
    </Box>
  )
}

export default SpeakCellView
