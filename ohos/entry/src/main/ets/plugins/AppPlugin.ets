import {
  FlutterPlugin,
  FlutterPluginBinding,
  MethodCall,
  MethodCallHandler,
  MethodChannel,
  MethodResult,
} from '@ohos/flutter_ohos';
import { deviceInfo } from '@kit.BasicServicesKit';
import { connection } from '@kit.NetworkKit';
import { fileIo } from '@kit.CoreFileKit';
import { promptAction } from '@kit.ArkUI';
import { globalState } from '../GlobalState';
import EntryAbility from '../entryability/EntryAbility';

export default class AppPlugin implements FlutterPlugin, MethodCallHandler {
  private parent: EntryAbility
  private channel: MethodChannel | undefined
  private netConnection: connection.NetConnection | undefined
  private watchingNetwork: boolean = false

  constructor(entryAbility: EntryAbility) {
    this.parent = entryAbility
  }

  getUniqueClassName(): string {
    return "AppPlugin"
  }

  onAttachedToEngine(binding: FlutterPluginBinding): void {
    this.channel = new MethodChannel(binding.getBinaryMessenger(), "com.follow.clash/app")
    this.channel.setMethodCallHandler(this)
  }

  onDetachedFromEngine(binding: FlutterPluginBinding): void {
    this.stopWatchingNetwork()
    if (this.channel != null) {
      this.channel.setMethodCallHandler(null)
    }
  }

  onMethodCall(call: MethodCall, result: MethodResult): void {
    switch (call.method) {
      case "moveTaskToBack":
        this.parent.handleMoveTaskToBack(result)
        break
      case "updateExcludeFromRecents": {
        const value = this.readBoolArg(call.args, 'value', false)
        globalState.excludeFromRecent = value
        result.success(true)
        break
      }
      case "initShortcuts":
        result.success(true)
        break
      case "getDeviceInfo":
        result.success(new Map<string, Object>([
          ['sdkInt', deviceInfo.sdkApiVersion],
          ['isTelevision', false],
        ]))
        break
      case "getDeviceNames": {
        const names: string[] = []
        const market = (deviceInfo.marketName ?? '').trim()
        const model = (deviceInfo.productModel ?? '').trim()
        if (market.length > 0) names.push(market)
        if (model.length > 0 && !names.includes(model)) names.push(model)
        result.success(names)
        break
      }
      case "watchNetwork": {
        const enable = call.args === true
        if (enable) this.startWatchingNetwork()
        else this.stopWatchingNetwork()
        result.success(true)
        break
      }
      case "getPackages":
        // OHOS cannot enumerate installed apps silently; return empty so editing
        // manual bundle lists never pops up the system antifraud picker.
        result.success("[]")
        break
      case "pickPackagesByAntifraudPicker":
        this.parent.handlePickPackagesByAntifraudPicker(result)
        break
      case "getChinaPackageNames":
        result.success("[]")
        break
      case "getPackageIcon":
        result.success("")
        break
      case "getPackageLabel":
        result.success(null)
        break
      case "isInstalledAppsPermissionGranted":
        result.success(true)
        break
      case "requestInstalledAppsPermission":
        result.success(false)
        break
      case "requestLocalNetworkPermission":
        result.success(true)
        break
      case "openAppSettings":
        result.success(false)
        break
      case "isBootRestoreEnabled":
        result.success(false)
        break
      case "setBootRestore":
        result.success(false)
        break
      case "getLastExitInfo":
        result.success(null)
        break
      case "extractAsset":
        this.handleExtractAsset(call, result)
        break
      case "enqueueDownload":
      case "queryDownload":
        result.error('UNSUPPORTED', 'System download manager is unavailable on OHOS', null)
        break
      case "clearDownloads":
        result.success(true)
        break
      case "canRequestPackageInstalls":
        result.success(false)
        break
      case "openInstallPermissionSettings":
        result.success(false)
        break
      case "installPackage":
        result.success(null)
        break
      case "locateCaCertificate":
        result.success(new Map<string, Object>([
          ['user', false],
          ['system', false],
          ['root', false],
        ]))
        break
      case "hasRootAccess":
        result.success(false)
        break
      case "installCaCertificateWithRoot":
        result.success(null)
        break
      case "removeCaCertificateWithRoot":
        result.success(false)
        break
      case "installCaCertificate":
        result.success(null)
        break
      case "openCertificateSettings":
        result.success(false)
        break
      case "tip": {
        const message = this.readStringArg(call.args, 'message', '')
        if (message.length > 0) {
          try {
            promptAction.showToast({ message })
          } catch (_) {}
        }
        result.success(true)
        break
      }
      case "startBackgroundRunning":
      case "stopBackgroundRunning":
        // Do not keep the main Flutter UI process alive with TASK_KEEPING;
        // VpnExtAbility owns background VPN execution.
        result.success(true)
        break
      default:
        result.notImplemented()
        break
    }
  }

  private readArg(args: Object | undefined, key: string): Object | undefined {
    if (args === undefined || args === null) return undefined
    if (args instanceof Map) {
      return (args as Map<string, Object>).get(key)
    }
    const record = args as Record<string, Object>
    return record[key]
  }

  private readBoolArg(args: Object | undefined, key: string, fallback: boolean): boolean {
    const value = this.readArg(args, key)
    return typeof value === 'boolean' ? value : fallback
  }

  private readStringArg(args: Object | undefined, key: string, fallback: string): string {
    const value = this.readArg(args, key)
    return typeof value === 'string' ? value : fallback
  }

  private handleExtractAsset(call: MethodCall, result: MethodResult): void {
    const asset = this.readStringArg(call.args, 'asset', '')
    const destPath = this.readStringArg(call.args, 'path', '')
    if (asset.length === 0 || destPath.length === 0) {
      result.error('INVALID_ARGUMENT', 'asset and path are required', null)
      return
    }
    const rawPath = asset.startsWith('flutter_assets/') ? asset : `flutter_assets/${asset}`
    try {
      const lastSlash = destPath.lastIndexOf('/')
      if (lastSlash > 0) {
        const dir = destPath.slice(0, lastSlash)
        if (!fileIo.accessSync(dir)) {
          fileIo.mkdirSync(dir, true)
        }
      }
      const bytes = this.parent.context.resourceManager.getRawFileContentSync(rawPath)
      const file = fileIo.openSync(destPath, fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.WRITE_ONLY)
      try {
        fileIo.writeSync(file.fd, bytes.buffer)
      } finally {
        fileIo.closeSync(file)
      }
      result.success(true)
    } catch (err) {
      const message = (err as Error)?.message ?? `${err}`
      result.error('EXTRACT_ASSET_FAILED', `Failed to extract ${rawPath}: ${message}`, null)
    }
  }

  private startWatchingNetwork(): void {
    if (this.watchingNetwork) return
    this.watchingNetwork = true
    try {
      this.netConnection = connection.createNetConnection()
      const emitState = () => {
        if (!this.watchingNetwork) return
        this.publishCurrentNetworkState()
      }
      this.netConnection.on('netAvailable', emitState)
      this.netConnection.on('netCapabilitiesChange', emitState)
      this.netConnection.on('netLost', emitState)
      this.netConnection.on('netUnavailable', emitState)
      this.netConnection.register(() => {
        emitState()
      })
    } catch (_) {
      this.watchingNetwork = false
    }
  }

  private stopWatchingNetwork(): void {
    if (!this.watchingNetwork && !this.netConnection) return
    this.watchingNetwork = false
    const conn = this.netConnection
    this.netConnection = undefined
    if (conn) {
      try {
        conn.unregister(() => {})
      } catch (_) {}
    }
  }

  private publishCurrentNetworkState(): void {
    try {
      connection.getDefaultNet().then((netHandle: connection.NetHandle) => {
        return connection.getNetCapabilities(netHandle)
      }).then((caps: connection.NetCapabilities) => {
        const bearers = caps.bearerTypes ?? []
        const wifi = bearers.includes(connection.NetBearType.BEARER_WIFI)
        const vpn = bearers.includes(connection.NetBearType.BEARER_VPN)
        this.channel?.invokeMethod('networkChanged', new Map<string, Object>([
          ['wifi', wifi],
          ['vpn', vpn],
        ]))
      }).catch(() => {
        this.channel?.invokeMethod('networkChanged', new Map<string, Object>([
          ['wifi', false],
          ['vpn', false],
        ]))
      })
    } catch (_) {
      this.channel?.invokeMethod('networkChanged', new Map<string, Object>([
        ['wifi', false],
        ['vpn', false],
      ]))
    }
  }
}
