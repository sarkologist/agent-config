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
  /** The default branch, which the slot goes back to. */
  base: string
}

declare module 'claude-code' {
  interface PluginState {
    'test-slot': {
      tests: Shaped<Test[]>
      /** The tests being freed, by id. */
      freeing: string[]
    }
  }
}
