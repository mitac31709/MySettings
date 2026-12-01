import { createBinding, createComputed } from "ags";
import { Gdk, Gtk } from "ags/gtk4";
import OverlayModule from "../../../modules/overlay";
import { openControlCenterPage } from "../../../modules/cc-nav";

export const Overlay = () => {
    const ov = OverlayModule.getDefault();

    const visible = createComputed(
        [createBinding(ov, "showBarIcon"), createBinding(ov, "active")],
        (show, active) => show || active,
    );

    return (
        <Gtk.Button
            visible={visible}
            class={createBinding(ov, "cssClass")}
            tooltipText={createBinding(ov, "tooltip")}
            onClicked={() => {
                if (ov.active) {
                    ov.toggleHide();
                } else {
                    openControlCenterPage("overlay");
                }
            }}
            $={(self) => {
                const rightClick = Gtk.GestureClick.new();
                rightClick.set_button(Gdk.BUTTON_SECONDARY);
                const rSig = rightClick.connect("released", () => {
                    openControlCenterPage("overlay");
                });
                self.add_controller(rightClick);

                const middleClick = Gtk.GestureClick.new();
                middleClick.set_button(Gdk.BUTTON_MIDDLE);
                const mSig = middleClick.connect("released", () => {
                    ov.toggleAutofade();
                });
                self.add_controller(middleClick);

                self.connect("destroy", () => {
                    rightClick.disconnect(rSig);
                    middleClick.disconnect(mSig);
                });
            }}
        >
            <Gtk.Box spacing={5} halign={Gtk.Align.CENTER} valign={Gtk.Align.CENTER}>
                <Gtk.Image iconName={createBinding(ov, "iconName")} />
                <Gtk.Box
                    class={createBinding(ov, "dotClass")}
                    valign={Gtk.Align.CENTER}
                    halign={Gtk.Align.CENTER}
                />
                <Gtk.Label
                    class="ov-label number"
                    visible={createBinding(ov, "barLabel").as((s) => s.length > 0)}
                    label={createBinding(ov, "barLabel")}
                />
            </Gtk.Box>
        </Gtk.Button>
    );
};
