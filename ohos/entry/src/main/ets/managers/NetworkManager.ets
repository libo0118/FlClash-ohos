import { connection } from "@kit.NetworkKit"

export type NetworkUpdateCallback = (dnsServers: string[], interfaceChanged: boolean) => void

interface PhysicalCandidate {
  netId: number
  priority: number
  dnsServers: string[]
}

export default class NetworkManager {
  private defaultConnection: connection.NetConnection | undefined
  private physicalConnection: connection.NetConnection | undefined
  private preDnsList: string[] = []
  private preBestNetId: number = -1
  private subscribed: boolean = false
  private callback: NetworkUpdateCallback | undefined
  private refreshSeq: number = 0

  private isVpnBearer(bearerTypes: connection.NetBearType[]): boolean {
    return bearerTypes.includes(connection.NetBearType.BEARER_VPN)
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
        const candidate: PhysicalCandidate = {
          netId: handle.netId,
          priority: this.bearerPriority(bearers, handle.netId === defaultNetId),
          dnsServers,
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

  async refresh(forceNotify: boolean = false): Promise<string[]> {
    const seq = ++this.refreshSeq
    const picked = await this.inspectPhysicalNetworks()
    if (seq !== this.refreshSeq) {
      return this.preDnsList.slice()
    }
    const bestId = picked ? picked.netId : -1
    const dnsList = picked ? picked.dnsServers : []
    const interfaceChanged = this.preBestNetId !== -1 && bestId !== -1 && bestId !== this.preBestNetId
    const dnsChanged = dnsList.length !== this.preDnsList.length ||
      dnsList.some((dns: string, i: number) => dns !== this.preDnsList[i])

    if (bestId !== -1) {
      this.preBestNetId = bestId
    }
    if (dnsChanged) {
      this.preDnsList = dnsList.slice()
    }

    const shouldNotify = (forceNotify && dnsList.length > 0) || dnsChanged || interfaceChanged
    if (shouldNotify && this.callback) {
      this.callback(dnsList.slice(), interfaceChanged)
    }
    return dnsList
  }

  getLastDnsServers(): string[] {
    return this.preDnsList.slice()
  }

  private bindEvents(netConn: connection.NetConnection): void {
    const trigger = (): void => {
      this.refresh(false).catch(() => {})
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

    // Also register default net listener as a fallback on ROMs that restrict NetSpecifier.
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
    this.callback = undefined
    this.subscribed = false
    ++this.refreshSeq
    const phys = this.physicalConnection
    const defConn = this.defaultConnection
    this.physicalConnection = undefined
    this.defaultConnection = undefined
    this.preDnsList = []
    this.preBestNetId = -1
    await this.unregisterConnection(phys)
    await this.unregisterConnection(defConn)
  }
}
