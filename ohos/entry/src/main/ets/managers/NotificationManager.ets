import { common, wantAgent, WantAgent } from '@kit.AbilityKit'
import { backgroundTaskManager } from '@kit.BackgroundTasksKit'
import { commonEventManager } from '@kit.BasicServicesKit'

const RETRY_DELAYS_MS: number[] = [1000, 3000, 5000]

/**
 * Manages the `TASK_KEEPING` continuous task strictly while the VPN is active
 * so HarmonyOS `aoco_lmkd` does not kill the app / `VpnExtAbility` under memory
 * pressure. Releases the task immediately when the VPN stops or `SERVICE_STOP`
 * fires, and caps cancel retries to avoid unbounded restart loops.
 */
export default class NotificationManager {
  private context: common.UIAbilityContext
  private subscriber: commonEventManager.CommonEventSubscriber | undefined
  private subscribed: boolean = false
  private desiredActive: boolean = false
  private running: boolean = false
  private starting: boolean = false
  private cancelListenerRegistered: boolean = false
  private retryTimer: number | undefined
  private retryAttempt: number = 0
  private startEpoch: number = 0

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

  startContinuousTask(): Promise<void> {
    this.desiredActive = true
    this.startEpoch += 1
    this.clearRetryTimer()
    this.retryAttempt = 0
    return this.ensureContinuousTask()
  }

  stopContinuousTask(): Promise<void> {
    this.desiredActive = false
    this.running = false
    this.retryAttempt = 0
    this.clearRetryTimer()
    this.unregisterCancelListener()
    return backgroundTaskManager.stopBackgroundRunning(this.context).catch(() => {})
  }

  private clearRetryTimer(): void {
    if (this.retryTimer !== undefined) {
      clearTimeout(this.retryTimer)
      this.retryTimer = undefined
    }
  }

  private unregisterCancelListener(): void {
    if (!this.cancelListenerRegistered) return
    this.cancelListenerRegistered = false
    try {
      backgroundTaskManager.off('continuousTaskCancel')
    } catch (_) {}
  }

  private registerCancelListener(): void {
    if (this.cancelListenerRegistered) return
    this.cancelListenerRegistered = true
    try {
      backgroundTaskManager.on(
        'continuousTaskCancel',
        (_cancelInfo: backgroundTaskManager.ContinuousTaskCancelInfo) => {
          this.running = false
          if (!this.desiredActive) {
            this.unregisterCancelListener()
            return
          }
          this.scheduleRetry()
        },
      )
    } catch (_) {
      this.cancelListenerRegistered = false
    }
  }

  private scheduleRetry(): void {
    if (!this.desiredActive || this.retryTimer !== undefined) return
    if (this.retryAttempt >= RETRY_DELAYS_MS.length) return
    const delay = RETRY_DELAYS_MS[this.retryAttempt]
    this.retryAttempt += 1
    this.retryTimer = setTimeout(() => {
      this.retryTimer = undefined
      if (!this.desiredActive || this.running || this.starting) return
      this.ensureContinuousTask().catch(() => {})
    }, delay)
  }

  private ensureContinuousTask(): Promise<void> {
    if (!this.desiredActive || this.running || this.starting) {
      return Promise.resolve()
    }
    this.starting = true
    const epoch = this.startEpoch
    const wantAgentInfo: wantAgent.WantAgentInfo = {
      wants: [{
        bundleName: this.context.applicationInfo.name,
        abilityName: 'EntryAbility',
      }],
      actionType: wantAgent.OperationType.START_ABILITY,
      requestCode: 0,
      actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG],
    }
    return wantAgent.getWantAgent(wantAgentInfo).then((wantAgentObj: WantAgent): Promise<void> => {
      if (!this.desiredActive || this.startEpoch !== epoch) {
        return Promise.resolve()
      }
      this.registerCancelListener()
      return backgroundTaskManager.startBackgroundRunning(
        this.context,
        backgroundTaskManager.BackgroundMode.TASK_KEEPING,
        wantAgentObj,
      ).then((): Promise<void> => {
        if (!this.desiredActive) {
          this.unregisterCancelListener()
          return backgroundTaskManager.stopBackgroundRunning(this.context).catch(() => {})
        }
        if (this.startEpoch !== epoch) {
          return Promise.resolve()
        }
        this.running = true
        this.retryAttempt = 0
        return Promise.resolve()
      })
    }).catch(() => {
      this.running = false
      if (this.desiredActive && this.startEpoch === epoch) {
        this.scheduleRetry()
      }
    }).finally(() => {
      this.starting = false
      if (
        this.desiredActive &&
        !this.running &&
        this.retryTimer === undefined &&
        this.startEpoch !== epoch
      ) {
        this.ensureContinuousTask().catch(() => {})
      }
    })
  }
}
