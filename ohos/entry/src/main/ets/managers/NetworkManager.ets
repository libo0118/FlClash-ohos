import { connection } from "@kit.NetworkKit"

const NETWORK_REFRESH_DEBOUNCE_MS = 200

export interface PhysicalIpv4Address {
  address: string
  prefixLength: number
}

export interface PhysicalNetworkSnapshot {
  dnsServers: string[]
  interfaceChanged: boolean
  isWifiOrEthernet: boolean
  ipv4Addresses: PhysicalIpv4Address[]
  gateways: string[]
  signature: string
}

export type NetworkUpdateCallback = (snapshot: PhysicalNetworkSnapshot) => void

interface PhysicalCandidate {
  netId: number
  priority: number
  dnsServers: string[]
  isWifiOrEthernet: boolean
  ipv4Addresses: PhysicalIpv4Address[]
  gateways: string[]
  signature: string
}

function emptySnapshot(): PhysicalNetworkSnapshot {
  return {
    dnsServers: [],
    interfaceChanged: false,
    isWifiOrEthernet: false,
    ipv4Addresses: [],
    gateways: [],
    signature: '',
  }
}

export default class NetworkManager {
  private defaultConnection: connection.NetConnection | undefined
  private physicalConnection: connection.NetConnection | undefined
  private preDnsList: string[] = []
  private preBestNetId: number = -1
  private preSignature: string = ''
  private lastSnapshot: PhysicalNetworkSnapshot = emptySnapshot()
  private subscribed: boolean = false
  private callback: NetworkUpdateCallback | undefined
  private refreshSeq: number = 0
  private refreshDebounceTimer: number = -1

  private isVpnBearer(bearerTypes: connection.NetBearType[]): boolean {
    return bearerTypes.includes(connection.NetBearType.BEARER_VPN)
  }

  private isWifiOrEthernetBearer(bearerTypes: connection.NetBearType[]): boolean {
    return (
      bearerTypes.includes(connection.NetBearType.BEARER_WIFI) ||
      bearerTypes.includes(connection.NetBearType.BEARER_ETHERNET)
    )
  }

  private bearerPriority(bearerTypes: connection.NetBearType[], isDefault: boolean): number {
    let base = 0
    if (bearerTypes.includes(connection.NetBearType.BEARER_ETHERNET)) {
      base = 40
    } else if (bearerTypes.includes(connection.NetBearType.BEARER_WIFI)) {
      base = 30
    } else if (bearerTypes.includes(connection.NetBearType.BEARER_CELLULAR)) {
      base = 20
    } else if (bearerTypes.includes(connection.NetBearType.BEARER_BLUETOOTH)) {
      base = 10
    }
    return isDefault ? base + 100 : base
  }

  private isUsableDns(address: connection.NetAddress): boolean {
    const ip = (address?.address ?? '').trim()
    if (!ip) return false
    if (
      ip === '0.0.0.0' ||
      ip === '::' ||
      ip === '127.0.0.1' ||
      ip === '::1' ||
      ip.startsWith('127.') ||
      ip.startsWith('169.254.') ||
      ip.startsWith('fe80:') ||
      ip.startsWith('172.19.0.') ||
      ip.startsWith('fdfe:dcba:9876::')
    ) {
      return false
    }
    return true
  }

  private isUsablePhysicalIpv4(ip: string): boolean {
    if (!ip || ip.includes(':')) return false
    if (
      ip === '0.0.0.0' ||
      ip === '127.0.0.1' ||
      ip.startsWith('127.') ||
      ip.startsWith('169.254.') ||
      ip.startsWith('172.19.0.')
    ) {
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

  private extractDnsList(props: connection.ConnectionProperties): string[] {
    const dnses = props?.dnses ?? []
    const formatted: string[] = []
    for (const addr of dnses) {
      if (this.isUsableDns(addr)) {
        formatted.push(this.asSocketAddressText(addr, 53))
      }
    }
    return Array.from(new Set<string>(formatted))
  }

  private extractIpv4Addresses(props: connection.ConnectionProperties): PhysicalIpv4Address[] {
    const linkAddresses = props?.linkAddresses ?? []
    const result: PhysicalIpv4Address[] = []
    const seen = new Set<string>()
    for (const link of linkAddresses) {
      const addr = link?.address
      if (!addr) continue
      if (addr.family === 2) continue
      const ip = (addr.address ?? '').trim()
      if (!this.isUsablePhysicalIpv4(ip)) continue
      const prefix = Number(link.prefixLength ?? 0)
      if (!Number.isInteger(prefix) || prefix < 1 || prefix > 32) continue
      const key = `${ip}/${prefix}`
      if (!seen.has(key)) {
        seen.add(key)
        result.push({ address: ip, prefixLength: prefix })
      }
    }
    return result
  }

  private extractGateways(props: connection.ConnectionProperties): string[] {
    const routes = props?.routes ?? []
    const defaults: string[] = []
    const others: string[] = []
    const seen = new Set<string>()
    for (const route of routes) {
      if (!route || route.hasGateway === false) continue
      const gwAddr = route.gateway
      if (!gwAddr || gwAddr.family === 2) continue
      const ip = (gwAddr.address ?? '').trim()
      if (!this.isUsablePhysicalIpv4(ip)) continue
      if (seen.has(ip)) continue
      seen.add(ip)
      if (route.isDefaultRoute) {
        defaults.push(ip)
      } else {
        others.push(ip)
      }
    }
    return [...defaults, ...others]
  }

  private buildSignature(
    netId: number,
    isWifiOrEthernet: boolean,
    ipv4Addresses: PhysicalIpv4Address[],
    gateways: string[],
  ): string {
    const addrs = ipv4Addresses
      .map((item: PhysicalIpv4Address) => `${item.address}/${item.prefixLength}`)
      .sort()
      .join(',')
    const gws = gateways.slice().sort().join(',')
    return `${netId}|${isWifiOrEthernet ? 1 : 0}|${addrs}|${gws}`
  }

  private cloneSnapshot(snapshot: PhysicalNetworkSnapshot): PhysicalNetworkSnapshot {
    return {
      dnsServers: snapshot.dnsServers.slice(),
      interfaceChanged: snapshot.interfaceChanged,
      isWifiOrEthernet: snapshot.isWifiOrEthernet,
      ipv4Addresses: snapshot.ipv4Addresses.map((item: PhysicalIpv4Address): PhysicalIpv4Address => ({
        address: item.address,
        prefixLength: item.prefixLength,
      })),
      gateways: snapshot.gateways.slice(),
      signature: snapshot.signature,
    }
  }

  private async inspectPhysicalNetworks(): Promise<PhysicalCandidate | null> {
    let defaultNetId = -1
    const handles: connection.NetHandle[] = []
    const seenIds = new Set<number>()

    try {
      const def = await connection.getDefaultNet()
      if (def && def.netId >= 100) {
        defaultNetId = def.netId
        seenIds.add(def.netId)
        handles.push(def)
      }
    } catch (_) {
      // Fallback to getAllNets() below.
    }

    try {
      const allNets = await connection.getAllNets()
      if (Array.isArray(allNets)) {
        for (const net of allNets) {
          if (net && net.netId >= 100 && !seenIds.has(net.netId)) {
            seenIds.add(net.netId)
            handles.push(net)
          }
        }
      }
    } catch (_) {
      // Ignore transient query failure.
    }

    let bestWithDns: PhysicalCandidate | null = null
    let bestAny: PhysicalCandidate | null = null

    for (const handle of handles) {
      try {
        const caps = await connection.getNetCapabilities(handle)
        const bearers = caps?.bearerTypes ?? []
        if (bearers.length === 0 || this.isVpnBearer(bearers)) {
          continue
        }
        const props = await connection.getConnectionProperties(handle)
        const dnsServers = this.extractDnsList(props)
        const isWifiOrEthernet = this.isWifiOrEthernetBearer(bearers)
        const ipv4Addresses = this.extractIpv4Addresses(props)
        const gateways = this.extractGateways(props)
        const candidate: PhysicalCandidate = {
          netId: handle.netId,
          priority: this.bearerPriority(bearers, handle.netId === defaultNetId),
          dnsServers,
          isWifiOrEthernet,
          ipv4Addresses,
          gateways,
          signature: this.buildSignature(handle.netId, isWifiOrEthernet, ipv4Addresses, gateways),
        }
        if (bestAny === null || candidate.priority > bestAny.priority) {
          bestAny = candidate
        }
        if (dnsServers.length > 0 && (bestWithDns === null || candidate.priority > bestWithDns.priority)) {
          bestWithDns = candidate
        }
      } catch (_) {
        // Skip networks whose properties cannot be read right now.
      }
    }

    return bestWithDns ?? bestAny
  }

  async refresh(forceNotify: boolean = false): Promise<PhysicalNetworkSnapshot> {
    const seq = ++this.refreshSeq
    const picked = await this.inspectPhysicalNetworks()
    if (seq !== this.refreshSeq) {
      return this.cloneSnapshot(this.lastSnapshot)
    }
    const bestId = picked ? picked.netId : -1
    const dnsList = picked ? picked.dnsServers : []
    const signature = picked ? picked.signature : ''
    const interfaceChanged = this.preBestNetId !== -1 && bestId !== -1 && bestId !== this.preBestNetId
    const signatureChanged = signature !== this.preSignature
    const dnsChanged = dnsList.length !== this.preDnsList.length ||
      dnsList.some((dns: string, i: number) => dns !== this.preDnsList[i])

    if (bestId !== -1) {
      this.preBestNetId = bestId
    }
    if (dnsChanged) {
      this.preDnsList = dnsList.slice()
    }
    if (signatureChanged) {
      this.preSignature = signature
    }

    const snapshot: PhysicalNetworkSnapshot = {
      dnsServers: dnsList.slice(),
      interfaceChanged,
      isWifiOrEthernet: picked ? picked.isWifiOrEthernet : false,
      ipv4Addresses: picked ? picked.ipv4Addresses : [],
      gateways: picked ? picked.gateways : [],
      signature,
    }
    this.lastSnapshot = snapshot

    const shouldNotify = forceNotify || dnsChanged || interfaceChanged || signatureChanged
    if (shouldNotify && this.callback) {
      this.callback(this.cloneSnapshot(snapshot))
    }
    return this.cloneSnapshot(snapshot)
  }

  getLastDnsServers(): string[] {
    return this.preDnsList.slice()
  }

  getLastSnapshot(): PhysicalNetworkSnapshot {
    return this.cloneSnapshot(this.lastSnapshot)
  }

  private clearRefreshDebounce(): void {
    if (this.refreshDebounceTimer !== -1) {
      clearTimeout(this.refreshDebounceTimer)
      this.refreshDebounceTimer = -1
    }
  }

  private scheduleRefresh(): void {
    this.clearRefreshDebounce()
    this.refreshDebounceTimer = setTimeout(() => {
      this.refreshDebounceTimer = -1
      this.refresh(false).catch(() => {})
    }, NETWORK_REFRESH_DEBOUNCE_MS)
  }

  private bindEvents(netConn: connection.NetConnection): void {
    const trigger = (): void => {
      this.scheduleRefresh()
    }
    netConn.on("netAvailable", (_netHandle: connection.NetHandle) => {
      trigger()
    })
    netConn.on("netCapabilitiesChange", (_info: connection.NetCapabilityInfo) => {
      trigger()
    })
    netConn.on("netConnectionPropertiesChange", (_info: connection.NetConnectionPropertyInfo) => {
      trigger()
    })
    netConn.on("netLost", (_netHandle: connection.NetHandle) => {
      trigger()
    })
    netConn.on("netUnavailable", () => {
      trigger()
    })
  }

  private registerConnection(netConn: connection.NetConnection): Promise<void> {
    return new Promise((resolve, reject) => {
      netConn.register((err: Error) => {
        if (err) {
          reject(err)
        } else {
          resolve()
        }
      })
    })
  }

  private unregisterConnection(netConn: connection.NetConnection | undefined): Promise<void> {
    if (!netConn) {
      return Promise.resolve()
    }
    return new Promise((resolve) => {
      netConn.unregister((_err: Error) => {
        resolve()
      })
    })
  }

  async subscribe(callback: NetworkUpdateCallback): Promise<void> {
    this.callback = callback
    if (this.subscribed) {
      await this.refresh(true)
      return
    }
    this.preDnsList = []
    this.preBestNetId = -1
    this.preSignature = ''
    this.lastSnapshot = emptySnapshot()

    // Register a specifier targeting physical bearers (Wi-Fi / Cellular / Ethernet) so
    // switching physical networks while VPN is active still emits callbacks.
    try {
      const specifier: connection.NetSpecifier = {
        netCapabilities: {
          bearerTypes: [
            connection.NetBearType.BEARER_WIFI,
            connection.NetBearType.BEARER_CELLULAR,
            connection.NetBearType.BEARER_ETHERNET,
          ],
        },
      }
      const phys = connection.createNetConnection(specifier)
      this.bindEvents(phys)
      await this.registerConnection(phys)
      this.physicalConnection = phys
    } catch (_) {
      this.physicalConnection = undefined
    }

    // Also register default net listener in parallel so WLAN+ route switches without
    // netLost still trigger the shared 200ms debounced refresh.
    try {
      const defConn = connection.createNetConnection()
      this.bindEvents(defConn)
      await this.registerConnection(defConn)
      this.defaultConnection = defConn
    } catch (_) {
      this.defaultConnection = undefined
    }

    this.subscribed = this.physicalConnection !== undefined || this.defaultConnection !== undefined
    await this.refresh(true)
  }

  async unsubscribe(): Promise<void> {
    this.clearRefreshDebounce()
    this.callback = undefined
    this.subscribed = false
    ++this.refreshSeq
    const phys = this.physicalConnection
    const defConn = this.defaultConnection
    this.physicalConnection = undefined
    this.defaultConnection = undefined
    this.preDnsList = []
    this.preBestNetId = -1
    this.preSignature = ''
    this.lastSnapshot = emptySnapshot()
    await this.unregisterConnection(phys)
    await this.unregisterConnection(defConn)
  }
}
