import { createBinding } from "ags";
import { Gtk } from "ags/gtk4";
import XLikesWallpaper from "../../../modules/x-likes-wallpaper";

export const XLikes = () => {
    const xl = XLikesWallpaper.getDefault();

    return (
        <Gtk.Button
            visible={createBinding(xl, "available")}
            class={createBinding(xl, "cssClass")}
            tooltipText={createBinding(xl, "tooltip")}
            onClicked={() => xl.toggle()}
        >
            <Gtk.Box spacing={4} halign={Gtk.Align.CENTER} valign={Gtk.Align.CENTER}>
                <Gtk.Image iconName={createBinding(xl, "iconName")} />
                <Gtk.Label class="xl-label" label={createBinding(xl, "label")} />
            </Gtk.Box>
        </Gtk.Button>
    );
};
