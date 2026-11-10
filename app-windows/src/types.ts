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
};

export type AppSettings = {
  fontSize: number;
  scrollback: number;
  theme: string;
};
