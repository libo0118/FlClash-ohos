import { common } from '@kit.AbilityKit'
import { backgroundTaskManager } from '@kit.BackgroundTasksKit'
import { commonEventManager } from '@kit.BasicServicesKit'

/**
 * Low-power HarmonyOS notification/background manager.
 *
 * The VPN runs in the dedicated `VpnExtAbility` (:vpn) process managed by the
 * system VPN lifecycle. Keeping a continuous background task on the main
 * Flutter UI `EntryAbility` prevented HarmonyOS from freezing the 269 MB UI
 * process in background and caused heavy idle CPU drain. Therefore this
 * manager intentionally does NOT request a continuous background task on the
 * UI process, and only ensures any legacy task is cleanly stopped.
 */
export default class NotificationManager {
  private context: common.UIAbilityContext
  private subscriber: commonEventManager.CommonEventSubscriber | undefined
  private subscribed: boolean = false

  constructor(context: common.UIAbilityContext) {
    this.context = context
    this.subscriber = commonEventManager.createSubscriberSync({
      events: ['SERVICE_STOP'],
    } as commonEventManager.CommonEventSubscribeInfo)
  }

  subscribe(): Promise<void> {
    if (this.subscribed || !this.subscriber) return Promise.resolve()
    this.subscribed = true
    return commonEventManager.subscribeToEvent(
      this.subscriber,
      (commonEventData: commonEventManager.CommonEventData) => {
        if (commonEventData.event === 'SERVICE_STOP') {
          this.stopContinuousTask().catch(() => {})
        }
      },
    ).catch((err: Error) => {
      this.subscribed = false
      throw err
    })
  }

  unsubscribe(): Promise<void> {
    if (this.subscribed && this.subscriber) {
      this.subscribed = false
      try {
        commonEventManager.unsubscribe(this.subscriber)
      } catch (_) {}
    }
    return this.stopContinuousTask().catch(() => {})
  }

  private stopContinuousTask(): Promise<void> {
    try {
      backgroundTaskManager.off('continuousTaskCancel')
    } catch (_) {}
    return backgroundTaskManager.stopBackgroundRunning(this.context).catch(() => {})
  }
}
