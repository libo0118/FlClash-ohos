import { vpnExtension, VpnExtensionAbility, connection, http } from '@kit.NetworkKit'
import { Want } from '@kit.AbilityKit'
import { rpc } from '@kit.IPCKit'
import { deviceInfo, BusinessError } from '@kit.BasicServicesKit'
import { util } from '@kit.ArkTS'
import AbilityConstant from '@ohos.app.ability.AbilityConstant'
import {
  startCore,
  startListen,
  stopListen,
  setPlatformHost,
  adoptTunFd,
} from 'core'
import { AccessControlMode, State, VpnOptions } from '../models/State'
import { ChunkedSender, ChunkedReader } from '../utils/Rpc'
import ConcordLocalClient from '../utils/ConcordLocalClient'
import PowerManager from '../managers/PowerManager'
import NetworkManager, { PhysicalNetworkSnapshot } from '../managers/NetworkManager'
import VpnCardManager from '../managers/VpnCardManager'
import { publishEvent } from '../utils/Event'

const IPV4_ADDRESS = '172.19.0.1/30'
const IPV6_ADDRESS = 'fdfe:dcba:9876::1/126'
const DNS = '172.19.0.2'
const DNS6 = 'fdfe:dcba:9876::2'
const NET_ANY = '0.0.0.0'
const NET_ANY6 = '::'
const DEFAULT_OHOS_MTU = 1400
const ANCHOR_PROBE_TIMEOUT_MS = 500
const ANCHOR_DEBOUNCE_MS = 300
const DEFAULT_EASYTIER_IDLE_TIMEOUT_MINUTES = 3

interface SocketEndpoint {
  socketPath: string
  token: string
}

interface DiagnosticLogRow {
  LogLevel: string
  Payload: string
  dateTime: string
}

interface DiagnosticEvent {
  type: string
  data: DiagnosticLogRow
}

interface DiagnosticMessage {
  method: string
  arguments: DiagnosticEvent
}

interface AnchorBypassPayload {
  active: boolean
  anchor: string
}

interface AnchorBypassEvent {
  type: string
  data: AnchorBypassPayload
}

interface AnchorBypassMessage {
  method: string
  arguments: AnchorBypassEvent
}

interface ParsedAnchor {
  host: string
  port: number
  normalized: string
}

interface SyncedSharedState {
  currentProfileName?: string
  openLogs?: boolean
  mode?: string
  pauseAnchorBypass?: boolean
  vpnOptions?: VpnOptions | null
}

function formatStageError(stage: string, error: Error | undefined): string {
  const detail = error?.message ?? String(error ?? '未知错误')
  return `${stage}: ${detail}`
}

function sanitizePackageList(packages: string[] | undefined): string[] {
  if (!Array.isArray(packages)) return []
  const cleaned = packages
    .map((item: string) => (typeof item === 'string' ? item.trim() : ''))
    .filter((item: string) => item.length > 0)
  return Array.from(new Set<string>(cleaned))
}

function normalizeMode(raw: string | undefined): string | null {
  if (typeof raw !== 'string') return null
  const mode = raw.trim().toLowerCase()
  if (mode === 'rule' || mode === 'global' || mode === 'direct') {
    return mode
  }
  return null
}

function sanitizeIdleTimeoutMinutes(raw: number | undefined): number {
  if (typeof raw !== 'number' || !Number.isFinite(raw) || raw < 0) {
    return DEFAULT_EASYTIER_IDLE_TIMEOUT_MINUTES
  }
  return Math.floor(raw)
}

function parseIpv4ToUint32(ip: string): number | null {
  const parts = ip.split('.')
  if (parts.length !== 4) return null
  let value = 0
  for (let i = 0; i < 4; i++) {
    const part = parts[i]
    if (part.length === 0 || part.length > 3) return null
    for (let j = 0; j < part.length; j++) {
      const code = part.charCodeAt(j)
      if (code < 48 || code > 57) return null
    }
    const octet = Number(part)
    if (octet < 0 || octet > 255) return null
    value = ((value << 8) | octet) >>> 0
  }
  return value
}

function parseAnchorHostPort(raw: string): ParsedAnchor | null {
  if (typeof raw !== 'string') return null
  let text = raw.trim()
  if (text.length === 0) return null
  if (text.startsWith('http://')) {
    text = text.slice(7)
  } else if (text.startsWith('https://')) {
    text = text.slice(8)
  }
  const slashIdx = text.indexOf('/')
  if (slashIdx >= 0) {
    text = text.slice(0, slashIdx)
  }
  const colonIdx = text.lastIndexOf(':')
  if (colonIdx <= 0 || colonIdx !== text.indexOf(':')) return null
  const host = text.slice(0, colonIdx).trim()
  const portText = text.slice(colonIdx + 1).trim()
  if (parseIpv4ToUint32(host) === null) return null
  if (portText.length === 0 || portText.length > 5) return null
  for (let i = 0; i < portText.length; i++) {
    const code = portText.charCodeAt(i)
    if (code < 48 || code > 57) return null
  }
  const port = Number(portText)
  if (!Number.isInteger(port) || port < 1 || port > 65535) return null
  return {
    host,
    port,
    normalized: `${host}:${port}`,
  }
}

function sanitizeAnchorList(anchors: string[] | undefined): string[] {
  if (!Array.isArray(anchors)) return []
  const cleaned: string[] = []
  const seen = new Set<string>()
  for (const item of anchors) {
    const parsed = parseAnchorHostPort(item)
    if (parsed !== null && !seen.has(parsed.normalized)) {
      seen.add(parsed.normalized)
      cleaned.push(parsed.normalized)
    }
  }
  return cleaned
}

function areStringArraysEqual(a: string[], b: string[]): boolean {
  if (a.length !== b.length) return false
  for (let i = 0; i < a.length; i++) {
    if (a[i] !== b[i]) return false
  }
  return true
}

export function matchAnchorsForSnapshot(
  anchors: string[],
  snapshot: PhysicalNetworkSnapshot,
): string[] {
  if (!snapshot.isWifiOrEthernet || anchors.length === 0 || snapshot.gateways.length === 0) {
    return []
  }
  const matched: string[] = []
  const seen = new Set<string>()
  for (const raw of anchors) {
    const parsed = parseAnchorHostPort(raw)
    if (parsed === null || seen.has(parsed.normalized)) continue
    if (snapshot.gateways.includes(parsed.host)) {
      seen.add(parsed.normalized)
      matched.push(parsed.normalized)
    }
  }
  return matched
}

export enum RPCType {
  initCore = 0,
  startService = 1,
  stopService = 2,
  getRunTime = 3,
  quickSetup = 4,
  setScreenState = 6,
  syncState = 7,
  setEventListener = 8,
}

export class ServiceStub extends rpc.RemoteObject {
  private parent: VpnExtAbility
  private reader: ChunkedReader = new ChunkedReader()

  constructor(descriptor: string, parent: VpnExtAbility) {
    super(descriptor)
    this.parent = parent
  }

  onRemoteMessageRequest(
    code: number,
    send: rpc.MessageSequence,
    reply: rpc.MessageSequence,
    _option: rpc.MessageOption,
  ): boolean | Promise<boolean> {
    if (code === RPCType.initCore) {
      this.parent.handleInitCore(reply)
      return true
    } else if (code === RPCType.startService) {
      const raw = this.reader.read(send)
      if (raw === null) return true
      const vpnOptions = JSON.parse(raw) as VpnOptions
      const runTime = send.readLong()
      const remote = send.readRemoteObject() as rpc.RemoteObject
      this.parent.handleStartService(vpnOptions, runTime, remote)
      return true
    } else if (code === RPCType.stopService) {
      const remote = send.readRemoteObject() as rpc.RemoteObject
      this.parent.handleStopService(remote)
      return true
    } else if (code === RPCType.getRunTime) {
      this.parent.handleGetRunTime(reply)
      return true
    } else if (code === RPCType.quickSetup) {
      const setupParams = this.reader.read(send)
      if (setupParams === null) return true
      const initParams = send.readString()
      const remote = send.readRemoteObject() as rpc.RemoteObject
      this.parent.handleQuickSetup(initParams, setupParams, remote)
      return true
    } else if (code === RPCType.setScreenState) {
      const screenOn = send.readBoolean()
      this.parent.handleSetScreenState(screenOn)
      return true
    } else if (code === RPCType.syncState) {
      const raw = this.reader.read(send)
      if (raw === null) return true
      this.parent.handleSyncState(raw)
      return true
    } else if (code === RPCType.setEventListener) {
      const remote = send.readRemoteObject() as rpc.RemoteObject
      this.parent.handleSetEventListener(remote)
      return true
    }
    return false
  }
}

export default class VpnExtAbility extends VpnExtensionAbility {
  private service: ServiceStub | undefined
  private vpnConnection: vpnExtension.VpnConnection | undefined
  private vpnId: string | undefined
  private powerManager: PowerManager | undefined
  private networkManager: NetworkManager | undefined
  private concord: ConcordLocalClient = new ConcordLocalClient()
  private listenEndpoint: SocketEndpoint | null = null
  private coreStarted: boolean = false
  private runTime: number = 0
  private sender: ChunkedSender = new ChunkedSender()
  private operation: Promise<void> = Promise.resolve()
  private startGeneration: number = 0
  private tunStarted: boolean = false
  private destroyed: boolean = false
  private diagnosticRemote: rpc.RemoteObject | undefined
  private diagnosticBacklog: string[] = []
  private diagnosticSending: boolean = false
  private eventListenerGeneration: number = 0
  private screenOn: boolean = true
  private idleSleeping: boolean = false
  private memoryPressure: number = 0
  private appliedPressure: number = -1
  private idlePhysicalSignature: string = ''
  private networkMonitoringStarted: boolean = false
  private logsEnabled: boolean = false
  private cachedState: State | null = null

  private autoDirectEnabled: boolean = true
  private upstreamAnchors: string[] = []
  private desiredUserMode: string = 'rule'
  private easyTierIdleTimeoutMinutes: number = DEFAULT_EASYTIER_IDLE_TIMEOUT_MINUTES
  private anchorBypassActive: boolean = false
  private anchorHitAddress: string = ''
  private manualOverridePaused: boolean = false
  private lastPhysicalSignature: string = ''
  private anchorProbeSeq: number = 0
  private anchorDebounceTimer: number = -1
  private latestAnchorMessage: string | undefined
  private deliveredAnchorMessage: string | undefined

  onCreate(_want: Want): void {
    this.vpnConnection = vpnExtension.createVpnConnection(this.context)
    this.powerManager = new PowerManager(
      (on: boolean) => {
        this.handleSetScreenState(on)
      },
      (sleeping: boolean) => {
        this.handleIdleChanged(sleeping)
      },
    )
    this.networkManager = new NetworkManager()
    if (this.ensureCoreListening() !== null) {
      this.startNetworkMonitoring()
    }
  }

  onDestroy(): void {
    new VpnCardManager(this.context).publish('stopped', false)
    if (this.tunStarted || this.runTime !== 0) {
      publishEvent('SERVICE_STOP', '').catch(() => {})
    }
    this.recordDiagnostic('VPN', 'info', '扩展销毁，开始清理')
    this.destroyed = true
    ++this.startGeneration
    this.clearAnchorDebounce()
    ++this.anchorProbeSeq
    this.enqueue(async () => {
      await this.stopVpn()
      this.networkMonitoringStarted = false
      await this.networkManager?.unsubscribe()
      this.concord.close()
      // concord_listen_stop is irreversible (Slot::Stopped); only invoke on process destroy.
      stopListen()
      this.listenEndpoint = null
    })
  }

  onConnect(_want: Want): rpc.RemoteObject {
    if (!this.service) this.service = new ServiceStub('ServiceStub', this)
    return this.service
  }

  onDisconnect(_want: Want): void {
    ++this.eventListenerGeneration
    this.diagnosticRemote = undefined
  }

  private applyEffectivePressure(): void {
    if (!this.coreStarted || this.destroyed) return
    const next = Math.max(
      this.memoryPressure,
      this.idleSleeping ? 2 : (this.screenOn ? 0 : 1),
    )
    if (next === this.appliedPressure) return
    this.appliedPressure = next
    this.concord.setPressure(next).catch(() => {})
  }

  onMemoryLevel(level: AbilityConstant.MemoryLevel): void {
    if (!this.coreStarted) return
    if (level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL) {
      this.memoryPressure = 2
      this.applyEffectivePressure()
      this.concord.releaseMemory().catch(() => {})
    } else if (level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW) {
      this.memoryPressure = 1
      this.applyEffectivePressure()
      this.concord.releaseMemory().catch(() => {})
    } else {
      this.memoryPressure = 0
      this.applyEffectivePressure()
    }
  }

  private ensureCoreListening(): SocketEndpoint | null {
    if (!this.coreStarted) {
      this.coreStarted = startCore()
      if (!this.coreStarted) {
        this.recordDiagnostic('VPN', 'error', 'Concord 内核启动失败')
        return null
      }
    }
    if (this.listenEndpoint !== null) {
      return this.listenEndpoint
    }
    const socketPath = `${this.context.filesDir}/concord.sock`
    const token = util.generateRandomUUID(true).replace(/-/g, '').toLowerCase()
    const rc = startListen(socketPath, token)
    if (rc === 0) {
      this.listenEndpoint = { socketPath, token }
      return this.listenEndpoint
    }
    this.recordDiagnostic('VPN', 'error', `Concord Unix Socket 监听失败: rc=${rc}`)
    return null
  }

  private toLinkAddress(cidr: string, family: number): vpnExtension.LinkAddress {
    const parts = cidr.split('/')
    const address: connection.NetAddress = { address: parts[0], family }
    return { address, prefixLength: Number(parts[1]) }
  }

  private toRouteInfo(cidr: string, family: number): vpnExtension.RouteInfo {
    const destination = this.toLinkAddress(cidr, family)
    const gateway: connection.NetAddress = { address: '', family }
    return {
      interface: '',
      destination,
      gateway,
      hasGateway: true,
      isDefaultRoute: destination.prefixLength === 0,
    }
  }

  private resolveSelfBundleName(): string {
    return this.context.applicationInfo?.name || 'com.follow.clash'
  }

  private clearAnchorDebounce(): void {
    if (this.anchorDebounceTimer !== -1) {
      clearTimeout(this.anchorDebounceTimer)
      this.anchorDebounceTimer = -1
    }
  }

  private publishAnchorBypass(active: boolean, anchor: string): void {
    const payload: AnchorBypassPayload = { active, anchor }
    const event: AnchorBypassEvent = { type: 'anchorBypass', data: payload }
    const envelope: AnchorBypassMessage = { method: 'message', arguments: event }
    this.latestAnchorMessage = JSON.stringify(envelope)
    this.flushDiagnosticLogs().catch(() => {})
  }

  private async probeUpstreamAnchor(anchor: string): Promise<boolean> {
    const req = http.createHttp()
    try {
      const options: http.HttpRequestOptions = {
        method: http.RequestMethod.GET,
        connectTimeout: ANCHOR_PROBE_TIMEOUT_MS,
        readTimeout: ANCHOR_PROBE_TIMEOUT_MS,
        usingCache: false,
        usingProxy: false,
        expectDataType: http.HttpDataType.STRING,
      }
      const response = await req.request(`http://${anchor}/version`, options)
      return response.responseCode === 200 || response.responseCode === 401
    } catch (_) {
      return false
    } finally {
      try {
        req.destroy()
      } catch (_) {
        // Ignore cleanup error.
      }
    }
  }

  private async restoreUserModeFromBypass(seq: number): Promise<void> {
    if (!this.anchorBypassActive) return
    const restoreMode = this.desiredUserMode || 'rule'
    this.anchorBypassActive = false
    this.anchorHitAddress = ''
    this.publishAnchorBypass(false, '')
    if (this.coreStarted && !this.destroyed && seq === this.anchorProbeSeq) {
      try {
        await this.concord.patchMode(restoreMode)
        this.recordDiagnostic('AutoDirect', 'info', `离开上游旁路由，恢复 ${restoreMode} 模式`)
      } catch (err) {
        this.recordDiagnostic(
          'AutoDirect',
          'warning',
          `恢复 ${restoreMode} 模式失败: ${(err as Error)?.message ?? String(err)}`,
        )
      }
    }
  }

  private async evaluateUpstreamAnchor(snapshot: PhysicalNetworkSnapshot): Promise<void> {
    const seq = ++this.anchorProbeSeq
    if (this.destroyed || !this.coreStarted || !this.tunStarted) {
      return
    }
    if (this.manualOverridePaused) {
      return
    }
    if (!this.autoDirectEnabled || this.upstreamAnchors.length === 0) {
      await this.restoreUserModeFromBypass(seq)
      return
    }

    const candidates = matchAnchorsForSnapshot(this.upstreamAnchors, snapshot)
    if (candidates.length === 0) {
      await this.restoreUserModeFromBypass(seq)
      return
    }

    let matchedAnchor = ''
    for (const candidate of candidates) {
      const ok = await this.probeUpstreamAnchor(candidate)
      if (seq !== this.anchorProbeSeq || this.destroyed || !this.tunStarted || this.manualOverridePaused) {
        return
      }
      if (ok) {
        matchedAnchor = candidate
        break
      }
    }

    if (matchedAnchor.length > 0) {
      if (!this.anchorBypassActive || this.anchorHitAddress !== matchedAnchor) {
        try {
          if (!this.anchorBypassActive) {
            const currentMode = await this.concord.getGeneralMode().catch(() => null)
            if (currentMode !== null && currentMode !== 'direct') {
              this.desiredUserMode = currentMode
            }
          }
          await this.concord.patchMode('direct')
          if (seq !== this.anchorProbeSeq || this.destroyed || !this.tunStarted || this.manualOverridePaused) {
            return
          }
          this.anchorBypassActive = true
          this.anchorHitAddress = matchedAnchor
          this.recordDiagnostic('AutoDirect', 'info', `命中上游旁路由 ${matchedAnchor}，自动切换直连模式`)
          this.publishAnchorBypass(true, matchedAnchor)
          this.concord.sleepEasyTier().catch(() => {})
        } catch (err) {
          this.recordDiagnostic(
            'AutoDirect',
            'warning',
            `切换直连模式失败 (${matchedAnchor}): ${(err as Error)?.message ?? String(err)}`,
          )
        }
      }
    } else {
      await this.restoreUserModeFromBypass(seq)
    }
  }

  private scheduleAnchorEvaluation(snapshot: PhysicalNetworkSnapshot, immediate: boolean): void {
    this.clearAnchorDebounce()
    if (this.destroyed || !this.coreStarted || !this.tunStarted) {
      return
    }
    if (snapshot.signature !== this.lastPhysicalSignature) {
      this.lastPhysicalSignature = snapshot.signature
      if (this.manualOverridePaused) {
        this.manualOverridePaused = false
      }
    }
    if (immediate) {
      this.evaluateUpstreamAnchor(snapshot).catch(() => {})
      return
    }
    this.anchorDebounceTimer = setTimeout(() => {
      this.anchorDebounceTimer = -1
      this.evaluateUpstreamAnchor(snapshot).catch(() => {})
    }, ANCHOR_DEBOUNCE_MS)
  }

  private startNetworkMonitoring(): void {
    if (!this.networkManager || this.networkMonitoringStarted) return
    this.networkMonitoringStarted = true
    this.networkManager.subscribe((snapshot: PhysicalNetworkSnapshot) => {
      if (snapshot.dnsServers.length > 0 || snapshot.interfaceChanged) {
        this.recordDiagnostic(
          'VPN',
          'info',
          `物理网络 DNS 更新: [${snapshot.dnsServers.join(', ')}] interfaceChanged=${snapshot.interfaceChanged}`,
        )
        if (this.coreStarted) {
          this.concord.updateNetwork(snapshot.dnsServers, snapshot.interfaceChanged).catch((err: Error) => {
            this.recordDiagnostic('VPN', 'warning', `推送物理 DNS 失败: ${err?.message ?? err}`)
          })
        }
      }
      if (this.tunStarted) {
        this.scheduleAnchorEvaluation(snapshot, false)
      }
    }).catch((err: Error) => {
      this.networkMonitoringStarted = false
      this.recordDiagnostic('VPN', 'warning', `订阅物理网络监听失败: ${err?.message ?? err}`)
    })
  }

  private async pushLatestPhysicalDns(interfaceChanged: boolean): Promise<PhysicalNetworkSnapshot | null> {
    if (!this.networkManager || !this.coreStarted) return null
    try {
      const snapshot = await this.networkManager.refresh(false)
      if (snapshot.dnsServers.length > 0) {
        this.recordDiagnostic('VPN', 'info', `同步物理 DNS 到 Concord: [${snapshot.dnsServers.join(', ')}]`)
        await this.concord.updateNetwork(snapshot.dnsServers, interfaceChanged)
      }
      return snapshot
    } catch (err) {
      this.recordDiagnostic('VPN', 'warning', `刷新物理 DNS 失败: ${(err as Error)?.message ?? err}`)
      return null
    }
  }

  private toVpnConfig(options: VpnOptions, processProtected: boolean): vpnExtension.VpnConfig {
    // Learned EasyTier routes change after creation; Concord matches them inside the existing TUN.
    const routeAddress: string[] = (options.routes && options.routes.length > 0)
      ? options.routes
      : (options.routeAddress ?? [])
    const ipv4RouteAddress = options.easyTierEnabled === true
      ? []
      : routeAddress.filter((it: string) => !it.includes(':'))
    const ipv6RouteAddress = routeAddress.filter((it: string) => it.includes(':'))

    const addresses: vpnExtension.LinkAddress[] = [this.toLinkAddress(IPV4_ADDRESS, 1)]
    const routes: vpnExtension.RouteInfo[] = ipv4RouteAddress.length > 0
      ? ipv4RouteAddress.map((it: string) => this.toRouteInfo(it, 1))
      : [this.toRouteInfo(`${NET_ANY}/0`, 1)]
    const dnsAddresses: string[] = [DNS]

    if (options.ipv6) {
      addresses.push(this.toLinkAddress(IPV6_ADDRESS, 2))
      routes.push(...(ipv6RouteAddress.length > 0
        ? ipv6RouteAddress.map((it: string) => this.toRouteInfo(it, 2))
        : [this.toRouteInfo(`${NET_ANY6}/0`, 2)]))
      dnsAddresses.push(DNS6)
    }

    const effectiveMtu = options.mtu > 0 ? options.mtu : DEFAULT_OHOS_MTU
    const config: vpnExtension.VpnConfig = {
      addresses,
      routes,
      dnsAddresses,
      mtu: effectiveMtu,
      isIPv4Accepted: true,
      isIPv6Accepted: options.ipv6,
      isInternal: true,
      isBlocking: !options.allowBypass,
    }

    const selfBundle = this.resolveSelfBundleName()
    const accessControl = options.accessControlProps
    let accessModeDesc = 'disabled'
    if (accessControl?.enable) {
      if (accessControl.mode === AccessControlMode.ACCEPT_SELECTED) {
        accessModeDesc = 'acceptSelected'
        // Never add selfBundle into trustedApplications: FlClash outbound sockets must bypass TUN.
        const cleaned = sanitizePackageList(accessControl.acceptList)
          .filter((it: string) => it !== selfBundle)
        if (cleaned.length > 0) {
          config.trustedApplications = cleaned
        }
      } else {
        accessModeDesc = 'rejectSelected'
        const cleaned = sanitizePackageList([...(accessControl.rejectList ?? []), selfBundle])
        if (cleaned.length > 0) {
          config.blockedApplications = cleaned
        }
      }
    } else if (!processProtected) {
      accessModeDesc = 'fallbackExcludeSelf'
      config.blockedApplications = [selfBundle]
    }

    const trustedDesc = config.trustedApplications ? config.trustedApplications.join(',') : ''
    const blockedDesc = config.blockedApplications ? config.blockedApplications.join(',') : ''
    this.recordDiagnostic(
      'VPN',
      'info',
      `VpnConfig: mode=${accessModeDesc}, mtu=${effectiveMtu}, ipv6=${options.ipv6}, processProtected=${processProtected}, trusted=[${trustedDesc}], blocked=[${blockedDesc}]`,
    )

    return config
  }

  private toTunAddresses(options: VpnOptions): string[] {
    const addresses: string[] = [IPV4_ADDRESS]
    if (options.ipv6) {
      addresses.push(IPV6_ADDRESS)
    }
    return addresses
  }

  private toTunDns(options: VpnOptions): string[] {
    if (options.dnsHijacking) {
      return [NET_ANY]
    }
    const dns: string[] = [DNS]
    if (options.ipv6) {
      dns.push(DNS6)
    }
    return dns
  }

  private handleIdleChanged(sleeping: boolean): void {
    if (this.idleSleeping === sleeping) return
    this.idleSleeping = sleeping
    if (!this.coreStarted || this.destroyed) return
    if (sleeping) {
      this.idlePhysicalSignature = this.networkManager?.getLastSnapshot().signature ?? ''
      this.applyEffectivePressure()
      this.concord.releaseMemory().catch(() => {})
      this.concord.sleepEasyTier().catch(() => {})
    } else {
      const prevSig = this.idlePhysicalSignature
      this.idlePhysicalSignature = ''
      this.applyEffectivePressure()
      if (this.tunStarted) {
        if (this.networkManager) {
          this.networkManager.refresh(false).then((snapshot: PhysicalNetworkSnapshot) => {
            if (this.tunStarted && !this.destroyed && (prevSig.length === 0 || snapshot.signature !== prevSig)) {
              this.concord.resetNetwork().catch(() => {})
            }
          }).catch(() => {})
        } else {
          this.concord.resetNetwork().catch(() => {})
        }
      }
    }
  }

  private async stopVpn(): Promise<void> {
    this.clearAnchorDebounce()
    ++this.anchorProbeSeq
    this.manualOverridePaused = false
    this.lastPhysicalSignature = ''
    if (this.anchorBypassActive) {
      this.anchorBypassActive = false
      this.anchorHitAddress = ''
      this.publishAnchorBypass(false, '')
    }
    await this.powerManager?.unsubscribe().catch(() => {})
    if (this.tunStarted) {
      try {
        await this.concord.stopTun()
      } catch (_) {
        // Ignore stopTun error during cleanup and proceed to release host & VPN.
      }
      this.tunStarted = false
    }
    if (this.coreStarted) {
      setPlatformHost(null)
    }
    await this.vpnConnection?.destroy()
    this.vpnId = undefined
    this.runTime = 0
    new VpnCardManager(this.context).publish('stopped', false)
  }

  private enqueue(task: () => Promise<void>, remote?: rpc.RemoteObject): void {
    const next = this.operation.then(async () => {
      try {
        await task()
        if (remote) this.sendResult(remote, this.runTime)
      } catch (error) {
        if (remote) {
          this.sendResult(remote, this.runTime, (error as Error)?.message ?? String(error))
        }
      }
    })
    this.operation = next.catch(() => {})
  }

  private recordDiagnostic(source: string, level: string, message: string): void {
    if (!this.logsEnabled && level !== 'error' && level !== 'warning' && source !== 'AutoDirect') {
      return
    }
    const text = `[${source}] ${message}`.slice(0, 2400)
    const row: DiagnosticLogRow = {
      LogLevel: level,
      Payload: text,
      dateTime: new Date().toISOString(),
    }
    const event: DiagnosticEvent = { type: 'nativeLog', data: row }
    const envelope: DiagnosticMessage = { method: 'message', arguments: event }
    this.diagnosticBacklog.push(JSON.stringify(envelope))
    if (this.diagnosticBacklog.length > 64) this.diagnosticBacklog.shift()
    this.flushDiagnosticLogs().catch(() => {})
  }

  private async flushDiagnosticLogs(): Promise<void> {
    if (this.diagnosticSending || !this.diagnosticRemote) return
    this.diagnosticSending = true
    try {
      while (this.diagnosticRemote &&
        (this.latestAnchorMessage !== this.deliveredAnchorMessage || this.diagnosticBacklog.length > 0)) {
        const remote = this.diagnosticRemote
        const listenerGeneration = this.eventListenerGeneration
        const anchorMsg = this.latestAnchorMessage !== this.deliveredAnchorMessage
          ? this.latestAnchorMessage
          : undefined
        const data = anchorMsg ?? this.diagnosticBacklog[0]
        try {
          await this.sender.send(remote, 0, data, null)
        } catch (_) {
          if (this.diagnosticRemote === remote && listenerGeneration === this.eventListenerGeneration) {
            this.diagnosticRemote = undefined
          }
          break
        }
        if (anchorMsg !== undefined) {
          if (listenerGeneration === this.eventListenerGeneration) {
            this.deliveredAnchorMessage = anchorMsg
          }
        } else if (this.diagnosticBacklog[0] === data) {
          this.diagnosticBacklog.shift()
        }
      }
    } finally {
      this.diagnosticSending = false
      if (this.diagnosticRemote &&
        (this.latestAnchorMessage !== this.deliveredAnchorMessage || this.diagnosticBacklog.length > 0)) {
        this.flushDiagnosticLogs().catch(() => {})
      }
    }
  }

  private sendResult(remote: rpc.RemoteObject, runTime: number, error: string = ''): void {
    const options = new rpc.MessageOption()
    const send = rpc.MessageSequence.create()
    const reply = rpc.MessageSequence.create()
    options.setAsync(false)
    send.writeLong(runTime)
    send.writeString(error)
    remote.sendMessageRequest(0, send, reply, options).finally(() => {
      send.reclaim()
      reply.reclaim()
    })
  }

  private sendCallback(remote: rpc.RemoteObject, data: string): void {
    this.sender.send(remote, 0, data, null).catch(() => {})
  }

  handleInitCore(reply: rpc.MessageSequence): void {
    const endpoint = this.ensureCoreListening()
    reply.writeString(endpoint ? JSON.stringify(endpoint) : '')
  }

  handleSetEventListener(remote: rpc.RemoteObject): void {
    ++this.eventListenerGeneration
    this.diagnosticRemote = remote
    this.deliveredAnchorMessage = undefined
    this.flushDiagnosticLogs().catch(() => {})
  }

  handleSetScreenState(screenOn: boolean): void {
    if (this.screenOn === screenOn) return
    this.screenOn = screenOn
    if (!this.coreStarted || this.destroyed) return
    this.applyEffectivePressure()
    if (!screenOn) {
      this.concord.releaseMemory().catch(() => {})
    }
  }

  handleSyncState(raw: string): void {
    try {
      const parsed = JSON.parse(raw) as SyncedSharedState
      if (typeof parsed.openLogs === 'boolean') {
        this.logsEnabled = parsed.openLogs
      }
      let anchorConfigChanged = false
      const opts = parsed.vpnOptions
      if (opts !== undefined && opts !== null) {
        if (typeof opts.autoDirectOnUpstreamGateway === 'boolean') {
          if (this.autoDirectEnabled !== opts.autoDirectOnUpstreamGateway) {
            this.autoDirectEnabled = opts.autoDirectOnUpstreamGateway
            anchorConfigChanged = true
          }
        }
        if (Array.isArray(opts.upstreamGatewayAnchors)) {
          const nextAnchors = sanitizeAnchorList(opts.upstreamGatewayAnchors)
          if (!areStringArraysEqual(this.upstreamAnchors, nextAnchors)) {
            this.upstreamAnchors = nextAnchors
            anchorConfigChanged = true
          }
        }
        const optMode = normalizeMode(opts.desiredMode)
        if (optMode !== null && (!this.anchorBypassActive || parsed.pauseAnchorBypass === true || optMode !== 'direct')) {
          this.desiredUserMode = optMode
        }
        if (typeof opts.easyTierIdleTimeoutMinutes === 'number') {
          const nextIdleMinutes = sanitizeIdleTimeoutMinutes(opts.easyTierIdleTimeoutMinutes)
          if (this.easyTierIdleTimeoutMinutes !== nextIdleMinutes) {
            this.easyTierIdleTimeoutMinutes = nextIdleMinutes
            if (this.coreStarted && !this.destroyed) {
              this.concord.configureEasyTierIdle(nextIdleMinutes * 60).catch(() => {})
            }
          }
        }
      }
      const stateMode = normalizeMode(parsed.mode)
      if (stateMode !== null && (!this.anchorBypassActive || parsed.pauseAnchorBypass === true || stateMode !== 'direct')) {
        this.desiredUserMode = stateMode
      }
      if (parsed.pauseAnchorBypass === true) {
        this.manualOverridePaused = true
        this.clearAnchorDebounce()
        ++this.anchorProbeSeq
        if (this.anchorBypassActive) {
          this.anchorBypassActive = false
          this.anchorHitAddress = ''
          this.publishAnchorBypass(false, '')
          const restoreMode = this.desiredUserMode || 'rule'
          if (this.coreStarted && !this.destroyed) {
            this.concord.patchMode(restoreMode).catch(() => {})
          }
          this.recordDiagnostic('AutoDirect', 'info', `用户手动切换模式，已暂停当前网段自动直连并恢复 ${restoreMode}`)
        }
      } else if (anchorConfigChanged && this.tunStarted && this.networkManager) {
        this.scheduleAnchorEvaluation(this.networkManager.getLastSnapshot(), true)
      }
      if (typeof parsed.currentProfileName === 'string' && parsed.currentProfileName.length > 0) {
        const easyTierEnabled = opts?.easyTierEnabled === true
        new VpnCardManager(this.context).updateSummary(parsed.currentProfileName, easyTierEnabled)
      }
      this.cachedState = parsed as State
    } catch (_) {
      // Ignore malformed state payload.
    }
  }

  handleStartService(vpnOptions: VpnOptions, runTime: number, remote: rpc.RemoteObject): void {
    const easyTierEnabled = vpnOptions.easyTierEnabled === true
    this.autoDirectEnabled = vpnOptions.autoDirectOnUpstreamGateway !== false
    this.upstreamAnchors = sanitizeAnchorList(vpnOptions.upstreamGatewayAnchors)
    this.easyTierIdleTimeoutMinutes = sanitizeIdleTimeoutMinutes(vpnOptions.easyTierIdleTimeoutMinutes)
    const startDesiredMode = normalizeMode(vpnOptions.desiredMode)
    if (startDesiredMode !== null) {
      this.desiredUserMode = startDesiredMode
    }
    this.recordDiagnostic(
      'VPN',
      'info',
      `收到启动请求，EasyTier=${easyTierEnabled ? '开启（原生）' : '关闭'}，自动旁路直连=${this.autoDirectEnabled ? '开启' : '关闭'}`,
    )
    const generation = ++this.startGeneration
    this.enqueue(async () => {
      let stage = 'VPN 初始化'
      try {
        await this.stopVpn()
        if (this.destroyed || generation !== this.startGeneration) return
        if (!this.ensureCoreListening()) {
          throw new Error('Concord 内核未就绪')
        }
        const connectionObj = this.vpnConnection
        if (!connectionObj) {
          throw new Error('VpnConnection 未初始化')
        }

        let latestSnapshot: PhysicalNetworkSnapshot | null = null
        if (vpnOptions.enable) {
          stage = 'VPN 同步物理 DNS'
          await this.pushLatestPhysicalDns(false)

          stage = 'VPN 进程网络保护'
          this.recordDiagnostic('VPN', 'info', stage)
          let processProtected = false
          try {
            await connectionObj.protectProcessNet()
            processProtected = true
            this.recordDiagnostic('VPN', 'info', 'protectProcessNet 成功')
          } catch (err) {
            processProtected = false
            const bizErr = err as BusinessError
            this.recordDiagnostic(
              'VPN',
              'warning',
              `protectProcessNet 失败，降级为逐句柄保护: code=${bizErr?.code ?? 'unknown'}, message=${bizErr?.message ?? String(err)}`,
            )
          }

          if (processProtected) {
            if (!setPlatformHost(true)) {
              throw new Error('注册 Concord 进程级保护宿主失败')
            }
          } else {
            const ok = setPlatformHost((fd: number): Promise<boolean> => {
              return connectionObj.protect(fd).then(() => true).catch(() => false)
            })
            if (!ok) {
              throw new Error('注册 Concord 逐句柄保护宿主失败')
            }
          }

          stage = 'VPN 建立虚拟网卡'
          this.recordDiagnostic('VPN', 'info', stage)
          const effectiveMtu = vpnOptions.mtu > 0 ? vpnOptions.mtu : DEFAULT_OHOS_MTU
          const vpnConfig = this.toVpnConfig(vpnOptions, processProtected)
          const fd = await connectionObj.create(vpnConfig)
          this.recordDiagnostic('VPN', 'info', `VPN 虚拟网卡已创建: fd=${fd}`)
          if (fd < 0) {
            throw new Error(`系统返回无效 TUN fd=${fd}`)
          }

          stage = 'Concord 接管 TUN'
          this.recordDiagnostic('VPN', 'info', stage)
          const handle = adoptTunFd(fd)
          if (handle <= 0) {
            throw new Error('Concord adoptTunFd 失败')
          }
          await this.concord.startTun(
            handle,
            effectiveMtu,
            this.toTunAddresses(vpnOptions),
            this.toTunDns(vpnOptions),
            vpnOptions.congestionController,
          )
          this.tunStarted = true
          latestSnapshot = await this.pushLatestPhysicalDns(false)

          stage = 'VPN 生成连接标识'
          this.recordDiagnostic('VPN', 'info', stage)
          this.vpnId = deviceInfo.sdkApiVersion >= 20
            ? await connectionObj.generateVpnId()
            : util.generateRandomUUID(true)
        }

        if (this.destroyed || generation !== this.startGeneration) {
          await this.stopVpn()
          return
        }

        stage = 'VPN 订阅电源状态'
        this.recordDiagnostic('VPN', 'info', stage)
        await this.powerManager?.subscribe().catch(() => {})
        this.startNetworkMonitoring()
        if (this.tunStarted) {
          const snapshotToEval = latestSnapshot ?? this.networkManager?.getLastSnapshot() ?? null
          if (snapshotToEval !== null) {
            this.scheduleAnchorEvaluation(snapshotToEval, true)
          }
        }
        this.concord.configureEasyTierIdle(this.easyTierIdleTimeoutMinutes * 60).catch(() => {})
        this.runTime = runTime !== 0 ? runTime : Date.now()
        new VpnCardManager(this.context).publish('connected', false)
        this.recordDiagnostic('VPN', 'info', '启动完成')
      } catch (error) {
        await this.stopVpn().catch(() => {})
        throw new Error(formatStageError(stage, error as Error))
      }
    }, remote)
  }

  handleStopService(remote: rpc.RemoteObject): void {
    new VpnCardManager(this.context).publish('stopping')
    this.recordDiagnostic('VPN', 'info', '收到停止请求')
    ++this.startGeneration
    this.enqueue(async () => {
      await this.stopVpn()
    }, remote)
  }

  handleGetRunTime(reply: rpc.MessageSequence): void {
    reply.writeLong(this.runTime)
  }

  handleQuickSetup(initParams: string, setupParams: string, remote: rpc.RemoteObject): void {
    this.enqueue(async () => {
      if (!this.ensureCoreListening()) {
        this.sendCallback(remote, 'Concord 内核未就绪')
        return
      }
      try {
        await this.concord.quickSetup(initParams, setupParams)
        this.concord.configureEasyTierIdle(this.easyTierIdleTimeoutMinutes * 60).catch(() => {})
        if (this.anchorBypassActive && !this.manualOverridePaused && this.tunStarted) {
          await this.concord.patchMode('direct').catch(() => {})
        }
        this.sendCallback(remote, '')
      } catch (error) {
        this.sendCallback(remote, (error as Error)?.message ?? String(error))
      }
    })
  }
}
