import { common } from '@kit.AbilityKit'
import { formBindingData, formProvider } from '@kit.FormKit'
import { fileIo as fs } from '@kit.CoreFileKit'
import { util } from '@kit.ArkTS'
import { rpc } from '@kit.IPCKit'

interface VpnCardRegistration { id: string; token: string }
interface VpnCardSummary {
  profileName: string
  easyTier: boolean
  ready: boolean
  easyTierStatus?: string
  vpnStatus?: string
}
export interface VpnCardRequest { formId: string; token: string; enable?: boolean }
interface VpnCardData {
  formId: string
  cardToken: string
  vpnStatus: string
  controlReady: boolean
  profileName: string
  easyTierEnabled: boolean
  easyTierStatus: string
}

export class VpnCardReply implements rpc.Parcelable {
  marshalling(sequence: rpc.MessageSequence): boolean {
    sequence.writeString('received')
    return true
  }
  unmarshalling(sequence: rpc.MessageSequence): boolean {
    sequence.readString()
    return true
  }
}

// Persist card authorization and a non-sensitive summary, never VPN credentials.
// Strictly deduplicates summary/status writes and FormKit IPC pushes to avoid idle battery drain.
export default class VpnCardManager {
  private static lastPublishedKey: string | undefined
  private context: common.Context

  constructor(context: common.Context) {
    this.context = context
  }

  private read(name: string): string {
    try {
      return fs.readTextSync(`${this.context.filesDir}/${name}.json`)
    } catch (_) {
      return ''
    }
  }

  private write(name: string, value: string): void {
    const target = `${this.context.filesDir}/${name}.json`
    const temporary = `${target}.tmp`
    const file = fs.openSync(temporary, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC)
    try {
      fs.writeSync(file.fd, value)
    } finally {
      fs.closeSync(file)
    }
    fs.renameSync(temporary, target)
  }

  private registrations(): VpnCardRegistration[] {
    try {
      const rows = JSON.parse(this.read('vpn-card-ids')) as VpnCardRegistration[]
      return rows.filter((row: VpnCardRegistration) => /^\d+$/.test(row.id) && typeof row.token === 'string')
    } catch (_) {
      return []
    }
  }

  private summary(): VpnCardSummary {
    try {
      const value = JSON.parse(this.read('vpn-card-summary')) as VpnCardSummary
      if (typeof value.profileName !== 'string' || typeof value.easyTier !== 'boolean' || typeof value.ready !== 'boolean') {
        throw new Error('Invalid card summary')
      }
      return value
    } catch (_) {
      return { profileName: '', easyTier: false, ready: false }
    }
  }

  private writeSummaryIfChanged(summary: VpnCardSummary): boolean {
    const serialized = JSON.stringify(summary)
    const existingRaw = this.read('vpn-card-summary')
    if (existingRaw === serialized) {
      return false
    }
    this.write('vpn-card-summary', serialized)
    return true
  }

  private pushForms(summary: VpnCardSummary, status: string, ready?: boolean, force: boolean = false): void {
    const effectiveReady = ready ?? summary.ready
    const publishKey = JSON.stringify([
      status,
      effectiveReady,
      summary.profileName,
      summary.easyTier,
      summary.easyTier ? (summary.easyTierStatus ?? 'unknown') : 'disabled',
    ])
    if (!force && VpnCardManager.lastPublishedKey === publishKey) {
      return
    }
    const rows = this.registrations()
    VpnCardManager.lastPublishedKey = publishKey
    if (rows.length === 0) {
      return
    }
    for (const registration of rows) {
      try {
        formProvider.updateForm(registration.id, this.dataFromSummary(registration, summary, status, effectiveReady)).catch(() => {})
      } catch (_) {}
    }
  }

  register(id: string): formBindingData.FormBindingData {
    const rows = this.registrations()
    let registration = rows.find((row: VpnCardRegistration) => row.id === id)
    if (!registration && /^\d+$/.test(id)) {
      registration = { id, token: util.generateRandomUUID(true) }
      rows.push(registration)
      this.write('vpn-card-ids', JSON.stringify(rows))
    }
    const summary = this.summary()
    return this.dataFromSummary(
      registration ?? { id: '', token: '' },
      summary,
      summary.vpnStatus ?? 'unknown',
      summary.ready,
    )
  }

  remove(id: string): void {
    this.write('vpn-card-ids', JSON.stringify(this.registrations().filter((row: VpnCardRegistration) => row.id !== id)))
  }

  accepts(request: VpnCardRequest): boolean {
    return typeof request.formId === 'string' && typeof request.token === 'string' &&
      this.registrations().some((row: VpnCardRegistration) => row.id === request.formId && row.token === request.token)
  }

  updateSummary(profileName: string, easyTier: boolean): void {
    try {
      const summary = this.summary()
      summary.profileName = profileName.slice(0, 64)
      summary.easyTier = easyTier
      if (!easyTier) summary.easyTierStatus = 'disabled'
      else if (!summary.easyTierStatus || summary.easyTierStatus === 'disabled') summary.easyTierStatus = 'unknown'
      this.writeSummaryIfChanged(summary)
    } catch (_) {}
  }

  setReady(ready: boolean): void {
    try {
      const summary = this.summary()
      if (summary.ready === ready) return
      summary.ready = ready
      this.writeSummaryIfChanged(summary)
    } catch (_) {}
  }

  setEasyTierStatus(status: string): void {
    if (!['disabled', 'starting', 'ready', 'unavailable', 'stopped'].includes(status)) return
    try {
      const summary = this.summary()
      summary.easyTierStatus = summary.easyTier ? status : 'disabled'
      const vpnStatus = summary.vpnStatus ?? 'unknown'
      this.writeSummaryIfChanged(summary)
      this.pushForms(summary, vpnStatus)
    } catch (_) {}
  }

  private dataFromSummary(
    registration: VpnCardRegistration,
    summary: VpnCardSummary,
    status: string,
    ready: boolean,
  ): formBindingData.FormBindingData {
    const data: VpnCardData = {
      formId: registration.id,
      cardToken: registration.token,
      vpnStatus: status,
      controlReady: ready,
      profileName: summary.profileName,
      easyTierEnabled: summary.easyTier,
      easyTierStatus: summary.easyTier ? (summary.easyTierStatus ?? 'unknown') : 'disabled',
    }
    return formBindingData.createFormBindingData(data)
  }

  publish(status: string, ready?: boolean): void {
    let summary = this.summary()
    try {
      const changed = summary.vpnStatus !== status
      summary.vpnStatus = status
      if (ready !== undefined) summary.ready = ready
      if (!summary.easyTier) summary.easyTierStatus = 'disabled'
      else if (status === 'stopped') summary.easyTierStatus = 'stopped'
      else if (status === 'starting' && changed) summary.easyTierStatus = 'starting'
      else if (status === 'connected') summary.easyTierStatus = 'ready'
      else if (status === 'failed') summary.easyTierStatus = 'unavailable'
      this.writeSummaryIfChanged(summary)
    } catch (_) {}
    this.pushForms(summary, status, ready)
  }
}
