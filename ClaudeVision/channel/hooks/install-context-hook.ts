#!/usr/bin/env bun
/**
 * Installs (or removes) the VisionClaude activity hook in your user-level Claude Code
 * settings (~/.claude/settings.json), so every Claude Code session on this computer keeps
 * the note the iPhone app uses to route questions. See context-hook.ts.
 *
 *   bun ClaudeVision/channel/hooks/install-context-hook.ts            install
 *   bun ClaudeVision/channel/hooks/install-context-hook.ts --remove   uninstall
 *
 * A backup of settings.json is saved next to it first. Other hooks and settings are kept.
 */
import { readFileSync, writeFileSync, existsSync, copyFileSync, mkdirSync } from 'fs'
import { homedir } from 'os'
import { join } from 'path'

const SETTINGS_DIR = join(homedir(), '.claude')
const SETTINGS = join(SETTINGS_DIR, 'settings.json')
const HOOK_SCRIPT = join(import.meta.dir, 'context-hook.ts').replaceAll('\\', '/')
const BUN = process.execPath.replaceAll('\\', '/')
const MARKER = 'context-hook.ts' // how we recognise our own entries
const remove = process.argv.includes('--remove')

type HookCommand = { type: 'command'; command: string; timeout?: number }
type HookGroup = { matcher?: string; hooks: HookCommand[] }
type Settings = { hooks?: Record<string, HookGroup[]>; [key: string]: unknown }

const command = `"${BUN}" "${HOOK_SCRIPT}"`
const wanted: Record<string, HookGroup> = {
  SessionStart: { hooks: [{ type: 'command', command, timeout: 5 }] },
  UserPromptSubmit: { hooks: [{ type: 'command', command, timeout: 5 }] },
  PostToolUse: { matcher: 'Edit|Write|MultiEdit|NotebookEdit', hooks: [{ type: 'command', command, timeout: 5 }] },
}

let settings: Settings = {}
if (existsSync(SETTINGS)) {
  const text = readFileSync(SETTINGS, 'utf8')
  try {
    settings = JSON.parse(text) as Settings
  } catch (e) {
    console.error(`Couldn't read ${SETTINGS} (not valid JSON): ${e}. Nothing changed.`)
    process.exit(1)
  }
  const backup = `${SETTINGS}.bak-visionclaude`
  copyFileSync(SETTINGS, backup)
  console.log(`Backed up settings to ${backup}`)
} else {
  mkdirSync(SETTINGS_DIR, { recursive: true })
}

settings.hooks ??= {}
for (const event of Object.keys(wanted)) {
  // Drop any earlier copy of our hook (e.g. from another clone path), keep everything else.
  const groups = (settings.hooks[event] ?? [])
    .map(group => ({ ...group, hooks: group.hooks.filter(h => !h.command?.includes(MARKER)) }))
    .filter(group => group.hooks.length > 0)
  if (!remove) groups.push(wanted[event])
  if (groups.length > 0) settings.hooks[event] = groups
  else delete settings.hooks[event]
}
if (Object.keys(settings.hooks).length === 0) delete settings.hooks

writeFileSync(SETTINGS, JSON.stringify(settings, null, 2) + '\n')
if (remove) {
  console.log('VisionClaude activity hook removed. New Claude Code sessions stop updating the note.')
} else {
  console.log('VisionClaude activity hook installed for SessionStart, UserPromptSubmit and PostToolUse.')
  console.log(`  command: ${command}`)
  console.log('New Claude Code sessions on this computer will keep ~/.claude/channels/visionclaude/context.json up to date.')
  console.log('Already-open sessions pick it up after a restart.')
}
