// OpenCode 2.6 server plugin. Wrap execution so a refusal prevents the call
// even when the user has already granted OpenCode permission to use the tool.
import { spawn, spawnSync } from "node:child_process"
import { homedir } from "node:os"
import { join } from "node:path"

function hook(name, data, args = []) {
  return new Promise((accept, reject) => {
    const child = spawn("/bin/bash", [join(homedir(), ".claude/hooks", name + ".sh"), ...args], {
      cwd: data.cwd,
      env: { ...process.env, AI_AGENT: "opencode" },
    })
    let output = "", error = ""
    child.on("error", reject)
    child.stdin.on("error", reject)
    child.stdout.on("data", chunk => { output += chunk })
    child.stderr.on("data", chunk => { error += chunk })
    child.on("close", code => {
      if (code !== 0) return reject(new Error(name + " failed: " + error))
      accept(output.trim())
    })
    child.stdin.end(JSON.stringify(data))
  }).then(text => text ? JSON.parse(text) : {})
}

const names = { shell: "Bash", edit: "Edit", write: "Write", patch: "apply_patch" }

function argumentsFor(tool, input) {
  if (tool === "shell") {
    // Both hooks expand ~ and resolve relative paths against the session cwd.
    return { command: input.command, workdir: input.workdir }
  }
  if (tool === "patch") return { command: input.patchText }
  return { file_path: input.path }
}

export default {
  id: "agent-config",
  async setup(ctx) {
    const cwd = ctx.location.directory
    // OpenCode gets the same reminder as Claude and Codex on the next model step.
    const warnings = new Map()
    // The shared scripts silently allow when these executables are missing.
    const missing = ["jq", "git"].filter(cmd => spawnSync(cmd, ["--version"]).status !== 0)
    await ctx.tool.transform(tools => {
      for (const [id, tool_name] of Object.entries(names)) {
        tools.update(id, tool => {
          const execute = tool.execute
          tool.execute = async (input, context) => {
            if (missing.length) throw new Error("Missing hook dependencies: " + missing.join(", "))
            const session_id = context.sessionID
            if (!session_id || !/^[A-Za-z0-9_.-]+$/.test(session_id)) {
              throw new Error("Unexpected OpenCode session ID")
            }
            const tool_input = argumentsFor(id, input)
            const data = { cwd, session_id, hook_event_name: "PreToolUse", tool_name, tool_input }
            let warning
            for (const name of ["git-policy", "checkout-lease"]) {
              const { hookSpecificOutput: result } = await hook(name, data)
              if (result?.permissionDecision === "deny") throw new Error(result.permissionDecisionReason)
              if (result?.additionalContext) warning = result.additionalContext
            }
            if (warning) warnings.set(session_id, warning)
            // Only these helpers need the session ID. Leave other commands
            // intact for OpenCode's permission checks and command display.
            if (id === "shell" && /(?:test-slot|agent-feedback)\.sh/.test(input.command)) {
              const env = "export AI_AGENT=opencode TEST_SLOT_SESSION=" + session_id +
                " AGENT_FEEDBACK_SESSION=" + session_id
              input = { ...input, command: env + "\n" + input.command }
            }
            return execute(input, context)
          }
        })
      }
    })
    // A session can resume after going idle. Keep its lease until expiry.
    await ctx.session.hook("experimental.step", async step => {
      const warning = warnings.get(step.sessionID)
      if (warning) {
        warnings.delete(step.sessionID)
        step.messages.push({ text: warning, description: "Git policy" })
      }
      const result = await hook("test-slot", { cwd, session_id: step.sessionID }, ["hook"])
      const text = result.reason || result.systemMessage
      if (text) step.messages.push({ text, description: "Test slot" })
    })
  },
}
