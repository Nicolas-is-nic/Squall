export type Connection =
  | { kind: "local" }
  | {
      kind: "ssh";
      host: string;
      port: number;
      username: string;
      password: string;
    };

export type Tab = {
  id: string;
  clientKey: string;
  title: string;
  connection: Connection;
  status: string;
  sessionId: number | null;
  view: "terminal" | "sftp";
};

export type HostKeyPrompt = {
  session_id: number;
  host: string;
  port: number;
  key_type: string;
  fingerprint: string;
  known_kind: string;
};

export type AuthPrompt = {
  session_id: number;
  name: string;
  instruction: string;
  prompts: { prompt: string; echo: boolean }[];
};

export type Envelope = {
  type?: string;
  payload?: Record<string, unknown>;
  reason?: string;
  message?: string;
};

export type Bookmark = {
  id: string;
  title: string;
  host: string;
  port: number;
  username: string;
  category: string;
  tags: string[];
  hasPassword?: boolean;
};

export type AppSettings = {
  fontSize: number;
  scrollback: number;
  theme: string;
  cursorStyle: string;
  cursorBlink: boolean;
  terminalType: string;
  sshReadyTimeout: number;
  keepaliveInterval: number;
  keepaliveCount: number;
  localShell: string;
  language: string;
  sftpShowHidden: boolean;
  dragDrop: string;
  externalEditor: string;
  startDirectoryLocal: string;
  sftpAutoRefresh: boolean;
  showSize: boolean;
  showMtime: boolean;
  globalProxy: boolean;
  defaultProxy: string;
  autoReconnect: boolean;
};
