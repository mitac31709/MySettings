import GObject, { property, register } from "ags/gobject";
import { execAsync } from "ags/process";
import { execApp } from "./apps";
import { decoder } from "./utils";
import GLib from "gi://GLib?version=2.0";
import Gio from "gi://Gio?version=2.0";

const STATUS_FILENAME = "my-settings-status.json";

interface StatusPayload {
    state?: string;
    same?: boolean;
    tooltip?: string;
}

// Does the running system match the live MySettings checkout?
// The JSON is produced by `my-settings-status` (systemd timer + right click).
@register({ GTypeName: "ClshMySettingsStatus" })
class MySettingsStatus extends GObject.Object {
    private static instance: MySettingsStatus | null = null;

    #statusPath: string;
    #monitor: Gio.FileMonitor | null = null;
    #pollId: number | null = null;
    #systemLink: string | null = null;

    @property(Boolean)
    applied = false;

    @property(Boolean)
    checking = false;

    @property(String)
    state = "unknown";

    @property(String)
    iconName = "emblem-important-symbolic";

    @property(String)
    cssClass = "my-settings unknown";

    @property(String)
    tooltip = "MySettings: 適用状態を確認中…\n左クリックで rebuild / 右クリックで再確認";

    constructor() {
        super();
        const runtimeRoot = GLib.get_user_runtime_dir() || "/tmp";
        this.#statusPath = `${runtimeRoot}/${STATUS_FILENAME}`;

        this.refresh();

        try {
            const dir = Gio.File.new_for_path(runtimeRoot);
            this.#monitor = dir.monitor_directory(Gio.FileMonitorFlags.NONE, null);
            this.#monitor.connect("changed", (_mon, file, otherFile) => {
                const name1 = file?.get_basename();
                const name2 = otherFile?.get_basename();
                if (name1 === STATUS_FILENAME || name2 === STATUS_FILENAME) {
                    this.refresh();
                }
            });
        } catch (err) {
            console.warn("Failed to watch my-settings-status:", err);
        }

        this.#pollId = GLib.timeout_add_seconds(GLib.PRIORITY_DEFAULT, 60, () => {
            this.refresh();
            return GLib.SOURCE_CONTINUE;
        });

        // Compare on startup so a Colorshell restart after rebuild is fresh
        // instead of waiting for the systemd timer.
        this.checkNow();
    }

    public static getDefault(): MySettingsStatus {
        if (!this.instance) {
            this.instance = new MySettingsStatus();
        }
        return this.instance;
    }

    #applyState(state: string): void {
        this.state = state;
        this.applied = state === "applied";
        if (state === "applied") {
            this.iconName = "object-select-symbolic";
            this.cssClass = "my-settings applied";
        } else if (state === "pending") {
            this.iconName = "software-update-urgent-symbolic";
            this.cssClass = "my-settings pending";
        } else {
            this.iconName = "emblem-important-symbolic";
            this.cssClass = "my-settings unknown";
        }
    }

    public refresh(): void {
        // A rebuild flips /run/current-system; re-probe immediately instead of
        // showing the previous answer until the next 15 min timer.
        const currentSystem = GLib.file_read_link("/run/current-system") ?? "";
        if (this.#systemLink === null) {
            this.#systemLink = currentSystem;
        } else if (currentSystem !== this.#systemLink) {
            this.#systemLink = currentSystem;
            this.checkNow();
        }

        if (!GLib.file_test(this.#statusPath, GLib.FileTest.EXISTS)) {
            this.#applyState("unknown");
            return;
        }

        try {
            const [ok, bytes] = GLib.file_get_contents(this.#statusPath);
            if (!ok) {
                return;
            }
            const raw = decoder.decode(bytes).trim();
            if (!raw) {
                return;
            }
            const parsed = JSON.parse(raw) as StatusPayload;
            const state =
                parsed.state === "applied" || parsed.state === "pending"
                    ? parsed.state
                    : "unknown";
            this.#applyState(state);
            if (typeof parsed.tooltip === "string" && parsed.tooltip.length > 0) {
                this.tooltip = parsed.tooltip;
            }
        } catch (err) {
            console.warn("Failed to parse my-settings-status:", err);
        }
    }

    public checkNow(): void {
        if (this.checking) {
            return;
        }
        this.checking = true;
        this.iconName = "view-refresh-symbolic";
        this.cssClass = "my-settings checking";

        const cmd =
            GLib.getenv("COLORSHELL_MY_SETTINGS_CHECK_CMD") || "my-settings-status";
        execAsync([cmd])
            .catch((err) => {
                console.warn("my-settings-status failed:", err);
            })
            .finally(() => {
                this.checking = false;
                this.refresh();
            });
    }

    public openRebuild(): void {
        const cmd = GLib.getenv("COLORSHELL_REBUILD_CMD") || "open-rebuild";
        execApp(cmd);
    }
}

export default MySettingsStatus;
