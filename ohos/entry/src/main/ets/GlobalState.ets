import { State } from './models/State'

export enum RunState {
  start, pending, stop
}

export class GlobalState {
  get state(): State {
    if (!AppStorage.has('shared_state')) AppStorage.setOrCreate('shared_state', new State())
    return AppStorage.get('shared_state') as State
  }
  set state(state: State) {
    AppStorage.setOrCreate('shared_state', state)
  }
  get runTime(): number {
    if (!AppStorage.has('run_time')) AppStorage.setOrCreate('run_time', 0)
    return AppStorage.get('run_time') as number
  }
  set runTime(timestamp: number) {
    AppStorage.setOrCreate('run_time', timestamp)
  }
  get runState(): RunState {
    if (!AppStorage.has('run_state')) AppStorage.setOrCreate('run_state', RunState.stop)
    return AppStorage.get('run_state') as RunState
  }
  set runState(state: RunState) {
    AppStorage.setOrCreate('run_state', state)
  }
  get excludeFromRecent(): boolean {
    if (!AppStorage.has('exclude_recent')) AppStorage.setOrCreate('exclude_recent', false)
    return AppStorage.get<boolean>('exclude_recent') as boolean
  }
  set excludeFromRecent(state: boolean) {
    AppStorage.setOrCreate('exclude_recent', state)
  }
  get excludeState(): boolean {
    if (!AppStorage.has('exclude_state')) AppStorage.setOrCreate('exclude_state', false)
    return AppStorage.get<boolean>('exclude_state') as boolean
  }
  set excludeState(state: boolean) {
    AppStorage.setOrCreate('exclude_state', state)
  }
  get socketPath(): string {
    if (!AppStorage.has('concord_socket_path')) AppStorage.setOrCreate('concord_socket_path', '')
    return AppStorage.get<string>('concord_socket_path') as string
  }
  set socketPath(value: string) {
    AppStorage.setOrCreate('concord_socket_path', value)
  }
  get socketToken(): string {
    if (!AppStorage.has('concord_socket_token')) AppStorage.setOrCreate('concord_socket_token', '')
    return AppStorage.get<string>('concord_socket_token') as string
  }
  set socketToken(value: string) {
    AppStorage.setOrCreate('concord_socket_token', value)
  }
  get observationSeq(): number {
    if (!AppStorage.has('service_obs_seq')) AppStorage.setOrCreate('service_obs_seq', 0)
    return AppStorage.get<number>('service_obs_seq') as number
  }
  set observationSeq(value: number) {
    AppStorage.setOrCreate('service_obs_seq', value)
  }
  get observationIntent(): number {
    if (!AppStorage.has('service_obs_intent')) AppStorage.setOrCreate('service_obs_intent', 0)
    return AppStorage.get<number>('service_obs_intent') as number
  }
  set observationIntent(value: number) {
    AppStorage.setOrCreate('service_obs_intent', value)
  }
  get observationGeneration(): number {
    if (!AppStorage.has('service_obs_generation')) AppStorage.setOrCreate('service_obs_generation', 1)
    return AppStorage.get<number>('service_obs_generation') as number
  }
  set observationGeneration(value: number) {
    AppStorage.setOrCreate('service_obs_generation', value)
  }
  get observationSerial(): number {
    if (!AppStorage.has('service_obs_serial')) AppStorage.setOrCreate('service_obs_serial', 0)
    return AppStorage.get<number>('service_obs_serial') as number
  }
  set observationSerial(value: number) {
    AppStorage.setOrCreate('service_obs_serial', value)
  }
}

export const globalState = new GlobalState()