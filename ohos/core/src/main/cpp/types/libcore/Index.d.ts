export const startCore: () => boolean;
export const startListen: (socketPath: string, token: string) => number;
export const stopListen: () => void;
export const setPlatformHost: (
  protectOrProcessProtected?: boolean | ((fd: number) => Promise<boolean> | boolean) | null,
) => boolean;
export const adoptTunFd: (fd: number) => number;
export const openLocalSession: (
  onFrame: (data: ArrayBuffer) => void,
  onClosed?: () => void,
) => number;
export const sendLocalFrame: (session: number, data: ArrayBuffer | Uint8Array) => boolean;
export const closeLocalSession: (session: number) => void;
