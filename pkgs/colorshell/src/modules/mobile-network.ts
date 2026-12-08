import { Accessor, createState } from "ags";
import { execAsync } from "ags/process";
import AstalNetwork from "gi://AstalNetwork";
import GLib from "gi://GLib?version=2.0";
import Gio from "gi://Gio?version=2.0";
import NM from "gi://NM";

export type MobileKind = "wwan" | "usb" | "bt" | "none";

export interface MobileNetworkState {
    /** True when mobile is the active (or connecting) primary uplink. */
    active: boolean;
    connected: boolean;
    connecting: boolean;
    modemPresent: boolean;
    wwanEnabled: boolean;
    kind: MobileKind;
    iface: string;
    connectionName: string;
    operator: string;
    accessTech: string;
    signal: number | null;
    roaming: boolean;
    modemState: string;
    iconName: string;
    barLabel: string;
    tileTitle: string;
    tileDescription: string;
    tooltip: string;
}

const EMPTY_STATE: MobileNetworkState = {
    active: false,
    connected: false,
    connecting: false,
    modemPresent: false,
    wwanEnabled: false,
    kind: "none",
    iface: "",
    connectionName: "",
    operator: "",
    accessTech: "",
    signal: null,
    roaming: false,
    modemState: "",
    iconName: "network-cellular-offline-symbolic",
    barLabel: "",
    tileTitle: "モバイル通信",
    tileDescription: "未接続",
    tooltip: "",
};

interface ModemTelemetry {
    operator: string;
    accessTech: string;
    signal: number | null;
    roaming: boolean;
    modemState: string;
}

const EMPTY_TELEMETRY: ModemTelemetry = {
    operator: "",
    accessTech: "",
    signal: null,
    roaming: false,
    modemState: "",
};

function isConnectingState(state: NM.DeviceState): boolean {
    return (
        state === NM.DeviceState.PREPARE
        || state === NM.DeviceState.CONFIG
        || state === NM.DeviceState.NEED_AUTH
        || state === NM.DeviceState.IP_CONFIG
        || state === NM.DeviceState.IP_CHECK
        || state === NM.DeviceState.SECONDARIES
    );
}

function isUsbTetherInterface(iface: string): boolean {
    if (!iface) return false;
    try {
        const linkPath = `/sys/class/net/${iface}/device/driver`;
        const file = Gio.File.new_for_path(linkPath);
        if (!file.query_exists(null)) return false;
        const info = file.query_info(
            "standard::symlink-target",
            Gio.FileQueryInfoFlags.NOFOLLOW_SYMLINKS,
            null,
        );
        const target = info.get_symlink_target() ?? "";
        const driver = target.split("/").pop() ?? "";
        return driver === "rndis_host" || driver === "ipheth";
    } catch {
        return false;
    }
}

function formatAccessTech(techs: unknown): string {
    const list = Array.isArray(techs)
        ? techs.map((t) => String(t).toLowerCase())
        : [];
    if (list.some((t) => t.includes("5g"))) return "5G";
    if (list.some((t) => t.includes("lte"))) return "LTE";
    if (list.some((t) => t.includes("hspa") || t.includes("hsdpa") || t.includes("hsupa"))) {
        return "H+";
    }
    if (list.some((t) => t.includes("umts") || t.includes("evdo"))) return "3G";
    if (list.some((t) => t.includes("edge"))) return "E";
    if (list.some((t) => t.includes("gprs") || t.includes("gsm") || t.includes("1xrtt"))) {
        return "G";
    }
    return "";
}

function pickCellularIcon(
    kind: MobileKind,
    connected: boolean,
    connecting: boolean,
    wwanEnabled: boolean,
    signal: number | null,
): string {
    if (connecting) return "network-cellular-acquiring-symbolic";
    if (connected) {
        if (kind !== "wwan" || signal === null) {
            return "network-cellular-connected-symbolic";
        }
        if (signal >= 80) return "network-cellular-signal-excellent-symbolic";
        if (signal >= 55) return "network-cellular-signal-good-symbolic";
        if (signal >= 30) return "network-cellular-signal-ok-symbolic";
        if (signal >= 1) return "network-cellular-signal-weak-symbolic";
        return "network-cellular-signal-none-symbolic";
    }
    if (!wwanEnabled) return "network-cellular-disabled-symbolic";
    return "network-cellular-offline-symbolic";
}

function modemStateLabel(state: string): string {
    switch (state.toLowerCase()) {
        case "connected":
            return "接続済み";
        case "connecting":
            return "接続中...";
        case "registered":
            return "待機中 (登録済み)";
        case "searching":
            return "圏内検索中...";
        case "enabled":
            return "有効";
        case "disabled":
            return "無効";
        case "locked":
            return "SIM ロック";
        case "failed":
            return "エラー";
        default:
            return "未接続";
    }
}

interface PrimaryCheck {
    active: boolean;
    connected: boolean;
    connecting: boolean;
    kind: MobileKind;
    iface: string;
    connectionName: string;
    modemPresent: boolean;
}

function inspectNetworkManager(client: NM.Client): PrimaryCheck {
    const devices = client.get_devices() ?? [];
    const modemDevices = devices.filter((d) => d.deviceType === NM.DeviceType.MODEM);
    const modemPresent = modemDevices.length > 0;

    const primary = client.primaryConnection;
    const primaryType = primary?.type ?? "";
    const primaryDevs = primary?.get_devices?.() ?? [];
    const primaryDev = primaryDevs[0] ?? null;

    if (primary && (primaryType === "gsm" || primaryType === "cdma")) {
        const state = primaryDev?.state ?? NM.DeviceState.ACTIVATED;
        return {
            active: true,
            connected: state === NM.DeviceState.ACTIVATED,
            connecting: isConnectingState(state),
            kind: "wwan",
            iface: primaryDev?.interface ?? "",
            connectionName: primary.id ?? "",
            modemPresent: true,
        };
    }

    if (primary && primaryType === "bluetooth") {
        const state = primaryDev?.state ?? NM.DeviceState.ACTIVATED;
        return {
            active: true,
            connected: state === NM.DeviceState.ACTIVATED,
            connecting: isConnectingState(state),
            kind: "bt",
            iface: primaryDev?.interface ?? "",
            connectionName: primary.id ?? "",
            modemPresent,
        };
    }

    if (
        primary
        && primaryType === "802-3-ethernet"
        && primaryDev
        && isUsbTetherInterface(primaryDev.interface ?? "")
    ) {
        const state = primaryDev.state;
        return {
            active: true,
            connected: state === NM.DeviceState.ACTIVATED,
            connecting: isConnectingState(state),
            kind: "usb",
            iface: primaryDev.interface ?? "",
            connectionName: primary.id ?? "",
            modemPresent,
        };
    }

    // If primary is regular Wi-Fi or regular Ethernet, mobile is not the active uplink.
    if (primary && (primaryType === "802-11-wireless" || primaryType === "802-3-ethernet")) {
        return {
            active: false,
            connected: false,
            connecting: false,
            kind: modemPresent ? "wwan" : "none",
            iface: modemDevices[0]?.interface ?? "",
            connectionName: modemDevices[0]?.activeConnection?.id ?? "",
            modemPresent,
        };
    }

    // Primary is null or a VPN/TUN (e.g. Cloudflare WARP / Tailscale) — check physical devices.
    const hasNonMobileActivated = devices.some((d) => {
        if (d.state !== NM.DeviceState.ACTIVATED) return false;
        if (d.deviceType === NM.DeviceType.WIFI) return true;
        if (
            d.deviceType === NM.DeviceType.ETHERNET
            && !isUsbTetherInterface(d.interface ?? "")
        ) {
            return true;
        }
        return false;
    });

    if (!hasNonMobileActivated) {
        const activeModem = modemDevices.find(
            (d) => d.state === NM.DeviceState.ACTIVATED || isConnectingState(d.state),
        );
        if (activeModem) {
            return {
                active: true,
                connected: activeModem.state === NM.DeviceState.ACTIVATED,
                connecting: isConnectingState(activeModem.state),
                kind: "wwan",
                iface: activeModem.interface ?? "",
                connectionName: activeModem.activeConnection?.id ?? "",
                modemPresent: true,
            };
        }

        const activeUsb = devices.find(
            (d) =>
                d.deviceType === NM.DeviceType.ETHERNET
                && (d.state === NM.DeviceState.ACTIVATED || isConnectingState(d.state))
                && isUsbTetherInterface(d.interface ?? ""),
        );
        if (activeUsb) {
            return {
                active: true,
                connected: activeUsb.state === NM.DeviceState.ACTIVATED,
                connecting: isConnectingState(activeUsb.state),
                kind: "usb",
                iface: activeUsb.interface ?? "",
                connectionName: activeUsb.activeConnection?.id ?? "",
                modemPresent,
            };
        }

        const activeBt = devices.find(
            (d) =>
                d.deviceType === NM.DeviceType.BT
                && (d.state === NM.DeviceState.ACTIVATED || isConnectingState(d.state)),
        );
        if (activeBt) {
            return {
                active: true,
                connected: activeBt.state === NM.DeviceState.ACTIVATED,
                connecting: isConnectingState(activeBt.state),
                kind: "bt",
                iface: activeBt.interface ?? "",
                connectionName: activeBt.activeConnection?.id ?? "",
                modemPresent,
            };
        }
    }

    return {
        active: false,
        connected: false,
        connecting: false,
        kind: modemPresent ? "wwan" : "none",
        iface: modemDevices[0]?.interface ?? "",
        connectionName: modemDevices[0]?.activeConnection?.id ?? "",
        modemPresent,
    };
}

function buildState(
    nm: PrimaryCheck,
    wwanEnabled: boolean,
    telemetry: ModemTelemetry,
): MobileNetworkState {
    const isWwan = nm.kind === "wwan";
    const tech = isWwan
        ? telemetry.accessTech || "LTE"
        : nm.kind === "usb"
            ? "USB"
            : nm.kind === "bt"
                ? "BT"
                : "";
    const signal = isWwan ? telemetry.signal : null;
    const operator = isWwan ? telemetry.operator : "";
    const roaming = isWwan ? telemetry.roaming : false;
    const modemState = isWwan ? telemetry.modemState : "";

    const iconName = pickCellularIcon(
        nm.kind,
        nm.connected,
        nm.connecting,
        wwanEnabled,
        signal,
    );

    let barLabel = "";
    if (nm.active) {
        if (nm.connecting) {
            barLabel = tech ? `${tech}...` : "接続中";
        } else if (isWwan) {
            const parts: string[] = [];
            if (tech) parts.push(tech);
            if (roaming) parts.push("R");
            if (signal !== null) parts.push(`${signal}%`);
            barLabel = parts.join(" ");
        } else {
            barLabel = tech;
        }
    }

    let tileTitle = "モバイル通信";
    if (isWwan) {
        if (operator && tech) {
            tileTitle = `${operator} (${tech})`;
        } else if (operator) {
            tileTitle = operator;
        } else if (nm.connectionName) {
            tileTitle = nm.connectionName;
        } else if (tech) {
            tileTitle = `モバイル通信 (${tech})`;
        }
    } else if (nm.kind === "usb") {
        tileTitle = nm.connectionName || "USB テザリング";
    } else if (nm.kind === "bt") {
        tileTitle = nm.connectionName || "Bluetooth テザリング";
    }

    const descParts: string[] = [];
    if (nm.connecting) {
        descParts.push("接続中...");
    } else if (nm.connected) {
        descParts.push("接続済み");
    } else if (!wwanEnabled && isWwan) {
        descParts.push("オフ");
    } else if (isWwan && modemState) {
        descParts.push(modemStateLabel(modemState));
    } else {
        descParts.push("未接続");
    }
    if (roaming) descParts.push("ローミング");
    if (nm.connectionName && nm.connectionName !== tileTitle && (nm.connected || nm.connecting)) {
        descParts.push(nm.connectionName);
    }
    if (signal !== null && (nm.connected || nm.modemPresent)) {
        descParts.push(`${signal}%`);
    }
    const tileDescription = descParts.join(" · ");

    const tipLines: string[] = [];
    if (nm.active) {
        const statusStr = nm.connecting ? "接続中..." : "接続済み";
        const kindStr = isWwan
            ? `モバイル通信 (${tech || "WWAN"})`
            : nm.kind === "usb"
                ? "USB テザリング"
                : "Bluetooth テザリング";
        tipLines.push(`${kindStr}: ${statusStr}`);
        if (nm.connectionName || operator) {
            const detail = [nm.connectionName, operator].filter(Boolean).join(" · ");
            tipLines.push(`回線: ${detail}`);
        }
        if (signal !== null) {
            tipLines.push(`電波強度: ${signal}%${roaming ? " (ローミング)" : ""}`);
        }
        if (nm.iface) {
            tipLines.push(`デバイス: ${nm.iface}`);
        }
        tipLines.push("左クリック: コントロールセンター / 右クリック: nmtui");
    }

    return {
        active: nm.active,
        connected: nm.connected,
        connecting: nm.connecting,
        modemPresent: nm.modemPresent,
        wwanEnabled,
        kind: nm.kind,
        iface: nm.iface,
        connectionName: nm.connectionName,
        operator,
        accessTech: tech,
        signal,
        roaming,
        modemState,
        iconName,
        barLabel,
        tileTitle,
        tileDescription,
        tooltip: tipLines.join("\n"),
    };
}

const [mobileNetwork, setMobileNetwork] = createState<MobileNetworkState>(EMPTY_STATE);

let latestTelemetry: ModemTelemetry = EMPTY_TELEMETRY;
let mmcliBusy = false;
let mmcliMissing = false;
let pollTimerId: number | null = null;
let currentPollSec = 0;

function recompute(): void {
    const net = AstalNetwork.get_default();
    const client = net.client;
    if (!client) {
        setMobileNetwork(EMPTY_STATE);
        return;
    }

    const nm = inspectNetworkManager(client);
    const wwanEnabled = Boolean(client.wwanEnabled);
    setMobileNetwork(buildState(nm, wwanEnabled, latestTelemetry));

    const desiredSec = !nm.modemPresent || mmcliMissing
        ? 0
        : nm.active
            ? 5
            : 30;
    ensurePollInterval(desiredSec);
}

async function refreshModemTelemetry(): Promise<void> {
    if (mmcliBusy || mmcliMissing) return;
    mmcliBusy = true;
    try {
        const out = await execAsync(["mmcli", "-m", "any", "-J"]);
        const parsed = JSON.parse(out) as {
            modem?: {
                generic?: {
                    state?: string;
                    "access-technologies"?: unknown;
                    "signal-quality"?: { value?: string | number };
                };
                "3gpp"?: {
                    "operator-name"?: string;
                    "registration-state"?: string;
                };
            };
        };
        const generic = parsed.modem?.generic;
        const gpp = parsed.modem?.["3gpp"];
        const sigRaw = generic?.["signal-quality"]?.value;
        const sigNum = sigRaw !== undefined && sigRaw !== "" ? Number(sigRaw) : NaN;

        latestTelemetry = {
            operator: (gpp?.["operator-name"] ?? "").trim(),
            accessTech: formatAccessTech(generic?.["access-technologies"]),
            signal: Number.isFinite(sigNum) ? Math.max(0, Math.min(100, Math.round(sigNum))) : null,
            roaming: (gpp?.["registration-state"] ?? "").toLowerCase() === "roaming",
            modemState: (generic?.state ?? "").trim(),
        };
    } catch (e: unknown) {
        const msg = e instanceof Error ? e.message : String(e);
        if (msg.includes("Failed to execute child process") || msg.includes("No such file")) {
            mmcliMissing = true;
        }
        latestTelemetry = EMPTY_TELEMETRY;
    } finally {
        mmcliBusy = false;
        recompute();
    }
}

function ensurePollInterval(seconds: number): void {
    if (seconds === currentPollSec) return;
    if (pollTimerId !== null) {
        GLib.source_remove(pollTimerId);
        pollTimerId = null;
    }
    currentPollSec = seconds;
    if (seconds <= 0) return;

    pollTimerId = GLib.timeout_add_seconds(GLib.PRIORITY_DEFAULT, seconds, () => {
        void refreshModemTelemetry();
        return GLib.SOURCE_CONTINUE;
    });
}

function watchNetworkManagerRestart(): void {
    let lastOwner: string | null = null;
    let restarting = false;

    try {
        Gio.bus_watch_name(
            Gio.BusType.SYSTEM,
            "org.freedesktop.NetworkManager",
            Gio.BusNameWatcherFlags.NONE,
            (_conn: Gio.DBusConnection, _name: string, nameOwner: string) => {
                if (!nameOwner) return;
                if (lastOwner === null) {
                    lastOwner = nameOwner;
                    return;
                }
                if (nameOwner === lastOwner || restarting) return;

                // NetworkManager restarted (e.g. during `rebuild`): AstalNetwork's
                // libnm NMClient retains disposed device/AP objects and breaks
                // Wi-Fi status/toggles with `G_IS_OBJECT` / `nm-client.c`
                // assertions until colorshell restarts with a fresh client.
                restarting = true;
                lastOwner = nameOwner;
                GLib.timeout_add(GLib.PRIORITY_DEFAULT, 500, () => {
                    void execAsync([
                        "systemctl",
                        "--user",
                        "try-restart",
                        "colorshell.service",
                    ]).catch(() => {
                        restarting = false;
                    });
                    return GLib.SOURCE_REMOVE;
                });
            },
            null,
        );
    } catch {
        // Ignore if system D-Bus is unavailable
    }
}

function setupWatchers(): void {
    watchNetworkManagerRestart();
    const net = AstalNetwork.get_default();
    const client = net.client;
    if (!client) return;

    const watchedDevices = new Set<NM.Device>();

    const attachDeviceSignals = () => {
        for (const dev of client.get_devices() ?? []) {
            if (watchedDevices.has(dev)) continue;
            if (
                dev.deviceType !== NM.DeviceType.MODEM
                && dev.deviceType !== NM.DeviceType.BT
                && dev.deviceType !== NM.DeviceType.ETHERNET
                && dev.deviceType !== NM.DeviceType.WIFI
            ) {
                continue;
            }
            watchedDevices.add(dev);
            dev.connect("state-changed", () => {
                recompute();
                if (dev.deviceType === NM.DeviceType.MODEM) {
                    void refreshModemTelemetry();
                }
            });
        }
    };

    const onNmChange = () => {
        attachDeviceSignals();
        recompute();
        if (inspectNetworkManager(client).modemPresent) {
            void refreshModemTelemetry();
        }
    };

    client.connect("notify::primary-connection", onNmChange);
    client.connect("notify::active-connections", onNmChange);
    client.connect("notify::devices", onNmChange);
    client.connect("notify::wwan-enabled", () => recompute());

    attachDeviceSignals();
    recompute();
    if (inspectNetworkManager(client).modemPresent) {
        void refreshModemTelemetry();
    }
}

setupWatchers();

export function setWwanEnabled(enabled: boolean): Promise<string> {
    return execAsync(["nmcli", "radio", "wwan", enabled ? "on" : "off"]);
}

export async function toggleMobileConnection(): Promise<void> {
    const state = mobileNetwork.peek();
    if (state.connected || state.connecting) {
        if (state.connectionName) {
            await execAsync(["nmcli", "connection", "down", state.connectionName]);
        } else if (state.iface) {
            await execAsync(["nmcli", "device", "disconnect", state.iface]);
        }
        return;
    }

    // Find first gsm connection profile and bring it up
    const out = await execAsync(["nmcli", "-t", "-f", "NAME,TYPE", "connection", "show"]);
    const line = out
        .split("\n")
        .map((l) => l.trim())
        .find((l) => l.endsWith(":gsm") || l.endsWith(":cdma"));
    if (line) {
        const name = line.slice(0, line.lastIndexOf(":"));
        await execAsync(["nmcli", "connection", "up", name]);
    } else if (state.iface) {
        await execAsync(["nmcli", "device", "connect", state.iface]);
    }
}

export { mobileNetwork };
export type MobileNetworkAccessor = Accessor<MobileNetworkState>;
