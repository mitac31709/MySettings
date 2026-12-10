import { createBinding } from "ags";
import { Gdk, Gtk } from "ags/gtk4";
import MySettingsStatus from "../../../modules/my-settings";

export const MySettings = () => {
    const status = MySettingsStatus.getDefault();

    return (
        <Gtk.Button
            class={createBinding(status, "cssClass")}
            tooltipText={createBinding(status, "tooltip")}
            onClicked={() => status.openRebuild()}
            $={(self) => {
                const rightClick = Gtk.GestureClick.new();
                rightClick.set_button(Gdk.BUTTON_SECONDARY);
                const sigId = rightClick.connect("released", () => {
                    status.checkNow();
                });
                self.add_controller(rightClick);
                self.connect("destroy", () => {
                    rightClick.disconnect(sigId);
                });
            }}
        >
            <Gtk.Image
                iconName={createBinding(status, "iconName")}
                halign={Gtk.Align.CENTER}
                valign={Gtk.Align.CENTER}
            />
        </Gtk.Button>
    );
};
