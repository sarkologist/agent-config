// Above the prompt: the test in this project's slot, and this session's own test wherever it is, with a
// button to free it. Notifies when this session puts a test in. What is in a slot, and freeing one, are
// test-slot.sh's (claude/hooks); this only asks it.
import { atom, read, update } from 'claude-code'
import type { EngineInterface, Register } from 'claude-code'

import type { Test } from '../types'

const LOOK_MS = 5_000
// Asks again though no state changed: a test is shown (its slot may have been deleted), or asking failed.
const LOOKS_PER_CHECK = 12

// Change the tag when Test's fields change: it declines what an earlier version stored.
const tests = atom({ plugin: 'test-slot', key: 'tests' } as const, [], { shape: 'tests-1' })
const pressed = atom({ plugin: 'test-slot', key: 'pressed' } as const, {})
const told = atom({ plugin: 'test-slot', key: 'told' } as const, null)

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

const ask = async ($: EngineInterface): Promise<Test[]> => {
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
  return shown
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
    const mine = (await ask($)).filter(test => test.mine)
    hasFailed = false
    const before = await read($, told)
    await update($, told, () => mine.map(test => test.id))
    if (before === null) return // a session that starts or resumes: not news
    for (const test of mine.filter(({ id }) => !before.includes(id))) {
      await $.ui.notify(`${test.label} is ready to test. Reload it first.`, {
        title: `${test.name}: test slot`,
        key: test.name,
      })
    }
  } catch (error) {
    $.ui.log(`test-slot: ${why(error)}`, { to: 'debug' })
  } finally {
    isLooking = false
  }
}

const why = (error: unknown) => (error instanceof Error ? error.message : String(error))

// Presses on a test that is being checked or freed do nothing.
const busy = new Set<string>()

const free = async ($: EngineInterface, test: Test) => {
  if (busy.has(test.id)) return
  busy.add(test.id)
  await update($, pressed, all => ({ ...all, [test.id]: 'free' as const }))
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
  await update($, pressed, ({ [test.id]: _, ...others }) => others)
  busy.delete(test.id)
}

const start = async ($: EngineInterface, test: Test) => {
  if (busy.has(test.id)) return
  busy.add(test.id)
  const now = (await ask($).catch(() => [test])).find(({ id }) => id === test.id)
  if (now !== undefined && !now.merged) await update($, pressed, all => ({ ...all, [now.id]: 'ask' as const }))
  busy.delete(test.id)
  if (now?.merged) await free($, now) // undefined: freed or replaced meanwhile
}

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    const started = await next(e)
    await update($, pressed, () => ({})) // a reload while freeing would leave it
    void look($)
    $.clock.every(LOOK_MS, () => void look($))
    return started
  })

  on('ui.render', { component: 'AbovePrompt' }, async ($, e, next) => {
    const shown = await read($, tests)
    if (e.props.hasSurvey || shown.length === 0) return next(e)
    const press = await read($, pressed)
    const { Box, Button, Text } = $.ui.resolve(e)

    return (
      <Box flexDirection="column">
        {shown.map(test => {
          const step = press[test.id]
          const who = test.mine ? 'this session' : test.title ? `"${test.title}"` : 'another session'
          return (
            <Box flexDirection="column">
              <Box gap={1}>
                <Text>
                  {test.name} test slot: <Text bold>{test.label}</Text>
                  <Text dimColor>
                    , from {who}, since {test.since}
                  </Text>
                </Text>
                {step === undefined && (
                  <Button key={`start ${test.id}`} label="Free slot" onPress={() => start($, test)} />
                )}
                {step === 'free' && <Text dimColor>Freeing…</Text>}
              </Box>
              {step === 'ask' && (
                <Box gap={1}>
                  <Text>
                    Not seen in {test.base || 'the default branch'}. If it isn't merged, you go back to a version
                    without it.
                  </Text>
                  <Button key={`keep ${test.id}`} label="Keep testing" onPress={() => update($, pressed, ({ [test.id]: _, ...others }) => others)} />
                  <Button key={`free ${test.id}`} label="Free it" onPress={() => free($, test)} />
                </Box>
              )}
            </Box>
          )
        })}
      </Box>
    )
  })
}
