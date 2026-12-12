import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { PassThrough } from 'node:stream'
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
    assert.equal(body.service_tier, 'priority')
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

const streaming = {
  'content-type': 'application/octet-stream',
  'x-jex-stream': 'pcm16-v1',
  'transfer-encoding': 'chunked'
}
function seal(audio, style = 0) {
  const data = Buffer.concat([audio, Buffer.from([style])])
  return Buffer.concat([data, createHash('sha256').update(data).digest()])
}

function pipe(run, body, fields = streaming, res = new EventEmitter()) {
  const req = Object.assign(body, {
    url: '/v1/dictate', method: 'POST', socket: { remoteAddress: '100.64.0.2' }, headers: fields
  })
  res.writeHead = status => { res.status = status }
  res.end = body => { res.body = body }
  return run(req, res).then(() => res)
}

test('capability requires an allowed phone and advertises only the requested stream version', async () => {
  const get = { method: 'GET', headers: { 'x-jex-stream': 'pcm16-v1' } }
  const run = handler(config, identify, () => assert.fail('no inference'))
  assert.equal((await submit(run, get)).body, '{"ready":true,"streaming":true}')
  assert.equal((await submit(handler(config, async () => null), get)).status, 403)
  assert.equal((await submit(run, { ...get, headers: { 'x-jex-stream': 'other' } })).status, 400)
  assert.equal((await submit(run, { method: 'GET', headers: {} })).body, '{"ready":true}')
})

test('stream starts receiving before stop, finalizes once after the last byte, shares the busy slot', async () => {
  const source = new PassThrough()
  const capsule = seal(pcm, 1)
  let calls = 0
  const run = handler(config, identify, async (_, audio, style) => {
    calls++
    assert.deepEqual(audio, pcm)
    assert.equal(style, 'verbatim')
    return 'finished'
  })
  const result = pipe(run, source)
  source.write(capsule.subarray(0, 16385))
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(source.readableLength, 0)
  assert.equal((await submit(run)).status, 429)
  source.write(capsule.subarray(16385, -1))
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(calls, 0)
  source.end(capsule.subarray(-1))
  assert.equal((await result).body, '{"text":"finished"}')
  assert.equal(calls, 1)
})

test('stream accepts exact sample limits and rejects incomplete, changed or oversized audio', async () => {
  for (const size of [9600, 960000]) {
    const run = handler(config, identify, (_, data, style) => {
      assert.equal(data.length, size)
      assert.equal(style, 'plain')
      return 'OK'
    })
    assert.equal((await pipe(run, Readable.from([seal(Buffer.alloc(size))]))).status, 200)
  }
  const altered = seal(pcm)
  altered[0] ^= 1
  for (const body of [Buffer.alloc(0), pcm, seal(pcm).subarray(0, -1), altered, seal(pcm, 2),
    ...[9598, 31999, 960002].map(n => seal(Buffer.alloc(n)))]) {
    let calls = 0
    const run = handler(config, identify, () => { calls++; return 'no' })
    assert.notEqual((await pipe(run, Readable.from([body]))).status, 200)
    assert.equal(calls, 0)
  }
})

test('stream identity and framing fail closed and every start counts against the same budget', async () => {
  for (const fields of [{ ...streaming, 'x-jex-style': 'plain' }, { ...streaming, 'transfer-encoding': undefined },
    { ...streaming, 'content-length': '32000' }, { ...streaming, 'x-jex-stream': 'v2' },
    { ...streaming, 'content-encoding': 'gzip' }, { ...headers, 'transfer-encoding': 'chunked' }]) {
    assert.equal((await submit(handler(config, identify), { headers: fields })).status, 400)
  }
  let calls = 0
  const adapter = () => { calls++; return 'ok' }
  assert.equal((await pipe(handler(config, async () => null, adapter), Readable.from([seal(pcm)]))).status, 403)
  const run = handler(config, identify, adapter, () => 1)
  for (let i = 0; i < 3; i++) {
    assert.equal((await submit(run)).status, 200)
    assert.equal((await pipe(run, Readable.from([seal(pcm)]))).status, 200)
  }
  assert.equal((await pipe(run, Readable.from([seal(pcm)]))).status, 429)
  assert.equal(calls, 6)
})

test('cancel while recording closes the stream without upstream audio and releases the slot', async () => {
  const source = new PassThrough()
  const res = new EventEmitter()
  let calls = 0
  const run = handler(config, identify, () => { calls++; return 'bad' })
  const result = pipe(run, source, streaming, res)
  source.write(pcm)
  await new Promise(resolve => setImmediate(resolve))
  res.emit('close')
  await result
  assert.equal(source.destroyed, true)
  assert.equal(calls, 0)
  assert.equal((await submit(run, { method: 'GET', headers: {} })).status, 200)
})

test('idle uploads are cut off without proxy calls and release the shared slot', async () => {
  let count = 0
  const run = handler(config, identify, () => { count++; return 'no' }, Date.now, 25)
  const source = new PassThrough()
  source.write(pcm)
  const result = await pipe(run, source)
  assert.notEqual(result.status, 200)
  assert.equal(source.destroyed, true)
  assert.equal(count, 0)
  assert.equal((await submit(run, { method: 'GET', headers: {} })).status, 200)
})

const report = {
  attempt: 12345678, build: 202601010001, source: 'warmAuto', namedField: false, wantsStream: true,
  mode: 'stream', outcome: 'astra', http: 200, audioMs: 1480, decisionMs: 1124, resultMs: 1191, completed: true
}

function metrics(run, value = report, overrides = {}) {
  const body = Buffer.from(typeof value === 'string' ? value : JSON.stringify(value))
  const req = Object.assign(Readable.from([body]), {
    url: '/v1/dictate/metrics', method: 'POST', socket: { remoteAddress: '100.64.0.2' },
    headers: { 'content-type': 'application/json', 'content-length': String(body.length), ...overrides }
  })
  const res = new EventEmitter()
  res.writeHead = status => { res.status = status }
  res.end = data => { res.body = data }
  return run(req, res).then(() => res)
}

test('only an authenticated phone may submit fixed-schema metrics and no report invokes inference', async () => {
  let calls = 0
  const events = []
  const run = id => handler(config, id, () => { calls++ }, Date.now, 5000, event => events.push(event))
  for (const id of [async () => null, async () => ({ Node: { StableID: 'first' }, UserProfile: { LoginName: 'other' } })]) {
    assert.equal((await metrics(run(id))).status, 403)
  }
  assert.equal(events.length, 0)
  const record = run(identify)
  assert.equal((await metrics(record)).status, 200)
  assert.equal(events[0].action, 'jex.dictation.phone')
  assert.deepEqual(events[0].metadata, report)
  assert.equal(events[0].duration_ms, report.resultMs)
  assert.equal(events[0].success, true)
  assert.equal((await metrics(record, { ...report, namedField: undefined, source: 'app', outcome: 'timedOut', http: 0 })).status, 200)
  assert.equal(events[1].error, 'timedOut')
  assert.equal(events[1].success, false)
  assert.equal((await metrics(record, { ...report, completed: false })).status, 200)
  assert.equal(events[2].error, 'no_result')
  assert.equal(calls, 0)
})

test('unknown fields, arbitrary strings, oversized or malformed reports are never recorded', async () => {
  const events = []
  const make = () => handler(config, identify, () => assert.fail(), Date.now, 5000, e => events.push(e))
  for (const value of ['{}', 'null', '[]', '{', 'x'.repeat(513), ...[
    { text: 'sentinel' }, { outcome: 'sentinel' }, { source: 'sentinel' }, { mode: 'sentinel' }, { attempt: '123' },
    { namedField: 'sentinel' }, { wantsStream: 1 }, { completed: null }, { http: 999 }, { build: -1 },
    { decisionMs: 5000 }, { audioMs: -0.1 }, { attempt: 2 ** 32 }, { resultMs: 600001 }, { outcome: 'incognito' }
  ].map(fields => ({ ...report, ...fields }))]) {
    assert.equal((await metrics(make(), value)).status, 400)
  }
  for (const fields of [{ 'content-length': '20' }, { 'transfer-encoding': 'chunked' }, { 'content-encoding': 'gzip' },
    { 'content-type': 'application/octet-stream' }, { 'x-jex-stream': 'pcm16-v1' }]) {
    assert.equal((await metrics(make(), report, fields)).status, 400)
  }
  assert.equal(events.length, 0)
})

test('report budget and pending report are independent of dictation slots, and logging failures are harmless', async () => {
  let calls = 0
  let time = 0
  const run = handler(config, identify, () => { calls++; return 'ok' }, () => time, 5000, () => { throw Error() })
  const pending = metrics(run)
  assert.equal((await metrics(run)).status, 429)
  assert.equal((await submit(run)).status, 200)
  assert.equal((await pending).status, 200)
  for (let index = 1; index < 12; index++) assert.equal((await metrics(run)).status, 200)
  assert.equal((await metrics(run)).status, 429)
  for (let index = 1; index < 6; index++) assert.equal((await submit(run)).status, 200)
  assert.equal((await submit(run)).status, 429)
  assert.equal(calls, 6)
  time = 60000
  assert.equal((await metrics(run)).status, 200)
})

test('relay timing matches the phone attempt with no identity, input, transcript or exception detail', async () => {
  let time = 0
  const events = []
  const run = handler(config, async () => { time += 5; return identify() }, () => {
    time += 1500
    if (events.length) throw Error('private failure')
    return 'private text'
  }, () => time, 5000, e => events.push(e))
  const fields = { ...headers, 'x-jex-attempt': String(report.attempt), 'x-extra': 'private header' }
  assert.equal((await submit(run, { headers: fields })).status, 200)
  assert.equal(events[0].action, 'jex.dictation.relay')
  assert.deepEqual(events[0].metadata, { attempt: report.attempt, route: 'clip', http: 200,
    identifyMs: 5, uploadMs: 0, upstreamMs: 1500 })
  assert.equal(events[0].duration_ms, 1505)
  assert.equal((await pipe(run, Readable.from([seal(pcm)]), { ...streaming, 'x-jex-attempt': 'private' })).status, 502)
  assert.equal(events[1].metadata.attempt, undefined)
  assert.equal(events[1].metadata.route, 'stream')
  assert.equal(events[1].error, 'upstream')
  assert.equal(events[1].success, false)
  assert.doesNotMatch(JSON.stringify(events), /private|first|100\.64|example|test-only/)
  for (let n = 0; n < 60; n++) await submit(run, { method: 'GET', headers: {} })
  assert.equal(events.length, 48)
})
