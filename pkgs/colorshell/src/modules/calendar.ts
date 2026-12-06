import GObject, { property, register } from "ags/gobject";
import { execAsync } from "ags/process";
import { decoder } from "./utils";
import GLib from "gi://GLib?version=2.0";
import Gio from "gi://Gio?version=2.0";

const EVENTS_FILENAME = "icloud-calendar-events.json";

export interface CalendarEvent {
    uid: string;
    summary: string;
    start: string;
    end: string;
    all_day: boolean;
    location: string;
    calendar: string;
    color: string;
}

export interface CalendarMeta {
    id: string;
    name: string;
    color: string;
}

interface CalendarDocument {
    status?: string;
    updated_at?: string;
    error?: string;
    calendars?: CalendarMeta[];
    days?: Record<string, CalendarEvent[]>;
}

function pad2(n: number): string {
    return String(n).padStart(2, "0");
}

export function formatDateKey(year: number, month: number, day: number): string {
    return `${year}-${pad2(month)}-${pad2(day)}`;
}

@register({ GTypeName: "ClshCalendarEvents" })
class CalendarEvents extends GObject.Object {
    private static instance: CalendarEvents | null = null;

    #eventsPath: string;
    #monitor: Gio.FileMonitor | null = null;
    #pollId: number | null = null;
    #raw = "";
    #days: Record<string, CalendarEvent[]> = {};

    @property(String)
    status = "loading";

    @property(String)
    error = "";

    @property(String)
    updatedAt = "";

    @property(Boolean)
    syncing = false;

    @property(Number)
    revision = 0;

    constructor() {
        super();
        const runtimeRoot = GLib.get_user_runtime_dir() || "/tmp";
        this.#eventsPath = `${runtimeRoot}/${EVENTS_FILENAME}`;
        this.refresh();

        try {
            const dir = Gio.File.new_for_path(runtimeRoot);
            this.#monitor = dir.monitor_directory(Gio.FileMonitorFlags.NONE, null);
            this.#monitor.connect("changed", (_mon, file, otherFile) => {
                const n1 = file?.get_basename();
                const n2 = otherFile?.get_basename();
                if (n1 === EVENTS_FILENAME || n2 === EVENTS_FILENAME) {
                    this.refresh();
                }
            });
        } catch (err) {
            console.warn("Failed to watch icloud-calendar-events.json:", err);
        }

        this.#pollId = GLib.timeout_add_seconds(GLib.PRIORITY_DEFAULT, 60, () => {
            this.refresh();
            return GLib.SOURCE_CONTINUE;
        });
    }

    public static getDefault(): CalendarEvents {
        if (!this.instance) {
            this.instance = new CalendarEvents();
        }
        return this.instance;
    }

    public refresh(): void {
        if (!GLib.file_test(this.#eventsPath, GLib.FileTest.EXISTS)) {
            if (this.status !== "unconfigured" || this.#raw !== "") {
                this.#raw = "";
                this.#days = {};
                this.status = "unconfigured";
                this.error = "未同期（同期ボタンまたはタイマー待ち）";
                this.updatedAt = "";
                this.revision += 1;
            }
            return;
        }

        try {
            const [ok, bytes] = GLib.file_get_contents(this.#eventsPath);
            if (!ok) return;
            const raw = decoder.decode(bytes).trim();
            if (!raw || raw === this.#raw) return;

            const parsed = JSON.parse(raw) as CalendarDocument;
            this.#raw = raw;
            this.#days = parsed.days && typeof parsed.days === "object" ? parsed.days : {};
            this.status = typeof parsed.status === "string" ? parsed.status : "ok";
            this.error = typeof parsed.error === "string" ? parsed.error : "";
            this.updatedAt = typeof parsed.updated_at === "string" ? parsed.updated_at : "";
            this.revision += 1;
        } catch (err) {
            console.warn("Failed to parse icloud-calendar-events.json:", err);
        }
    }

    public getEventsForDate(year: number, month: number, day: number): CalendarEvent[] {
        const key = formatDateKey(year, month, day);
        const list = this.#days[key];
        return Array.isArray(list) ? list : [];
    }

    public getMarkedDaysForMonth(year: number, month: number): number[] {
        const prefix = `${year}-${pad2(month)}-`;
        const marked: number[] = [];
        for (const [key, list] of Object.entries(this.#days)) {
            if (!key.startsWith(prefix) || !Array.isArray(list) || list.length === 0) {
                continue;
            }
            const day = Number.parseInt(key.slice(prefix.length), 10);
            if (Number.isInteger(day) && day >= 1 && day <= 31) {
                marked.push(day);
            }
        }
        return marked;
    }

    public getStatusText(): string {
        if (this.syncing) return "同期中…";
        if (this.status === "unconfigured") return "未設定";
        if (this.status === "error") return "同期エラー";
        if (this.updatedAt) {
            const match = this.updatedAt.match(/T(\d{2}:\d{2})/);
            if (match) return `同期 ${match[1]}`;
        }
        return "iCloud";
    }

    public syncNow(): void {
        if (this.syncing) return;
        this.syncing = true;
        this.revision += 1;

        const cmd = GLib.getenv("COLORSHELL_CALENDAR_SYNC_CMD") || "icloud-calendar-sync";
        execAsync([cmd])
            .catch((err) => {
                console.warn("icloud-calendar-sync failed:", err);
            })
            .finally(() => {
                this.syncing = false;
                this.refresh();
                this.revision += 1;
            });
    }
}

export default CalendarEvents;
