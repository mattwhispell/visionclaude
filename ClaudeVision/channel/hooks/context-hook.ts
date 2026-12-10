#!/usr/bin/env bun
/**
 * VisionClaude activity hook.
 *
 * Runs from every Claude Code session on this computer (installed at user level by
 * install-context-hook.ts) and keeps a small note of what you've been working on:
 *   ~/.claude/channels/visionclaude/context.json
 *     projects: last 10 folders (cwd) with activity
 *     files:    last 20 files edited (Edit/Write/MultiEdit/NotebookEdit)
 *     prompts:  last 5 prompts you typed (first 200 characters each)
 *
 * The channel server serves it at GET /context (token required), and the iPhone app uses it
 * to send an unlabelled question to the computer that was working on that topic.
 *
 * Hook events: SessionStart, UserPromptSubmit, PostToolUse. It must never disturb the
 * session, so it prints nothing (UserPromptSubmit output would be added to the prompt)
 * and always exits 0.
 */
import { readFileSync, writeFileSync, mkdirSync, renameSync } from 'fs'
import { homedir } from 'os'
import { join, basename } from 'path'

const STATE_DIR = join(homedir(), '.claude', 'channels', 'visionclaude')
const FILE = join(STATE_DIR, 'context.json')
const MAX_PROJECTS = 10
const MAX_FILES = 20
const MAX_PROMPTS = 5
const PROMPT_CHARS = 200

type Project = { path: string; lastActive: string }
type EditedFile = { path: string; at: string }
type Prompt = { text: string; cwd?: string; at: string }
type Note = { projects: Project[]; files: EditedFile[]; prompts: Prompt[]; updated: string }

type HookInput = {
  hook_event_name?: string
  cwd?: string
  prompt?: string
  tool_name?: string
  tool_input?: { file_path?: string; notebook_path?: string }
}

/** The VisionClaude channel session itself isn't a project: its prompts come from the phone. */
function ignored(cwd: string): boolean {
  return basename(cwd).toLowerCase() === 'visionclaude-session'
}

function load(): Note {
  try {
    const note = JSON.parse(readFileSync(FILE, 'utf8')) as Partial<Note>
    return {
      projects: note.projects ?? [],
      files: note.files ?? [],
      prompts: note.prompts ?? [],
      updated: note.updated ?? new Date(0).toISOString(),
    }
  } catch {
    return { projects: [], files: [], prompts: [], updated: new Date(0).toISOString() }
  }
}

/** Moves (or adds) an entry to the front, keeping at most `max`. */
function bump<T>(list: T[], entry: T, same: (a: T) => boolean, max: number): T[] {
  return [entry, ...list.filter(item => !same(item))].slice(0, max)
}

function samePath(a: string, b: string): boolean {
  return process.platform === 'win32' ? a.toLowerCase() === b.toLowerCase() : a === b
}

function update(note: Note, input: HookInput, now: string): Note {
  const cwd = input.cwd
  if (cwd && !ignored(cwd)) {
    note.projects = bump(note.projects, { path: cwd, lastActive: now }, p => samePath(p.path, cwd), MAX_PROJECTS)
  }
  if (cwd && ignored(cwd)) return note

  switch (input.hook_event_name) {
    case 'UserPromptSubmit': {
      const text = (input.prompt ?? '').replace(/\s+/g, ' ').trim().slice(0, PROMPT_CHARS)
      if (text) note.prompts = [{ text, cwd, at: now }, ...note.prompts].slice(0, MAX_PROMPTS)
      break
    }
    case 'PostToolUse': {
      const path = input.tool_input?.file_path ?? input.tool_input?.notebook_path
      if (path) note.files = bump(note.files, { path, at: now }, f => samePath(f.path, path), MAX_FILES)
      break
    }
  }
  return note
}

try {
  const raw = await Bun.stdin.text()
  const input = JSON.parse(raw) as HookInput
  const now = new Date().toISOString()
  const note = update(load(), input, now)
  note.updated = now
  mkdirSync(STATE_DIR, { recursive: true })
  // Write then rename, so the server never reads a half-written file.
  const tmp = `${FILE}.${process.pid}.tmp`
  writeFileSync(tmp, JSON.stringify(note, null, 2))
  renameSync(tmp, FILE)
} catch {
  // Never break the session over a note.
}
process.exit(0)
