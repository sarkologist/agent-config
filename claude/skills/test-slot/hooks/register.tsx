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
const pressed = atom({ plugin: 'test-slot', key: 'pressed' } as const, null)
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
    const now = `${await $.session.root()}\n${dir === undefined ? '' : await versions($, dir)}`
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
    $.ui.log(`test-slot: ${error instanceof Error ? error.message : error}`, { to: 'debug' })
  } finally {
    isLooking = false
  }
}

const free = async ($: EngineInterface, test: Test) => {
  await update($, pressed, () => ({ id: test.id, step: 'free' as const }))
  try {
    // It may build: as long as a process may take.
    const { exitCode, stderr } = await run($, ['release', '--of', test.id], test.repo, 600_000)
    $.ui.toast(
      exitCode === 0
        ? `${test.name}'s test slot is free. Reload it to go back to ${test.base}.`
        : `Not freed. ${stderr.trim()}`,
      { timeoutMs: 10_000 },
    )
    await ask($)
  } catch (error) {
    $.ui.toast(`Not freed. ${error instanceof Error ? error.message : error}`, { timeoutMs: 10_000 })
  } finally {
    await update($, pressed, () => null)
  }
}

const done = async ($: EngineInterface, test: Test) => {
  const now = (await ask($).catch(() => [test])).find(({ id }) => id === test.id)
  if (now === undefined) return // freed or replaced meanwhile
  if (now.merged) return free($, now)
  await update($, pressed, () => ({ id: now.id, step: 'ask' as const }))
}

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    const started = await next(e)
    await update($, pressed, () => null) // a reload while freeing would leave it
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
          const step = press?.id === test.id ? press.step : null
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
                {step === null && (
                  <Button key={`done ${test.id}`} label="Done testing" onPress={() => done($, test)} />
                )}
                {step === 'free' && <Text dimColor>Freeing…</Text>}
              </Box>
              {step === 'ask' && (
                <Box gap={1}>
                  <Text>
                    Not in {test.base || 'the default branch'} yet: you would go back to a version without it.
                  </Text>
                  <Button key={`keep ${test.id}`} label="Keep testing" onPress={() => update($, pressed, () => null)} />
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
