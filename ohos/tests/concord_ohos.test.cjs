// Contract & unit checks for the Concord + native EasyTier HarmonyOS architecture.
// Runs against the actual ArkTS sources with HarmonyOS APIs mocked.
// Usage: node ohos/tests/concord_ohos.test.cjs
const assert = require('node:assert/strict')
const { execFileSync } = require('node:child_process')
const fs = require('node:fs')
const path = require('node:path')
const vm = require('node:vm')
const { stripTypeScriptTypes } = require('node:module')

const repoRoot = path.resolve(__dirname, '../..')
const etsRoot = path.join(repoRoot, 'ohos/entry/src/main/ets')

function readEts(rel) {
  return fs.readFileSync(path.join(etsRoot, rel), 'utf8')
}

function loadVpnCardManager() {
  const files = new Map()
  let writeCount = 0
  let renameCount = 0
  const updates = []
  let token = 0

  const context = vm.createContext({
    rpc: { RemoteObject: class {}, MessageSequence: class {} },
    fs: {
      OpenMode: { CREATE: 1, WRITE_ONLY: 2, TRUNC: 4 },
      readTextSync(name) {
        if (!files.has(name)) throw Error('missing')
        return files.get(name)
      },
      openSync(name) {
        return { fd: name }
      },
      writeSync(fd, value) {
        writeCount += 1
        files.set(fd, value)
      },
      closeSync() {},
      renameSync(from, to) {
        renameCount += 1
        files.set(to, files.get(from))
        files.delete(from)
      },
    },
    formBindingData: { createFormBindingData: (data) => data },
    formProvider: {
      updateForm(id, data) {
        updates.push({ id, data })
        return Promise.resolve()
      },
    },
    util: { generateRandomUUID: () => `token-${++token}` },
    console,
  })

  let source = readEts('managers/VpnCardManager.ets')
  source = source.replace(/^import[\s\S]*?from\s+['"][^'"]+['"];?[^\S\r\n]*\r?\n/gm, '')
  source = source.replace(/\bexport default /g, '').replace(/\bexport /g, '')
  vm.runInContext(stripTypeScriptTypes(source, { mode: 'transform' }), context, {
    filename: 'managers/VpnCardManager.ets',
  })
  vm.runInContext('globalThis.VpnCardManager = VpnCardManager', context)

  return {
    VpnCardManager: context.VpnCardManager,
    get writeCount() { return writeCount },
    get renameCount() { return renameCount },
    resetCounters() {
      writeCount = 0
      renameCount = 0
      updates.length = 0
    },
    updates,
  }
}

function testVpnCardDeduplication() {
  const harness = loadVpnCardManager()
  const manager = new harness.VpnCardManager({ filesDir: '/private/files' })
  manager.register('10001')
  manager.updateSummary('Profile A', true)
  manager.setReady(true)
  manager.publish('connected')
  manager.setEasyTierStatus('ready')

  harness.resetCounters()
  // Repeating identical values must perform zero disk writes and zero FormKit IPC.
  manager.setEasyTierStatus('ready')
  manager.setEasyTierStatus('ready')
  manager.updateSummary('Profile A', true)
  manager.publish('connected')
  assert.equal(harness.writeCount, 0, 'duplicate card updates must not rewrite summary file')
  assert.equal(harness.renameCount, 0, 'duplicate card updates must not rename summary file')
  assert.equal(harness.updates.length, 0, 'duplicate card updates must not trigger formProvider.updateForm')

  // Real state changes must still persist and notify FormKit using boolean summary.easyTier.
  manager.setEasyTierStatus('unavailable')
  assert.ok(harness.writeCount > 0, 'real easyTierStatus change must persist summary')
  assert.equal(harness.updates.length, 1, 'real easyTierStatus change must update registered card')
  assert.equal(harness.updates[0].data.easyTierStatus, 'unavailable')

  harness.resetCounters()
  manager.publish('stopped')
  assert.ok(harness.writeCount > 0, 'real vpnStatus change must persist summary')
  assert.equal(harness.updates.length, 1, 'real vpnStatus change must update registered card')
  assert.equal(harness.updates[0].data.vpnStatus, 'stopped')
}

function testNativeEasyTierNoLegacyGlue() {
  // Removed legacy ArkTS EasyTier HAR wrapper files must not return.
  assert.equal(
    fs.existsSync(path.join(etsRoot, 'managers/EasyTierManager.ets')),
    false,
    'legacy EasyTierManager.ets must be removed after switching to native libconcord_easytier.so',
  )
  assert.equal(
    fs.existsSync(path.join(etsRoot, 'models/EasyTierTypes.ets')),
    false,
    'legacy EasyTierTypes.ets must be removed after switching to native libconcord_easytier.so',
  )

  const ohPkg = fs.readFileSync(path.join(repoRoot, 'ohos/entry/oh-package.json5'), 'utf8')
  assert.ok(!ohPkg.includes('easytier-ohrs'), 'oh-package.json5 must not depend on easytier-ohrs.har')

  const stateSrc = readEts('models/State.ets')
  assert.ok(!stateSrc.includes('networkSecret'), 'State.ets must not carry EasyTier networkSecret across IPC')
  assert.ok(!/class\s+EasyTierProps\b/.test(stateSrc), 'State.ets must remove legacy EasyTierProps class')
  assert.match(stateSrc, /easyTierEnabled/, 'VpnOptions in State.ets must expose boolean easyTierEnabled')

  const vpnSrc = readEts('extensionAbility/VpnExtAbility.ets')
  for (const forbidden of ['easytier-ohrs', 'EasyTierManager', 'EasyTierTypes', 'networkSecret', 'setTelemetryActive']) {
    assert.ok(!vpnSrc.includes(forbidden), `VpnExtAbility.ets must not contain legacy reference: ${forbidden}`)
  }

  const pluginSrc = readEts('plugins/ServicePlugin.ets')
  for (const forbidden of ['easytier-ohrs', 'EasyTierManager', 'networkSecret', 'setTelemetryActive']) {
    assert.ok(!pluginSrc.includes(forbidden), `ServicePlugin.ets must not contain legacy reference: ${forbidden}`)
  }
}

function testVpnExtAbilityConcordContract() {
  const src = readEts('extensionAbility/VpnExtAbility.ets')

  // One-shot concord_listen guard: stopListen must only appear inside onDestroy cleanup.
  assert.match(src, /startListen\s*\(/, 'VpnExtAbility must call startListen')
  assert.match(src, /stopListen\s*\(/, 'VpnExtAbility must call stopListen on destroy')
  const stopListenMatches = src.match(/stopListen\s*\(/g) ?? []
  assert.equal(stopListenMatches.length, 1, 'stopListen is irreversible and should only be invoked once (in onDestroy)')

  // Unified RPCType enum contract shared with EntryAbility (setTelemetryActive retired).
  for (const [name, value] of [
    ['initCore', 0],
    ['startService', 1],
    ['stopService', 2],
    ['getRunTime', 3],
    ['quickSetup', 4],
    ['setScreenState', 6],
    ['syncState', 7],
    ['setEventListener', 8],
  ]) {
    assert.match(src, new RegExp(`${name}\\s*=\\s*${value}\\b`), `RPCType.${name} must equal ${value}`)
  }

  // VpnConfig hygiene for HarmonyOS 7 + Concord.
  assert.match(src, /isInternal\s*:\s*true/, 'VpnConfig must set isInternal: true')
  assert.match(src, /isBlocking\s*:\s*!.*allowBypass/, 'VpnConfig must set isBlocking: !allowBypass')
  assert.match(src, /trim\s*\(/, 'VpnConfig app package lists must trim entries')
  assert.match(src, /new\s+Set\s*[<(]/, 'VpnConfig app package lists must deduplicate entries')
  assert.match(src, /easyTierEnabled/, 'VpnExtAbility must read lightweight boolean easyTierEnabled')

  // Host protection fast path.
  assert.match(src, /protectProcessNet/, 'VpnExtAbility should attempt protectProcessNet() fast path')
}

function testPowerAndNotificationContracts() {
  const power = readEts('managers/PowerManager.ets')
  assert.match(power, /SCREEN_OFF/, 'PowerManager must subscribe to SCREEN_OFF')
  assert.match(power, /SCREEN_ON/, 'PowerManager must subscribe to SCREEN_ON')
  assert.match(power, /DEVICE_IDLE_MODE_CHANGED/, 'PowerManager must subscribe to DEVICE_IDLE_MODE_CHANGED')

  const notif = readEts('managers/NotificationManager.ets')
  assert.ok(
    !/TASK_KEEPING/.test(notif),
    'NotificationManager must not hold TASK_KEEPING on the main Flutter UI process',
  )
}

function testPrismUiPatchScript() {
  const scriptPath = path.join(repoRoot, '.github/patch-prism-ui-ohos.cjs')
  if (!fs.existsSync(scriptPath)) {
    console.log('SKIP: .github/patch-prism-ui-ohos.cjs not present yet')
    return
  }
  const output = execFileSync(process.execPath, [scriptPath, '--check'], {
    cwd: repoRoot,
    encoding: 'utf8',
    stdio: 'pipe',
  })
  assert.ok(output.length >= 0)
}

function main() {
  const checks = [
    ['VpnCardManager deduplication', testVpnCardDeduplication],
    ['Native EasyTier cleanup (no legacy HAR/secret glue)', testNativeEasyTierNoLegacyGlue],
    ['VpnExtAbility Concord contract', testVpnExtAbilityConcordContract],
    ['PowerManager & NotificationManager contracts', testPowerAndNotificationContracts],
    ['patch-prism-ui-ohos.cjs --check', testPrismUiPatchScript],
  ]

  let failed = 0
  for (const [name, fn] of checks) {
    try {
      fn()
      console.log(`PASS: ${name}`)
    } catch (error) {
      failed += 1
      console.error(`FAIL: ${name}\n  ${error.message}`)
    }
  }
  if (failed > 0) {
    process.exitCode = 1
  } else {
    console.log('All Concord OHOS contract checks passed.')
  }
}

main()
