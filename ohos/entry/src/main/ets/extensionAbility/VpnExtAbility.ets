import { vpnExtension, VpnExtensionAbility, connection } from '@kit.NetworkKit'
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
import {
  EasyTierManagerLike,
  EasyTierRouteSnapshot,
  EasyTierStartOptions,
} from '../models/EasyTierTypes'
import { ChunkedSender, ChunkedReader } from '../utils/Rpc'
import ConcordLocalClient from '../utils/ConcordLocalClient'
import PowerManager from '../managers/PowerManager'
import NetworkManager from '../managers/NetworkManager'
import VpnCardManager from '../managers/VpnCardManager'

const IPV4_ADDRESS = '172.19.0.1/30'
const IPV6_ADDRESS = 'fdfe:dcba:9876::1/126'
const DNS = '172.19.0.2'
const DNS6 = 'fdfe:dcba:9876::2'
const NET_ANY = '0.0.0.0'
const NET_ANY6 = '::'
const DEFAULT_OHOS_MTU = 1400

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

interface EasyTierRouteEvent {
  type: string
  data: EasyTierRouteSnapshot
}

interface EasyTierRouteMessage {
  method: string
  arguments: EasyTierRouteEvent
}

interface SyncedSharedState {
  currentProfileName?: string
  openLogs?: boolean
  vpnOptions?: VpnOptions | null
}

function sanitizeSecret(message: string, secret: string): string {
  if (!secret) return message
  const escaped = JSON.stringify(secret).slice(1, -1)
  return message.split(escaped).join('[已隐藏]').split(secret).join('[已隐藏]')
}

function formatStageError(stage: string, error: Error | undefined, secret: string): string {
  const detail = error?.message ?? String(error ?? '未知错误')
  return sanitizeSecret(`${stage}: ${detail}`, secret)
}

function sanitizePackageList(packages: string[] | undefined): string[] {
  if (!Array.isArray(packages)) return []
  const cleaned = packages
    .map((item: string) => (typeof item === 'string' ? item.trim() : ''))
    .filter((item: string) => item.length > 0)
  return Array.from(new Set<string>(cleaned))
}

export enum RPCType {
  initCore = 0,
  startService = 1,
  stopService = 2,
  getRunTime = 3,
  quickSetup = 4,
  setTelemetryActive = 5,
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
    } else if (code === RPCType.setTelemetryActive) {
      const active = send.readBoolean()
      this.parent.handleSetTelemetryActive(active)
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
  private easyTier: EasyTierManagerLike | undefined
  private operation: Promise<void> = Promise.resolve()
  private startGeneration: number = 0
  private tunStarted: boolean = false
  private destroyed: boolean = false
  private diagnosticRemote: rpc.RemoteObject | undefined
  private diagnosticBacklog: string[] = []
  private diagnosticSending: boolean = false
  private eventListenerGeneration: number = 0
  private latestRouteSnapshot: string | undefined
  private deliveredRouteSnapshot: string | undefined
  private networkSecret: string = ''
  private telemetryActive: boolean = false
  private screenOn: boolean = true
  private logsEnabled: boolean = false
  private cachedState: State | null = null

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
    this.recordDiagnostic('VPN', 'info', '扩展销毁，开始清理')
    this.destroyed = true
    ++this.startGeneration
    this.easyTier?.cancel()
    this.enqueue(async () => {
      await this.stopVpn()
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

  onMemoryLevel(level: AbilityConstant.MemoryLevel): void {
    if (!this.coreStarted) return
    if (level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL) {
      this.concord.setPressure(2).catch(() => {})
      this.concord.releaseMemory().catch(() => {})
    } else if (level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW) {
      this.concord.setPressure(1).catch(() => {})
      this.concord.releaseMemory().catch(() => {})
    } else {
      this.concord.setPressure(0).catch(() => {})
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

  private async ensureEasyTier(): Promise<EasyTierManagerLike> {
    if (this.easyTier) {
      return this.easyTier
    }
    // Dynamically import EasyTierManager so libeasytier_ohrs.so is never loaded when disabled.
    const module = await import('../managers/EasyTierManager')
    const instance: EasyTierManagerLike = module.createEasyTierManager(
      `${this.context.filesDir}/easytier`,
      () => {
        ++this.startGeneration
        this.enqueue(async () => {
          await this.stopVpn()
        })
      },
      (level: string, message: string) => {
        this.recordDiagnostic('EasyTier', level, message)
      },
      (snapshot: EasyTierRouteSnapshot) => {
        this.recordRoutes(snapshot)
      },
    )
    instance.setTelemetryActive(this.telemetryActive)
    instance.setScreenOn(this.screenOn)
    instance.setLogsEnabled(this.logsEnabled)
    this.easyTier = instance
    return instance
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

  private startNetworkMonitoring(): void {
    if (!this.networkManager) return
    this.networkManager.subscribe((dnsServers: string[], interfaceChanged: boolean) => {
      this.recordDiagnostic(
        'VPN',
        'info',
        `物理网络 DNS 更新: [${dnsServers.join(', ')}] interfaceChanged=${interfaceChanged}`,
      )
      if (this.coreStarted) {
        this.concord.updateNetwork(dnsServers, interfaceChanged).catch((err: Error) => {
          this.recordDiagnostic('VPN', 'warning', `推送物理 DNS 失败: ${err?.message ?? err}`)
        })
      }
    }).catch((err: Error) => {
      this.recordDiagnostic('VPN', 'warning', `订阅物理网络监听失败: ${err?.message ?? err}`)
    })
  }

  private async pushLatestPhysicalDns(interfaceChanged: boolean): Promise<void> {
    if (!this.networkManager || !this.coreStarted) return
    try {
      const dnsServers = await this.networkManager.refresh(false)
      if (dnsServers.length > 0) {
        this.recordDiagnostic('VPN', 'info', `同步物理 DNS 到 Concord: [${dnsServers.join(', ')}]`)
        await this.concord.updateNetwork(dnsServers, interfaceChanged)
      }
    } catch (err) {
      this.recordDiagnostic('VPN', 'warning', `刷新物理 DNS 失败: ${(err as Error)?.message ?? err}`)
    }
  }

  private toVpnConfig(options: VpnOptions, processProtected: boolean): vpnExtension.VpnConfig {
    // Learned EasyTier routes change after creation; Concord matches them inside the existing TUN.
    const routeAddress: string[] = (options.routes && options.routes.length > 0)
      ? options.routes
      : (options.routeAddress ?? [])
    const ipv4RouteAddress = options.easyTier?.enable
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
    if (!this.coreStarted) return
    if (sleeping) {
      this.concord.releaseMemory().catch(() => {})
    } else if (this.tunStarted) {
      this.concord.resetNetwork().catch(() => {})
    }
  }

  private async stopVpn(): Promise<void> {
    await this.powerManager?.unsubscribe().catch(() => {})
    if (this.easyTier) {
      await this.easyTier.stop()
    }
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

  private enqueue(task: () => Promise<void>, remote?: rpc.RemoteObject, secret: string = ''): void {
    const next = this.operation.then(async () => {
      try {
        await task()
        if (remote) this.sendResult(remote, this.runTime)
      } catch (error) {
        if (remote) {
          this.sendResult(remote, this.runTime, sanitizeSecret((error as Error)?.message ?? String(error), secret))
        }
      }
    })
    this.operation = next.catch(() => {})
  }

  private recordDiagnostic(source: string, level: string, message: string): void {
    const text = sanitizeSecret(`[${source}] ${message}`, this.networkSecret).slice(0, 2400)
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
        (this.latestRouteSnapshot !== this.deliveredRouteSnapshot || this.diagnosticBacklog.length > 0)) {
        const remote = this.diagnosticRemote
        const listenerGeneration = this.eventListenerGeneration
        const route = this.latestRouteSnapshot !== this.deliveredRouteSnapshot ? this.latestRouteSnapshot : undefined
        const data = route ?? this.diagnosticBacklog[0]
        try {
          await this.sender.send(remote, 0, data, null)
        } catch (_) {
          if (this.diagnosticRemote === remote && listenerGeneration === this.eventListenerGeneration) {
            this.diagnosticRemote = undefined
          }
          break
        }
        if (route !== undefined) {
          if (listenerGeneration === this.eventListenerGeneration) {
            this.deliveredRouteSnapshot = route
          }
        } else if (this.diagnosticBacklog[0] === data) {
          this.diagnosticBacklog.shift()
        }
      }
    } finally {
      this.diagnosticSending = false
      if (this.diagnosticRemote &&
        (this.latestRouteSnapshot !== this.deliveredRouteSnapshot || this.diagnosticBacklog.length > 0)) {
        this.flushDiagnosticLogs().catch(() => {})
      }
    }
  }

  private recordRoutes(snapshot: EasyTierRouteSnapshot): void {
    const cardStatus = snapshot.status === 'ready'
      ? (snapshot.peerStatus === 'ready' ? 'ready' : 'unavailable')
      : snapshot.status
    try {
      new VpnCardManager(this.context).setEasyTierStatus(cardStatus)
    } catch (_) {
      // Card update failure must never disrupt VPN operation.
    }
    const event: EasyTierRouteEvent = { type: 'easyTierRoutes', data: snapshot }
    const envelope: EasyTierRouteMessage = { method: 'message', arguments: event }
    this.latestRouteSnapshot = JSON.stringify(envelope)
    this.flushDiagnosticLogs().catch(() => {})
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
    this.deliveredRouteSnapshot = undefined
    this.flushDiagnosticLogs().catch(() => {})
  }

  handleSetTelemetryActive(active: boolean): void {
    this.telemetryActive = active
    this.easyTier?.setTelemetryActive(active)
  }

  handleSetScreenState(screenOn: boolean): void {
    this.screenOn = screenOn
    this.easyTier?.setScreenOn(screenOn)
  }

  handleSyncState(raw: string): void {
    try {
      const parsed = JSON.parse(raw) as SyncedSharedState
      if (typeof parsed.openLogs === 'boolean') {
        this.logsEnabled = parsed.openLogs
        this.easyTier?.setLogsEnabled(this.logsEnabled)
      }
      if (typeof parsed.currentProfileName === 'string' && parsed.currentProfileName.length > 0) {
        const easyTierEnabled = parsed.vpnOptions?.easyTier?.enable === true
        new VpnCardManager(this.context).updateSummary(parsed.currentProfileName, easyTierEnabled)
      }
      this.cachedState = parsed as State
    } catch (_) {
      // Ignore malformed state payload.
    }
  }

  handleStartService(vpnOptions: VpnOptions, runTime: number, remote: rpc.RemoteObject): void {
    const networkSecret = vpnOptions.easyTier?.networkSecret ?? ''
    this.networkSecret = networkSecret
    this.recordDiagnostic('VPN', 'info', `收到启动请求，EasyTier=${vpnOptions.easyTier?.enable ? '开启' : '关闭'}`)
    const generation = ++this.startGeneration
    this.easyTier?.cancel()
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
          await this.pushLatestPhysicalDns(false)

          if (vpnOptions.easyTier?.enable) {
            stage = 'EasyTier 启动'
            this.recordDiagnostic('VPN', 'info', stage)
            const easyTier = await this.ensureEasyTier()
            const startOptions: EasyTierStartOptions = {
              processProtected,
              logsEnabled: this.logsEnabled,
            }
            await easyTier.start(
              vpnOptions.easyTier,
              connectionObj,
              vpnOptions.easyTierRouteConfigTag ?? '',
              startOptions,
            )
          }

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
        this.runTime = runTime !== 0 ? runTime : Date.now()
        new VpnCardManager(this.context).publish('connected', false)
        this.recordDiagnostic('VPN', 'info', '启动完成')
      } catch (error) {
        await this.stopVpn().catch(() => {})
        throw new Error(formatStageError(stage, error as Error, networkSecret))
      }
    }, remote, networkSecret)
  }

  handleStopService(remote: rpc.RemoteObject): void {
    new VpnCardManager(this.context).publish('stopping')
    this.recordDiagnostic('VPN', 'info', '收到停止请求')
    ++this.startGeneration
    this.easyTier?.cancel()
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
        this.sendCallback(remote, '')
      } catch (error) {
        this.sendCallback(remote, (error as Error)?.message ?? String(error))
      }
    })
  }
}
