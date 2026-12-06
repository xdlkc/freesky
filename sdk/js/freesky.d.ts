export type Direction = "up" | "down" | "left" | "right" | "u" | "d" | "l" | "r";
export type SelectionType = "text" | "cursor_before" | "cursor_after";
export type MouseButton = "left" | "right" | "middle" | "l" | "r" | "m";
export type PasteFormat = "text" | "md" | "html";

export class FreeSkyError extends Error {
  code: string;
  details?: Record<string, unknown>;
  constructor(code: string, message: string, details?: Record<string, unknown> | null);
}

export interface AppEntry {
  id: string;
  name: string;
  display_name: string;
  displayName: string;
  bundle_identifier: string;
  path: string;
  pid?: number;
  is_running: boolean;
  isRunning: boolean;
}

export interface ScreenshotInfo {
  url: string | null;
  mimeType: string;
  data?: string;
  path?: string;
  width?: number;
  height?: number;
  points_per_pixel?: number;
  points_per_pixel_y?: number;
}

export interface AppState {
  app: string | null;
  appName: string | null;
  pid: number | null;
  window: Record<string, unknown> | null;
  windows: Array<Record<string, unknown>>;
  launched: boolean;
  diff: boolean;
  elementCount: number;
  truncated: boolean;
  omittedElements: number;
  elapsedMs: number | null;
  warnings: Array<Record<string, unknown>>;
  text: string;
  screenshot: ScreenshotInfo | null;
  raw: unknown;
}

export interface ActionResult extends Record<string, unknown> {
  ok: boolean;
  state?: AppState;
  return_state_error?: Record<string, unknown>;
}

export interface FreeSkyClientOptions {
  binary?: string;
  args?: string[];
  env?: Record<string, string | undefined>;
  timeoutMs?: number;
}

export interface FreeSkyClient {
  readonly target: "mac";
  readonly binary: string;
  callTool(name: string, args?: Record<string, unknown>, timeoutMs?: number): Promise<Array<Record<string, unknown>>>;
  close(): Promise<void>;
  list_apps(args?: { include_installed?: boolean }): Promise<AppEntry[]>;
  get_app_state(args: {
    app: string;
    window_id?: number;
    screenshot?: boolean;
    launch?: boolean;
    foreground?: boolean;
    disable_diff?: boolean;
    disableDiff?: boolean;
    wait_for_settle?: boolean;
  }): Promise<AppState>;
  click(args: {
    app: string;
    element_index?: number;
    x?: number;
    y?: number;
    mouse_button?: MouseButton;
    click_count?: number;
    modifiers?: string;
    key?: string;
    duration?: number;
    foreground?: boolean;
    return_state?: boolean;
  }): Promise<ActionResult>;
  drag(args: {
    app: string;
    element_index?: number;
    from_x?: number;
    from_y?: number;
    to_x: number;
    to_y: number;
    foreground?: boolean;
    return_state?: boolean;
  }): Promise<ActionResult>;
  scroll(args: {
    app: string;
    element_index?: number;
    x?: number;
    y?: number;
    direction: Direction;
    pages?: number;
    lines?: number;
    foreground?: boolean;
    return_state?: boolean;
  }): Promise<ActionResult>;
  type_text(args: {
    app: string;
    text: string;
    element_index?: number;
    foreground?: boolean;
    return_state?: boolean;
  }): Promise<ActionResult>;
  press_key(args: {
    app: string;
    key: string;
    element_index?: number;
    duration?: number;
    foreground?: boolean;
    return_state?: boolean;
  }): Promise<ActionResult>;
  paste(args: {
    app: string;
    text: string;
    format?: PasteFormat;
    element_index?: number;
    foreground?: boolean;
    return_state?: boolean;
  }): Promise<ActionResult>;
  set_value(args: {
    app: string;
    element_index: number;
    value: string;
    submit?: boolean;
    return_state?: boolean;
  }): Promise<ActionResult>;
  select_text(args: {
    app: string;
    element_index: number;
    text: string;
    prefix?: string;
    suffix?: string;
    selection_type?: SelectionType;
    return_state?: boolean;
  }): Promise<ActionResult>;
  perform_secondary_action(args: {
    app: string;
    element_index: number;
    action: string;
    return_state?: boolean;
  }): Promise<ActionResult>;
}

export function resolveBinary(customPath?: string): string;
export function createFreeSky(options?: FreeSkyClientOptions): FreeSkyClient;
export const sky: FreeSkyClient;
export default sky;
