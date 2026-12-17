import Tile from "../Tile";
import PowerSaveModule from "../../../../modules/power-save";
import { createBinding, createComputed } from "ags";
import type Pages from "../pages";

export const TilePowerSave = (pages: Pages) => {
    const ps = PowerSaveModule.getDefault();
    const isSpecialMode = createComputed(
        [createBinding(ps, "active"), createBinding(ps, "performance")],
        (eco, perf) => eco || perf,
    );

    return (
        <Tile
            title="電源モード"
            icon={createBinding(ps, "iconName")}
            description={createBinding(ps, "tileDescription")}
            hasArrow
            state={isSpecialMode}
            onEnabled={() => {
                if (!ps.active && !ps.performance) {
                    ps.turnOn();
                }
            }}
            onDisabled={() => {
                if (ps.active || ps.performance) {
                    ps.turnOff();
                }
            }}
            onClicked={() => pages.toggle("power-save")}
        />
    );
};
