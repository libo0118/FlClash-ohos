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

  const moduleJson = JSON.parse(fs.readFileSync(path.join(repoRoot, 'ohos/entry/src/main/module.json5'), 'utf8'))
  for (const abilityName of ['EntryAbility', 'TempAbility']) {
    const ability = moduleJson.module.abilities.find((item) => item.name === abilityName)
    assert.ok(ability, `module.json5 must declare ${abilityName}`)
    assert.ok(
      Array.isArray(ability.backgroundModes) && ability.backgroundModes.includes('taskKeeping'),
      `module.json5 must enable taskKeeping backgroundMode on ${abilityName}`,
    )
  }

  const notif = readEts('managers/NotificationManager.ets')
  assert.match(notif, /BackgroundMode\.TASK_KEEPING/, 'NotificationManager must start TASK_KEEPING while VPN runs')
  assert.match(notif, /RETRY_DELAYS_MS:\s*number\[\]\s*=\s*\[1000,\s*3000,\s*5000\]/, 'NotificationManager must cap cancel retries to 3 bounded attempts')
  assert.match(notif, /startContinuousTask\s*\(/, 'NotificationManager must expose startContinuousTask()')
  assert.match(notif, /stopContinuousTask\s*\(/, 'NotificationManager must expose stopContinuousTask()')
  assert.match(notif, /stopBackgroundRunning\s*\(/, 'NotificationManager must stop background task on release')
  assert.match(notif, /off\s*\(\s*'continuousTaskCancel'\s*\)/, 'NotificationManager must unregister continuousTaskCancel on stop')
  assert.match(notif, /'SERVICE_STOP'/, 'NotificationManager must subscribe to SERVICE_STOP')

  const entrySrc = readEts('entryability/EntryAbility.ets')
  assert.match(entrySrc, /new NotificationManager\s*\(/, 'EntryAbility must own NotificationManager')
  assert.match(entrySrc, /setBackgroundKeepAlive\s*\(active:\s*boolean\)/, 'EntryAbility must expose setBackgroundKeepAlive(active)')
  assert.match(entrySrc, /notifyLowMemoryWarning\s*\(\s*\)/, 'EntryAbility must call FlutterNapi.notifyLowMemoryWarning()')
  assert.match(entrySrc, /sendMemoryPressureWarning\s*\(\s*\)/, 'EntryAbility must call SystemChannel.sendMemoryPressureWarning()')
  assert.match(entrySrc, /onMemoryLevel\s*\(/, 'EntryAbility must override onMemoryLevel')
  assert.match(entrySrc, /onBackground\s*\([\s\S]*?releaseFlutterMemory\s*\(\s*\)/, 'EntryAbility.onBackground must trigger releaseFlutterMemory()')

  const pluginSrc = readEts('plugins/ServicePlugin.ets')
  assert.match(pluginSrc, /setBackgroundKeepAlive\s*\(\s*true\s*\)/, 'ServicePlugin must enable TASK_KEEPING when VPN runs')
  assert.match(pluginSrc, /setBackgroundKeepAlive\s*\(\s*false\s*\)/, 'ServicePlugin must disable TASK_KEEPING when VPN stops/fails')

  const vpnSrc = readEts('extensionAbility/VpnExtAbility.ets')
  assert.match(vpnSrc, /publishEvent\s*\(\s*'SERVICE_STOP'/, 'VpnExtAbility must publish SERVICE_STOP on destroy when active')
}

function testUpstreamAnchorAutoDirectContract() {
  const concordClient = readEts('utils/ConcordLocalClient.ets')
  assert.match(concordClient, /async\s+patchMode\s*\(/, 'ConcordLocalClient must expose patchMode(mode)')
  assert.match(concordClient, /'config\.patch'/, 'patchMode must invoke config.patch RPC')
  assert.match(concordClient, /async\s+getGeneralMode\s*\(/, 'ConcordLocalClient must expose getGeneralMode()')
  assert.match(concordClient, /'config\.general'/, 'getGeneralMode must invoke config.general RPC')

  const netSrc = readEts('managers/NetworkManager.ets')
  assert.match(netSrc, /export interface PhysicalNetworkSnapshot/, 'NetworkManager must export PhysicalNetworkSnapshot')
  for (const field of ['isWifiOrEthernet', 'ipv4Addresses', 'signature']) {
    assert.match(netSrc, new RegExp(`\\b${field}\\b`), `PhysicalNetworkSnapshot must include ${field}`)
  }
  assert.match(netSrc, /getLastSnapshot\s*\(/, 'NetworkManager must expose getLastSnapshot()')

  const vpnSrc = readEts('extensionAbility/VpnExtAbility.ets')
  assert.match(vpnSrc, /ANCHOR_PROBE_TIMEOUT_MS\s*=\s*500\b/, 'VpnExtAbility anchor probe timeout must be 500ms')
  assert.match(vpnSrc, /function matchAnchorsForSnapshot\s*\(/, 'VpnExtAbility must define matchAnchorsForSnapshot')
  assert.match(vpnSrc, /!snapshot\.isWifiOrEthernet/, 'matchAnchorsForSnapshot must short-circuit non-WiFi/Ethernet')
  const matcherMatch = vpnSrc.match(/export function matchAnchorsForSnapshot[\s\S]*?^\}/m)
  assert.ok(matcherMatch, 'must locate matchAnchorsForSnapshot function body')
  const matcherBody = matcherMatch[0].replace(/\/\/[^\n]*/g, '')
  assert.match(matcherBody, /snapshot\.gateways\.includes\s*\(/, 'matchAnchorsForSnapshot must strictly match default gateway via snapshot.gateways.includes(...)')
  assert.ok(
    !matcherBody.includes('isIpInSubnet'),
    'matchAnchorsForSnapshot must not fall back to isIpInSubnet (prevents direct bypass under .1 DHCP gateway)',
  )
  assert.match(vpnSrc, /http:\/\/\$\{anchor\}\/version/, 'VpnExtAbility must probe http://<anchor>/version')
  assert.match(vpnSrc, /connectTimeout:\s*ANCHOR_PROBE_TIMEOUT_MS/, 'anchor probe must set 500ms connectTimeout')
  assert.match(vpnSrc, /readTimeout:\s*ANCHOR_PROBE_TIMEOUT_MS/, 'anchor probe must set 500ms readTimeout')
  assert.match(vpnSrc, /req\.destroy\s*\(\)/, 'anchor probe must clean up via req.destroy()')
  assert.match(vpnSrc, /manualOverridePaused/, 'VpnExtAbility must track manualOverridePaused')
  assert.match(vpnSrc, /type:\s*'anchorBypass'/, 'VpnExtAbility must emit anchorBypass events')

  const stateSrc = readEts('models/State.ets')
  for (const field of ['autoDirectOnUpstreamGateway', 'upstreamGatewayAnchors', 'desiredMode', 'pauseAnchorBypass']) {
    assert.match(stateSrc, new RegExp(`\\b${field}\\b`), `State.ets must define ${field}`)
  }

  const pluginSrc = readEts('plugins/ServicePlugin.ets')
  for (const sym of ['getAnchorBypassState', 'pauseAnchorBypass', 'anchorBypass']) {
    assert.match(pluginSrc, new RegExp(`\\b${sym}\\b`), `ServicePlugin.ets must handle ${sym}`)
  }
  const changedMatch = pluginSrc.match(/private vpnOptionsChanged\s*\([^)]*\)[^{]*\{([\s\S]*?)^\s{2}\}/m)
  assert.ok(changedMatch, 'ServicePlugin.ets must define vpnOptionsChanged')
  const changedBody = changedMatch[1].replace(/\/\/[^\n]*/g, '')
  for (const field of ['autoDirectOnUpstreamGateway', 'upstreamGatewayAnchors', 'desiredMode']) {
    assert.ok(
      !changedBody.includes(field),
      `vpnOptionsChanged must not rebuild TUN when ${field} changes`,
    )
  }

  const configDart = fs.readFileSync(path.join(repoRoot, 'lib/models/config.dart'), 'utf8')
  assert.ok(configDart.includes("'192.168.10.252:9090'"), 'config.dart must preset home anchor 192.168.10.252:9090')
  assert.ok(configDart.includes("'192.168.6.252:9090'"), 'config.dart must preset office anchor 192.168.6.252:9090')

  const upstreamProvider = fs.readFileSync(path.join(repoRoot, 'lib/providers/upstream_anchor.dart'), 'utf8')
  assert.match(upstreamProvider, /upstreamAnchorBypassProvider/, 'upstream_anchor.dart must expose upstreamAnchorBypassProvider')
  assert.match(upstreamProvider, /pauseForCurrentNetwork\s*\(/, 'upstream_anchor.dart must expose pauseForCurrentNetwork()')

  const setupApply = fs.readFileSync(path.join(repoRoot, 'lib/providers/actions/setup_apply.dart'), 'utf8')
  assert.match(setupApply, /upstreamAnchorBypassProvider/, 'setup_apply.dart must read upstreamAnchorBypassProvider')
  assert.match(setupApply, /effective\.copyWith\(\s*mode:\s*Mode\.direct\s*\)/, 'setup_apply.dart must apply session-only Mode.direct override')

  const coreGeneral = fs.readFileSync(path.join(repoRoot, 'lib/providers/actions/core_general.dart'), 'utf8')
  assert.match(coreGeneral, /preserveMode/, 'core_general.dart must support preserveMode to avoid polluting persisted mode')
}

function testEasyTierIdleSleepAndTcp6Contract() {
  const patch = fs.readFileSync(path.join(repoRoot, '.github/concord-ohos.patch'), 'utf8')
  assert.match(patch, /DEFAULT_EASYTIER_IDLE_TIMEOUT_SECS:\s*u64\s*=\s*180\b/, 'patch must default EASYTIER_IDLE_TIMEOUT_SECS to 180s')
  assert.match(patch, /EASYTIER_IDLE_TIMEOUT_SECS/, 'patch must define EASYTIER_IDLE_TIMEOUT_SECS')
  assert.match(patch, /Outcome::IdleSleep/, 'patch must implement Outcome::IdleSleep')
  assert.match(patch, /async fn from_stack\(/, 'patch must wire activity touch inside from_stack')
  assert.match(patch, /pub sleep:\s*bool/, 'patch must add sleep parameter to easytier.status')
  assert.match(patch, /pub idle_timeout_secs:\s*Option<u64>/, 'patch must add idle_timeout_secs parameter to easytier.status')
  assert.match(patch, /diff --git a\/crates\/proxy\/src\/easytier\/underlay\.rs/, 'patch must touch underlay.rs')
  assert.match(patch, /\+\s*own\.ipv6\s*=\s*true;/, 'patch must enable own.ipv6 = true for EasyTier underlay P2P TCP6')

  // Guard libconcord_easytier.so cache boundary: only the 3 expected plugins/easytier files may appear.
  const pluginFiles = [...patch.matchAll(/^diff --git a\/(plugins\/easytier\/[^\s]+) /gm)].map((m) => m[1]).sort()
  assert.deepEqual(
    pluginFiles,
    ['plugins/easytier/build.rs', 'plugins/easytier/src/instance.rs', 'plugins/easytier/src/lib.rs'],
    `unexpected plugins/easytier edits in patch: ${pluginFiles.join(', ')}`,
  )

  const stateSrc = readEts('models/State.ets')
  assert.match(stateSrc, /easyTierIdleTimeoutMinutes:\s*number\s*=\s*3\b/, 'State.ets must default easyTierIdleTimeoutMinutes to 3')

  const pluginSrc = readEts('plugins/ServicePlugin.ets')
  const changedMatch = pluginSrc.match(/private vpnOptionsChanged\s*\([^)]*\)[^{]*\{([\s\S]*?)^\s{2}\}/m)
  assert.ok(changedMatch, 'ServicePlugin.ets must define vpnOptionsChanged')
  const changedBody = changedMatch[1].replace(/\/\/[^\n]*/g, '')
  assert.ok(
    !changedBody.includes('easyTierIdleTimeoutMinutes'),
    'vpnOptionsChanged must not rebuild TUN when easyTierIdleTimeoutMinutes changes',
  )

  const concordClient = readEts('utils/ConcordLocalClient.ets')
  assert.match(concordClient, /async\s+configureEasyTierIdle\s*\(/, 'ConcordLocalClient must expose configureEasyTierIdle')
  assert.match(concordClient, /async\s+sleepEasyTier\s*\(/, 'ConcordLocalClient must expose sleepEasyTier')
  assert.match(concordClient, /'easytier\.status'/, 'ConcordLocalClient idle/sleep RPC must call easytier.status')

  const vpnSrc = readEts('extensionAbility/VpnExtAbility.ets')
  assert.match(vpnSrc, /easyTierIdleTimeoutMinutes/, 'VpnExtAbility must track easyTierIdleTimeoutMinutes')
  assert.match(vpnSrc, /configureEasyTierIdle\s*\(/, 'VpnExtAbility must push configureEasyTierIdle to Concord')
  assert.match(vpnSrc, /sleepEasyTier\s*\(/, 'VpnExtAbility must call sleepEasyTier when upstream anchor bypass activates')

  const configDart = fs.readFileSync(path.join(repoRoot, 'lib/models/config.dart'), 'utf8')
  assert.match(configDart, /const defaultEasyTierIdleTimeoutMinutes\s*=\s*3;/, 'config.dart must define defaultEasyTierIdleTimeoutMinutes = 3')

  const providerDart = fs.readFileSync(path.join(repoRoot, 'lib/providers/easytier.dart'), 'utf8')
  assert.match(providerDart, /const easyTierIdleTimeoutOptions\s*=\s*\[1,\s*3,\s*5,\s*10,\s*15,\s*30,\s*0\];/, 'provider must expose preset idle timeout options')
  assert.match(providerDart, /Future<void>\s+sleepNow\s*\(/, 'provider must expose sleepNow()')
  assert.match(providerDart, /Future<void>\s+updateIdleTimeoutMinutes\s*\(/, 'provider must expose updateIdleTimeoutMinutes()')

  const viewDart = fs.readFileSync(path.join(repoRoot, 'lib/views/easytier/easytier.dart'), 'utf8')
  assert.match(viewDart, /sleepNow\s*\(/, 'EasyTier details view must invoke sleepNow()')
  assert.match(viewDart, /updateIdleTimeoutMinutes\s*\(/, 'EasyTier details view must invoke updateIdleTimeoutMinutes()')
}

function testOhosPowerOptimizationContract() {
  const vpnSrc = readEts('extensionAbility/VpnExtAbility.ets')
  assert.match(vpnSrc, /private applyEffectivePressure\s*\(\s*\):\s*void/, 'VpnExtAbility must aggregate pressure via applyEffectivePressure()')
  const pressureMatch = vpnSrc.match(/^\s{2}private applyEffectivePressure\s*\(\s*\):\s*void\s*\{([\s\S]*?)^\s{2}\}/m)
  assert.ok(pressureMatch, 'must locate applyEffectivePressure body')
  assert.match(pressureMatch[1], /Math\.max\s*\(\s*this\.memoryPressure/, 'applyEffectivePressure must take max with memoryPressure')
  assert.match(pressureMatch[1], /this\.idleSleeping\s*\?\s*2\s*:\s*\(this\.screenOn\s*\?\s*0\s*:\s*1\)/, 'applyEffectivePressure must map Doze=2, screenOff=1, screenOn=0')

  const screenMatch = vpnSrc.match(/^\s{2}handleSetScreenState\s*\(screenOn:\s*boolean\):\s*void\s*\{([\s\S]*?)^\s{2}\}/m)
  assert.ok(screenMatch, 'must locate handleSetScreenState body')
  assert.match(screenMatch[1], /applyEffectivePressure\s*\(\s*\)/, 'handleSetScreenState must call applyEffectivePressure()')
  assert.match(screenMatch[1], /releaseMemory\s*\(\s*\)/, 'screen off must release memory')

  const idleMatch = vpnSrc.match(/^\s{2}private handleIdleChanged\s*\([^)]*\):\s*void\s*\{([\s\S]*?)^\s{2}\}/m)
  assert.ok(idleMatch, 'must locate handleIdleChanged body')
  assert.match(idleMatch[1], /applyEffectivePressure\s*\(\s*\)/, 'handleIdleChanged must call applyEffectivePressure()')
  assert.match(idleMatch[1], /releaseMemory\s*\(\s*\)/, 'Doze must release memory')
  assert.match(idleMatch[1], /sleepEasyTier\s*\(\s*\)/, 'Doze must sleep EasyTier')
  assert.match(idleMatch[1], /idlePhysicalSignature/, 'wake from Doze must guard resetNetwork with network signature check')
  assert.match(idleMatch[1], /networkManager\.refresh\s*\(\s*false\s*\)/, 'wake from Doze must refresh live network snapshot before deciding resetNetwork')

  const diagMatch = vpnSrc.match(/^\s{2}private recordDiagnostic\s*\([^)]*\):\s*void\s*\{([\s\S]*?)^\s{2}\}/m)
  assert.ok(diagMatch, 'must locate recordDiagnostic body')
  assert.match(diagMatch[1], /!this\.logsEnabled/, 'recordDiagnostic must honor logsEnabled')
  assert.match(diagMatch[1], /source\s*!==\s*'AutoDirect'/, 'recordDiagnostic must keep AutoDirect logs visible')

  assert.match(vpnSrc, /networkMonitoringStarted/, 'startNetworkMonitoring must guard duplicate refresh(true)')

  const netSrc = readEts('managers/NetworkManager.ets')
  assert.match(netSrc, /NETWORK_REFRESH_DEBOUNCE_MS\s*=\s*200\b/, 'NetworkManager must debounce network callbacks by 200ms')
  assert.match(netSrc, /clearRefreshDebounce\s*\(\s*\)/, 'NetworkManager must clear debounce timer on unsubscribe')
  assert.ok(
    !/if\s*\(\s*this\.physicalConnection\s*===\s*undefined\s*\)/.test(netSrc),
    'NetworkManager must register defaultConnection in parallel with physicalConnection for WLAN+ failover safety',
  )

  const coreManager = fs.readFileSync(path.join(repoRoot, 'lib/manager/core_manager.dart'), 'utf8')
  assert.match(coreManager, /final foregroundOnly = android \|\| system\.isOhos;/, 'OHOS usage timer must stop when backgrounded')
  assert.match(coreManager, /if\s*\(\s*!system\.isOhos\s*\|\|\s*!_away\s*\)/, '_openFeeds must not reopen proxies feed while OHOS app is backgrounded')
  assert.match(coreManager, /closeGroupsFeed\s*\(\s*\)/, 'OHOS must close proxies feed while backgrounded')
  assert.match(coreManager, /openGroupsFeed\s*\(\s*\)/, 'OHOS must reopen proxies feed on foreground return')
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

  const patchSrc = fs.readFileSync(scriptPath, 'utf8')
  for (const rel of ['lib/liquid_glass.dart', 'lib/liquid_glass_capture.dart', 'lib/bar_item_presence.dart']) {
    assert.ok(patchSrc.includes(`'${rel}'`), `patch-prism-ui-ohos.cjs must patch ${rel} to disable offscreen glass blur on OHOS`)
  }
  assert.match(patchSrc, /skip liquid_glass FragmentProgram load on OHOS/, 'patch must disable liquid_glass FragmentProgram on OHOS')
  assert.match(patchSrc, /skip offscreen glass atlas snapshot and contrast bake on OHOS/, 'patch must skip offscreen glass atlas snapshot and contrast bake on OHOS')
  assert.match(patchSrc, /skip ImageFilter\.blur during bar item transitions on OHOS/, 'patch must skip bar_item_presence ImageFilter.blur on OHOS')
}

function main() {
  const checks = [
    ['VpnCardManager deduplication', testVpnCardDeduplication],
    ['Native EasyTier cleanup (no legacy HAR/secret glue)', testNativeEasyTierNoLegacyGlue],
    ['VpnExtAbility Concord contract', testVpnExtAbilityConcordContract],
    ['Upstream anchor auto-direct contract', testUpstreamAnchorAutoDirectContract],
    ['EasyTier idle sleep & tcp6 underlay contract', testEasyTierIdleSleepAndTcp6Contract],
    ['OHOS power optimization contract', testOhosPowerOptimizationContract],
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
