import { util } from '@kit.ArkTS'
import { openLocalSession, sendLocalFrame, closeLocalSession } from 'core'

interface RpcError {
  code?: number
  message?: string
}

interface RpcResponse {
  id?: number
  result?: Object
  error?: RpcError
}

interface PendingRequest {
  resolve: (value: Object | null) => void
  reject: (reason: Error) => void
  timer: number
}

interface HelloProtocolRange {
  min: number
  max: number
}

interface HelloClientInfo {
  name: string
  version: string
}

interface CoreHelloParams {
  protocol: HelloProtocolRange
  client: HelloClientInfo
}

interface TunSourceParam {
  kind: string
  handle: number
}

interface TunStartParams {
  source: TunSourceParam
  mtu: number
  address: string[]
  dns: string[]
  congestionController?: string
}

interface CoreInitParams {
  home: string
  sdkInt?: number
}

interface NetworkUpdateParams {
  dnsServers?: string[]
  interfaceChanged?: boolean
}

interface SetPressureParams {
  level: number
}

interface ConfigPatchModeParams {
  mode: string
}

interface EasyTierStatusParams {
  activate: boolean
  sleep: boolean
  idleTimeoutSecs?: number
}

interface ReplaySourceParam {
  replay: Object
}

interface ConfigApplyReplayParams {
  source: ReplaySourceParam
}

interface RpcRequestEnvelope {
  jsonrpc: string
  id: number
  method: string
  params: Object
}

function readStringField(record: Record<string, Object>, key: string): string {
  const value = record[key]
  return typeof value === 'string' ? value : ''
}

function readNumberField(record: Record<string, Object>, key: string): number | undefined {
  const value = record[key]
  return typeof value === 'number' ? value : undefined
}

export default class ConcordLocalClient {
  private session: number = 0
  private helloSession: number = 0
  private helloPromise: Promise<void> | null = null
  private nextId: number = 1
  private pending: Map<number, PendingRequest> = new Map<number, PendingRequest>()
  private readonly encoder: util.TextEncoder = util.TextEncoder.create()
  private readonly decoder: util.TextDecoder = util.TextDecoder.create()

  private ensureSession(): number {
    if (this.session > 0) {
      return this.session
    }
    const opened = openLocalSession(
      (data: ArrayBuffer) => {
        this.handleFrame(data)
      },
      () => {
        this.handleClosed()
      },
    )
    if (opened <= 0) {
      throw new Error('Concord 本地会话打开失败（内核未启动）')
    }
    this.session = opened
    this.helloSession = 0
    this.helloPromise = null
    return opened
  }

  private async ensureReady(): Promise<number> {
    const sid = this.ensureSession()
    if (this.helloSession !== sid || this.helloPromise === null) {
      const helloParams: CoreHelloParams = {
        protocol: { min: 1, max: 1 },
        client: { name: 'flclash-ohos-vpn', version: '1' },
      }
      this.helloSession = sid
      this.helloPromise = this.sendRpc(sid, 'core.hello', helloParams, 10000)
        .then(() => {
          return
        })
        .catch((err: Error) => {
          if (this.helloSession === sid) {
            this.helloSession = 0
            this.helloPromise = null
          }
          throw err
        })
    }
    await this.helloPromise
    return sid
  }

  private handleFrame(data: ArrayBuffer): void {
    let text = ''
    try {
      text = this.decoder.decodeToString(new Uint8Array(data))
    } catch (_) {
      return
    }
    if (!text) return
    let parsed: RpcResponse
    try {
      parsed = JSON.parse(text) as RpcResponse
    } catch (_) {
      return
    }
    if (typeof parsed.id !== 'number') {
      return
    }
    const entry = this.pending.get(parsed.id)
    if (!entry) {
      return
    }
    this.pending.delete(parsed.id)
    clearTimeout(entry.timer)
    if (parsed.error) {
      const msg = parsed.error.message ?? `RPC 错误 (${parsed.error.code ?? -1})`
      entry.reject(new Error(msg))
    } else {
      entry.resolve(parsed.result ?? null)
    }
  }

  private handleClosed(): void {
    this.session = 0
    this.helloSession = 0
    this.helloPromise = null
    const pendingEntries = Array.from(this.pending.values())
    this.pending.clear()
    for (const entry of pendingEntries) {
      clearTimeout(entry.timer)
      entry.reject(new Error('Concord 本地会话已关闭'))
    }
  }

  private sendRpc(
    sessionId: number,
    method: string,
    params: Object,
    timeoutMs: number,
  ): Promise<Object | null> {
    return new Promise<Object | null>((resolve, reject) => {
      const id = this.nextId++
      const envelope: RpcRequestEnvelope = {
        jsonrpc: '2.0',
        id,
        method,
        params,
      }
      const bytes = this.encoder.encodeInto(JSON.stringify(envelope))
      const timer = setTimeout(() => {
        if (this.pending.delete(id)) {
          reject(new Error(`Concord RPC 超时: ${method}`))
        }
      }, timeoutMs)
      this.pending.set(id, { resolve, reject, timer })
      const ok = sendLocalFrame(sessionId, bytes)
      if (!ok) {
        this.pending.delete(id)
        clearTimeout(timer)
        this.session = 0
        this.helloSession = 0
        this.helloPromise = null
        reject(new Error(`Concord RPC 发送失败: ${method}`))
      }
    })
  }

  async call(
    method: string,
    params: Object = new Object(),
    timeoutMs: number = 15000,
  ): Promise<Object | null> {
    const sessionId = await this.ensureReady()
    return await this.sendRpc(sessionId, method, params, timeoutMs)
  }

  async coreInit(home: string, sdkInt?: number): Promise<void> {
    const params: CoreInitParams = { home }
    if (sdkInt !== undefined && sdkInt > 0) {
      params.sdkInt = sdkInt
    }
    await this.call('core.init', params, 15000)
  }

  async startTun(
    handle: number,
    mtu: number,
    address: string[],
    dns: string[],
    congestionController?: string,
  ): Promise<void> {
    const params: TunStartParams = {
      source: { kind: 'inherited', handle },
      mtu,
      address,
      dns,
    }
    if (congestionController && congestionController.trim().length > 0) {
      params.congestionController = congestionController.trim()
    }
    await this.call('tun.start', params, 15000)
  }

  async stopTun(): Promise<void> {
    await this.call('tun.stop', new Object(), 10000)
  }

  async startEngine(): Promise<void> {
    await this.call('engine.start', new Object(), 10000)
  }

  async stopEngine(): Promise<void> {
    await this.call('engine.stop', new Object(), 10000)
  }

  async updateNetwork(dnsServers: string[] | null, interfaceChanged: boolean): Promise<void> {
    const params: NetworkUpdateParams = {}
    if (dnsServers !== null) {
      params.dnsServers = dnsServers
    }
    if (interfaceChanged) {
      params.interfaceChanged = true
    }
    await this.call('network.update', params, 5000)
  }

  async resetNetwork(): Promise<void> {
    await this.call('network.reset', new Object(), 5000)
  }

  async releaseMemory(): Promise<void> {
    await this.call('core.releaseMemory', new Object(), 5000)
  }

  async setPressure(level: number): Promise<void> {
    const params: SetPressureParams = { level }
    await this.call('core.setPressure', params, 5000)
  }

  async patchMode(mode: string): Promise<void> {
    const normalized = mode.trim().toLowerCase()
    if (normalized !== 'rule' && normalized !== 'global' && normalized !== 'direct') {
      return
    }
    const params: ConfigPatchModeParams = { mode: normalized }
    await this.call('config.patch', params, 5000)
  }

  async getGeneralMode(): Promise<string | null> {
    const res = await this.call('config.general', new Object(), 5000)
    if (res === null || typeof res !== 'object') {
      return null
    }
    const mode = readStringField(res as Record<string, Object>, 'mode').trim().toLowerCase()
    return mode.length > 0 ? mode : null
  }

  async configureEasyTierIdle(timeoutSecs: number): Promise<void> {
    const normalized = Number.isFinite(timeoutSecs) && timeoutSecs >= 0
      ? Math.floor(timeoutSecs)
      : 180
    const params: EasyTierStatusParams = {
      activate: false,
      sleep: false,
      idleTimeoutSecs: normalized,
    }
    await this.call('easytier.status', params, 5000)
  }

  async sleepEasyTier(): Promise<void> {
    const params: EasyTierStatusParams = {
      activate: false,
      sleep: true,
    }
    await this.call('easytier.status', params, 5000)
  }

  async applyReplay(replay: Object): Promise<void> {
    const params: ConfigApplyReplayParams = {
      source: { replay },
    }
    await this.call('config.apply', params, 20000)
  }

  async quickSetup(initParamsJson: string, replayJson: string): Promise<void> {
    if (initParamsJson.trim().length > 0) {
      const parsedInit = JSON.parse(initParamsJson) as Record<string, Object>
      const home = readStringField(parsedInit, 'home') || readStringField(parsedInit, 'home-dir')
      if (home.length > 0) {
        const sdkInt = readNumberField(parsedInit, 'sdkInt') ?? readNumberField(parsedInit, 'sdk-int')
        await this.coreInit(home, sdkInt)
      }
    }
    if (replayJson.trim().length > 0) {
      const replay = JSON.parse(replayJson) as Object
      await this.applyReplay(replay)
    }
  }

  close(): void {
    const current = this.session
    this.session = 0
    this.helloSession = 0
    this.helloPromise = null
    if (current > 0) {
      closeLocalSession(current)
    }
    this.handleClosed()
  }
}
