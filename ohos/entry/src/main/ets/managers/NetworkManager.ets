import { connection } from "@kit.NetworkKit";
import { Network } from "../models/Network"

export type NetworkUpdateCallback = (dnsServers: string[], interfaceChanged: boolean) => void

export default class NetworkManager {
  private netConnection: connection.NetConnection
  private networkMap: Map<number, Network> = new Map<number, Network>()
  private preDnsList: string[] = []
  private preBestNetId: number = -1
  private subscribed: boolean = false

  constructor() {
    this.netConnection = connection.createNetConnection()
  }

  private isVpnNetwork(network: Network): boolean {
    return network.bearerTypes.includes(connection.NetBearType.BEARER_VPN)
  }

  private isUsableDns(address: connection.NetAddress): boolean {
    const ip = (address?.address ?? '').trim()
    if (!ip) return false
    if (ip === '127.0.0.1' || ip === '::1' || ip.startsWith('172.19.0.') || ip.startsWith('fdfe:dcba:9876::')) {
      return false
    }
    return true
  }

  private asSocketAddressText(address: connection.NetAddress, port: number): string {
    const ip = address.address.trim()
    if (address.family === 2 || ip.includes(':')) {
      return `[${ip}]:${port}`
    }
    return `${ip}:${port}`
  }

  private pickBestPhysical(): [number, Network | null] {
    let bestId = -1
    let bestScore = -1
    let bestNet: Network | null = null
    this.networkMap.forEach((network: Network, netId: number) => {
      if (this.isVpnNetwork(network)) return
      const score = Math.max(-1, ...network.bearerTypes)
      if (bestNet === null || score > bestScore) {
        bestScore = score
        bestId = netId
        bestNet = network
      }
    })
    return [bestId, bestNet]
  }

  private handleNetworkUpdate(callback: NetworkUpdateCallback): void {
    const picked = this.pickBestPhysical()
    const bestId = picked[0]
    const bestNet = picked[1]
    const rawDns = bestNet ? bestNet.dnses.filter((addr: connection.NetAddress) => this.isUsableDns(addr)) : []
    const dnsList = Array.from(new Set<string>(rawDns.map((addr: connection.NetAddress) => this.asSocketAddressText(addr, 53))))
    const interfaceChanged = this.preBestNetId !== -1 && bestId !== this.preBestNetId
    const dnsChanged = dnsList.length !== this.preDnsList.length ||
      dnsList.some((dns: string, i: number) => dns !== this.preDnsList[i])

    if (!dnsChanged && !interfaceChanged) return
    this.preBestNetId = bestId
    this.preDnsList = dnsList
    callback(dnsList, interfaceChanged)
  }

  subscribe(callback: NetworkUpdateCallback): Promise<void> {
    if (this.subscribed) {
      return Promise.resolve()
    }
    this.networkMap.clear()
    this.preDnsList = []
    this.preBestNetId = -1
    return new Promise((resolve, reject) => {
      this.netConnection.on("netAvailable", (netHandle: connection.NetHandle) => {
        if (netHandle?.netId) {
          this.networkMap.set(netHandle.netId, new Network())
          this.handleNetworkUpdate(callback)
        }
      })

      this.netConnection.on("netCapabilitiesChange", (netCapabilityInfo: connection.NetCapabilityInfo) => {
        const netId = netCapabilityInfo?.netHandle?.netId
        const bearerTypes = netCapabilityInfo?.netCap?.bearerTypes
        if (netId && bearerTypes) {
          const network = this.networkMap.get(netId)
          if (network) network.bearerTypes = bearerTypes
          this.handleNetworkUpdate(callback)
        }
      })

      this.netConnection.on("netConnectionPropertiesChange", (netConnectionPropertyInfo: connection.NetConnectionPropertyInfo) => {
        const netId = netConnectionPropertyInfo?.netHandle?.netId
        const dnses = netConnectionPropertyInfo?.connectionProperties?.dnses
        if (netId && dnses) {
          const network = this.networkMap.get(netId)
          if (network) network.dnses = dnses
          this.handleNetworkUpdate(callback)
        }
      })

      this.netConnection.on("netLost", (netHandle: connection.NetHandle) => {
        if (netHandle?.netId) {
          this.networkMap.delete(netHandle.netId)
          this.handleNetworkUpdate(callback)
        }
      })

      this.netConnection.register((err: Error) => {
        if (err) {
          reject(err)
        } else {
          this.subscribed = true
          resolve()
        }
      })
    })
  }

  unsubscribe(): Promise<void> {
    if (!this.subscribed) {
      return Promise.resolve()
    }
    this.subscribed = false
    this.networkMap.clear()
    this.preDnsList = []
    this.preBestNetId = -1
    return new Promise((resolve) => {
      this.netConnection.unregister((_err: Error) => {
        resolve()
      })
    })
  }
}
