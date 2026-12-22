import { Gdk, Gtk } from "ags/gtk4";
import Wireplumber from "../../../modules/volume";
import Battery from "../../../modules/battery";
import { sysfsBattery } from "../../../modules/sysfs-battery";
import { mobileNetwork } from "../../../modules/mobile-network";
import { hotspot } from "../../../modules/hotspot";
import { openNmtui } from "../../../modules/sysstats";
import Notifications from "../../../modules/notifications";
import Windows from "../../../window";
import Recording from "../../../modules/recording";
import { Accessor, createBinding, createComputed, With } from "ags";
import { variableToBoolean } from "../../../modules/utils";
import Bluetooth from "../../../modules/bluetooth";
import GObject from "ags/gobject";
import AstalBluetooth from "gi://AstalBluetooth";
import AstalNetwork from "gi://AstalNetwork";
import AstalWp from "gi://AstalWp";
import GLib from "gi://GLib?version=2.0";

export const Status = () => {
    const upowerHasBat = Battery.getDefault().bindHasBattery();
    const upowerPct = Battery.getDefault().bindPercentage();
    const upowerIcon = Battery.getDefault().bindIcon();

    const batVisible = createComputed([sysfsBattery, upowerHasBat], (sb, hasUp) =>
        sb.present || hasUp,
    );
    const batClass = sysfsBattery((sb) => (sb.present ? sb.cssClass : "battery"));
    const batIcon = createComputed([sysfsBattery, upowerIcon], (sb, icon) =>
        sb.present ? sb.iconName : icon,
    );
    const batPct = createComputed([sysfsBattery, upowerPct], (sb, pct) =>
        sb.present ? sb.barLabel : pct,
    );
    const batTooltip = sysfsBattery((sb) => (sb.present ? sb.tooltip : ""));

    return (
        <Gtk.Button
            class={createBinding(Windows.getDefault(), "openWindows").as((openWins) =>
                openWins.includes("control-center") ? "open status" : "status",
            )}
            onClicked={() => Windows.getDefault().toggle("control-center")}
        >
            <Gtk.Box>
                <Gtk.Box class={"volume-indicators"} spacing={5}>
                    <BatteryStatus
                        visible={batVisible}
                        class={batClass}
                        icon={batIcon}
                        percentage={batPct}
                        tooltip={batTooltip}
                    />
                    <VolumeStatus
                        class="sink"
                        endpoint={Wireplumber.getDefault().getDefaultSink()}
                        icon={createBinding(
                            Wireplumber.getDefault().getDefaultSink(),
                            "volumeIcon",
                        ).as((icon) =>
                            !Wireplumber.getDefault().isMutedSink()
                            && Wireplumber.getDefault().getSinkVolume() > 0
                                ? icon
                                : "audio-volume-muted-symbolic",
                        )}
                    />

                    <VolumeStatus
                        class="source"
                        endpoint={Wireplumber.getDefault().getDefaultSource()}
                        icon={createBinding(
                            Wireplumber.getDefault().getDefaultSource(),
                            "volumeIcon",
                        ).as((icon) =>
                            !Wireplumber.getDefault().isMutedSource()
                            && Wireplumber.getDefault().getSourceVolume() > 0
                                ? icon
                                : "microphone-sensitivity-muted-symbolic",
                        )}
                    />
                </Gtk.Box>
                <Gtk.Revealer
                    revealChild={createBinding(Recording.getDefault(), "recording")}
                    transitionDuration={500}
                    transitionType={Gtk.RevealerTransitionType.SLIDE_LEFT}
                >
                    <Gtk.Box>
                        <Gtk.Image
                            class={"recording state"}
                            iconName={"media-record-symbolic"}
                            css={"margin-right: 6px;"}
                        />
                        <Gtk.Label
                            label={createBinding(Recording.getDefault(), "recordingTime")}
                            class={"rec-time"}
                        />
                    </Gtk.Box>
                </Gtk.Revealer>
                <StatusIcons />
            </Gtk.Box>
        </Gtk.Button>
    ) as Gtk.Button;
};

function VolumeStatus(props: {
    class?: string;
    endpoint: AstalWp.Endpoint;
    icon?: string | Accessor<string>;
}) {
    return (
        <Gtk.Box
            spacing={2}
            class={props.class}
            $={(self) => {
                const conns: Map<GObject.Object, number> = new Map();
                const controllerScroll = Gtk.EventControllerScroll.new(
                    Gtk.EventControllerScrollFlags.VERTICAL
                    | Gtk.EventControllerScrollFlags.KINETIC,
                );

                conns.set(
                    controllerScroll,
                    controllerScroll.connect("scroll", (_, _dx, dy) => {
                        dy > 0
                            ? Wireplumber.getDefault().decreaseEndpointVolume(
                                props.endpoint,
                                5,
                            )
                            : Wireplumber.getDefault().increaseEndpointVolume(
                                props.endpoint,
                                5,
                            );

                        return true;
                    }),
                );

                conns.set(
                    self,
                    self.connect("destroy", () =>
                        conns.forEach((id, obj) => obj.disconnect(id)),
                    ),
                );
            }}
        >
            {props.icon && <Gtk.Image iconName={props.icon} />}
            <Gtk.Label
                class={"volume"}
                label={createBinding(props.endpoint, "volume").as(
                    (vol) => `${Math.floor(vol * 100)}%`,
                )}
            />
        </Gtk.Box>
    ) as Gtk.Box;
}

function BatteryStatus(props: {
    visible?: Accessor<boolean>;
    class?: string | Accessor<string>;
    percentage?: Accessor<string>;
    icon?: string | Accessor<string>;
    tooltip?: Accessor<string>;
}) {
    return (
        <Gtk.Box
            visible={props.visible}
            spacing={3}
            class={props.class}
            tooltipText={props.tooltip}
            $={(self) => {
                let pulseDim = false;
                const timerId = GLib.timeout_add(GLib.PRIORITY_DEFAULT, 700, () => {
                    const level = sysfsBattery.peek().alertLevel;
                    if (level === "critical" || level === "danger") {
                        pulseDim = !pulseDim;
                        if (pulseDim) self.add_css_class("pulse-dim");
                        else self.remove_css_class("pulse-dim");
                    } else if (pulseDim) {
                        pulseDim = false;
                        self.remove_css_class("pulse-dim");
                    }
                    return GLib.SOURCE_CONTINUE;
                });
                self.connect("destroy", () => {
                    GLib.source_remove(timerId);
                });
            }}
        >
            {props.icon && <Gtk.Image iconName={props.icon} />}
            <Gtk.Label class={"level number"} label={props.percentage} />
        </Gtk.Box>
    ) as Gtk.Box;
}

function StatusIcons() {
    const net = AstalNetwork.get_default();
    const primaryBinding = createBinding(net, "primary");
    const wifiBinding = createBinding(net, "wifi");

    const networkMode = createComputed(
        [mobileNetwork, primaryBinding],
        (mobile, primary) => (mobile.active ? "mobile" : primary),
    );

    const networkClass = mobileNetwork((m) => {
        if (!m.active) return "network-status";
        if (m.connecting) return "network-status mobile connecting";
        if (m.signal !== null && m.signal < 30) return "network-status mobile weak";
        return "network-status mobile";
    });

    const networkTooltip = createComputed(
        [mobileNetwork, primaryBinding, wifiBinding],
        (mobile, primary, wifi) => {
            if (mobile.active && mobile.tooltip) {
                return mobile.tooltip;
            }
            if (primary === AstalNetwork.Primary.WIFI && wifi) {
                const ssid = wifi.ssid || "Wi-Fi";
                const strength = Number.isFinite(wifi.strength) ? ` (${wifi.strength}%)` : "";
                return `Wi-Fi: ${ssid}${strength}\n左クリック: コントロールセンター / 右クリック: nmtui`;
            }
            if (primary === AstalNetwork.Primary.WIRED) {
                return "有線ネットワーク: 接続済み\n左クリック: コントロールセンター / 右クリック: nmtui";
            }
            return "ネットワーク: 未接続\n左クリック: コントロールセンター / 右クリック: nmtui";
        },
    );

    return (
        <Gtk.Box class={"status-icons"} spacing={8}>
            <Gtk.Image
                iconName={createComputed(
                    [
                        createBinding(AstalBluetooth.get_default(), "isPowered"),
                        createBinding(AstalBluetooth.get_default(), "isConnected"),
                    ],
                    (powered, connected) => {
                        return powered
                            ? connected
                                ? "bluetooth-active-symbolic"
                                : "bluetooth-symbolic"
                            : "bluetooth-disabled-symbolic";
                    },
                )}
                class={"bluetooth state"}
                visible={createBinding(Bluetooth.getDefault(), "adapter").as(Boolean)}
            />

            <Gtk.Box
                class={"hotspot state"}
                spacing={2}
                visible={hotspot((h) => h.active)}
                tooltipText={hotspot((h) =>
                    `モバイルホットスポット稼働中\nSSID: ${h.ssid}\n接続台数: ${h.clients}台\n左クリック: コントロールセンター`,
                )}
            >
                <Gtk.Image iconName={"network-wireless-hotspot-symbolic"} />
                <Gtk.Label
                    class={"hotspot-clients number"}
                    visible={hotspot((h) => h.clients > 0)}
                    label={hotspot((h) => `${h.clients}`)}
                />
            </Gtk.Box>

            <Gtk.Box
                class={networkClass}
                spacing={3}
                tooltipText={networkTooltip}
                $={(self) => {
                    const rightClick = Gtk.GestureClick.new();
                    rightClick.set_button(Gdk.BUTTON_SECONDARY);
                    const sigId = rightClick.connect("released", () => {
                        openNmtui();
                    });
                    self.add_controller(rightClick);
                    self.connect("destroy", () => {
                        rightClick.disconnect(sigId);
                    });
                }}
            >
                <With value={networkMode}>
                    {(mode: "mobile" | AstalNetwork.Primary) => {
                        if (mode === "mobile") {
                            return (
                                <Gtk.Box spacing={3}>
                                    <Gtk.Image
                                        class={"mobile-icon"}
                                        iconName={mobileNetwork((m) => m.iconName)}
                                    />
                                    <Gtk.Label
                                        class={"mobile-label"}
                                        visible={mobileNetwork((m) => m.barLabel.length > 0)}
                                        label={mobileNetwork((m) => m.barLabel)}
                                    />
                                </Gtk.Box>
                            );
                        }

                        const device = mode === AstalNetwork.Primary.WIRED
                            ? net.wired
                            : mode === AstalNetwork.Primary.WIFI
                                ? net.wifi
                                : null;
                        if (!device) {
                            return <Gtk.Image iconName={"network-no-route-symbolic"} />;
                        }

                        return <Gtk.Image iconName={createBinding(device, "iconName")} />;
                    }}
                </With>
            </Gtk.Box>

            <Gtk.Box>
                <Gtk.Image
                    class={"bell state"}
                    iconName={createBinding(
                        Notifications.getDefault().getNotifd(),
                        "dontDisturb",
                    ).as((dnd) =>
                        dnd
                            ? "minus-circle-filled-symbolic"
                            : "preferences-system-notifications-symbolic",
                    )}
                />
                <Gtk.Image
                    iconName={"circle-filled-symbolic"}
                    class={"notification-count"}
                    visible={variableToBoolean(
                        createBinding(Notifications.getDefault(), "history"),
                    )}
                />
            </Gtk.Box>
        </Gtk.Box>
    );
}
