// A disposable home, real hook scripts and a stand-in OpenCode tool registry.
import assert from "node:assert/strict"
import { execFileSync } from "node:child_process"
import { mkdtempSync, mkdirSync, symlinkSync, writeFileSync, readFileSync, rmSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"

const home = mkdtempSync(join(tmpdir(), "opencode-test-"))
try {
  for (const key of Object.keys(process.env)) {
    if (/^(GIT_POLICY_|CHECKOUT_LEASE_|AGENT_FEEDBACK_|TEST_SLOT_|GIT_DIR$|GIT_WORK_TREE$)/.test(key)) {
      delete process.env[key]
    }
  }
  process.env.HOME = home
  const cwd = join(home, "my project")
  execFileSync("git", ["init", "-q", cwd])
  const hooks = join(home, ".claude/hooks")
  mkdirSync(hooks, { recursive: true })
  for (const name of ["git-policy", "checkout-lease", "agent-feedback", "test-slot"]) {
    symlinkSync(new URL("./common/hooks/" + name + ".sh", import.meta.url), join(hooks, name + ".sh"))
  }
  writeFileSync(join(hooks, "git-policy.immutable"), cwd + "\traw/**\n")
  // OpenCode loads .js as ESM. Use .mjs here for older Node versions.
  const modulePath = join(home, "plugin.mjs")
  writeFileSync(modulePath, readFileSync(new URL("./opencode/plugins/agent-config.js", import.meta.url)))
  const plugin = (await import(modulePath)).default
  let calls = 0, step
  const tools = {}
  await plugin.setup({
    location: { directory: cwd },
    tool: { transform: fn => fn({ update(id, update) {
      tools[id] = { execute(input) { calls++; return input } }
      update(tools[id])
    } }) },
    session: { hook(name, fn) { assert.equal(name, "experimental.step"); step = fn } },
  })
  const run = (id, input, sessionID = "ses_one") => tools[id].execute(input, { sessionID })
  const shell = { command: "git status" }
  assert.deepEqual(await run("shell", shell), shell)
  await assert.rejects(run("shell", { command: "git add ." }), /blanket-staging/)
  for (const id of ["edit", "write"]) {
    await assert.rejects(run(id, { path: "raw/file" }), /immutable-dir/)
  }
  const patch = path => ({ patchText: "*** Begin Patch\n*** Add File: " + path + "\n+hi\n*** End Patch" })
  await assert.rejects(run("patch", patch("raw/file")), /immutable-dir/)
  await run("write", { path: "file" })
  await assert.rejects(run("patch", patch("other"), "ses_two"), /checkout-lease/)
  await assert.rejects(run("shell", { command: "git add file", workdir: "." }, "ses_two"), /checkout-lease/)
  assert.equal(calls, 2)
  const other = join(home, "other")
  execFileSync("git", ["init", "-q", other])
  await run("edit", { path: join(other, "file") }, "ses_two")
  await assert.rejects(run("shell", { command: "git add file", workdir: "~/other" }), /checkout-lease/)
  const helper = await run("shell", { command: "bash ~/.claude/hooks/test-slot.sh put" })
  assert.match(helper.command, /TEST_SLOT_SESSION=ses_one/)
  const messages = []
  await step({ sessionID: "ses_one", messages })
  assert.deepEqual(messages, [])
  const release = { command: "gh release create v2" }
  assert.deepEqual(await run("shell", release), release)
  await step({ sessionID: "ses_two", messages })
  assert.deepEqual(messages, [])
  await step({ sessionID: "ses_one", messages })
  assert.match(messages[0].text, /release warning/)
  await step({ sessionID: "ses_one", messages })
  assert.equal(messages.length, 1)
  console.log("OpenCode plugin checks passed")
} finally {
  rmSync(home, { recursive: true, force: true })
}
