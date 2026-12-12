import assert from 'node:assert/strict'
import { EventEmitter } from 'node:events'
import { Readable } from 'node:stream'
import { test } from 'node:test'
import { configuration, handler, transcribe } from './relay.mjs'

const env = {
  JEX_HOST: '100.64.0.1', JEX_PORT: '8465', JEX_NODES: 'first,second', JEX_LOGIN: 'example',
  JEX_PROXY: 'https://proxy.example.ts.net/v1/responses', JEX_MODEL: 'test-model'
}
const config = { ...configuration(env), enabled: true, key: 'test-only' }
const identify = async () => ({ Node: { StableID: 'first' }, UserProfile: { LoginName: 'example' } })
const pcm = Buffer.alloc(32000, 7)
const headers = { 'content-type': 'application/octet-stream', 'content-length': String(pcm.length), 'x-jex-style': 'plain' }

async function submit(run, changes = {}, res = new EventEmitter()) {
  const req = Object.assign(Readable.from([pcm]), {
    url: '/v1/dictate', method: 'POST', socket: { remoteAddress: '100.64.0.2' }, headers, ...changes
  })
  res.writeHead = (status, fields) => { res.status = status; res.fields = fields }
  res.end = body => { res.body = body }
  await run(req, res)
  return res
}

test('only private TLS upstream and a concrete tailnet listen IP, disabled by default', async () => {
  for (const changes of [{ JEX_HOST: '0.0.0.0' }, { JEX_HOST: '100.128.0.1' }, { JEX_NODES: 'one,one' },
    { JEX_PROXY: 'http://proxy.example.ts.net/v1/responses' }, { JEX_PROXY: 'https://example.org/v1/responses' }]) {
    assert.throws(() => configuration({ ...env, ...changes }))
  }
  assert.equal((await submit(handler(configuration(env), identify))).status, 503)
})

test('requires both node identity and owner, ignores forwarded IP', async () => {
  let calls = 0
  const count = () => { calls++; return 'hello' }
  for (const id of [null, { Node: { StableID: 'other' }, UserProfile: { LoginName: 'example' } },
    { Node: { StableID: 'first' }, UserProfile: { LoginName: 'other' } }]) {
    assert.equal((await submit(handler(config, async () => id, count))).status, 403)
  }
  const run = handler(config, identify, count)
  assert.equal((await submit(run, { socket: { remoteAddress: '127.0.0.1' },
    headers: { ...headers, 'x-forwarded-for': '100.64.0.2' } })).status, 403)
  assert.equal((await submit(handler(config, async () => { throw Error('offline') }, count))).status, 502)
  assert.equal(calls, 0)
})

test('one fixed route, style, and bounded complete 16 bit PCM', async () => {
  let calls = 0
  const run = handler(config, identify, () => { calls++; return 'hi' })
  for (const changes of [{ method: 'PUT' }, { url: '/v1/responses' }, { url: '/v1/dictate?test' }]) {
    assert.equal((await submit(run, changes)).status, 404)
  }
  for (const change of [{ 'content-type': 'application/json' }, { 'x-jex-style': 'other' },
    ...[undefined, '9580', '960001', '960002', '32001', '34000'].map(size => ({ 'content-length': size }))]) {
    assert.equal((await submit(run, { headers: { ...headers, ...change } })).status, 400)
  }
  assert.equal(calls, 0)
})

test('single concurrent job, rolling rate limit, no retries, no upstream error disclosure', async () => {
  let time = 0, count = 0
  const run = handler(config, identify, async () => { count++; throw Error('private content') }, () => time)
  const pending = submit(run)
  assert.equal((await submit(run)).status, 429)
  const failed = await pending
  assert.equal(failed.status, 502)
  assert.equal(failed.body, '{}')
  assert.equal(count, 1)
  for (let i = 0; i < 5; i++) assert.equal((await submit(run)).status, 502)
  assert.equal((await submit(run)).status, 429)
  time = 60_000
  assert.equal((await submit(run)).status, 502)
  assert.equal(count, 7)
})

test('disconnect aborts in-flight inference', async () => {
  const res = new EventEmitter()
  let cancelled = false
  const run = handler(config, identify, async (_, __, ___, signal) => {
    res.emit('close')
    cancelled = signal.aborted
    return 'discard'
  })
  const result = await submit(run, {}, res)
  assert.equal(cancelled, true)
  assert.equal(result.body, '{}')
})

test('fixed Responses API envelope, exact PCM samples, no storage, text-only result', async () => {
  for (const style of ['plain', 'verbatim']) {
    let options
    const run = handler(config, identify, (...args) => transcribe(...args, async (url, request) => {
      assert.equal(url, config.proxy)
      options = request
      return Response.json({ status: 'completed', model: config.model, output: [
        { type: 'reasoning', content: [] },
        { type: 'message', content: [{ type: 'output_text', text: ' Hello! ' }] }
      ] })
    }))
    const res = await submit(run, { headers: { ...headers, 'x-jex-style': style } })
    assert.equal(res.status, 200)
    assert.equal(res.fields['Cache-Control'], 'no-store')
    assert.equal(res.body, '{"text":"Hello!"}')
    assert.equal(options.redirect, 'error')
    assert.equal(options.headers['X-Cliproxy-Agent'], 'name=jex/dictation,row=dictation,role=relay')
    const body = JSON.parse(options.body)
    assert.equal(body.store, false)
    assert.equal(body.model, config.model)
    assert.equal(body.reasoning.effort, 'low')
    const [prompt, audio] = body.input[0].content
    assert.equal(prompt.text.includes('[laughs]'), style === 'verbatim')
    assert.deepEqual(audio.format, { type: 'audio/wav' })
    const wave = Buffer.from(audio.audio_url.split(',')[1], 'base64')
    assert.equal(wave.toString('ascii', 0, 4), 'RIFF')
    assert.equal(wave.readUInt32LE(24), 16000)
    assert.equal(wave.readUInt32LE(40), pcm.length)
    assert.deepEqual(wave.subarray(44), pcm)
  }
})

test('reject incomplete, blank, oversized, wrong-model and failed responses', async () => {
  for (const value of [{ status: 'incomplete' }, { status: 'completed', model: 'other' },
    { status: 'completed', model: config.model, output: [] }, 'x'.repeat(300000), null]) {
    await assert.rejects(transcribe(config, pcm, 'plain', undefined,
      async () => value ? Response.json(value) : new Response('error', { status: 400 })))
  }
})

test('readiness verifies the actual phone with no body or proxy call', async () => {
  let called = false
  const run = handler(config, identify, () => { called = true })
  const get = { method: 'GET', headers: {} }
  const ready = await submit(run, get)
  assert.equal(ready.status, 200)
  assert.equal(ready.body, '{"ready":true}')
  assert.equal((await submit(handler(config, async () => null), get)).status, 403)
  assert.equal((await submit(run, { method: 'GET' })).status, 400)
  assert.equal(called, false)
})

test('personal logging acceptance enables a single phone and still enforces identity', async () => {
  const personal = { ...env, JEX_NODES: 'first', JEX_ACCEPT_PROXY_LOGGING: 'yes' }
  const run = handler(configuration(personal), identify, async () => 'ok')
  assert.equal((await submit(run)).status, 200)
  const other = async () => ({ Node: { StableID: 'second' }, UserProfile: { LoginName: 'example' } })
  assert.equal((await submit(handler(configuration(personal), other))).status, 403)
  assert.equal(configuration({ ...personal, JEX_ACCEPT_PROXY_LOGGING: 'no' }).enabled, false)
  assert.equal(configuration({ ...env, JEX_PROXY_PRIVACY_VERIFIED: 'yes' }).enabled, true)
  for (const invalid of ['', 'first,', 'first,second,third']) {
    assert.throws(() => configuration({ ...personal, JEX_NODES: invalid }))
  }
})
