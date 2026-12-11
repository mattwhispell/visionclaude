#!/usr/bin/env bun
/**
 * VisionClaude Channel for Claude Code.
 *
 * Bridges an iOS app (camera + voice + Meta Ray-Ban glasses) into a running
 * Claude Code session via the MCP channel contract. Messages from the phone
 * arrive over WebSocket/HTTP and are pushed as channel notifications. Claude
 * replies via the reply tool, which forwards back to the iOS app.
 *
 * Supports:
 *  - Text messages (voice transcriptions)
 *  - Image uploads (camera frames, glasses frames)
 *  - Voice + image combo (describe what I see)
 *  - File attachments
 *  - ElevenLabs TTS for voice responses
 */

import { Server } from '@modelcontextprotocol/sdk/server/index.js'
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js'
import {
  ListToolsRequestSchema,
  CallToolRequestSchema,
} from '@modelcontextprotocol/sdk/types.js'
import { readFileSync, writeFileSync, appendFileSync, mkdirSync, statSync, copyFileSync, existsSync, unlinkSync, readdirSync, renameSync } from 'fs'
import { homedir, networkInterfaces } from 'os'
import { join, extname, basename } from 'path'
import type { ServerWebSocket } from 'bun'

// ── Config ──────────────────────────────────────────────────────────────────
const PORT = Number(process.env.VISIONCLAUDE_PORT ?? 18790)
// Bumped when the phone app relies on something new here; the app says when a computer's
// channel is older (it needs a restart after `git pull`). 2: queued replies, "edit" messages.
const SERVER_VERSION = 2
const STATE_DIR = join(homedir(), '.claude', 'channels', 'visionclaude')
const INBOX_DIR = join(STATE_DIR, 'inbox')    // images from phone
const OUTBOX_DIR = join(STATE_DIR, 'outbox')  // files from Claude
const ENV_FILE = join(STATE_DIR, '.env')
const CONTEXT_FILE = join(STATE_DIR, 'context.json') // recent activity, see hooks/context-hook.ts
const MEMORY_DIR = join(STATE_DIR, 'memories')       // "remember where I put this": photos + notes
const MEMORY_FILE = join(MEMORY_DIR, 'memories.json')

// Load .env for ElevenLabs key
try {
  for (const line of readFileSync(ENV_FILE, 'utf8').split('\n')) {
    const m = line.match(/^(\w+)=(.*)$/)
    if (m && process.env[m[1]] === undefined) process.env[m[1]] = m[2]
  }
} catch {}

// Voice approvals: relay Claude Code's Allow/Deny tool prompts to the phone. Off unless
// VISIONCLAUDE_PERMISSION_RELAY=1 (environment or the .env above), because anyone holding the
// channel token can then approve tool use on this computer.
const PERMISSION_RELAY = /^(1|true|yes|on)$/i.test(process.env.VISIONCLAUDE_PERMISSION_RELAY ?? '')

let ELEVENLABS_KEY = process.env.ELEVENLABS_API_KEY ?? ''
const ELEVENLABS_VOICE = process.env.ELEVENLABS_VOICE_ID ?? 'XB0fDUnXU5powFXDhCwa' // Charlotte
const ELEVENLABS_MODEL = 'eleven_flash_v2_5'

// ── Auth ──────────────────────────────────────────────────────────────────
// Generate a random token on first run, save it, reuse on restarts
function loadOrCreateToken(): string {
  const tokenFile = join(STATE_DIR, '.channel-token')
  try {
    const existing = readFileSync(tokenFile, 'utf8').trim()
    if (existing.length >= 16) return existing
  } catch {}
  // Generate a 32-char hex token
  const token = Array.from(crypto.getRandomValues(new Uint8Array(16)))
    .map(b => b.toString(16).padStart(2, '0'))
    .join('')
  mkdirSync(STATE_DIR, { recursive: true })
  writeFileSync(tokenFile, token, { mode: 0o600 })
  return token
}
const CHANNEL_TOKEN = process.env.VISIONCLAUDE_TOKEN ?? loadOrCreateToken()

function checkAuth(req: Request): boolean {
  // Check Authorization header: "Bearer <token>"
  const authHeader = req.headers.get('authorization')
  if (authHeader === `Bearer ${CHANNEL_TOKEN}`) return true
  // Check query param: ?token=<token>
  const url = new URL(req.url)
  if (url.searchParams.get('token') === CHANNEL_TOKEN) return true
  return false
}

function unauthorized(): Response {
  return Response.json(
    { error: 'unauthorized', hint: 'Set the channel token in iOS app Settings → Channel Token' },
    { status: 401 }
  )
}

// ── Types ───────────────────────────────────────────────────────────────────
type WireOut =
  | { type: 'reply'; id: string; text: string; speak?: string; audio_url?: string; image_url?: string }
  | { type: 'edit'; id: string; text: string }
  | { type: 'status'; status: string }
  | { type: 'thinking'; text: string }
  | { type: 'permission'; request_id: string; tool_name: string; description: string; input_preview: string }

const clients = new Set<ServerWebSocket<unknown>>()

// Tool approvals Claude Code asked us to relay, by request_id. Only these ids are answered.
type PendingPermission = { tool_name: string; description: string; input_preview: string; at: number }
const pendingPermissions = new Map<string, PendingPermission>()
const PERMISSION_TTL_MS = 10 * 60 * 1000
let seq = 0

// Activity log (last 50 messages)
type ActivityEntry = { ts: string; direction: 'in' | 'out'; source: string; text: string; hasImage?: boolean }
const activityLog: ActivityEntry[] = []
function logActivity(entry: ActivityEntry) {
  activityLog.unshift(entry)
  if (activityLog.length > 50) activityLog.length = 50
}

function nextId() { return `vc${Date.now()}-${++seq}` }

/** Only the two sources the app sends; anything else (it ends up in a file name) is 'iphone'. */
function cleanSource(s: unknown): 'iphone' | 'rayban' {
  return s === 'rayban' ? 'rayban' : 'iphone'
}

// ── Housekeeping ────────────────────────────────────────────────────────────
// Phone photos (inbox) and TTS audio / attachments (outbox) are only needed for a while;
// memories keep their own copies. Old files are deleted at start and every 6 hours.
const KEEP_FILES_MS = 7 * 24 * 60 * 60 * 1000
function pruneOldFiles(dir: string, maxAgeMs = KEEP_FILES_MS): number {
  let removed = 0
  let names: string[] = []
  try { names = readdirSync(dir) } catch { return 0 }
  const cutoff = Date.now() - maxAgeMs
  for (const name of names) {
    const path = join(dir, name)
    try {
      const st = statSync(path)
      if (st.isFile() && st.mtimeMs < cutoff) { unlinkSync(path); removed++ }
    } catch {}
  }
  return removed
}

/** phone.log: keep the current file under ~5 MB, with one older file beside it. */
const PHONE_LOG = join(STATE_DIR, 'phone.log')
const PHONE_LOG_MAX = 5 * 1024 * 1024
let phoneLogChecks = 0
function appendPhoneLog(line: string) {
  if (++phoneLogChecks % 200 === 1) {
    try {
      if (statSync(PHONE_LOG).size > PHONE_LOG_MAX) renameSync(PHONE_LOG, PHONE_LOG + '.1')
    } catch {}
  }
  appendFileSync(PHONE_LOG, line)
}

function broadcast(m: WireOut): number {
  const data = JSON.stringify(m)
  let sent = 0
  for (const ws of clients) if (ws.readyState === 1 && ws.send(data) !== 0) sent++
  return sent
}

// Replies sent while no phone is connected (network change, iOS closed the app) are kept
// and delivered when the phone reconnects, if it's within REPLY_QUEUE_MS.
const REPLY_QUEUE_MS = 15 * 60 * 1000
const undelivered: { data: string; at: number }[] = []

function sendReply(m: WireOut): boolean {
  if (broadcast(m) > 0) return true
  undelivered.push({ data: JSON.stringify(m), at: Date.now() })
  if (undelivered.length > 20) undelivered.shift()
  return false
}

function flushUndelivered(ws: ServerWebSocket<unknown>) {
  const now = Date.now()
  const fresh = undelivered.splice(0).filter(r => now - r.at < REPLY_QUEUE_MS)
  for (const r of fresh) {
    // Tell the phone how late it is, so it can say "while you were away".
    const msg = JSON.parse(r.data)
    msg.late_seconds = Math.round((now - r.at) / 1000)
    ws.send(JSON.stringify(msg))
  }
  if (fresh.length) log(`📬 delivered ${fresh.length} reply(ies) sent while the phone was away`)
}

function log(msg: string) {
  process.stderr.write(`[visionclaude] ${msg}\n`)
}

// ── ElevenLabs TTS ──────────────────────────────────────────────────────────
async function generateTTS(text: string): Promise<string | undefined> {
  if (!ELEVENLABS_KEY) return undefined
  try {
    const resp = await fetch(
      `https://api.elevenlabs.io/v1/text-to-speech/${ELEVENLABS_VOICE}`,
      {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          'xi-api-key': ELEVENLABS_KEY,
        },
        body: JSON.stringify({
          text: text.slice(0, 2000),
          model_id: ELEVENLABS_MODEL,
          voice_settings: { stability: 0.5, similarity_boost: 0.75 },
        }),
        // The reply waits for this audio: never let a stalled request hold the answer back.
        signal: AbortSignal.timeout(15_000),
      }
    )
    if (!resp.ok) {
      log(`TTS error: ${resp.status}`)
      return undefined
    }
    mkdirSync(OUTBOX_DIR, { recursive: true })
    const buf = Buffer.from(await resp.arrayBuffer())
    const name = `tts-${Date.now()}.mp3`
    writeFileSync(join(OUTBOX_DIR, name), buf)
    return `/files/${name}`
  } catch (e) {
    log(`TTS error: ${e}`)
    return undefined
  }
}

// ── Memories ("remember where I put this") ──────────────────────────────────
// Each memory is the user's note plus the photo taken when they said it. Kept on this computer
// in MEMORY_DIR (the inbox photo is copied, so cleaning the inbox doesn't lose it).
type Memory = { id: string; ts: string; item: string; note: string; photo?: string }

function loadMemories(): Memory[] {
  try {
    const list = JSON.parse(readFileSync(MEMORY_FILE, 'utf8'))
    return Array.isArray(list) ? list : []
  } catch {
    return []
  }
}

function saveMemories(list: Memory[]) {
  mkdirSync(MEMORY_DIR, { recursive: true })
  writeFileSync(MEMORY_FILE, JSON.stringify(list, null, 2))
}

const IMAGE_EXTS = new Set(['.jpg', '.jpeg', '.png', '.gif', '.webp', '.heic'])

function addMemory(item: string, note: string, imagePath?: string): Memory {
  const id = `m${Date.now().toString(36)}${Math.random().toString(36).slice(2, 5)}`
  let photo: string | undefined
  if (imagePath) {
    const ext = extname(imagePath).toLowerCase()
    if (!IMAGE_EXTS.has(ext)) throw new Error(`not an image: ${imagePath}`)
    if (!existsSync(imagePath)) throw new Error(`photo not found: ${imagePath}`)
    mkdirSync(MEMORY_DIR, { recursive: true })
    photo = join(MEMORY_DIR, `${id}${ext}`)
    copyFileSync(imagePath, photo)
  }
  const memory: Memory = { id, ts: new Date().toISOString(), item: item.trim(), note: note.trim(), ...(photo ? { photo } : {}) }
  const list = loadMemories()
  list.push(memory)
  saveMemories(list)
  log(`🧠 remembered ${memory.item}: ${memory.note.slice(0, 60)}${photo ? ' [+photo]' : ''}`)
  return memory
}

const STOP_WORDS = new Set(['the', 'a', 'an', 'my', 'i', 'is', 'are', 'where', 'did', 'put', 'left', 'what', 'of', 'to', 'in', 'on', 'it', 'me'])

function words(s: string): string[] {
  return s.toLowerCase().replace(/[^a-z0-9 ]+/g, ' ').split(/\s+/)
    .filter(w => w.length > 1 && !STOP_WORDS.has(w))
    .map(w => w.replace(/(es|s)$/, '')) // keys → key, glasses → glass
}

/** Memories that share words with the query, best match first, newest first on ties. No query: newest 20. */
function findMemories(query: string): Memory[] {
  const list = loadMemories().reverse()
  const q = new Set(words(query))
  if (q.size === 0) return list.slice(0, 20)
  return list
    .map(m => ({ m, score: words(`${m.item} ${m.note}`).filter(w => q.has(w)).length }))
    .filter(x => x.score > 0)
    .sort((a, b) => b.score - a.score)
    .slice(0, 10)
    .map(x => x.m)
}

function forgetMemory(id: string): Memory | undefined {
  const list = loadMemories()
  const i = list.findIndex(m => m.id === id)
  if (i < 0) return undefined
  const [gone] = list.splice(i, 1)
  saveMemories(list)
  if (gone.photo) try { unlinkSync(gone.photo) } catch {}
  log(`🧠 forgot ${gone.item}`)
  return gone
}

function describeMemory(m: Memory): string {
  return `- id ${m.id} | ${m.ts} | ${m.item}: ${m.note}${m.photo ? ` | photo: ${m.photo}` : ''}`
}

// ── MCP Channel Server ──────────────────────────────────────────────────────
const mcp = new Server(
  { name: 'visionclaude', version: '1.0.0' },
  {
    capabilities: {
      tools: {},
      experimental: {
        'claude/channel': {},
        ...(PERMISSION_RELAY ? { 'claude/channel/permission': {} } : {}),
      },
    },
    instructions: [
      'VisionClaude bridges an iOS app with camera, voice, and Meta Ray-Ban glasses.',
      '',
      'Messages arrive as <channel source="visionclaude" ...>.',
      'If the tag has a file_path attribute, Read that file — it is an image from the phone camera or glasses.',
      '',
      'IMPORTANT VISION INSTRUCTIONS:',
      '- When an image is attached, ALWAYS describe what you see with high specificity.',
      '- Read all visible text exactly (signs, screens, labels, brands, prices).',
      '- Use proper nouns: "silver MacBook Pro" not "a laptop", "iPhone 15 Pro" not "a phone".',
      '- Note spatial relationships: "to the left of", "behind the", "on top of".',
      '- Be conversational — the user is wearing glasses or holding a phone, speak naturally.',
      '',
      'Reply ONLY through the reply tool — your transcript output never reaches the iOS app.',
      'Replies are read aloud through the glasses. Keep them concise (1-3 sentences) unless asked for detail.',
      'When the full answer is longer (code, lists, steps, paths), put it in `text` and also pass `speak`:',
      'a 1-3 sentence spoken summary with no markdown, code or URLs. Only `speak` is read aloud; `text` is shown on the phone.',
      'If a message starts with [Context: working in <folder>], the user is asking about that project.',
      'Messages carry a [Mode: <name>] tag. The mode\'s instructions are sent in full only when it changes;',
      'a bare tag means the instructions you were given earlier for that mode still apply.',
      'Messages without a file_path have no picture: answer from the conversation, don\'t describe an image.',
      '',
      'MEMORIES ("remember where I put this"):',
      '- When the user asks you to remember where something is ("remember I left my keys in the kitchen drawer",',
      '  "remember where I parked"), call remember with the item, a note combining their words with what the photo',
      '  shows (landmarks, the container, the room), and the message\'s file_path as image_path when there is one.',
      '  Then confirm briefly out loud. If the message seems cut off, save what you have and ask for the rest.',
      '- When they ask where something is, call recall with the item. Answer from the note and say how long ago it',
      '  was saved; Read the photo if the note is unclear, and pass it in reply\'s files so it shows on the phone.',
      '- "Forget my keys" or "I found my keys": recall it, then forget by id.',
      `The iOS app connects via WebSocket at ws://localhost:${PORT}/ws.`,
    ].join('\n'),
  },
)

// ── Tools: reply + reply_with_voice ─────────────────────────────────────────
mcp.setRequestHandler(ListToolsRequestSchema, async () => ({
  tools: [
    {
      name: 'reply',
      description: 'Send a reply to the VisionClaude iOS app. It is read aloud (speak if given, otherwise text). If ElevenLabs is configured, TTS audio is generated automatically.',
      inputSchema: {
        type: 'object',
        properties: {
          text: { type: 'string', description: 'The full reply, shown in the app transcript' },
          speak: { type: 'string', description: 'Optional short spoken version (1-3 plain sentences, no markdown or code). Read aloud instead of text.' },
          reply_to: { type: 'string', description: 'Message ID to reply to (optional)' },
          files: { type: 'array', items: { type: 'string' }, description: 'File paths to attach' },
        },
        required: ['text'],
      },
    },
    {
      name: 'edit_message',
      description: 'Edit a previously sent reply.',
      inputSchema: {
        type: 'object',
        properties: {
          message_id: { type: 'string' },
          text: { type: 'string' },
        },
        required: ['message_id', 'text'],
      },
    },
    {
      name: 'remember',
      description: 'Save where the user put something: a short item name, a note, and optionally the photo from their message. Kept on this computer across sessions.',
      inputSchema: {
        type: 'object',
        properties: {
          item: { type: 'string', description: 'What it is, short: "car keys", "passport", "where I parked"' },
          note: { type: 'string', description: 'Where it is: the user\'s words plus useful details from the photo' },
          image_path: { type: 'string', description: 'The file_path of the photo from the user\'s message (optional)' },
        },
        required: ['item', 'note'],
      },
    },
    {
      name: 'recall',
      description: 'Look up saved memories by item or words in the note. Empty query lists the 20 newest. Returns id, time, item, note and photo path.',
      inputSchema: {
        type: 'object',
        properties: {
          query: { type: 'string', description: 'What they\'re looking for, e.g. "keys"' },
        },
      },
    },
    {
      name: 'forget',
      description: 'Delete a saved memory (and its photo) by the id recall returned.',
      inputSchema: {
        type: 'object',
        properties: { id: { type: 'string' } },
        required: ['id'],
      },
    },
  ],
}))

mcp.setRequestHandler(CallToolRequestSchema, async req => {
  const args = (req.params.arguments ?? {}) as Record<string, unknown>
  try {
    switch (req.params.name) {
      case 'reply': {
        const speak = typeof args.speak === 'string' && args.speak.trim() ? args.speak.trim() : undefined
        const text = typeof args.text === 'string' && args.text.trim() ? args.text : (speak ?? '')
        if (!text) throw new Error('text is required')
        const id = nextId()

        // Generate TTS audio in parallel (of the spoken version)
        const audioPromise = generateTTS(speak ?? text)

        // Handle file attachments
        const files = (args.files as string[] | undefined) ?? []
        let imageUrl: string | undefined
        let attachNote = ''
        if (files[0]) {
          // A bad attachment shouldn't lose the reply itself.
          try {
            mkdirSync(OUTBOX_DIR, { recursive: true })
            const ext = extname(files[0]).toLowerCase()
            const out = `${Date.now()}-${Math.random().toString(36).slice(2, 8)}${ext}`
            copyFileSync(files[0], join(OUTBOX_DIR, out))
            // A picture is shown with the reply on the phone.
            if (IMAGE_EXTS.has(ext) && ext !== '.heic') imageUrl = `/files/${out}`
          } catch (e) {
            attachNote = ` (attachment failed: ${e instanceof Error ? e.message : e})`
          }
        }

        const audioUrl = await audioPromise
        const delivered = sendReply({ type: 'reply', id, text, speak, audio_url: audioUrl, image_url: imageUrl })
        logActivity({ ts: new Date().toISOString(), direction: 'out', source: 'claude', text: text.slice(0, 100) })
        log(`→ reply${delivered ? '' : ' (queued, phone not connected)'}: ${text.slice(0, 80)}${text.length > 80 ? '...' : ''}`)

        const status = delivered ? `sent ${id}` : `queued ${id}: the phone isn't connected; it gets the reply when it reconnects (within 15 min)`
        return { content: [{ type: 'text', text: `${status}${audioUrl ? ' (with audio)' : ''}${attachNote}` }] }
      }

      case 'edit_message': {
        // Its own type: the phone shows the new text but doesn't read a whole reply out again.
        broadcast({ type: 'edit', id: String(args.message_id ?? ''), text: String(args.text ?? '') })
        return { content: [{ type: 'text', text: 'ok' }] }
      }

      case 'remember': {
        const item = String(args.item ?? '').trim()
        const note = String(args.note ?? '').trim()
        if (!item || !note) throw new Error('item and note are required')
        const imagePath = typeof args.image_path === 'string' && args.image_path.trim() ? args.image_path.trim() : undefined
        const m = addMemory(item, note, imagePath)
        return { content: [{ type: 'text', text: `saved ${m.id}${m.photo ? ` with photo ${m.photo}` : ' (no photo)'}` }] }
      }

      case 'recall': {
        const query = String(args.query ?? '')
        const found = findMemories(query)
        const total = loadMemories().length
        const text = found.length
          ? `${found.length} match(es) of ${total} saved (now ${new Date().toISOString()}):\n${found.map(describeMemory).join('\n')}`
          : `No memories match "${query}" (${total} saved).`
        return { content: [{ type: 'text', text }] }
      }

      case 'forget': {
        const gone = forgetMemory(String(args.id ?? ''))
        return { content: [{ type: 'text', text: gone ? `forgot ${gone.id} (${gone.item})` : `no memory with id ${args.id}` }] }
      }

      default:
        return { content: [{ type: 'text', text: `unknown: ${req.params.name}` }], isError: true }
    }
  } catch (err) {
    return {
      content: [{ type: 'text', text: `${req.params.name}: ${err instanceof Error ? err.message : err}` }],
      isError: true,
    }
  }
})

// ── Voice approvals (permission relay) ──────────────────────────────────────
// Claude Code sends notifications/claude/channel/permission_request when a tool needs approval
// (only if we declared claude/channel/permission). The phone answers with a permission_verdict
// message, which we pass back as notifications/claude/channel/permission. The terminal dialog
// stays open too; whichever answers first wins.
function prunePermissions() {
  const now = Date.now()
  for (const [id, p] of pendingPermissions) if (now - p.at > PERMISSION_TTL_MS) pendingPermissions.delete(id)
}

if (PERMISSION_RELAY) {
  mcp.fallbackNotificationHandler = async notification => {
    if (notification.method !== 'notifications/claude/channel/permission_request') return
    const p = (notification.params ?? {}) as Record<string, unknown>
    const requestId = typeof p.request_id === 'string' ? p.request_id : ''
    if (!/^[a-z]{5}$/.test(requestId)) return
    prunePermissions()
    const pending: PendingPermission = {
      tool_name: String(p.tool_name ?? 'tool').slice(0, 100),
      description: String(p.description ?? '').slice(0, 300),
      input_preview: String(p.input_preview ?? '').slice(0, 1000),
      at: Date.now(),
    }
    pendingPermissions.set(requestId, pending)
    const { at: _at, ...shown } = pending
    broadcast({ type: 'permission', request_id: requestId, ...shown })
    log(`🔐 approval needed: ${pending.tool_name} (${requestId}) → sent to ${clients.size} client(s)`)
  }
}

function answerPermission(requestId: string, behavior: 'allow' | 'deny'): boolean {
  prunePermissions()
  if (!pendingPermissions.has(requestId)) return false
  pendingPermissions.delete(requestId)
  void mcp.notification({
    method: 'notifications/claude/channel/permission',
    params: { request_id: requestId, behavior },
  })
  log(`🔐 ${behavior} ${requestId} (from phone)`)
  return true
}

// Connect MCP over stdio
await mcp.connect(new StdioServerTransport())

// ── Deliver messages from iOS to Claude ─────────────────────────────────────
function deliver(
  id: string,
  text: string,
  source: 'iphone' | 'rayban',
  image?: { path: string; name: string }
): void {
  void mcp.notification({
    method: 'notifications/claude/channel',
    params: {
      content: text || (image ? `(image from ${source})` : '(empty)'),
      meta: {
        chat_id: source,
        message_id: id,
        user: 'phone',
        source,
        ts: new Date().toISOString(),
        ...(image ? { file_path: image.path } : {}),
      },
    },
  })
  log(`← ${source}: ${text.slice(0, 60)}${image ? ` [+image: ${image.name}]` : ''}`)
}

// ── HTTP + WebSocket Server ─────────────────────────────────────────────────
function mime(ext: string) {
  const m: Record<string, string> = {
    '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg', '.png': 'image/png',
    '.gif': 'image/gif', '.webp': 'image/webp', '.mp3': 'audio/mpeg',
    '.mp4': 'video/mp4', '.pdf': 'application/pdf', '.txt': 'text/plain',
  }
  return m[ext] ?? 'application/octet-stream'
}

Bun.serve({
  port: PORT,
  hostname: '0.0.0.0',  // allow LAN connections from phone
  async fetch(req, server) {
    const url = new URL(req.url)

    // ── WebSocket upgrade ───────────────────────────────────────────────
    if (url.pathname === '/ws') {
      if (!checkAuth(req)) return unauthorized()
      if (server.upgrade(req)) return
      return new Response('upgrade failed', { status: 400 })
    }

    // ── Health check (no auth — just a ping) ─────────────────────────
    if (url.pathname === '/health') {
      return Response.json({
        status: 'ok',
        version: SERVER_VERSION,
        mode: 'channel',
        clients: clients.size,
        tts: !!ELEVENLABS_KEY,
        auth: 'required',
        permission_relay: PERMISSION_RELAY,
      })
    }

    // ── Recent activity on this computer (for routing questions between hosts) ──
    // Written by hooks/context-hook.ts from every Claude Code session on this machine.
    if (url.pathname === '/context') {
      if (!checkAuth(req)) return unauthorized()
      try {
        return new Response(readFileSync(CONTEXT_FILE, 'utf8'), {
          headers: { 'content-type': 'application/json' },
        })
      } catch {
        return Response.json({})
      }
    }

    // ── Local IP endpoint ─────────────────────────────────────────────
    if (url.pathname === '/local-ip') {
      const nets = networkInterfaces()
      const ips: string[] = []
      for (const name of Object.keys(nets)) {
        for (const net of nets[name] ?? []) {
          if (net.family === 'IPv4' && !net.internal) ips.push(net.address)
        }
      }
      return Response.json({ ips, preferred: ips[0] ?? 'unknown' })
    }

    // ── Token endpoint (localhost only — so user can grab it) ────────
    if (url.pathname === '/token') {
      // Decided by the connection's address: the Host header is whatever the client says.
      const addr = server.requestIP(req)?.address ?? ''
      const isLocal = addr === '127.0.0.1' || addr === '::1' || addr === '::ffff:127.0.0.1'
      if (!isLocal) {
        return Response.json({ error: 'token only available from localhost' }, { status: 403 })
      }
      return Response.json({ token: CHANNEL_TOKEN })
    }

    // ── Serve files (TTS audio, attachments) ────────────────────────────
    if (url.pathname.startsWith('/files/')) {
      // TTS audio and files Claude attached: token required (the app adds ?token=).
      if (!checkAuth(req)) return unauthorized()
      const f = url.pathname.slice(7)
      if (f.includes('..') || f.includes('/')) return new Response('bad', { status: 400 })
      try {
        return new Response(readFileSync(join(OUTBOX_DIR, f)), {
          headers: {
            'content-type': mime(extname(f).toLowerCase()),
            'access-control-allow-origin': '*',
          },
        })
      } catch {
        return new Response('404', { status: 404 })
      }
    }

    // ── Auth-protected endpoints ────────────────────────────────────────
    if (['/upload', '/message', '/files/'].some(p => url.pathname.startsWith(p)) && !checkAuth(req)) {
      return unauthorized()
    }

    // ── Image upload from iOS app ───────────────────────────────────────
    if (url.pathname === '/upload' && req.method === 'POST') {
      return (async () => {
        const form = await req.formData()
        const id = String(form.get('id') ?? nextId())
        const text = String(form.get('text') ?? '')
        const source = cleanSource(form.get('source'))
        const f = form.get('image') ?? form.get('file')

        let image: { path: string; name: string } | undefined
        if (f instanceof File && f.size > 0) {
          mkdirSync(INBOX_DIR, { recursive: true })
          const named = extname(f.name).toLowerCase()
          const ext = IMAGE_EXTS.has(named) ? named : '.jpg'
          const path = join(INBOX_DIR, `${Date.now()}-${source}${ext}`)
          writeFileSync(path, Buffer.from(await f.arrayBuffer()))
          image = { path, name: f.name }
          log(`📷 saved ${source} image: ${path} (${(f.size / 1024).toFixed(0)}KB)`)
        }

        deliver(id, text, source, image)
        return new Response(null, { status: 204 })
      })()
    }

    // ── Text-only message via POST ──────────────────────────────────────
    if (url.pathname === '/message' && req.method === 'POST') {
      return (async () => {
        const body = await req.json() as { text?: string; source?: string; id?: string }
        const id = body.id ?? nextId()
        const source = cleanSource(body.source)
        const text = body.text ?? ''
        deliver(id, text, source)
        logActivity({ ts: new Date().toISOString(), direction: 'in', source, text: text.slice(0, 100) })
        return Response.json({ ok: true, id, delivered_to: clients.size, clients: clients.size })
      })()
    }

    // ── Activity log ─────────────────────────────────────────────────────
    if (url.pathname === '/activity') {
      if (!checkAuth(req)) return unauthorized()
      return Response.json({ activity: activityLog })
    }

    // ── Send iMessage/SMS via AppleScript ──────────────────────────────
    if (url.pathname === '/send-sms' && req.method === 'POST') {
      if (!checkAuth(req)) return unauthorized()
      try {
        const body = await req.json() as { phone?: string; message?: string }
        if (!body.phone || !body.message) {
          return Response.json({ error: 'missing phone or message' }, { status: 400 })
        }
        // Support both phone numbers and email addresses (Apple ID)
        const recipient = body.phone.includes('@')
          ? body.phone.trim()  // email — use as-is
          : body.phone.replace(/[^0-9+]/g, '')  // phone — strip non-numeric
        const msg = body.message.replace(/\\/g, '\\\\').replace(/"/g, '\\"') // escape for AppleScript
        const script = `
          tell application "Messages"
            set targetService to 1st service whose service type = iMessage
            set targetBuddy to buddy "${recipient}" of targetService
            send "${msg}" to targetBuddy
          end tell
        `
        const proc = Bun.spawn(['osascript', '-e', script], { stderr: 'pipe', stdout: 'pipe' })
        const exitCode = await proc.exited
        if (exitCode === 0) {
          logActivity({ ts: new Date().toISOString(), direction: 'out', source: 'imessage', text: `→ ${recipient}: ${body.message.slice(0, 60)}` })
          return Response.json({ ok: true, method: 'imessage' })
        } else {
          const stderr = await new Response(proc.stderr).text()
          return Response.json({ ok: false, error: stderr.trim() || 'AppleScript failed' }, { status: 500 })
        }
      } catch (e) {
        return Response.json({ error: String(e) }, { status: 500 })
      }
    }

    // ── CORS preflight ──────────────────────────────────────────────────
    if (req.method === 'OPTIONS') {
      return new Response(null, {
        headers: {
          'access-control-allow-origin': '*',
          'access-control-allow-methods': 'GET, POST, OPTIONS',
          'access-control-allow-headers': 'content-type',
        },
      })
    }

    // ── Save ElevenLabs key ─────────────────────────────────────────────
    if (url.pathname === '/config/tts' && req.method === 'POST') {
      if (!checkAuth(req)) return unauthorized()
      try {
        const body = await req.json() as { key?: string }
        if (!body.key) return Response.json({ error: 'missing key' }, { status: 400 })
        mkdirSync(STATE_DIR, { recursive: true })
        // Read existing .env, update or add ELEVENLABS_API_KEY
        let envContent = ''
        try { envContent = readFileSync(ENV_FILE, 'utf8') } catch {}
        if (envContent.includes('ELEVENLABS_API_KEY=')) {
          envContent = envContent.replace(/ELEVENLABS_API_KEY=.*/, `ELEVENLABS_API_KEY=${body.key}`)
        } else {
          envContent += `\nELEVENLABS_API_KEY=${body.key}`
        }
        writeFileSync(ENV_FILE, envContent.trim() + '\n')
        // Update in-memory key immediately — no restart needed
        ELEVENLABS_KEY = body.key
        process.env.ELEVENLABS_API_KEY = body.key
        log(`🎙 ElevenLabs key updated (live, no restart needed)`)
        return Response.json({ ok: true, applied: true })
      } catch (e) {
        return Response.json({ error: String(e) }, { status: 500 })
      }
    }

    // ── Root: show status page ──────────────────────────────────────────
    if (url.pathname === '/') {
      try {
        const html = readFileSync(join(import.meta.dir, 'status.html'), 'utf8')
        return new Response(html, {
          headers: { 'content-type': 'text/html; charset=utf-8' },
        })
      } catch {
        return new Response('Status page not found', { status: 500 })
      }
    }

    return new Response('404', { status: 404 })
  },

  websocket: {
    open: ws => {
      clients.add(ws)
      log(`📱 client connected (${clients.size} total)`)
      ws.send(JSON.stringify({ type: 'status', status: 'connected' }))
      flushUndelivered(ws)
    },
    close: ws => {
      clients.delete(ws)
      log(`📱 client disconnected (${clients.size} total)`)
    },
    message: (_, raw) => {
      try {
        const msg = JSON.parse(String(raw)) as {
          type?: string
          id?: string
          text?: string
          source?: string
          image?: string  // base64
          request_id?: string
          behavior?: string
        }

        // The phone's glasses/session log lines, for debugging without a Mac.
        if (msg.type === 'log') {
          appendPhoneLog(`${new Date().toISOString()} ${String(msg.text ?? '').slice(0, 500)}\n`)
          return
        }

        // Answer to a relayed tool approval (only for ids Claude Code sent us).
        if (msg.type === 'permission_verdict') {
          if (msg.behavior !== 'allow' && msg.behavior !== 'deny') return
          if (!answerPermission(String(msg.request_id ?? ''), msg.behavior)) {
            log(`🔐 ignored verdict for unknown or expired request ${String(msg.request_id).slice(0, 10)}`)
          }
          return
        }

        const id = msg.id ?? nextId()
        const source = cleanSource(msg.source)

        // If image is included as base64, save to disk
        let image: { path: string; name: string } | undefined
        if (msg.image) {
          mkdirSync(INBOX_DIR, { recursive: true })
          const buf = Buffer.from(msg.image, 'base64')
          const path = join(INBOX_DIR, `${Date.now()}-${source}.jpg`)
          writeFileSync(path, buf)
          image = { path, name: `${source}-frame.jpg` }
          log(`📷 saved ${source} frame via WS (${(buf.length / 1024).toFixed(0)}KB)`)
        }

        if (msg.text?.trim() || image) {
          deliver(id, msg.text?.trim() ?? '', source, image)
        }
      } catch (e) {
        log(`WS parse error: ${e}`)
      }
    },
  },
})

function housekeeping() {
  const removed = pruneOldFiles(INBOX_DIR) + pruneOldFiles(OUTBOX_DIR)
  if (removed) log(`🧹 removed ${removed} file(s) older than 7 days from inbox/outbox`)
}
housekeeping()
setInterval(housekeeping, 6 * 60 * 60 * 1000)

log(`🚀 VisionClaude channel running on http://0.0.0.0:${PORT}`)
log(`   WebSocket: ws://localhost:${PORT}/ws`)
log(`   Health:    http://localhost:${PORT}/health`)
log(`   Upload:    POST http://localhost:${PORT}/upload`)
log(`   TTS:       ${ELEVENLABS_KEY ? '✅ ElevenLabs configured' : '❌ No ElevenLabs key'}`)
log(`   Approvals: ${PERMISSION_RELAY ? '✅ tool approvals are relayed to the phone' : 'only on this computer (set VISIONCLAUDE_PERMISSION_RELAY=1 to answer by voice)'}`)
log(``)
log(`   🔐 Channel Token: ${CHANNEL_TOKEN}`)
log(`   Dashboard:  http://localhost:${PORT}`)
log(`   Enter token in iOS app → Settings → Channel Token`)

// Auto-open dashboard in default browser
if (process.platform !== 'win32') Bun.spawn(['open', `http://localhost:${PORT}`], { stdout: 'ignore', stderr: 'ignore' })
