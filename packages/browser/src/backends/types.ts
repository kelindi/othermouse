// In-process view of a browser backend. Socket backends (extension via native host) are
// wrapped by the JSON-RPC client in ./socket.ts; in-process backends (managed Chromium, mcpapps) implement this directly.
// Shared contract with extension/background.js: do not change shapes without updating both sides.

export type BackendType = "iab" | "dot" | "extension" | "cdp" | "mcpapps";

export interface BackendInfo {
  type: BackendType;
  name: string;
  family?: string;
  version?: string;
  discoveryScope?: "session";
  apiSupportOverrides?: Record<string, boolean>;
  capabilities: { browser: string[]; tab: string[] };
  metadata?: { extensionInstanceId?: string; sessionId?: string };
  executionPolicy?: { documentOnly?: boolean; clickDispatch?: "synthetic" | "physical" };
  profileName?: string;
}

/** Merged into every session-scoped request. */
export interface SessionParams {
  session_id: string;
  turn_id: string;
  session_context: "live";
}

export interface BackendTab { id: string; providerTabId?: string; url?: string; title?: string }
export interface BackendUserTab extends BackendTab { providerTabId: string; lastOpened?: string; tabGroup?: string }
export interface CdpTarget { tabId: string; sessionId?: string }

/** Notifications backend → service. */
export type BackendEvent =
  | { method: "onCDPEvent"; params: { source: CdpTarget; method: string; params: unknown } }
  | { method: "onCDPDetach"; params: { tabId: string; reason: string } }
  | { method: "onDownloadChange"; params: { id: string; filename: string; url: string; status: string } }
  | { method: "onPageEvent"; params: { tabId: string; type: string } };

export interface Backend {
  /** Stable id for this connection (socket path or "iab"/"mcpapps"). */
  readonly key: string;
  getInfo(): Promise<BackendInfo>;
  getTabs(p: SessionParams): Promise<{ tabs: BackendTab[] }>;
  getUserTabs(p: SessionParams): Promise<{ tabs: BackendUserTab[] }>;
  getUserHistory(p: SessionParams & { queries?: string[]; limit?: number; from?: string; to?: string }): Promise<{ items: { url: string; title?: string; dateVisited: string }[] }>;
  createTab(p: SessionParams & { preferredWindowId?: string }): Promise<{ id: string }>;
  claimUserTab(p: SessionParams & { tabId: string }): Promise<{ id: string; title?: string; url?: string }>;
  markTab(p: SessionParams & { tabId: string; status: "handoff" | "deliverable" }): Promise<Record<string, never>>;
  nameSession(p: SessionParams & { name: string }): Promise<Record<string, never>>;
  attach(p: SessionParams & { tabId: string }): Promise<Record<string, never>>;
  detach(p: SessionParams & { tabId: string }): Promise<Record<string, never>>;
  executeCdp(p: SessionParams & { target: CdpTarget; method: string; commandParams?: Record<string, unknown> }): Promise<any>;
  getCommittedTabUrl(p: SessionParams & { tabId: string }): Promise<{ url: string }>;
  executeUnhandledCommand(p: SessionParams & { capability: string; command: string; args: unknown }): Promise<unknown>;
  moveMouse(p: SessionParams & { tabId: string; x: number; y: number }): void;
  allowDownload(p: SessionParams & { tabId: string }): Promise<Record<string, never>>;
  turnEnded(p: { session_id: string; turn_id: string }): Promise<Record<string, never>>;
  ping(): Promise<"pong">;
  /** Subscribe to backend notifications; returns an unsubscribe function. */
  onEvent(listener: (event: BackendEvent) => void): () => void;
  /** Called when the backend goes away (socket closed, browser exited). */
  onClose(listener: () => void): () => void;
  close(): void;
}
