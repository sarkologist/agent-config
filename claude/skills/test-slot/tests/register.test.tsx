// Run: claude plugin test claude/skills/test-slot (the folder). test-slot.sh is stood in for here; what it
// answers is tested in claude/hooks/test-slot-test.sh.
import { expect, mock, test } from 'claude-code/testing'
import type { On } from 'claude-code'

import type { Free, Test } from '../types'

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
}
const FREE: Free = {
  name: 'ext',
  repo: '/code/ext',
  slot: '/slots/ext',
  commit: 'abc',
  label: 'main abc1234',
  since: '14:05',
  latest: 'A blue dot (#12)',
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
const world = (on: On, start: Test[], free: Free | null = null) => {
  const slot = {
    tests: start,
    free,
    store: {} as Record<string, unknown>, // shared with other sessions
    isStoreBroken: false,
    root: '/code/ext',
    removed: [] as string[], // folders that are gone
    timesOut: false,
    reading: undefined as Promise<void> | undefined, // holds back what the store answers
    written: undefined as (() => Promise<void>) | undefined, // runs after each value the mod keeps
    folders: [] as (string | undefined)[], // where the script ran
    version: 1,
    session: 's1',
    fails: '',
    releasing: undefined as Promise<void> | undefined,
    runs: [] as string[][],
    envs: [] as unknown[],
    toasts: [] as string[],
    set(next: Test[], nextFree: Free | null = null) {
      slot.tests = next
      slot.free = nextFree
      slot.version += 1
    },
  }
  on('session.start', (_, e) => ({ cwd: e.cwd }))
  on('ui.render', ($, e) => {
    const { Text } = $.ui.resolve(e)
    return <Text>engine</Text>
  })
  on('session.id', () => ({ value: slot.session }))
  on('session.root', () => ({ value: slot.root }))
  on('session.cwd', () => ({ value: slot.root }))
  on('fs.list', () => ({ value: [{ name: 'ext', kind: 'dir', size: 0, mtimeMs: 0, isLink: false }] }))
  on('fs.stat', (_, e) => {
    if (slot.removed.includes(e.path)) throw new Error('ENOENT')
    return { value: { kind: 'file', size: 1, mtimeMs: 1, isLink: false, version: slot.version } }
  })
  on('process.run', async (_, e) => {
    if (slot.removed.includes(e.init?.cwd ?? '')) throw new Error('ENOENT')
    slot.folders.push(e.init?.cwd)
    if (slot.timesOut) throw new Error('timed out')
    slot.runs.push(e.argv.slice(2))
    slot.envs.push(e.init?.env)
    const answer = (exitCode: number, stdout: string, stderr = '') => ({
      value: { exitCode, stdout, stderr, isStdoutTruncated: false, isStderrTruncated: false },
    })
    if (e.argv[2] === 'status') return answer(0, JSON.stringify(
        e.init?.cwd === '/'
          ? { dir: '/state', repo: '', tests: [], free: null }
          : { dir: '/state', repo: '/code/ext', tests: slot.tests, free: slot.free },
      ))
    await slot.releasing
    if (slot.fails) return answer(1, '', slot.fails)
    slot.set([])
    return answer(0, '')
  })
  on('state.set', async (_, e, next) => {
    const set = await next(e)
    await slot.written?.()
    return set
  })
  on('store.get', async (_, e) => {
    if (slot.isStoreBroken) throw new Error('locked')
    const value = slot.store[e.key]
    await slot.reading
    return { value }
  })
  on('store.set', (_, e) => {
    if (slot.isStoreBroken) throw new Error('locked')
    slot.store[e.key] = e.value
    return { value: undefined }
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

test('a test put in later shows within seconds', async ($, on) => {
  const clock = mock.clock(on)
  const slot = world(on, [])
  await $.session.start(START)
  await clock.advance(10_000)
  slot.set([TEST])
  await clock.advance(5_000)

  const ui = await $.ui.mount({ ...BAND, surface: 'desktop' })
  expect(await ui.find({ type: 'Text', text: /my-branch/ })).toBeDefined()
  await ui.unmount()
})

test('no slot shows nothing', async ($, on) => {
  const clock = mock.clock(on)
  world(on, [])
  await $.session.start(START)
  await clock.settle()

  const ui = await $.ui.mount({ ...BAND, surface: 'desktop' })
  expect((await ui.find({ type: 'Text' }))?.text).toBe('engine')
  await ui.unmount()
})

test('a free slot shows the default branch and what it last got, on every surface', async ($, on) => {
  const clock = mock.clock(on)
  world(on, [], FREE)
  await $.session.start(START)
  await clock.settle()

  for (const surface of ['terminal', 'desktop', 'vscode', 'mobile'] as const) {
    const ui = await $.ui.mount({ ...BAND, surface })
    const line = await ui.find({ type: 'Text', text: /test slot/ })
    expect(line?.text).toBe('ext test slot: main abc1234, since 14:05. Latest: A blue dot (#12)')
    expect(await ui.find({ type: 'Button', text: /Free slot/ })).toBeUndefined()
    await ui.unmount()
  }
})

test('dismissed, it is gone until the default branch moves on', async ($, on) => {
  const clock = mock.clock(on)
  const slot = world(on, [], FREE)
  await $.session.start(START)
  await clock.settle()

  const ui = await $.ui.mount({ ...BAND, surface: 'desktop' })
  await ui.press({ key: 'dismiss abc' })
  expect(await ui.find({ type: 'Text', text: /test slot/ })).toBeUndefined()
  expect(slot.store).toEqual({ '/code/ext': 'abc' })

  slot.set([TEST]) // a test and back, on the same commit
  await clock.advance(5_000)
  expect(await ui.find({ type: 'Text', text: /my-branch/ })).toBeDefined()
  slot.set([], { ...FREE, since: '15:00' })
  await clock.advance(5_000)
  expect(await ui.find({ type: 'Text', text: /test slot/ })).toBeUndefined()

  slot.set([], { ...FREE, commit: 'def', label: 'main def5678' })
  await clock.advance(5_000)
  expect(await ui.find({ type: 'Text', text: /main def5678/ })).toBeDefined()
  await ui.unmount()
})

test('dismissed in another session, it goes here too, without a process', async ($, on) => {
  const clock = mock.clock(on)
  const slot = world(on, [], FREE)
  await $.session.start(START)
  await clock.advance(5_000)
  const runs = slot.runs.length

  const ui = await $.ui.mount({ ...BAND, surface: 'desktop' })
  expect(await ui.find({ key: 'dismiss abc' })).toBeDefined()
  slot.store['/code/ext'] = 'abc'
  await clock.advance(5_000)
  expect(await ui.find({ type: 'Text', text: /test slot/ })).toBeUndefined()
  expect(slot.runs).toHaveLength(runs)
  await ui.unmount()
})

test('one that could not be dismissed says why and stays', async ($, on) => {
  const clock = mock.clock(on)
  const slot = world(on, [], FREE)
  slot.isStoreBroken = true
  await $.session.start(START)
  await clock.settle()

  const ui = await $.ui.mount({ ...BAND, surface: 'desktop' })
  await ui.press({ key: 'dismiss abc' })
  expect(slot.toasts).toHaveLength(1)
  expect(slot.toasts[0]).toMatch(/^Not dismissed\. /)
  expect(await ui.find({ key: 'dismiss abc' })).toBeDefined()
  await ui.unmount()
})

test("a session's test elsewhere and this project's free slot show together, each with its button", async ($, on) => {
  const clock = mock.clock(on)
  world(on, [{ ...TEST, name: 'other', here: false }], FREE)
  await $.session.start(START)
  await clock.settle()

  const ui = await $.ui.mount({ ...BAND, surface: 'desktop' })
  expect(await ui.find({ type: 'Text', text: /other test slot: my-branch/ })).toBeDefined()
  await ui.press({ key: 'dismiss abc' })
  expect(await ui.find({ type: 'Text', text: /ext test slot/ })).toBeUndefined()
  expect(await ui.find({ key: `free ${TEST.id}` })).toBeDefined()
  await ui.unmount()
})

test("dismissed in one project, the session's next project shows, and the dismissed line doesn't flash", async ($, on) => {
  const clock = mock.clock(on)
  const slot = world(on, [], FREE)
  slot.store['/code/ext'] = 'abc'
  await $.session.start(START)
  await clock.settle()

  const ui = await $.ui.mount({ ...BAND, surface: 'desktop' })
  expect(await ui.find({ type: 'Text', text: /test slot/ })).toBeUndefined()
  slot.root = '/code/two'
  slot.free = { ...FREE, name: 'two', repo: '/code/two', slot: '/slots/two' }
  let flashes = 0
  slot.written = async () => {
    const now = await $.ui.mount({ ...BAND, requestId: 'now', surface: 'desktop' })
    if (await now.find({ type: 'Text', text: /ext test slot/ })) flashes += 1
    await now.unmount()
  }
  await clock.advance(5_000)
  for (let i = 0; i < 20 && !(await ui.find({ type: 'Text', text: /two test slot/ })); i++) await clock.settle()
  slot.written = undefined
  expect(flashes).toBe(0)
  expect(await ui.find({ type: 'Text', text: /two test slot/ })).toBeDefined()
  await ui.unmount()
})

test("with the session's worktree removed, it asks in the project", async ($, on) => {
  const clock = mock.clock(on)
  const slot = world(on, [])
  slot.root = '/worktrees/dots'
  await $.session.start(START)
  await clock.settle()
  expect(slot.folders).toEqual(['/worktrees/dots'])

  slot.removed = ['/worktrees/dots']
  slot.set([], FREE)
  await clock.advance(5_000)
  expect(slot.folders.at(-1)).toBe('/code/ext')
  const ui = await $.ui.mount({ ...BAND, surface: 'desktop' })
  expect(await ui.find({ type: 'Text', text: /main abc1234/ })).toBeDefined()
  await ui.unmount()
})

test('a failed ask is tried again, in the project, also once the worktree is gone', async ($, on) => {
  const clock = mock.clock(on)
  const slot = world(on, [], FREE)
  slot.root = '/worktrees/dots'
  await $.session.start(START)
  await clock.advance(10_000)

  slot.removed = ['/worktrees/dots']
  slot.timesOut = true
  slot.set([], { ...FREE, commit: 'def', label: 'main def5678' })
  await clock.advance(5_000)
  slot.timesOut = false
  await clock.advance(60_000)
  expect(slot.folders).not.toContain('/')
  const ui = await $.ui.mount({ ...BAND, surface: 'desktop' })
  expect(await ui.find({ type: 'Text', text: /main def5678/ })).toBeDefined()
  await ui.unmount()
})

test('a press while it asks is not undone by the answer', async ($, on) => {
  const clock = mock.clock(on)
  const slot = world(on, [], FREE)
  await $.session.start(START)
  await clock.advance(10_000)

  const ui = await $.ui.mount({ ...BAND, surface: 'desktop' })
  let finish = () => {}
  slot.reading = new Promise(resolve => (finish = resolve))
  slot.set([], { ...FREE, since: '15:00' })
  await clock.advance(5_000)
  await ui.press({ key: 'dismiss abc' })
  finish()
  await clock.settle()
  expect(await ui.find({ type: 'Text', text: /test slot/ })).toBeUndefined()
  await ui.unmount()
})

test('the next day it asks again, as the time then needs its day', async ($, on) => {
  const clock = mock.clock(on, { now: new Date(2026, 0, 1, 23, 59, 30).getTime() })
  const slot = world(on, [], FREE)
  await $.session.start(START)
  await clock.advance(10_000)
  const runs = slot.runs.length
  slot.free = { ...FREE, since: '01 Jan 14:05' }
  await clock.advance(10_000)
  expect(slot.runs).toHaveLength(runs)
  await clock.advance(20_000)
  expect(slot.runs).toHaveLength(runs + 1)

  const ui = await $.ui.mount({ ...BAND, surface: 'desktop' })
  expect((await ui.find({ type: 'Text', text: /test slot/ }))?.text).toMatch(/since 01 Jan 14:05/)
  await ui.unmount()
})

test('a slot that is deleted goes from the line', async ($, on) => {
  const clock = mock.clock(on)
  const slot = world(on, [], FREE)
  await $.session.start(START)
  await clock.advance(10_000)
  slot.removed = ['/slots/ext']
  slot.free = null
  await clock.advance(5_000)

  const ui = await $.ui.mount({ ...BAND, surface: 'desktop' })
  expect(await ui.find({ type: 'Text', text: /test slot/ })).toBeUndefined()
  await ui.unmount()
})

test('no process runs while a free slot does not change', async ($, on) => {
  const clock = mock.clock(on)
  const slot = world(on, [], FREE)
  await $.session.start(START)
  await clock.advance(10_000)
  const runs = slot.runs.length
  await clock.advance(600_000)
  expect(slot.runs).toHaveLength(runs)
})

test('one press frees it, that test and no other', async ($, on) => {
  const clock = mock.clock(on)
  const slot = world(on, [TEST])
  await $.session.start(START)
  await clock.settle()

  const ui = await $.ui.mount({ ...BAND, surface: 'desktop' })
  await ui.press({ key: `free ${TEST.id}` })
  expect(slot.runs).toContainEqual(['release', '--of', TEST.id])
  expect(slot.toasts).toEqual(["ext's test slot is free. Reload it to go back to origin/main."])
  expect(await ui.find({ type: 'Text', text: /test slot/ })).toBeUndefined()
  await ui.unmount()
})

test('a slot that could not be freed says why, and the line stays', async ($, on) => {
  const clock = mock.clock(on)
  const slot = world(on, [TEST])
  slot.fails = 'test-slot: another put or release is running; try again\n'
  await $.session.start(START)
  await clock.settle()

  const ui = await $.ui.mount({ ...BAND, surface: 'desktop' })
  await ui.press({ key: `free ${TEST.id}` })
  expect(slot.toasts).toEqual(['Not freed. test-slot: another put or release is running; try again'])
  expect(await ui.find({ key: `free ${TEST.id}` })).toBeDefined()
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
  const slot = world(on, [TEST])
  let finish = () => {}
  slot.releasing = new Promise(resolve => (finish = resolve))
  await $.session.start(START)
  await clock.settle()

  const ui = await $.ui.mount({ ...BAND, surface: 'desktop' })
  const first = ui.press({ key: `free ${TEST.id}` })
  const second = ui.press({ key: `free ${TEST.id}` }).catch(() => undefined) // the button may be gone
  await clock.settle()
  finish()
  await Promise.all([first, second])
  expect(slot.runs.filter(([command]) => command === 'release')).toHaveLength(1)
  expect(slot.toasts).toHaveLength(1)
  await ui.unmount()
})

test('only the end of a long failure is shown: the reason', async ($, on) => {
  const clock = mock.clock(on)
  const slot = world(on, [TEST])
  slot.fails = `${'noise\n'.repeat(1000)}test-slot: the build failed\n`
  await $.session.start(START)
  await clock.settle()

  const ui = await $.ui.mount({ ...BAND, surface: 'desktop' })
  await ui.press({ key: `free ${TEST.id}` })
  expect(slot.toasts).toEqual(['Not freed. noise noise test-slot: the build failed'])
  await ui.unmount()
})
