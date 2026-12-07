/** Jingyu plugin SDK v1 type declarations. */
export interface PluginBridge {
  postMessage(message: string): void;
  addEventListener(type: 'message', listener: (event: { data: string }) => void): void;
  removeEventListener?(type: 'message', listener: (event: { data: string }) => void): void;
}

export interface PluginSdkOptions {
  requestTimeoutMs?: number;
}

export interface PluginRegistration {
  handle: string;
  slot: string;
  [key: string]: unknown;
  unregister(): Promise<boolean>;
}

export interface PluginDocumentPayload {
  name: string;
  mime: 'application/vnd.openxmlformats-officedocument.wordprocessingml.document'
    | 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'
    | 'application/vnd.openxmlformats-officedocument.presentationml.presentation';
  /** Base64-encoded OOXML bytes; decoded size must be 1..40 KiB. */
  dataBase64: string;
  previewTitle: string;
  previewLines: string[];
}

export class PluginBridgeError extends Error {
  readonly code: number;
  readonly data?: unknown;
}

export interface PluginSdk {
  request<T = unknown>(method: string, params?: Record<string, unknown>): Promise<T>;
  notify(method: string, params?: Record<string, unknown>): void;
  subscribe(method: string, handler: (params: Record<string, unknown>) => void): () => void;
  dispose(): void;
  host: {
    getInfo(): Promise<{ bundleId: string; pluginId: string; platform: string; apiVersion: number }>;
    log(message: string): void;
  };
  ui: {
    setTitle(title: string): Promise<void>;
    close(): Promise<void>;
    toast(message: string): Promise<void>;
    registerSlot(value: Record<string, unknown>): Promise<PluginRegistration>;
    unregisterSlot(handle: string): Promise<boolean>;
  };
  document: {
    save(value: PluginDocumentPayload): Promise<boolean>;
    present(value: PluginDocumentPayload): Promise<boolean>;
  };
  storage: {
    get(key: string): Promise<string | null>;
    set(key: string, value: string): Promise<boolean>;
    remove(key: string): Promise<boolean>;
    keys(): Promise<string[]>;
  };
  settings: {
    read(): Promise<Record<string, unknown>>;
    write(config: Record<string, unknown>): Promise<boolean>;
  };
  events: {
    on(name: string, handler: (params: Record<string, unknown>) => void): Promise<() => void>;
    off(name: string): Promise<boolean>;
  };
}

export function createPluginSdk(bridge?: PluginBridge, options?: PluginSdkOptions): PluginSdk;