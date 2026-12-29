import { vpnExtension } from '@kit.NetworkKit'
import { EasyTierProps } from './State'

export type EasyTierRouteStatus = 'starting' | 'ready' | 'stopped'
export type EasyTierPeerStatus = EasyTierRouteStatus | 'unavailable'

export interface EasyTierStartOptions {
  processProtected?: boolean
  logsEnabled?: boolean
}

export interface EasyTierPeerSnapshot {
  peerId: string
  hostname: string
  ipv4: string | null
  connectionType: 'direct' | 'relay'
  latencyMs: number | null
  protocols: string[]
  connections: string[]
}

export interface EasyTierRouteSnapshot {
  sessionId: string
  configTag: string
  revision: number
  status: EasyTierRouteStatus
  cidrs: string[]
  peerStatus: EasyTierPeerStatus
  virtualIpv4: string | null
  peers: EasyTierPeerSnapshot[]
  capturedAt: number
}

export interface EasyTierManagerLike {
  start(
    props: EasyTierProps,
    connection: vpnExtension.VpnConnection,
    configTag?: string,
    options?: EasyTierStartOptions,
  ): Promise<void>
  stop(): Promise<void>
  cancel(): void
  setTelemetryActive(active: boolean): void
  setScreenOn(on: boolean): void
  setLogsEnabled(enabled: boolean): void
}
