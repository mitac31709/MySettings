import Tile from "../Tile";
import OverlayModule from "../../../../modules/overlay";
import { createBinding, createComputed } from "ags";
import type Pages from "../pages";

export const TileOverlay = (pages: Pages) => {
    const ov = OverlayModule.getDefault();

    const activeState = createComputed(
        [createBinding(ov, "active"), createBinding(ov, "hidden")],
        (active, hidden) => active && !hidden,
    );

    return (
        <Tile
            title="背面オーバーレイ"
            icon={createBinding(ov, "iconName")}
            description={createBinding(ov, "tileDescription")}
            hasArrow
            state={activeState}
            onEnabled={() => {
                if (ov.active && ov.hidden) {
                    ov.toggleHide();
                } else if (!ov.active) {
                    pages.toggle("overlay");
                }
            }}
            onDisabled={() => {
                if (ov.active) {
                    ov.toggle();
                }
            }}
            onClicked={() => pages.toggle("overlay")}
        />
    );
};
