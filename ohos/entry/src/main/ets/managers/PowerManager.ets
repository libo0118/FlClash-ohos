import { commonEventManager } from '@kit.BasicServicesKit'

const SCREEN_OFF_DEBOUNCE_MS = 15000

export default class PowerManager {
  private subscriber: commonEventManager.CommonEventSubscriber | undefined
  private subscribed: boolean = false
  private onScreenChanged: (on: boolean) => void
  private onIdleChanged: (sleeping: boolean) => void
  private screenOn: boolean = true
  private sleeping: boolean = false
  private screenOffTimer: number | undefined

  constructor(
    onScreenChanged: (on: boolean) => void,
    onIdleChanged: (sleeping: boolean) => void,
  ) {
    this.onScreenChanged = onScreenChanged
    this.onIdleChanged = onIdleChanged
    this.subscriber = commonEventManager.createSubscriberSync({
      events: [
        commonEventManager.Support.COMMON_EVENT_SCREEN_OFF,
        commonEventManager.Support.COMMON_EVENT_SCREEN_ON,
        commonEventManager.Support.COMMON_EVENT_DEVICE_IDLE_MODE_CHANGED,
      ],
    } as commonEventManager.CommonEventSubscribeInfo)
  }

  private clearScreenOffTimer(): void {
    if (this.screenOffTimer !== undefined) {
      clearTimeout(this.screenOffTimer)
      this.screenOffTimer = undefined
    }
  }

  private dispatchScreenState(on: boolean): void {
    if (on) {
      this.clearScreenOffTimer()
      if (!this.screenOn) {
        this.screenOn = true
        this.onScreenChanged(true)
      }
      return
    }
    if (!this.screenOn || this.screenOffTimer !== undefined) return
    // Delay brief screen-off transitions to avoid thrashing on quick wakeups.
    this.screenOffTimer = setTimeout(() => {
      this.screenOffTimer = undefined
      if (this.screenOn) {
        this.screenOn = false
        this.onScreenChanged(false)
      }
    }, SCREEN_OFF_DEBOUNCE_MS)
  }

  private dispatchIdleState(rawSleeping: Object | undefined): void {
    if (typeof rawSleeping !== 'boolean') return
    if (this.sleeping === rawSleeping) return
    this.sleeping = rawSleeping
    this.onIdleChanged(rawSleeping)
  }

  subscribe(): Promise<void> {
    if (this.subscribed || !this.subscriber) return Promise.resolve()
    this.subscribed = true
    return commonEventManager.subscribeToEvent(
      this.subscriber,
      (commonEventData: commonEventManager.CommonEventData) => {
        const event = commonEventData.event
        if (event === commonEventManager.Support.COMMON_EVENT_SCREEN_OFF) {
          this.dispatchScreenState(false)
        } else if (event === commonEventManager.Support.COMMON_EVENT_SCREEN_ON) {
          this.dispatchScreenState(true)
        } else if (event === commonEventManager.Support.COMMON_EVENT_DEVICE_IDLE_MODE_CHANGED) {
          this.dispatchIdleState(commonEventData.parameters?.['sleeping'] as Object | undefined)
        }
      },
    ).catch((err: Error) => {
      this.subscribed = false
      throw err
    })
  }

  unsubscribe(): Promise<void> {
    this.clearScreenOffTimer()
    if (!this.subscribed || !this.subscriber) return Promise.resolve()
    this.subscribed = false
    try {
      commonEventManager.unsubscribe(this.subscriber)
    } catch (_) {}
    return Promise.resolve()
  }
}
