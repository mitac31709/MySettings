import GObject, { property, register } from "ags/gobject";
import { execAsync } from "ags/process";
import GLib from "gi://GLib?version=2.0";
import Gio from "gi://Gio?version=2.0";

interface XLikesPayload {
    state?: string;
    enabled?: boolean;
}

// vaio だけ COLORSHELL_X_LIKES_CMD を渡す。無い端末ではボタンを出さない。
@register({ GTypeName: "ClshXLikesWallpaper" })
class XLikesWallpaper extends GObject.Object {
    private static instance: XLikesWallpaper | null = null;

    #cmd = "";
    #refreshing = false;
    #pending = false;
    #pollId: number | null = null;
    #monitor: Gio.FileMonitor | null = null;

    @property(Boolean)
    available = false;

    @property(Boolean)
    enabled = true;

    @property(String)
    label = "…";

    @property(String)
    iconName = "preferences-desktop-wallpaper-symbolic";

    @property(String)
    cssClass = "x-likes";

    @property(String)
    tooltip = "X いいね壁紙: 確認中…";

    constructor() {
        super();
        this.#cmd = GLib.getenv("COLORSHELL_X_LIKES_CMD") || "";
        this.available = this.#cmd.length > 0;
        if (!this.available) {
            return;
        }

        this.refresh();
        this.#watchState();
        this.#pollId = GLib.timeout_add_seconds(GLib.PRIORITY_DEFAULT, 5, () => {
            this.refresh();
            return GLib.SOURCE_CONTINUE;
        });
    }

    public static getDefault(): XLikesWallpaper {
        if (!this.instance) {
            this.instance = new XLikesWallpaper();
        }
        return this.instance;
    }

    #watchState(): void {
        const stateBase = GLib.getenv("XDG_STATE_HOME") || `${GLib.get_home_dir()}/.local/state`;
        const stateDir = `${stateBase}/x-likes-wallpaper`;
        try {
            GLib.mkdir_with_parents(stateDir, 0o755);
            const dir = Gio.File.new_for_path(stateDir);
            this.#monitor = dir.monitor_directory(Gio.FileMonitorFlags.NONE, null);
            this.#monitor.connect("changed", (_mon, file, otherFile) => {
                const n1 = file?.get_basename();
                const n2 = otherFile?.get_basename();
                if (n1 === "disabled" || n2 === "disabled") {
                    this.refresh();
                }
            });
        } catch (err) {
            console.warn("Failed to watch x-likes-wallpaper state dir:", err);
        }
    }

    public refresh(): void {
        if (!this.#cmd) {
            return;
        }
        if (this.#refreshing) {
            this.#pending = true;
            return;
        }
        this.#refreshing = true;

        execAsync([this.#cmd, "state"])
            .then((out) => {
                const raw = out.trim();
                if (!raw) return;
                let parsed: XLikesPayload;
                try {
                    parsed = JSON.parse(raw) as XLikesPayload;
                } catch (err) {
                    console.warn("x-likes-wallpaper state was not JSON:", err);
                    return;
                }
                const on = parsed.state !== "off" && parsed.enabled !== false;
                this.enabled = on;
                this.label = on ? "ON" : "OFF";
                this.cssClass = on ? "x-likes on" : "x-likes off";
                this.tooltip = on
                    ? "X いいね壁紙: ON\nクリックで OFF（既定の壁紙に戻す。取得は続く）"
                    : "X いいね壁紙: OFF\nクリックで ON（すぐ次の壁紙へ）";
            })
            .catch((err) => {
                console.warn("x-likes-wallpaper state failed:", err);
            })
            .finally(() => {
                this.#refreshing = false;
                if (this.#pending) {
                    this.#pending = false;
                    this.refresh();
                }
            });
    }

    public toggle(): void {
        if (!this.#cmd) {
            return;
        }
        execAsync([this.#cmd, "toggle"])
            .catch((err) => console.warn("x-likes-wallpaper toggle failed:", err))
            .finally(() => this.refresh());
    }
}

export default XLikesWallpaper;
