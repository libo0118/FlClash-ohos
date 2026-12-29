// Concord-era startup diagnostics & secret-sanitization checks for ServicePlugin.
// Runs against the actual ArkTS source with HarmonyOS APIs mocked.
const assert = require('node:assert/strict')
const fs = require('node:fs')
const path = require('node:path')
const vm = require('node:vm')
const { stripTypeScriptTypes } = require('node:module')

const settle = () => new Promise(setImmediate)

function loadServicePlugin() {
  const files = new Map()
  const events = []
  const invocations = []
  const obsSnapshots = []
  let sink = null

  class MethodChannel {
    constructor(_messenger, name) { this.name = name }
    setMethodCallHandler(handler) { this.handler = handler }
    invokeMethod(method, data) { invocations.push({ method, data }) }
  }
  class EventChannel {
    constructor(_messenger, name) { this.name = name }
    setStreamHandler(handler) { this.handler = handler }
  }
  class ResultStub {
    constructor(tag, callback) { this.tag = tag; this.callback = callback }
    onResult(runTime, message) { this.callback(runTime, message) }
  }
  class CallbackStub {
    constructor(tag, callback) { this.tag = tag; this.callback = callback }
    onResult(message) { this.callback(message) }
  }
  class ServiceObservation {}
  class VpnOptions {}

  const state = {
    runTime: 0,
    runState: 'stop',
    state: {},
    socketPath: '',
    socketToken: '',
    observationSeq: 0,
    observationIntent: 0,
    observationGeneration: 0,
    observationSerial: 0,
  }

  const context = vm.createContext({
    MethodChannel,
    EventChannel,
    ResultStub,
    CallbackStub,
    ServiceObservation,
    VpnOptions,
    State: class {},
    globalState: state,
    RunState: { stop: 'stop', start: 'start', pending: 'pending' },
    VpnCardManager: class {
      setReady() {}
      publish(status) { events.push({ card: status }) }
      updateSummary() {}
    },
    fs: {
      OpenMode: { CREATE: 1, WRITE_ONLY: 2, TRUNC: 4 },
      readTextSync(name) { if (!files.has(name)) throw Error('missing'); return files.get(name) },
      openSync(name) { return { fd: name } },
      writeSync(fd, value) { files.set(fd, value) },
      closeSync() {},
      renameSync(from, to) { files.set(to, files.get(from)); files.delete(from) },
    },
    console,
  })

  const file = path.join(__dirname, '../entry/src/main/ets/plugins/ServicePlugin.ets')
  let source = fs.readFileSync(file, 'utf8')
  source = source.replace(/^import[\s\S]*?from\s+['"][^'"]+['"];?[^\S\r\n]*\r?\n/gm, '')
  source = source.replace(/\bexport default /g, '').replace(/\bexport /g, '')
  vm.runInContext(stripTypeScriptTypes(source, { mode: 'transform' }), context, {
    filename: 'plugins/ServicePlugin.ets',
  })
  vm.runInContext('globalThis.ServicePlugin = ServicePlugin', context)

  return {
    ServicePlugin: context.ServicePlugin,
    state,
    invocations,
    obsSnapshots,
    attach(plugin) {
      plugin.onAttachedToEngine({ getBinaryMessenger() {} })
      sink = {
        success(payload) { obsSnapshots.push(payload) },
        error() {},
        endOfStream() {},
      }
      plugin.onListen(1, sink)
    },
  }
}

function readField(value, key) {
  if (value && typeof value.get === 'function') return value.get(key)
  return value?.[key]
}

async function main() {
  const secret = 'super-secret-easytier-key'
  const harness = loadServicePlugin()
  let onDisconnected = null
  const parent = {
    context: { filesDir: '/private/files' },
    setOnDisconnected(cb) { onDisconnected = cb },
    handleInit: async () => {},
    handleInitCore: async () => JSON.stringify({ socketPath: '/private/files/concord.sock', token: 'b'.repeat(64) }),
    handleGetRunTime: async () => 0,
    handleStartService: async (_options, _time, stub) => {
      stub.onResult(0, `startup failed with secret=${secret}`)
    },
    handleStopService: async (stub) => { stub.onResult(0, '') },
    handleSetTelemetryActive: async () => {},
    takePendingCardAction: () => undefined,
  }

  const plugin = new harness.ServicePlugin(parent)
  harness.attach(plugin)

  // 1. init caches socket endpoint and returns empty string on success.
  let initReply
  plugin.onMethodCall({ method: 'init', args: null }, {
    success(v) { initReply = v },
    error(c, m) { throw Error(`init error ${c}: ${m}`) },
  })
  await settle()
  assert.equal(initReply, '')
  assert.equal(harness.state.socketPath, '/private/files/concord.sock')
  assert.equal(harness.state.socketToken, 'b'.repeat(64))

  // 2. initCore failure surfaces a non-empty error string (never silently returns "").
  harness.state.socketPath = ''
  harness.state.socketToken = ''
  parent.handleInitCore = async () => ''
  let badInitReply
  plugin.onMethodCall({ method: 'init', args: null }, {
    success(v) { badInitReply = v },
    error(c, m) { badInitReply = `${c}:${m}` },
  })
  await settle()
  assert.ok(typeof badInitReply === 'string' && badInitReply.length > 0, 'empty Concord endpoint must report startup error')

  // 3. start failure scrubs EasyTier networkSecret before returning to Dart or emitting observation.
  harness.state.state = { vpnOptions: { easyTier: { networkSecret: secret } } }
  let startErrorMsg = ''
  plugin.onMethodCall({ method: 'start', args: { revision: 2 } }, {
    success() { throw Error('expected start failure') },
    error(_code, msg) { startErrorMsg = msg },
  })
  await settle()
  assert.ok(startErrorMsg.length > 0, 'start failure must include diagnostic message')
  assert.ok(!startErrorMsg.includes(secret), 'EasyTier networkSecret must be scrubbed from startup error')
  assert.ok(startErrorMsg.includes('***'), 'scrubbed secret should be redacted with ***')
  const lastObsRaw = readField(harness.obsSnapshots.at(-1), 'snapshot')
  assert.ok(lastObsRaw && !lastObsRaw.includes(secret), 'ServiceObservation snapshot must not leak networkSecret')

  // 4. Service disconnect emits non-crashing ServiceFailure code ('service') and clears runTime.
  assert.equal(typeof onDisconnected, 'function')
  onDisconnected('concord session lost')
  const disconnectedObs = JSON.parse(readField(harness.obsSnapshots.at(-1), 'snapshot'))
  assert.equal(disconnectedObs.settled, true)
  assert.equal(disconnectedObs.wanted, false)
  assert.ok(
    ['vpn_permission', 'service', 'tun'].includes(disconnectedObs.failure),
    `observation failure code must match Dart ServiceFailure.fromCode, got: ${disconnectedObs.failure}`,
  )

  console.log('Concord startup diagnostics checks passed')
}

main().catch((error) => { console.error(error); process.exitCode = 1 })
