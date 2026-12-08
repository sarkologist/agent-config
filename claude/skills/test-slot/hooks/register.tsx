// Above the prompt: the test in this project's slot, and this session's own test wherever it is, with a
// button to free it. What is in a slot, and freeing one, are test-slot.sh's (claude/hooks); this only asks it.
import { atom, read, update } from 'claude-code'
import type { EngineInterface, Register } from 'claude-code'

import type { Test } from '../types'

const LOOK_MS = 5_000
// Asks again though no state changed: a test is shown (its slot may have been deleted), or asking failed.
const LOOKS_PER_CHECK = 12

// Change the tag when Test's fields change: it declines what an earlier version stored.
const tests = atom({ plugin: 'test-slot', key: 'tests' } as const, [], { shape: 'tests-2' })
const freeing = atom({ plugin: 'test-slot', key: 'freeing' } as const, [])

let dir: string | undefined // where the state files are
let seen = ''
let looks = 0
let isLooking = false
let hasFailed = false

const run = async ($: EngineInterface, args: string[], cwd: string, timeoutMs: number) =>
  $.process.run(['bash', `${$.plugin.root}/../../hooks/test-slot.sh`, ...args], {
    cwd,
    timeoutMs,
    env: { TEST_SLOT_SESSION: await $.session.id() },
  })

// Changes when a test is put in or a slot freed, without starting a process.
const versions = async ($: EngineInterface, of: string) => {
  const projects = await $.fs.list(of).catch(() => [])
  const found = await Promise.all(
    projects.map(async ({ name }) => {
      const state = await $.fs.stat(`${of}/${name}/state.json`).catch(() => undefined)
      return `${name} ${state?.version ?? 0}`
    }),
  )
  return found.join('\n')
}

const ask = async ($: EngineInterface): Promise<void> => {
  const root = await $.session.root()
  // The session's folder may be a worktree that has been removed.
  const { exitCode, stdout, stderr } = await run($, ['status', '--json'], root, 20_000).catch(() =>
    run($, ['status', '--json'], '/', 20_000),
  )
  if (exitCode !== 0) throw new Error(stderr)
  const answer = JSON.parse(stdout) as { dir: string; tests: Test[] }
  dir = answer.dir
  const shown = answer.tests.filter(test => test.here || test.mine)
  await update($, tests, () => shown)
}

const look = async ($: EngineInterface) => {
  if (isLooking) return
  isLooking = true
  try {
    // The id too: /clear starts another session in this one, with none of the values kept here.
    const now = `${await $.session.id()} ${await $.session.root()}\n${dir === undefined ? '' : await versions($, dir)}`
    const isDue = ++looks % LOOKS_PER_CHECK === 0 && (hasFailed || (await read($, tests)).length > 0)
    if (now === seen && !isDue) return
    seen = now
    hasFailed = true
    await ask($)
    hasFailed = false
  } catch (error) {
    $.ui.log(`test-slot: ${why(error)}`, { to: 'debug' })
  } finally {
    isLooking = false
  }
}

const why = (error: unknown) => (error instanceof Error ? error.message : String(error))

// A press while that test is being freed does nothing.
const busy = new Set<string>()

const free = async ($: EngineInterface, test: Test) => {
  if (busy.has(test.id)) return
  busy.add(test.id)
  await update($, freeing, ids => [...ids, test.id])
  try {
    // It may build: as long as a process may take.
    const { exitCode, stderr } = await run($, ['release', '--of', test.id], test.repo, 600_000)
    // The script's own reason comes last, after what a build printed. A toast is one line.
    if (exitCode !== 0) throw new Error(stderr.trim().split('\n').slice(-3).join(' ').slice(-500))
    $.ui.toast(`${test.name}'s test slot is free. Reload it to go back to ${test.base}.`, { timeoutMs: 10_000 })
  } catch (error) {
    $.ui.toast(`Not freed. ${why(error)}`, { timeoutMs: 10_000 })
  }
  await ask($).catch(() => undefined) // else the next look does
  await update($, freeing, ids => ids.filter(id => id !== test.id))
  busy.delete(test.id)
}

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    const started = await next(e)
    await update($, freeing, () => []) // a reload while freeing would leave it
    void look($)
    $.clock.every(LOOK_MS, () => void look($))
    return started
  })

  on('ui.render', { component: 'AbovePrompt' }, async ($, e, next) => {
    const shown = await read($, tests)
    if (e.props.hasSurvey || shown.length === 0) return next(e)
    const ids = await read($, freeing)
    const { Box, Button, Text } = $.ui.resolve(e)

    return (
      <Box flexDirection="column">
        {shown.map(test => {
          const who = test.mine ? 'this session' : test.title ? `"${test.title}"` : 'another session'
          return (
            <Box gap={1}>
              <Text>
                {test.name} test slot: <Text bold>{test.label}</Text>
                <Text dimColor>
                  , from {who}, since {test.since}
                </Text>
              </Text>
              {ids.includes(test.id) ? (
                <Text dimColor>Freeing…</Text>
              ) : (
                <Button key={`free ${test.id}`} label="Free slot" onPress={() => free($, test)} />
              )}
            </Box>
          )
        })}
      </Box>
    )
  })
}
