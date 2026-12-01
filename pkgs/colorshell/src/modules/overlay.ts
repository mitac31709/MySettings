import GObject, { property, register } from "ags/gobject";
import { execAsync } from "ags/process";
import { decoder } from "./utils";
import GLib from "gi://GLib?version=2.0";
import Gio from "gi://Gio?version=2.0";

const STATUS_FILENAME = "hypr-overlay-status.json";

export const FG_ALPHA_PRESETS: ReadonlyArray<number> = [40, 50, 60, 70, 80, 90];
export const TYPING_DELTA_PRESETS: ReadonlyArray<number> = [10, 15, 20, 25, 30];
export const TYPING_IDLE_PRESETS: ReadonlyArray<{ ms: number; label: string }> = [
    { ms: 500, label: "0.5秒" },
    { ms: 1000, label: "1.0秒" },
    { ms: 1500, label: "1.5秒" },
    { ms: 2000, label: "2.0秒" },
    { ms: 3000, label: "3.0秒" },
];

interface OverlayStatusPayload {
    active?: boolean;
    hidden?: boolean;
    title?: string;
    fg_alpha?: number;
    typing_delta?: number;
    typing_idle_ms?: number;
    autofade?: boolean;
    typing?: boolean;
    effective_alpha?: number;
    show_bar_icon?: boolean;
}

@register({ GTypeName: "ClshOverlay" })
class Overlay extends GObject.Object {
    private static instance: Overlay | null = null;

    #statusPath: string;
    #fileMonitor: Gio.FileMonitor | null = null;
    #runtimeMonitor: Gio.FileMonitor | null = null;
    #pollId: number | null = null;

    @property(Boolean)
    active = false;

    @property(Boolean)
    hidden = false;

    @property(String)
    title = "";

    @property(Number)
    fgAlpha = 60;

    @property(Number)
    typingDelta = 20;

    @property(Number)
    typingIdleMs = 1500;

    @property(Boolean)
    autofade = true;

    @property(Boolean)
    typing = false;

    @property(Number)
    effectiveAlpha = 60;

    @property(Boolean)
    showBarIcon = true;

    @property(String)
    iconName = "view-dual-symbolic";

    @property(String)
    cssClass = "overlay off";

    @property(String)
    dotClass = "ov-dot off";

    @property(String)
    barLabel = "";

    @property(String)
    tileDescription = "OFF · 自動くっきり ON";

    @property(String)
    tooltip = "背面オーバーレイ: OFF\nSuper+O: 切替 / 右クリック: 設定";

    constructor() {
        super();
        const runtimeRoot = GLib.get_user_runtime_dir() || "/tmp";
        this.#statusPath = `${runtimeRoot}/${STATUS_FILENAME}`;
        this.#watch(runtimeRoot);
        if (!this.#readStatus()) {
            this.#ctl("sync");
        }
        this.#pollId = GLib.timeout_add_seconds(GLib.PRIORITY_DEFAULT, 5, () => {
            this.#readStatus();
            return GLib.SOURCE_CONTINUE;
        });
    }

    public static getDefault(): Overlay {
        if (!this.instance) {
            this.instance = new Overlay();
        }
        return this.instance;
    }

    #hyprctlCmd(): string {
        return GLib.getenv("COLORSHELL_HYPRCTL_CMD") || "hyprctl";
    }

    #ctl(action: string, value?: boolean | number) {
        const arg =
            value === undefined
                ? `hypr_overlay_ctl(${JSON.stringify(action)})`
                : `hypr_overlay_ctl(${JSON.stringify(action)}, ${JSON.stringify(value)})`;
        execAsync([this.#hyprctlCmd(), "dispatch", arg])
            .then(() => {
                GLib.timeout_add(GLib.PRIORITY_DEFAULT, 80, () => {
                    this.#readStatus();
                    return GLib.SOURCE_REMOVE;
                });
            })
            .catch(() => {});
    }

    #watch(runtimeRoot: string) {
        try {
            const file = Gio.File.new_for_path(this.#statusPath);
            this.#fileMonitor = file.monitor_file(Gio.FileMonitorFlags.NONE, null);
            this.#fileMonitor.connect("changed", () => {
                this.#readStatus();
            });
        } catch {
            this.#fileMonitor = null;
        }
        try {
            const rt = Gio.File.new_for_path(runtimeRoot);
            this.#runtimeMonitor = rt.monitor_directory(Gio.FileMonitorFlags.NONE, null);
            this.#runtimeMonitor.connect("changed", (_m, file) => {
                if (file?.get_basename() === STATUS_FILENAME) {
                    this.#readStatus();
                }
            });
        } catch {
            this.#runtimeMonitor = null;
        }
    }

    #readStatus(): boolean {
        try {
            const [ok, bytes] = GLib.file_get_contents(this.#statusPath);
            if (!ok || !bytes) return false;
            const raw = decoder.decode(bytes).trim();
            if (!raw) return false;
            this.#apply(JSON.parse(raw) as OverlayStatusPayload);
            return true;
        } catch {
            return false;
        }
    }

    #apply(p: OverlayStatusPayload) {
        const active = Boolean(p.active);
        const hidden = Boolean(p.hidden);
        const title = typeof p.title === "string" ? p.title : "";
        const fgAlpha = typeof p.fg_alpha === "number" ? p.fg_alpha : 60;
        const typingDelta = typeof p.typing_delta === "number" ? p.typing_delta : 20;
        const typingIdleMs = typeof p.typing_idle_ms === "number" ? p.typing_idle_ms : 1500;
        const autofade = p.autofade !== undefined ? Boolean(p.autofade) : true;
        const typing = Boolean(p.typing);
        const effectiveAlpha =
            typeof p.effective_alpha === "number" ? p.effective_alpha : fgAlpha;
        const showBarIcon = p.show_bar_icon !== undefined ? Boolean(p.show_bar_icon) : true;

        this.active = active;
        this.hidden = hidden;
        this.title = title;
        this.fgAlpha = fgAlpha;
        this.typingDelta = typingDelta;
        this.typingIdleMs = typingIdleMs;
        this.autofade = autofade;
        this.typing = typing;
        this.effectiveAlpha = effectiveAlpha;
        this.showBarIcon = showBarIcon;

        const typingTarget = Math.min(95, fgAlpha + typingDelta);

        if (active && hidden) {
            this.cssClass = "overlay hidden";
            this.dotClass = "ov-dot hidden";
            this.barLabel = "退避";
            this.tileDescription = "一時退避中";
        } else if (active) {
            this.cssClass = typing ? "overlay on typing" : "overlay on";
            this.dotClass = "ov-dot on";
            this.barLabel = typing ? `${effectiveAlpha}%↑` : `${fgAlpha}%`;
            this.tileDescription = autofade
                ? `${fgAlpha}% · 入力時 ${typingTarget}%`
                : `${fgAlpha}% · 固定`;
        } else {
            this.cssClass = "overlay off";
            this.dotClass = "ov-dot off";
            this.barLabel = "";
            this.tileDescription = autofade
                ? `OFF · ${fgAlpha}%→${typingTarget}%`
                : `OFF · ${fgAlpha}% 固定`;
        }

        const lines: string[] = [];
        if (active && hidden) {
            lines.push(`背面オーバーレイ: 一時退避中${title ? ` (${title})` : ""}`);
        } else if (active) {
            lines.push(`背面オーバーレイ: ON${title ? ` (${title})` : ""}`);
        } else {
            lines.push("背面オーバーレイ: OFF");
        }
        lines.push(
            `作業窓不透明度: ${fgAlpha}%${autofade ? `（入力時 ${typingTarget}% / ${(typingIdleMs / 1000).toFixed(1)}秒で復帰）` : "（Auto-fade OFF）"}`,
        );
        lines.push("左クリック: 退避/設定 / 右クリック: 設定 / 中クリック: Auto-fade 切替");
        this.tooltip = lines.join("\n");
    }

    public toggle() {
        this.#ctl("toggle");
    }

    public toggleHide() {
        this.#ctl("hide");
    }

    public setAutofade(enabled: boolean) {
        this.#ctl("autofade", enabled);
    }

    public toggleAutofade() {
        this.#ctl("autofade_toggle");
    }

    public setFgAlpha(pct: number) {
        this.#ctl("fg_alpha", pct);
    }

    public adjustAlpha(delta: number) {
        this.#ctl("adjust_alpha", delta);
    }

    public setTypingDelta(delta: number) {
        this.#ctl("typing_delta", delta);
    }

    public setTypingIdleMs(ms: number) {
        this.#ctl("typing_idle_ms", ms);
    }

    public setShowBarIcon(show: boolean) {
        this.#ctl("show_bar_icon", show);
    }

    public dispose() {
        if (this.#pollId !== null) {
            GLib.source_remove(this.#pollId);
            this.#pollId = null;
        }
        this.#fileMonitor?.cancel();
        this.#runtimeMonitor?.cancel();
    }
}

export default Overlay;
