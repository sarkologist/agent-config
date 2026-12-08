// Run: claude plugin test claude/skills/test-slot (the folder). test-slot.sh is stood in for here; what it
// answers is tested in claude/hooks/test-slot-test.sh.
import { expect, mock, test } from 'claude-code/testing'
import type { On } from 'claude-code'

import type { Test } from '../types'

const TEST: Test = {
  id: '1 abc s1',
  name: 'ext',
  repo: '/code/ext',
  slot: '/slots/ext',
  label: 'my-branch abc1234',
  since: '14:05',
  title: '',
  here: true,
  mine: true,
  base: 'origin/main',
  merged: false,
}
const BAND = {
  plugin: 'test-slot',
  component: 'AbovePrompt',
  requestId: 'band',
  props: {
    hasSurvey: false,
    isCollapsed: false,
    isWorking: false,
    maxRows: 20,
    bodyColumns: 100,
    scroll: { offset: 0, bodyRows: 19 },
    view: {},
  },
} as const

// The engine and test-slot.sh beneath the mod: `slot.tests` is what the script answers.
const world = (on: On, start: Test[]) => {
  const slot = {
    tests: start,
    version: 1,
    session: 's1',
    fails: '',
    releasing: undefined as Promise<void> | undefined,
    runs: [] as string[][],
    envs: [] as unknown[],
    notes: [] as string[],
    toasts: [] as string[],
    set(next: Test[]) {
      slot.tests = next
      slot.version += 1
    },
  }
  on('session.start', (_, e) => ({ cwd: e.cwd }))
  on('ui.render', ($, e) => {
    const { Text } = $.ui.resolve(e)
    return <Text>engine</Text>
  })
  on('session.id', () => ({ value: slot.session }))
  on('session.root', () => ({ value: '/code/ext' }))
  on('fs.list', () => ({ value: [{ name: 'ext', kind: 'dir', size: 0, mtimeMs: 0, isLink: false }] }))
  on('fs.stat', () => ({ value: { kind: 'file', size: 1, mtimeMs: 1, isLink: false, version: slot.version } }))
  on('process.run', async (_, e) => {
    slot.runs.push(e.argv.slice(2))
    slot.envs.push(e.init?.env)
    const answer = (exitCode: number, stdout: string, stderr = '') => ({
      value: { exitCode, stdout, stderr, isStdoutTruncated: false, isStderrTruncated: false },
    })
    if (e.argv[2] === 'status') return answer(0, JSON.stringify({ dir: '/state', tests: slot.tests }))
    await slot.releasing
    if (slot.fails) return answer(1, '', slot.fails)
    slot.set([])
    return answer(0, '')
  })
  on('ui.notify', (_, e) => {
    slot.notes.push(e.text)
    return { value: { isSent: true, channel: 'client' } }
  })
  on('ui.toast', (_, e) => {
    slot.toasts.push(e.text ?? '')
    return { value: undefined }
  })
  return slot
}
const START = { cwd: '/code/ext', surface: 'desktop', isInteractive: true } as const

test('the line says what is in the slot and whose it is, on every surface', async ($, on) => {
  const clock = mock.clock(on)
  const slot = world(on, [TEST])
  await $.session.start(START)
  await clock.settle()

  for (const surface of ['terminal', 'desktop', 'vscode', 'mobile'] as const) {
    const ui = await $.ui.mount({ ...BAND, surface })
    const line = await ui.find({ type: 'Text', text: /my-branch/ })
    expect(line?.text).toBe('ext test slot: my-branch abc1234, from this session, since 14:05')
    await ui.unmount()
  }
  expect(slot.envs[0]).toEqual({ TEST_SLOT_SESSION: 's1' })
})

test("another session's test is named by its title; one in another project is not shown", async ($, on) => {
  const clock = mock.clock(on)
  world(on, [
    { ...TEST, mine: false, title: 'Dots' },
    { ...TEST, id: '2', name: 'other', mine: false, here: false },
  ])
  await $.session.start(START)
  await clock.settle()

  const ui = await $.ui.mount({ ...BAND, surface: 'desktop' })
  expect((await ui.find({ type: 'Text', text: /ext test slot/ }))?.text).toMatch(/from "Dots"/)
  expect(await ui.find({ type: 'Text', text: /other test slot/ })).toBeUndefined()
  await ui.unmount()
})

test('a test this session puts in is notified once; what was there before, and others, are not', async ($, on) => {
  const clock = mock.clock(on)
  const slot = world(on, [TEST])
  await $.session.start(START)
  await clock.advance(10_000)
  expect(slot.notes).toEqual([])

  slot.set([{ ...TEST, id: '2', label: 'my-branch def5678' }])
  await clock.advance(120_000)
  expect(slot.notes).toEqual(['my-branch def5678 is ready to test. Reload it first.'])

  slot.set([{ ...TEST, id: '3', mine: false }])
  await clock.advance(10_000)
  expect(slot.notes).toHaveLength(1)
})

test('a free slot shows nothing, and no process runs while nothing changes', async ($, on) => {
  const clock = mock.clock(on)
  const slot = world(on, [])
  await $.session.start(START)
  await clock.advance(10_000)
  const runs = slot.runs.length
  await clock.advance(600_000)
  expect(slot.runs).toHaveLength(runs)

  const ui = await $.ui.mount({ ...BAND, surface: 'desktop' })
  expect((await ui.find({ type: 'Text' }))?.text).toBe('engine')
  await ui.unmount()
})

test('pressed, and merged: freed at once, that test and no other', async ($, on) => {
  const clock = mock.clock(on)
  const slot = world(on, [TEST])
  await $.session.start(START)
  await clock.settle()
  slot.tests = [{ ...TEST, merged: true }] // merged since the last look

  const ui = await $.ui.mount({ ...BAND, surface: 'desktop' })
  await ui.press({ key: `start ${TEST.id}` })
  expect(slot.runs).toContainEqual(['release', '--of', TEST.id])
  expect(slot.toasts).toEqual(["ext's test slot is free. Reload it to go back to origin/main."])
  expect(await ui.find({ type: 'Text', text: /test slot/ })).toBeUndefined()
  await ui.unmount()
})

test('pressed, not merged: asks first', async ($, on) => {
  const clock = mock.clock(on)
  const slot = world(on, [TEST])
  await $.session.start(START)
  await clock.settle()

  const ui = await $.ui.mount({ ...BAND, surface: 'desktop' })
  const released = () => slot.runs.filter(([command]) => command === 'release').length
  await ui.press({ key: `start ${TEST.id}` })
  expect(await ui.find({ type: 'Text', text: /Not seen in origin\/main/ })).toBeDefined()
  expect(released()).toBe(0)
  await ui.press({ key: `keep ${TEST.id}` })
  expect(await ui.find({ type: 'Text', text: /Not seen in origin\/main/ })).toBeUndefined()
  expect(released()).toBe(0)
  await ui.press({ key: `start ${TEST.id}` })
  await ui.press({ key: `free ${TEST.id}` })
  expect(released()).toBe(1)
  await ui.unmount()
})

test('a slot that could not be freed says why, and the line stays', async ($, on) => {
  const clock = mock.clock(on)
  const slot = world(on, [{ ...TEST, merged: true }])
  slot.fails = 'test-slot: another put or release is running; try again\n'
  await $.session.start(START)
  await clock.settle()

  const ui = await $.ui.mount({ ...BAND, surface: 'desktop' })
  await ui.press({ key: `start ${TEST.id}` })
  expect(slot.toasts).toEqual(['Not freed. test-slot: another put or release is running; try again'])
  expect(await ui.find({ key: `start ${TEST.id}` })).toBeDefined()
  await ui.unmount()
})

test('after /clear, which empties the values and changes the id, it looks again', async ($, on) => {
  const clock = mock.clock(on)
  const slot = world(on, [])
  await $.session.start(START)
  await clock.advance(10_000)
  const runs = slot.runs.length
  slot.session = 's2'
  await clock.advance(5_000)
  expect(slot.runs).toHaveLength(runs + 1)
  expect(slot.envs.at(-1)).toEqual({ TEST_SLOT_SESSION: 's2' })
})

test('a second press while it is being freed does nothing', async ($, on) => {
  const clock = mock.clock(on)
  const slot = world(on, [{ ...TEST, merged: true }, { ...TEST, id: '2', name: 'other' }])
  let finish = () => {}
  slot.releasing = new Promise(resolve => (finish = resolve))
  await $.session.start(START)
  await clock.settle()

  const ui = await $.ui.mount({ ...BAND, surface: 'desktop' })
  const first = ui.press({ key: `start ${TEST.id}` })
  const second = ui.press({ key: `start ${TEST.id}` }).catch(() => undefined) // the button may be gone
  await clock.settle()
  await ui.press({ key: 'start 2' })
  finish()
  await Promise.all([first, second])
  expect(slot.runs.filter(([command]) => command === 'release')).toHaveLength(1)
  expect(slot.toasts).toHaveLength(1)
  await ui.unmount()
})

test('only the end of a long failure is shown: the reason', async ($, on) => {
  const clock = mock.clock(on)
  const slot = world(on, [{ ...TEST, merged: true }])
  slot.fails = `${'noise\n'.repeat(1000)}test-slot: the build failed\n`
  await $.session.start(START)
  await clock.settle()

  const ui = await $.ui.mount({ ...BAND, surface: 'desktop' })
  await ui.press({ key: `start ${TEST.id}` })
  expect(slot.toasts).toEqual(['Not freed. noise noise test-slot: the build failed'])
  await ui.unmount()
})
