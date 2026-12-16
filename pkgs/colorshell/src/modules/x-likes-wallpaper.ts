import GObject, { property, register } from "ags/gobject";
import { execAsync } from "ags/process";
import GLib from "gi://GLib?version=2.0";
import Gio from "gi://Gio?version=2.0";

// vaio だけ COLORSHELL_X_LIKES_CMD を渡す。無い端末ではボタンを出さない。
@register({ GTypeName: "ClshXLikesWallpaper" })
class XLikesWallpaper extends GObject.Object {
    private static instance: XLikesWallpaper | null = null;

    #cmd = "";
    #stateDir = "";
    #disabledPath = "";
    #pollId: number | null = null;
    #monitor: Gio.FileMonitor | null = null;
    #initialized = false;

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

        const stateBase = GLib.getenv("XDG_STATE_HOME") || `${GLib.get_home_dir()}/.local/state`;
        this.#stateDir = `${stateBase}/x-likes-wallpaper`;
        this.#disabledPath = `${this.#stateDir}/disabled`;

        this.refresh();
        this.#watchState();
        // FileMonitor delivers immediate updates; keep only a slow fallback stat poll.
        this.#pollId = GLib.timeout_add_seconds(GLib.PRIORITY_DEFAULT, 60, () => {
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
        try {
            GLib.mkdir_with_parents(this.#stateDir, 0o755);
            const dir = Gio.File.new_for_path(this.#stateDir);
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
        const on = !GLib.file_test(this.#disabledPath, GLib.FileTest.EXISTS);
        if (this.#initialized && this.enabled === on) {
            return;
        }
        this.#initialized = true;
        this.enabled = on;
        this.label = on ? "ON" : "OFF";
        this.cssClass = on ? "x-likes on" : "x-likes off";
        this.tooltip = on
            ? "X いいね壁紙: ON\nクリックで OFF（既定の壁紙に戻す。取得は続く）"
            : "X いいね壁紙: OFF\nクリックで ON（すぐ次の壁紙へ）";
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
