export enum AccessControlMode {
  ACCEPT_SELECTED = "acceptSelected",
  REJECT_SELECTED = "rejectSelected",
}

export class AccessControlProps {
  enable: boolean = false
  mode: AccessControlMode = AccessControlMode.ACCEPT_SELECTED
  acceptList: string[] = []
  rejectList: string[] = []

  constructor() {
  }
}

export class EasyTierProps {
  enable: boolean = false
  ipv6: boolean = false
  networkName: string = ''
  networkSecret: string = ''
  peerUrls: string[] = []
  cidrs: string[] = []
}

export class VpnOptions {
  enable: boolean = false
  port: number = 0
  ipv6: boolean = false
  dnsHijacking: boolean = false
  accessControlProps: AccessControlProps = new AccessControlProps()
  allowBypass: boolean = false
  systemProxy: boolean = false
  bypassDomain: string[] = []
  stack: string = ""
  routeAddress: string[] = []
  routes: string[] = []
  inet4Address: string = ''
  inet6Address: string = ''
  mtu: number = 1400
  congestionController: string = ''
  easyTier: EasyTierProps = new EasyTierProps()
  easyTierRouteConfigTag: string = ''

  constructor() {
  }
}

export class SetupParams {
  testUrl: string = ""
  selectedMap: Record<string, string> = {}

  constructor() {
  }
}

export class ServiceRunId {
  generation: number = 0
  serial: number = 0
}

export class ServiceRunSnapshot {
  options: VpnOptions = new VpnOptions()
  startedAt: number = 0
}

export class ServiceObservation {
  seq: number = 0
  intent: number = 0
  wanted: boolean = false
  paused: boolean = false
  settled: boolean = true
  owner: number | null = null
  failure: string | null = null
  failureMessage: string | null = null
  failedControl: number | null = null
  failedOperation: number | null = null
  run: ServiceRunId | null = null
  actual: ServiceRunSnapshot | null = null
}

export class State {
  startTip: string = "Starting VPN..."
  stopTip: string = "Stopping VPN..."
  crashlytics: boolean = true
  currentProfileName: string = "FlClash"
  stopText: string = "Stop"
  onlyStatisticsProxy: boolean = false
  openLogs: boolean = false
  showStopAction: boolean = true
  mitm: boolean = false
  externalController: string = ""
  externalControllerCors: boolean = false
  vpnOptions: VpnOptions | null = null
  setupParams: SetupParams | null = null

  constructor() {
  }
}
