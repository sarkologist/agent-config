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

/** This project's slot, holding the default branch, as `test-slot.sh status --json` gives it. */
export type Free = {
  /** The project. */
  name: string
  repo: string
  slot: string
  commit: string
  /** The branch and commit. */
  label: string
  since: string
  /** What its last commit brought: a subject, or a pull request's title and number. */
  latest: string
}

declare module 'claude-code' {
  interface PluginState {
    'test-slot': {
      tests: Shaped<Test[]>
      /** The tests being freed, by id. */
      freeing: string[]
      /** The project's folder, as last known; '' if none. */
      repo: string
      /** `isDismissed`: that commit's line was dismissed, here or in another session. */
      free: Shaped<(Free & { isDismissed: boolean }) | null>
    }
  }
}
