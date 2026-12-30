import {
  EventChannel,
  EventSink,
  FlutterPlugin,
  FlutterPluginBinding,
  MethodCall,
  MethodCallHandler,
  MethodChannel,
  MethodResult,
  StreamHandler,
} from '@ohos/flutter_ohos';
import { CallbackStub, ResultStub } from '../entryability/EntryAbility'
import { ServiceObservation, State, VpnOptions } from '../models/State'
import { globalState, RunState } from '../GlobalState';
import EntryAbility from '../entryability/EntryAbility';
import VpnCardManager from '../managers/VpnCardManager'
import { hilog } from '@kit.PerformanceAnalysisKit'

const HILOG_DOMAIN = 0x0001
const HILOG_TAG = 'FlClashService'

function logService(level: 'info' | 'warn' | 'error', message: string): void {
  const formatted = `[${HILOG_TAG}] ${message}`
  try {
    if (level === 'error') hilog.error(HILOG_DOMAIN, HILOG_TAG, '%{public}s', message)
    else if (level === 'warn') hilog.warn(HILOG_DOMAIN, HILOG_TAG, '%{public}s', message)
    else hilog.info(HILOG_DOMAIN, HILOG_TAG, '%{public}s', message)
  } catch (_) {
    if (level === 'error') console.error(formatted)
    else if (level === 'warn') console.warn(formatted)
    else console.info(formatted)
  }
}

function summarizeVpnAccess(options: VpnOptions | null | undefined): string {
  if (!options) return 'vpnOptions=null'
  const ac = options.accessControlProps
  if (!ac) return `enable=${options.enable} accessControl=null`
  const allowLen = Array.isArray(ac.acceptList) ? ac.acceptList.length : 0
  const denyLen = Array.isArray(ac.rejectList) ? ac.rejectList.length : 0
  return `enable=${options.enable} acEnable=${ac.enable} mode=${ac.mode} accept=${allowLen} reject=${denyLen} mtu=${options.mtu}`
}

function clampMessage(message: string): string {
  return (message ?? '').slice(0, 2400)
}

interface NativeLogPayload {
  LogLevel?: string
  Payload: string
}

interface AnchorBypassState {
  active: boolean
  anchor: string
}

interface EventEnvelopeBody {
  type?: string
  data?: Object
}

interface EventEnvelope {
  type?: string
  data?: Object
  arguments?: EventEnvelopeBody
}

interface SocketEndpoint {
  socketPath: string
  token: string
}

export default class ServicePlugin implements FlutterPlugin, MethodCallHandler, StreamHandler {
  private parent: EntryAbility
  private channel: MethodChannel | undefined
  private observationChannel: EventChannel | undefined
  private observationSink: EventSink | undefined
  private observationListenerId: number | undefined
  private lastSeenRevision: number = 0
  private dartSession: number = 0

  private cardReady: boolean = false
  private cardPending: boolean = false
  private queuedCardAction: boolean | undefined
  private cardStateRevision: number = 0
  private lastCardProfile: string | undefined
  private lastCardEasyTier: boolean | undefined
  private get cardManager(): VpnCardManager { return new VpnCardManager(this.parent.context) }

  private obsWanted: boolean = false
  private obsPaused: boolean = false
  private obsSettled: boolean = true
  private obsOwner: number | null = null
  private obsFailure: string | null = null
  private obsFailureMessage: string | null = null
  private obsFailedControl: number | null = null
  private obsFailedOperation: number | null = null
  private obsActiveOptions: VpnOptions | null = null
  private obsStartedAt: number = 0
  private lastAnchorBypass: AnchorBypassState = { active: false, anchor: '' }

  constructor(entryAbility: EntryAbility) {
    this.parent = entryAbility
  }

  getUniqueClassName(): string {
    return "ServicePlugin"
  }

  onAttachedToEngine(binding: FlutterPluginBinding): void {
    this.channel = new MethodChannel(binding.getBinaryMessenger(), "com.follow.clash/service")
    this.channel.setMethodCallHandler(this)
    this.observationChannel = new EventChannel(binding.getBinaryMessenger(), "com.follow.clash/service/observation")
    this.observationChannel.setStreamHandler(this)
  }

  onDetachedFromEngine(binding: FlutterPluginBinding): void {
    this.cardReady = false
    this.cardPending = false
    this.queuedCardAction = undefined
    ++this.cardStateRevision
    this.cardManager.setReady(false)
    this.cardManager.publish('unknown', false)
    this.observationSink = undefined
    this.observationListenerId = undefined
    this.observationChannel?.setStreamHandler(null)
    if (this.channel != null) {
      this.channel.setMethodCallHandler(null)
    }
    this.dartSession = 0
  }

  onListen(args: Object, events: EventSink): void {
    this.observationSink = events
    this.observationListenerId = typeof args === 'number' ? args : 1
    this.emitObservation()
    this.emitAnchorBypass()
  }

  onCancel(args: Object): void {
    if (args === undefined || args === null || args === this.observationListenerId) {
      this.observationSink = undefined
      this.observationListenerId = undefined
    }
  }

  onMethodCall(call: MethodCall, result: MethodResult): void {
    const rev = this.readNumberArg(call.args, 'revision')
    if (rev !== undefined && rev > this.lastSeenRevision) {
      this.lastSeenRevision = rev
    }

    switch (call.method) {
      case "init":
        this.handleInit(result)
        break
      case "getSocketEndpoint":
        this.handleGetSocketEndpoint(result)
        break
      case "session":
        this.dartSession = typeof call.args === 'number' ? call.args : 0
        result.success(null)
        break
      case "syncState":
        this.handleSyncState(call, result)
        break
      case "getAnchorBypassState":
        result.success(new Map<string, Object>([
          ['active', this.lastAnchorBypass.active],
          ['anchor', this.lastAnchorBypass.anchor],
        ]))
        break
      case "pauseAnchorBypass":
        this.handlePauseAnchorBypass(result)
        break
      case "restore":
        this.handleRestore(rev ?? 0, result)
        break
      case "claim":
        if (rev !== undefined) {
          globalState.observationIntent = rev
          this.obsOwner = rev
        }
        this.obsWanted = true
        this.obsSettled = false
        this.obsFailure = null
        this.obsFailureMessage = null
        this.emitObservation()
        result.success(0)
        break
      case "take":
        if (rev !== undefined) {
          globalState.observationIntent = rev
          this.obsOwner = rev
        }
        this.obsWanted = true
        this.obsPaused = false
        this.emitObservation()
        result.success(0)
        break
      case "pause":
        if (rev !== undefined) globalState.observationIntent = rev
        this.obsPaused = true
        this.obsSettled = true
        this.emitObservation()
        result.success(0)
        break
      case "resume":
        if (rev !== undefined) globalState.observationIntent = rev
        this.obsPaused = false
        this.obsSettled = true
        this.emitObservation()
        result.success(0)
        break
      case "rollback":
      case "stop":
        this.handleStop(rev ?? 0, result, typeof call.args === 'object' && call.args !== null)
        break
      case "restart":
        this.handleRestart(rev ?? 0, result)
        break
      case "start":
        this.handleStart(rev ?? 0, result, typeof call.args === 'object' && call.args !== null)
        break
      case "cancel":
        this.obsSettled = true
        this.emitObservation()
        result.success(null)
        break
      case "setUsageRecording":
      case "collectUsage":
      case "dropUsage":
      case "clearUsage":
        result.success(null)
        break
      case "listUsage":
        result.success([])
        break
      case "readUsage":
        result.error('USAGE_SPOOL', 'Usage spool unavailable on OHOS', null)
        break
      case "shutdown":
        this.handleShutdown(result)
        break
      case "getRunTime":
        this.handleGetRunTime(result)
        break
      case 'vpnCardReady':
        this.cardReady = call.args === true
        this.cardManager.setReady(this.cardReady)
        result.success(true)
        if (!this.cardReady) this.cardManager.publish('unknown', false)
        if (this.cardReady) {
          const parentPending = this.parent.takePendingCardAction()
          const pending = this.queuedCardAction ?? parentPending
          this.queuedCardAction = undefined
          if (pending !== undefined) this.requestCardAction(pending)
          else this.refreshCard()
        }
        break
      case 'vpnCardComplete':
        this.cardPending = false
        result.success(true)
        if (call.args === 'failed') this.cardManager.publish('failed')
        else if (call.args === 'openRequired') this.cardManager.publish('unknown', false)
        else this.refreshCard()
        break
      default:
        result.notImplemented()
        break
    }
  }

  private readNumberArg(args: Object | undefined, key: string): number | undefined {
    if (args === undefined || args === null) return undefined
    if (args instanceof Map) {
      const val = (args as Map<string, Object>).get(key)
      return typeof val === 'number' ? val : undefined
    }
    if (typeof args === 'object') {
      const val = (args as Record<string, Object>)[key]
      return typeof val === 'number' ? val : undefined
    }
    return undefined
  }

  private emitObservation(): void {
    if (!this.observationSink || this.observationListenerId === undefined) return
    const obs = new ServiceObservation()
    globalState.observationSeq += 1
    obs.seq = globalState.observationSeq
    obs.intent = globalState.observationIntent
    obs.wanted = this.obsWanted
    obs.paused = this.obsPaused
    obs.settled = this.obsSettled
    obs.owner = this.obsOwner
    obs.failure = this.obsFailure
    obs.failureMessage = this.obsFailureMessage
    obs.failedControl = this.obsFailedControl
    obs.failedOperation = this.obsFailedOperation
    if (globalState.runTime > 0 && this.obsActiveOptions !== null) {
      obs.run = { generation: globalState.observationGeneration, serial: globalState.observationSerial }
      obs.actual = { options: this.obsActiveOptions, startedAt: this.obsStartedAt || globalState.runTime }
    } else if (this.obsSettled && this.obsWanted && !this.obsPaused) {
      // Keep ServiceObservation invariant valid (settled && wanted && !paused => run != null)
      obs.wanted = false
    }
    try {
      this.observationSink.success(new Map<string, Object>([
        ['listener', this.observationListenerId],
        ['seen', this.lastSeenRevision],
        ['snapshot', JSON.stringify(obs)],
      ]))
    } catch (_) {}
  }

  queueCardAction(enable: boolean): void {
    if (this.cardReady) this.requestCardAction(enable)
    else if (this.queuedCardAction === undefined) this.queuedCardAction = enable
  }

  requestCardAction(enable: boolean): void {
    if (!this.cardReady || !this.channel) {
      this.cardManager.publish('unknown', false)
      return
    }
    if (this.cardPending || globalState.runState === RunState.pending) return
    this.cardPending = true
    ++this.cardStateRevision
    this.cardManager.publish(enable ? 'starting' : 'stopping')
    this.channel.invokeMethod('vpnCardToggle', enable)
  }

  refreshCard(): void {
    if (!this.cardReady) {
      this.cardManager.publish('unknown', false)
      return
    }
    if (this.cardPending || globalState.runState === RunState.pending) return
    const revision = this.cardStateRevision
    this.parent.handleGetRunTime().then((runTime: number) => {
      if (revision !== this.cardStateRevision) return
      globalState.runTime = runTime
      if (globalState.runState !== RunState.pending) {
        globalState.runState = runTime === 0 ? RunState.stop : RunState.start
        this.parent.setBackgroundKeepAlive(runTime !== 0)
        this.cardManager.publish(runTime === 0 ? 'stopped' : 'connected')
      }
    }).catch(() => { this.cardManager.publish('failed', false) })
  }

  private emitAnchorBypass(): void {
    this.channel?.invokeMethod('anchorBypass', JSON.stringify(this.lastAnchorBypass))
  }

  private handlePauseAnchorBypass(result: MethodResult): void {
    const current = globalState.state ?? new State()
    current.pauseAnchorBypass = true
    const payload = JSON.stringify(current)
    current.pauseAnchorBypass = false
    globalState.state = current
    this.lastAnchorBypass = { active: false, anchor: '' }
    this.emitAnchorBypass()
    this.parent.handleSyncState(payload).catch(() => {})
    result.success(null)
  }

  private handleEventPayload(raw: string): void {
    try {
      const parsed = JSON.parse(raw) as EventEnvelope
      const inner = parsed.arguments ?? parsed
      const type = inner.type ?? ''
      if (type === 'anchorBypass') {
        const data = inner.data as AnchorBypassState | undefined
        const active = data?.active === true
        const anchor = typeof data?.anchor === 'string' ? data.anchor : ''
        this.lastAnchorBypass = { active, anchor }
        this.emitAnchorBypass()
        return
      }
      if (type === 'nativeLog' || type === 'log') {
        this.channel?.invokeMethod('nativeLog', JSON.stringify(inner.data ?? parsed))
        return
      }
      if (type === 'serviceObservation') {
        this.emitObservation()
        return
      }
    } catch (_) {
      // Forward unparseable lines as diagnostic log for visibility.
      const fallback: NativeLogPayload = { Payload: raw }
      this.channel?.invokeMethod('nativeLog', JSON.stringify(fallback))
    }
  }

  private handleInit(result: MethodResult): void {
    const callbackStub = new CallbackStub("setEventListener", (data: string) => {
      this.handleEventPayload(data)
    })
    this.parent.setOnDisconnected((message: string) => {
      globalState.runTime = 0
      globalState.runState = RunState.stop
      globalState.socketPath = ''
      globalState.socketToken = ''
      this.obsWanted = false
      this.obsPaused = false
      this.obsSettled = true
      this.obsOwner = null
      this.obsActiveOptions = null
      this.obsStartedAt = 0
      this.obsFailure = 'service'
      this.obsFailureMessage = message
      this.lastAnchorBypass = { active: false, anchor: '' }
      this.parent.setBackgroundKeepAlive(false)
      ++this.cardStateRevision
      this.cardPending = false
      this.cardManager.publish('failed', false)
      this.emitObservation()
      this.emitAnchorBypass()
      const stoppedPayload = new Map<string, Object | null>([
        ['revision', this.lastSeenRevision],
        ['control', null],
      ])
      this.channel?.invokeMethod('stopped', stoppedPayload)
      const crashLog: NativeLogPayload = { LogLevel: 'error', Payload: message }
      this.channel?.invokeMethod('nativeLog', JSON.stringify(crashLog))
    })
    this.parent.handleInit(callbackStub).then(() => {
      return this.parent.handleInitCore()
    }).then((endpointJson: string) => {
      const endpoint = this.cacheEndpoint(endpointJson)
      if (endpoint === null) {
        result.success("Failed to initialize Concord local socket endpoint")
        return
      }
      result.success("")
    }).catch((err: Error) => {
      result.success(err.message ?? `${err}`)
    })
  }

  private cacheEndpoint(endpointJson: string): SocketEndpoint | null {
    if (!endpointJson || endpointJson.length === 0) return null
    try {
      const parsed = JSON.parse(endpointJson) as SocketEndpoint
      if (parsed.socketPath && parsed.token) {
        globalState.socketPath = parsed.socketPath
        globalState.socketToken = parsed.token
        return parsed
      }
    } catch (_) {}
    return null
  }

  private handleGetSocketEndpoint(result: MethodResult): void {
    if (globalState.socketPath.length > 0 && globalState.socketToken.length > 0) {
      result.success(new Map<string, Object>([
        ['socketPath', globalState.socketPath],
        ['token', globalState.socketToken],
      ]))
      return
    }
    this.parent.handleInitCore().then((endpointJson: string) => {
      const endpoint = this.cacheEndpoint(endpointJson)
      if (endpoint) {
        result.success(new Map<string, Object>([
          ['socketPath', endpoint.socketPath],
          ['token', endpoint.token],
        ]))
      } else {
        result.success(null)
      }
    }).catch(() => {
      result.success(null)
    })
  }

  private handleShutdown(result: MethodResult): void {
    this.parent.handleShutdown().finally(() => {
      globalState.runTime = 0
      globalState.runState = RunState.stop
      globalState.socketPath = ''
      globalState.socketToken = ''
      this.obsWanted = false
      this.obsSettled = true
      this.obsOwner = null
      this.obsActiveOptions = null
      this.obsStartedAt = 0
      this.lastAnchorBypass = { active: false, anchor: '' }
      this.parent.setBackgroundKeepAlive(false)
      ++this.cardStateRevision
      this.cardManager.publish('stopped')
      this.emitObservation()
      this.emitAnchorBypass()
      result.success(true)
    })
  }

  private handleSyncState(call: MethodCall, result: MethodResult): void {
    const raw = call.args as string
    let parsed: State
    try {
      parsed = JSON.parse(raw) as State
    } catch (_) {
      result.success("Invalid shared state")
      return
    }
    const previousOptions = globalState.state?.vpnOptions ?? null
    if ((parsed.vpnOptions === null || parsed.vpnOptions === undefined) && previousOptions !== null) {
      // Never wipe a valid cached VpnOptions with a transient loading snapshot.
      parsed.vpnOptions = previousOptions
    }
    globalState.state = parsed
    logService('info', `syncState: ${summarizeVpnAccess(parsed.vpnOptions)}`)
    const profileName = parsed.currentProfileName ?? 'FlClash'
    const easyTierEnable = parsed.vpnOptions?.easyTierEnabled === true
    if (this.lastCardProfile !== profileName || this.lastCardEasyTier !== easyTierEnable) {
      this.lastCardProfile = profileName
      this.lastCardEasyTier = easyTierEnable
      this.cardManager.updateSummary(profileName, easyTierEnable)
      if (globalState.runState !== RunState.pending) {
        globalState.runState = globalState.runTime === 0 ? RunState.stop : RunState.start
        this.cardManager.publish(globalState.runTime === 0 ? 'stopped' : 'connected')
      }
    }
    this.parent.handleSyncState(raw).catch(() => {})
    result.success("")
  }

  private vpnOptionsChanged(next: VpnOptions): boolean {
    if (this.obsActiveOptions === null) return true
    try {
      // Intentionally excludes desiredMode / autoDirectOnUpstreamGateway /
      // upstreamGatewayAnchors / easyTierIdleTimeoutMinutes because they apply
      // live via syncState without rebuilding the TUN interface.
      return JSON.stringify(this.obsActiveOptions.accessControlProps) !== JSON.stringify(next.accessControlProps) ||
        this.obsActiveOptions.enable !== next.enable ||
        this.obsActiveOptions.ipv6 !== next.ipv6 ||
        this.obsActiveOptions.mtu !== next.mtu ||
        this.obsActiveOptions.allowBypass !== next.allowBypass ||
        this.obsActiveOptions.dnsHijacking !== next.dnsHijacking ||
        (this.obsActiveOptions.easyTierEnabled === true) !== (next.easyTierEnabled === true)
    } catch (_) {
      return true
    }
  }

  private handleRestore(revision: number, result: MethodResult): void {
    if (revision > 0) globalState.observationIntent = revision
    this.parent.handleGetRunTime().then((runTime: number) => {
      globalState.runTime = runTime
      if (runTime > 0) {
        globalState.runState = RunState.start
        this.obsWanted = true
        this.obsPaused = false
        this.obsSettled = true
        this.obsStartedAt = runTime
        if (!this.obsActiveOptions) this.obsActiveOptions = globalState.state?.vpnOptions ?? new VpnOptions()
        this.parent.setBackgroundKeepAlive(true)
        this.emitObservation()
        result.success(runTime)
      } else {
        globalState.runState = RunState.stop
        this.obsWanted = false
        this.obsSettled = true
        this.obsActiveOptions = null
        this.obsStartedAt = 0
        this.parent.setBackgroundKeepAlive(false)
        this.emitObservation()
        result.success(null)
      }
    }).catch(() => {
      result.success(null)
    })
  }

  private handleStart(revision: number, result: MethodResult, v097Contract: boolean): void {
    if (revision > 0) {
      globalState.observationIntent = revision
      this.obsOwner = revision
    }
    const latestOptions = globalState.state?.vpnOptions ?? new VpnOptions()
    if (globalState.runState === RunState.start && this.vpnOptionsChanged(latestOptions)) {
      logService('info', `handleStart: options changed while running, restarting (${summarizeVpnAccess(latestOptions)})`)
      this.handleRestart(revision, result, v097Contract)
      return
    }
    if (globalState.runState === RunState.stop) {
      globalState.runState = RunState.pending
      this.obsWanted = true
      this.obsPaused = false
      this.obsSettled = false
      this.obsFailure = null
      this.obsFailureMessage = null
      ++this.cardStateRevision
      this.cardManager.publish('starting')
      this.emitObservation()
      const options = latestOptions
      logService('info', `handleStart: ${summarizeVpnAccess(options)}`)
      let completed = false
      const finish = (runTime: number, error: string): void => {
        if (completed) return
        completed = true
        const message = clampMessage(error)
        globalState.runTime = message ? 0 : runTime
        globalState.runState = globalState.runTime !== 0 ? RunState.start : RunState.stop
        this.obsSettled = true
        if (globalState.runTime !== 0) {
          globalState.observationSerial += 1
          this.obsActiveOptions = options
          this.obsStartedAt = globalState.runTime
          this.parent.setBackgroundKeepAlive(true)
        } else {
          this.obsWanted = false
          this.obsActiveOptions = null
          this.obsStartedAt = 0
          this.parent.setBackgroundKeepAlive(false)
          if (message) {
            this.obsFailure = 'service'
            this.obsFailureMessage = message
            this.obsFailedOperation = revision
            this.obsOwner = null
          }
        }
        ++this.cardStateRevision
        this.cardManager.publish(message ? 'failed' : globalState.runTime !== 0 ? 'connected' : 'stopped')
        this.emitObservation()
        if (message) {
          result.error('VPN_START_FAILED', message, null)
        } else {
          result.success(v097Contract ? null : runTime !== 0)
        }
      }
      const resultStub = new ResultStub("handleStart", finish)
      this.parent.handleStartService(options, globalState.runTime, resultStub).catch((error: Error) => {
        finish(0, `VPN 启动请求: ${error.message ?? error}`)
      })
      return
    }
    if (globalState.runState === RunState.start) {
      this.parent.setBackgroundKeepAlive(true)
    }
    result.success(v097Contract ? null : globalState.runState === RunState.start)
  }

  private handleStop(revision: number, result: MethodResult, v097Contract: boolean): void {
    if (revision > 0) globalState.observationIntent = revision
    this.obsOwner = null
    if (globalState.runState !== RunState.stop) {
      globalState.runState = RunState.pending
      this.obsWanted = false
      this.obsPaused = false
      this.obsSettled = false
      ++this.cardStateRevision
      this.cardManager.publish('stopping')
      this.emitObservation()
      let completed = false
      const finish = (runTime: number, error: string): void => {
        if (completed) return
        completed = true
        const message = clampMessage(error)
        globalState.runTime = runTime
        globalState.runState = runTime !== 0 ? RunState.start : RunState.stop
        this.obsSettled = true
        if (runTime === 0) {
          this.obsActiveOptions = null
          this.obsStartedAt = 0
          this.lastAnchorBypass = { active: false, anchor: '' }
          this.parent.setBackgroundKeepAlive(false)
        }
        ++this.cardStateRevision
        this.cardManager.publish(message ? 'failed' : runTime !== 0 ? 'connected' : 'stopped')
        this.emitObservation()
        this.emitAnchorBypass()
        const stoppedPayload = new Map<string, Object | null>([
          ['revision', revision],
          ['control', null],
        ])
        this.channel?.invokeMethod('stopped', stoppedPayload)
        if (message) {
          result.error('VPN_STOP_FAILED', message, null)
        } else {
          result.success(v097Contract ? 0 : runTime === 0)
        }
      }
      const resultStub = new ResultStub("handleStop", finish)
      this.parent.handleStopService(resultStub).catch((error: Error) => {
        finish(globalState.runTime, `VPN 停止请求: ${error.message ?? error}`)
      })
      return
    }
    this.obsWanted = false
    this.obsSettled = true
    this.obsActiveOptions = null
    this.obsStartedAt = 0
    this.parent.setBackgroundKeepAlive(false)
    this.emitObservation()
    result.success(v097Contract ? 0 : true)
  }

  private handleRestart(revision: number, result: MethodResult, respondNullOnSuccess: boolean = false): void {
    if (revision > 0) {
      globalState.observationIntent = revision
      this.obsOwner = revision
    }
    globalState.runState = RunState.pending
    this.obsWanted = true
    this.obsPaused = false
    this.obsSettled = false
    this.obsFailure = null
    this.obsFailureMessage = null
    ++this.cardStateRevision
    this.cardManager.publish('stopping')
    this.emitObservation()
    logService('info', `handleRestart: stopping before rebuild (rev=${revision})`)

    let stopCompleted = false
    const startAfterStop = (stopError: string): void => {
      if (stopCompleted) return
      stopCompleted = true
      if (stopError && stopError.length > 0) {
        logService('warn', `handleRestart: stop reported error before rebuild: ${stopError}`)
      }
      globalState.runTime = 0
      globalState.runState = RunState.pending
      this.cardManager.publish('starting')
      // Re-read the latest synced options after stop completes so rapid updates win.
      const options = globalState.state?.vpnOptions ?? new VpnOptions()
      logService('info', `handleRestart: starting with ${summarizeVpnAccess(options)}`)
      let startCompleted = false
      const finishStart = (runTime: number, error: string): void => {
        if (startCompleted) return
        startCompleted = true
        const message = clampMessage(error)
        globalState.runTime = message ? 0 : runTime
        globalState.runState = globalState.runTime !== 0 ? RunState.start : RunState.stop
        this.obsSettled = true
        if (globalState.runTime !== 0) {
          globalState.observationSerial += 1
          this.obsWanted = true
          this.obsActiveOptions = options
          this.obsStartedAt = globalState.runTime
          this.obsFailure = null
          this.obsFailureMessage = null
          this.parent.setBackgroundKeepAlive(true)
          logService('info', `handleRestart: rebuilt TUN ok (runTime=${globalState.runTime})`)
        } else {
          this.obsWanted = false
          this.obsOwner = null
          this.obsActiveOptions = null
          this.obsStartedAt = 0
          this.obsFailure = message ? 'service' : null
          this.obsFailureMessage = message || null
          this.parent.setBackgroundKeepAlive(false)
          logService('error', `handleRestart: rebuild failed: ${message}`)
        }
        ++this.cardStateRevision
        this.cardManager.publish(message ? 'failed' : globalState.runTime !== 0 ? 'connected' : 'stopped')
        this.emitObservation()
        if (respondNullOnSuccess) {
          if (message) result.error('VPN_START_FAILED', message, null)
          else result.success(null)
        } else {
          result.success(globalState.runTime !== 0 ? 0 : null)
        }
      }
      const startStub = new ResultStub("restartStart", finishStart)
      this.parent.handleStartService(options, 0, startStub).catch((error: Error) => {
        finishStart(0, `VPN 重启请求: ${error.message ?? error}`)
      })
    }

    const stopStub = new ResultStub("restartStop", (_runTime: number, error: string) => {
      startAfterStop(error)
    })
    this.parent.handleStopService(stopStub).catch((error: Error) => {
      startAfterStop(`${error.message ?? error}`)
    })
  }

  private handleGetRunTime(result: MethodResult): void {
    this.parent.handleGetRunTime().then((runTime: number) => {
      globalState.runTime = runTime
      if (globalState.runState !== RunState.pending) {
        globalState.runState = runTime === 0 ? RunState.stop : RunState.start
        this.parent.setBackgroundKeepAlive(runTime !== 0)
      }
    }).finally(() => {
      result.success(globalState.runTime)
    })
  }
}
