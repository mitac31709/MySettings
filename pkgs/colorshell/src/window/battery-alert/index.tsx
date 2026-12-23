import { Astal, Gtk } from "ags/gtk4";
import GLib from "gi://GLib?version=2.0";
import Windows from "..";
import { createSubscription } from "../../modules/utils";
import {
    dismissBatteryBanner,
    isBatteryBannerDismissed,
    onBannerDismissChange,
    sysfsBattery,
} from "../../modules/sysfs-battery";

let batteryAlertInitialized = false;

function syncBatteryAlertWindow(): void {
    const b = sysfsBattery.peek();
    const shouldOpen = b.bannerVisible && !isBatteryBannerDismissed();
    const windows = Windows.getDefault();

    if (shouldOpen) {
        if (!windows.isOpen("battery-alert")) {
            windows.open("battery-alert");
        }
    } else if (windows.isOpen("battery-alert")) {
        windows.close("battery-alert");
    }
}

export function initBatteryAlert(): void {
    if (batteryAlertInitialized) {
        return;
    }
    batteryAlertInitialized = true;

    syncBatteryAlertWindow();
    createSubscription(sysfsBattery, syncBatteryAlertWindow);
    onBannerDismissChange(syncBatteryAlertWindow);
}

export const BatteryAlertBanner = Windows.forMonitors(() => {
    return (
        <Astal.Window
            namespace="battery-alert"
            class="battery-alert-window"
            layer={Astal.Layer.OVERLAY}
            anchor={Astal.WindowAnchor.TOP}
            exclusivity={Astal.Exclusivity.IGNORE}
            marginTop={48}
            canFocus={false}
        >
            <Gtk.Box
                class={sysfsBattery((b) => `battery-alert-banner ${b.alertLevel}`)}
                spacing={12}
                valign={Gtk.Align.CENTER}
                $={(box) => {
                    let pulseOn = false;
                    const timerId = GLib.timeout_add(GLib.PRIORITY_DEFAULT, 650, () => {
                        const b = sysfsBattery.peek();
                        if (b.bannerVisible && b.alertLevel === "danger") {
                            pulseOn = !pulseOn;
                            if (pulseOn) box.add_css_class("pulse");
                            else box.remove_css_class("pulse");
                        } else if (pulseOn) {
                            pulseOn = false;
                            box.remove_css_class("pulse");
                        }
                        return GLib.SOURCE_CONTINUE;
                    });
                    box.connect("destroy", () => {
                        GLib.source_remove(timerId);
                    });
                }}
            >
                <Gtk.Image
                    class="battery-alert-icon"
                    iconName="battery-caution-symbolic"
                />
                <Gtk.Box orientation={Gtk.Orientation.VERTICAL} spacing={1} hexpand>
                    <Gtk.Label
                        class="battery-alert-title number"
                        xalign={0}
                        label={sysfsBattery((b) => b.alertTitle)}
                    />
                    <Gtk.Label
                        class="battery-alert-detail"
                        xalign={0}
                        label={sysfsBattery((b) => b.alertDetail)}
                    />
                </Gtk.Box>
                <Gtk.Button
                    class="battery-alert-dismiss"
                    tooltipText="一時的に閉じる（残量がさらに減ると再表示されます）"
                    onClicked={() => {
                        const b = sysfsBattery.peek();
                        dismissBatteryBanner(b.alertLevel, b.percent);
                    }}
                >
                    <Gtk.Image iconName="window-close-symbolic" />
                </Gtk.Button>
            </Gtk.Box>
        </Astal.Window>
    );
});
