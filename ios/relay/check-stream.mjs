// Run on macOS with Node 24 and Xcode. No relay credentials or microphone.
import assert from 'node:assert/strict'
import { execFileSync, spawn } from 'node:child_process'
import { once } from 'node:events'
import { mkdtempSync, rmSync } from 'node:fs'
import { createServer } from 'node:http'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { handler } from './relay.mjs'

const scratch = mkdtempSync(join(tmpdir(), 'jex-stream-'))
const program = join(scratch, 'check-stream')
let calls = 0
let bytes = 0
let client
const receive = handler(
  { enabled: true, nodes: new Set(['fixture']), login: 'test' },
  async () => ({ Node: { StableID: 'fixture' }, UserProfile: { LoginName: 'test' } }),
  async (_, audio, style) => {
    calls++
    const blocks = Array.from({ length: 6 }, (_, i) => Buffer.alloc(16_384, i + 1))
    assert.deepEqual(audio, Buffer.concat([...blocks, Buffer.alloc(256, 7)]))
    assert.equal(style, 'verbatim')
    return 'complete'
  }
)

const server = createServer((req, res) => {
  // Supply a test identity to the same handler that processes real uploads.
  receive({
    url: req.url, method: req.method, headers: req.headers,
    socket: { remoteAddress: '100.64.0.2' }, destroy: () => req.destroy(),
    async *[Symbol.asyncIterator]() {
      for await (const block of req) {
        bytes += block.length
        yield block
        if (bytes % 16_384 === 0) {
          assert.equal(calls, 0)
          client.stdin.write(bytes + '\n')
        }
      }
    }
  }, res)
})

try {
  execFileSync('swiftc', ['-swift-version', '6', '-parse-as-library',
    '../HEXShared/AstraUpload.swift', 'CheckStream.swift', '-o', program],
  { cwd: import.meta.dirname, stdio: 'inherit' })
  server.listen(0, '127.0.0.1')
  await once(server, 'listening')
  client = spawn(program, [String(server.address().port)], { stdio: ['pipe', 'inherit', 'inherit'], timeout: 15_000 })
  const [code, signal] = await once(client, 'exit')
  assert.equal(code, 0, signal ?? 'Swift upload failed')
  assert.equal(bytes, 6 * 16_384 + 256 + 33)
  assert.equal(calls, 1)
  console.log('PASS six blocks arrived before stop, final samples and style matched, one inference')
} finally {
  server.close()
  server.closeAllConnections()
  rmSync(scratch, { recursive: true, force: true })
}
