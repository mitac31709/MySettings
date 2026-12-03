import { Gdk, Gtk } from "ags/gtk4";
import { Separator } from "../../widget/Separator";
import { PopupWindow } from "../../widget/PopupWindow";
import { BigMedia } from "./widgets/BigMedia";
import { time, variableToBoolean } from "../../modules/utils";
import { getWorldClockSnapshot, triggerNtpSync } from "../../modules/worldclock";
import CalendarEvents, { CalendarEvent } from "../../modules/calendar";
import { createBinding } from "ags";
import { generalConfig } from "../../config";
import Windows from "..";
import Media from "../../modules/media";
import AstalMpris from "gi://AstalMpris";
import GLib from "gi://GLib?version=2.0";
import Pango from "gi://Pango?version=1.0";

function clearChildren(box: Gtk.Box): void {
    let child = box.get_first_child();
    while (child) {
        const next = child.get_next_sibling();
        box.remove(child);
        child = next;
    }
}

function formatEventTime(ev: CalendarEvent): string {
    if (ev.all_day) return "終日";
    if (ev.start && ev.end) return `${ev.start}–${ev.end}`;
    return ev.start || "";
}

function makeDotCssProvider(color: string): Gtk.CssProvider {
    const provider = new Gtk.CssProvider();
    provider.load_from_string(`box.cal-ev-dot { background-color: ${color}; }`);
    return provider;
}

function buildEventRow(ev: CalendarEvent): Gtk.Box {
    const row = new Gtk.Box({
        orientation: Gtk.Orientation.HORIZONTAL,
        spacing: 8,
    });
    row.add_css_class("cal-ev-row");

    const dot = new Gtk.Box();
    dot.add_css_class("cal-ev-dot");
    dot.set_valign(Gtk.Align.CENTER);
    if (/^#[0-9a-fA-F]{6}$/.test(ev.color)) {
        dot.get_style_context().add_provider(
            makeDotCssProvider(ev.color),
            Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION,
        );
    }
    row.append(dot);

    const timeLabel = new Gtk.Label({
        label: formatEventTime(ev),
        xalign: 0,
    });
    timeLabel.add_css_class("cal-ev-time");
    timeLabel.add_css_class("number");
    timeLabel.set_valign(Gtk.Align.START);
    row.append(timeLabel);

    const body = new Gtk.Box({
        orientation: Gtk.Orientation.VERTICAL,
        spacing: 1,
        hexpand: true,
    });

    const title = new Gtk.Label({
        label: ev.summary,
        xalign: 0,
        hexpand: true,
    });
    title.add_css_class("cal-ev-title");
    title.set_ellipsize(Pango.EllipsizeMode.END);
    body.append(title);

    const metaParts: string[] = [];
    if (ev.calendar) metaParts.push(ev.calendar);
    if (ev.location) metaParts.push(ev.location);
    if (metaParts.length > 0) {
        const meta = new Gtk.Label({
            label: metaParts.join(" · "),
            xalign: 0,
            hexpand: true,
        });
        meta.add_css_class("cal-ev-meta");
        meta.set_ellipsize(Pango.EllipsizeMode.END);
        body.append(meta);
    }

    row.append(body);
    return row;
}

export const CenterWindow = Windows.forFocusedMonitor(() => {
    const notifPopupHPos = generalConfig.getProperty("notifications.position_h", "string");
    const worldSnap = time((dt) => getWorldClockSnapshot(dt));
    const calEvents = CalendarEvents.getDefault();

    let calendarWidget: Gtk.Calendar | null = null;
    let eventsListBox: Gtk.Box | null = null;
    let dateHeaderLabel: Gtk.Label | null = null;
    let statusLabel: Gtk.Label | null = null;
    let todayButton: Gtk.Button | null = null;
    let syncButton: Gtk.Button | null = null;

    const getSelectedDate = (): GLib.DateTime => {
        return calendarWidget?.get_date() ?? GLib.DateTime.new_now_local();
    };

    const isSameYmd = (a: GLib.DateTime, b: GLib.DateTime): boolean =>
        a.get_year() === b.get_year()
        && a.get_month() === b.get_month()
        && a.get_day_of_month() === b.get_day_of_month();

    const syncMarksAndEvents = (): void => {
        const selected = getSelectedDate();
        const year = selected.get_year();
        const month = selected.get_month();
        const day = selected.get_day_of_month();
        const today = GLib.DateTime.new_now_local();

        if (calendarWidget) {
            calendarWidget.clear_marks();
            for (const markedDay of calEvents.getMarkedDaysForMonth(year, month)) {
                calendarWidget.mark_day(markedDay);
            }
        }

        if (dateHeaderLabel) {
            const labelText = selected.format("%m/%d (%a)") || `${month}/${day}`;
            dateHeaderLabel.set_label(isSameYmd(selected, today) ? `今日 · ${labelText}` : labelText);
        }

        if (todayButton) {
            todayButton.set_visible(!isSameYmd(selected, today));
        }

        if (statusLabel) {
            statusLabel.set_label(calEvents.getStatusText());
            statusLabel.remove_css_class("ok");
            statusLabel.remove_css_class("error");
            statusLabel.remove_css_class("unconfigured");
            if (calEvents.status === "ok") statusLabel.add_css_class("ok");
            else if (calEvents.status === "error") statusLabel.add_css_class("error");
            else statusLabel.add_css_class("unconfigured");
        }

        if (syncButton) {
            syncButton.set_sensitive(!calEvents.syncing);
        }

        if (!eventsListBox) return;
        clearChildren(eventsListBox);

        const events = calEvents.getEventsForDate(year, month, day);
        if (calEvents.status === "error" && calEvents.error) {
            const errLabel = new Gtk.Label({
                label: calEvents.error,
                xalign: 0,
                wrap: true,
            });
            errLabel.add_css_class("cal-ev-error");
            eventsListBox.append(errLabel);
        }

        if (events.length === 0) {
            const emptyText = calEvents.status === "unconfigured"
                ? (calEvents.error || "Apple カレンダー未設定")
                : "予定はありません";
            const empty = new Gtk.Label({
                label: emptyText,
                xalign: 0,
                wrap: true,
            });
            empty.add_css_class("cal-ev-empty");
            eventsListBox.append(empty);
            return;
        }

        for (const ev of events) {
            eventsListBox.append(buildEventRow(ev));
        }
    };

    const revHandlerId = calEvents.connect("notify::revision", () => {
        syncMarksAndEvents();
    });

    return (
        <PopupWindow
            namespace={"center-window"}
            marginTop={10}
            class={"center-window"}
            onKeyPressed={(_, keyval) => {
                if (keyval === Gdk.KEY_space) {
                    Media.getDefault().player?.available
                        && Media.getDefault().player!.play_pause();
                    return true;
                }
            }}
            $={(self) => {
                self.connect("destroy", () => {
                    calEvents.disconnect(revHandlerId);
                });
                if (notifPopupHPos !== "center") return;

                generalConfig.setProperty("notifications.position_h", "left", false);
            }}
            onClosed={() => {
                const currentNotifPopupHPos = generalConfig.getProperty(
                    "notifications.position_h",
                    "string",
                );
                if (currentNotifPopupHPos === notifPopupHPos) return;

                generalConfig.setProperty("notifications.position_h", notifPopupHPos, false);
            }}
        >
            <Gtk.Box
                class={"container"}
                spacing={6}
                valign={Gtk.Align.START}
                halign={Gtk.Align.CENTER}
            >
                <Gtk.Box class={"left"} orientation={Gtk.Orientation.VERTICAL} spacing={8}>
                    <Gtk.Box
                        class={"datetime"}
                        orientation={Gtk.Orientation.VERTICAL}
                        halign={Gtk.Align.CENTER}
                        valign={Gtk.Align.CENTER}
                    >
                        <Gtk.Label
                            class={"time number"}
                            label={time((t) => t.format("%H:%M:%S")!)}
                        />
                        <Gtk.Label
                            class={"date"}
                            label={time((d) => d.format("%Y-%m-%d (%a)")!)}
                        />
                    </Gtk.Box>
                    <Gtk.Box class={"calendar-box"} hexpand={true} valign={Gtk.Align.START}>
                        <Gtk.Calendar
                            showHeading={true}
                            showDayNames={true}
                            showWeekNumbers={false}
                            $={(cal) => {
                                calendarWidget = cal;
                                cal.connect("day-selected", () => syncMarksAndEvents());
                                cal.connect("next-month", () => syncMarksAndEvents());
                                cal.connect("prev-month", () => syncMarksAndEvents());
                                cal.connect("next-year", () => syncMarksAndEvents());
                                cal.connect("prev-year", () => syncMarksAndEvents());
                                syncMarksAndEvents();
                            }}
                        />
                    </Gtk.Box>

                    <Gtk.Box
                        class={"calendar-events"}
                        orientation={Gtk.Orientation.VERTICAL}
                        spacing={6}
                    >
                        <Gtk.Box class={"cal-ev-header"} spacing={6}>
                            <Gtk.Label
                                class={"cal-ev-date"}
                                xalign={0}
                                hexpand
                                $={(lbl) => {
                                    dateHeaderLabel = lbl;
                                    syncMarksAndEvents();
                                }}
                            />
                            <Gtk.Button
                                class={"cal-ev-today-btn reactive-secondary"}
                                visible={false}
                                tooltipText={"今日に戻る"}
                                onClicked={() => {
                                    if (calendarWidget) {
                                        calendarWidget.select_day(GLib.DateTime.new_now_local());
                                        syncMarksAndEvents();
                                    }
                                }}
                                $={(btn) => {
                                    todayButton = btn;
                                }}
                            >
                                <Gtk.Label label={"今日"} />
                            </Gtk.Button>
                            <Gtk.Label
                                class={"cal-ev-status"}
                                xalign={1}
                                $={(lbl) => {
                                    statusLabel = lbl;
                                    syncMarksAndEvents();
                                }}
                            />
                            <Gtk.Button
                                class={"cal-ev-sync-btn reactive-secondary"}
                                tooltipText={"Apple カレンダーを今すぐ同期"}
                                onClicked={() => calEvents.syncNow()}
                                $={(btn) => {
                                    syncButton = btn;
                                }}
                            >
                                <Gtk.Image iconName={"view-refresh-symbolic"} />
                            </Gtk.Button>
                        </Gtk.Box>

                        <Gtk.ScrolledWindow
                            class={"cal-ev-scroll"}
                            hscrollbarPolicy={Gtk.PolicyType.NEVER}
                            vscrollbarPolicy={Gtk.PolicyType.AUTOMATIC}
                            propagateNaturalHeight={true}
                            maxContentHeight={180}
                        >
                            <Gtk.Box
                                class={"cal-ev-list"}
                                orientation={Gtk.Orientation.VERTICAL}
                                spacing={5}
                                $={(box) => {
                                    eventsListBox = box;
                                    syncMarksAndEvents();
                                }}
                            />
                        </Gtk.ScrolledWindow>
                    </Gtk.Box>

                    <Gtk.Box
                        class={"world-clocks"}
                        orientation={Gtk.Orientation.VERTICAL}
                        spacing={3}
                    >
                        {[0, 1, 2, 3].map((idx) => (
                            <Gtk.Box class={"wc-row"} spacing={8}>
                                <Gtk.Label
                                    class={"wc-tag"}
                                    xalign={0}
                                    label={worldSnap((s) => s.zones[idx]?.tag ?? "")}
                                />
                                <Gtk.Label
                                    class={"wc-value number"}
                                    xalign={0}
                                    hexpand
                                    label={worldSnap((s) => s.zones[idx]?.datetime ?? "")}
                                />
                                <Gtk.Label
                                    class={"wc-meta number"}
                                    xalign={1}
                                    label={worldSnap((s) => s.zones[idx]?.meta ?? "")}
                                />
                            </Gtk.Box>
                        ))}
                        <Gtk.Box class={"wc-row wc-gpst"} spacing={8}>
                            <Gtk.Label class={"wc-tag"} xalign={0} label="GPST" />
                            <Gtk.Label
                                class={"wc-value number"}
                                xalign={0}
                                hexpand
                                label={worldSnap((s) => s.gpst.datetime)}
                            />
                            <Gtk.Label
                                class={"wc-meta number"}
                                xalign={1}
                                label={worldSnap((s) => s.gpst.meta)}
                            />
                        </Gtk.Box>
                        <Gtk.Box class={"wc-row wc-unix"} spacing={8}>
                            <Gtk.Label class={"wc-tag"} xalign={0} label="UNIX" />
                            <Gtk.Label
                                class={"wc-value number"}
                                xalign={0}
                                hexpand
                                label={worldSnap((s) => s.unix.datetime)}
                            />
                            <Gtk.Label class={"wc-meta"} xalign={1} label="sec" />
                        </Gtk.Box>
                        <Gtk.Box class={"wc-ntp-bar"} spacing={8}>
                            <Gtk.Label
                                class={worldSnap((s) =>
                                    `wc-ntp-state ${s.ntpSynced ? "synced" : "waiting"}`,
                                )}
                                xalign={0}
                                hexpand
                                label={worldSnap((s) =>
                                    s.ntpSynced ? "NTP: 同期済み" : "NTP: 同期待ち",
                                )}
                            />
                            <Gtk.Button
                                class={"wc-ntp-button reactive-secondary"}
                                tooltipText={"systemd-timesyncd を再起動して時刻を即時同期"}
                                onClicked={() => triggerNtpSync()}
                            >
                                <Gtk.Box spacing={4}>
                                    <Gtk.Image iconName={"view-refresh-symbolic"} />
                                    <Gtk.Label label={"NTP 同期"} />
                                </Gtk.Box>
                            </Gtk.Button>
                        </Gtk.Box>
                    </Gtk.Box>
                </Gtk.Box>

                <Separator
                    orientation={Gtk.Orientation.HORIZONTAL}
                    cssColor="gray"
                    margin={5}
                    spacing={8}
                    alpha={0.3}
                    visible={variableToBoolean(
                        createBinding(AstalMpris.get_default(), "players"),
                    )}
                />
                <BigMedia />
            </Gtk.Box>
        </PopupWindow>
    );
});
