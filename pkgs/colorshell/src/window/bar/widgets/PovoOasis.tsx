import { Gtk } from "ags/gtk4";
import GLib from "gi://GLib?version=2.0";
import { openPovoOasis } from "../../../modules/sysstats";

export const PovoOasis = () => {
    const enabled = Boolean(GLib.getenv("COLORSHELL_POVO_CMD"));

    return (
        <Gtk.Button
            visible={enabled}
            class="povo-oasis"
            tooltipText="povo Data Oasis / データ管理を開く"
            onClicked={() => openPovoOasis()}
        >
            <Gtk.Box spacing={4} halign={Gtk.Align.CENTER} valign={Gtk.Align.CENTER}>
                <Gtk.Image iconName="network-cellular-signal-excellent-symbolic" />
                <Gtk.Label class="povo-label" label="povo" />
            </Gtk.Box>
        </Gtk.Button>
    );
};
