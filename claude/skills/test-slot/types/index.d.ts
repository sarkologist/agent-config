/** A test in a project's slot, as `test-slot.sh status --json` gives it. */
export type Test = {
  id: string
  /** The project. */
  name: string
  repo: string
  slot: string
  /** The branch and commit, as the user sees it on screen. */
  label: string
  since: string
  /** The title of the session that put it there; empty if it has none. */
  title: string
  /** In the project this session is in. */
  here: boolean
  /** Put there by this session. */
  mine: boolean
  /** The default branch, and whether the test is in it, as last fetched. */
  base: string
  merged: boolean
}

/** What the user pressed on a test: asked whether they mean it, or being freed. */
export type Pressed = { id: string; step: 'ask' | 'free' } | null

declare module 'claude-code' {
  interface PluginState {
    'test-slot': {
      tests: Shaped<Test[]>
      pressed: Pressed
      /** This session's tests the user was told about; null before the first look. */
      told: string[] | null
    }
  }
}
