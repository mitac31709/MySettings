import { Accessor, createState } from "ags";
import { execAsync } from "ags/process";
import AstalNetwork from "gi://AstalNetwork";
import GLib from "gi://GLib?version=2.0";

export interface HotspotState {
    active: boolean;
    wifiAvailable: boolean;
    ssid: string;
    password: string;
    band: string;
    iface: string;
    ip: string;
    clients: number;
    busy: boolean;
}

const EMPTY_STATE: HotspotState = {
    active: false,
    wifiAvailable: false,
    ssid: "",
    password: "",
    band: "bg",
    iface: "",
    ip: "10.42.0.1",
    clients: 0,
    busy: false,
};

function hotspotCmd(): string {
    return GLib.getenv("COLORSHELL_HOTSPOT_CMD") || "hotspot";
}

function ghosttyCmd(): string {
    return GLib.getenv("COLORSHELL_GHOSTTY_CMD") || "ghostty";
}

const [state, setState] = createState<HotspotState>(EMPTY_STATE);

let refreshing = false;
let pendingRefresh = false;
let pollSourceId: number | null = null;

function syncClientPoll(active: boolean): void {
    if (active && pollSourceId === null) {
        pollSourceId = GLib.timeout_add_seconds(GLib.PRIORITY_DEFAULT, 10, () => {
            if (!state.peek().active) {
                pollSourceId = null;
                return GLib.SOURCE_REMOVE;
            }
            void refreshHotspot();
            return GLib.SOURCE_CONTINUE;
        });
    } else if (!active && pollSourceId !== null) {
        GLib.source_remove(pollSourceId);
        pollSourceId = null;
    }
}

export async function refreshHotspot(): Promise<void> {
    if (refreshing) {
        pendingRefresh = true;
        return;
    }
    refreshing = true;
    try {
        const out = await execAsync([hotspotCmd(), "status", "--json"]);
        const parsed = JSON.parse(out) as Partial<HotspotState>;
        const prev = state.peek();
        const next: HotspotState = {
            active: Boolean(parsed.active),
            wifiAvailable: Boolean(parsed.wifiAvailable),
            ssid: typeof parsed.ssid === "string" ? parsed.ssid : "",
            password: typeof parsed.password === "string" ? parsed.password : "",
            band: typeof parsed.band === "string" ? parsed.band : "bg",
            iface: typeof parsed.iface === "string" ? parsed.iface : "",
            ip: typeof parsed.ip === "string" ? parsed.ip : "10.42.0.1",
            clients: typeof parsed.clients === "number" ? parsed.clients : 0,
            busy: prev.busy,
        };
        setState(next);
        syncClientPoll(next.active);
    } catch {
        // Keep previous state on transient query errors
    } finally {
        refreshing = false;
        if (pendingRefresh) {
            pendingRefresh = false;
            void refreshHotspot();
        }
    }
}

export async function setHotspotEnabled(enable: boolean): Promise<void> {
    const cur = state.peek();
    if (cur.busy) return;
    setState({ ...cur, busy: true });
    try {
        await execAsync([hotspotCmd(), enable ? "on" : "off"]);
    } finally {
        setState({ ...state.peek(), busy: false });
        await refreshHotspot();
    }
}

export async function toggleHotspot(): Promise<void> {
    await setHotspotEnabled(!state.peek().active);
}

export function openHotspotQr(): void {
    const cmd = hotspotCmd();
    const script = `${JSON.stringify(cmd)} qr; echo ""; read -n 1 -s -r -p "Press any key to close..."`;
    void execAsync([ghosttyCmd(), "-e", "bash", "-lc", script]).catch(() => {});
}

// Subscribe to NetworkManager connection state changes for reactive updates.
try {
    const client = AstalNetwork.get_default().client;
    let debounceId: number | null = null;
    const scheduleRefresh = () => {
        if (debounceId !== null) return;
        debounceId = GLib.timeout_add(GLib.PRIORITY_DEFAULT, 400, () => {
            debounceId = null;
            void refreshHotspot();
            return GLib.SOURCE_REMOVE;
        });
    };
    client.connect("notify::active-connections", scheduleRefresh);
    client.connect("notify::state", scheduleRefresh);
} catch {
    // AstalNetwork unavailable
}

void refreshHotspot();

export const hotspot: Accessor<HotspotState> = state;
