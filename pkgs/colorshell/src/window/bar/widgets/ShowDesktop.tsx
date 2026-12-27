import { Gtk } from "ags/gtk4";
import { createBinding, createComputed, createState } from "ags";
import AstalHyprland from "gi://AstalHyprland";
import Compositor from "../../../compositor";

interface DesktopToggleState {
    desktopWsId: number;
    returnWsId: number;
    closedSpecial: string | null;
}

const [desktopState, setDesktopState] = createState<DesktopToggleState | null>(null);

function isLuaConfig(): boolean {
    const comp = Compositor.getDefault() as unknown as { configProvider?: number };
    return comp.configProvider === 1;
}

function focusWorkspace(id: number): void {
    const hypr = AstalHyprland.get_default();
    if (isLuaConfig()) {
        hypr.dispatch("hl.dsp.focus", `{workspace=${id}}`);
    } else {
        hypr.dispatch("workspace", String(id));
    }
}

function toggleSpecialWorkspace(name: string): void {
    const hypr = AstalHyprland.get_default();
    const clean = name.replace(/^special:/, "");
    if (isLuaConfig()) {
        hypr.dispatch("hl.dsp.workspace.toggle_special", `(${JSON.stringify(clean)})`);
    } else {
        hypr.dispatch("togglespecialworkspace", clean);
    }
}

function hasNonPinnedClients(wsId: number): boolean {
    const hypr = AstalHyprland.get_default();
    return hypr
        .get_clients()
        .some((c) => c.get_workspace()?.get_id() === wsId && !c.get_pinned());
}

function toggleShowDesktop(): void {
    const hypr = AstalHyprland.get_default();
    const mon = hypr.get_focused_monitor();
    const specialWs = mon?.get_special_workspace();
    const specialName = specialWs?.get_name() ?? "";
    const hasSpecial = specialName.startsWith("special:");

    const focusedWs = hypr.get_focused_workspace();
    const curId = focusedWs?.get_id() ?? 0;

    const state = desktopState.get();
    const currentlyShowing =
        state !== null &&
        curId === state.desktopWsId &&
        !hasSpecial &&
        !hasNonPinnedClients(state.desktopWsId);

    if (currentlyShowing) {
        if (state.returnWsId > 0 && state.returnWsId !== curId) {
            focusWorkspace(state.returnWsId);
        }
        if (state.closedSpecial) {
            toggleSpecialWorkspace(state.closedSpecial);
        }
        setDesktopState(null);
        return;
    }

    if (hasSpecial) {
        toggleSpecialWorkspace(specialName);
    }

    if (curId > 0 && hasNonPinnedClients(curId)) {
        const used = new Set(
            hypr
                .get_workspaces()
                .map((w) => w.get_id())
                .filter((id) => id > 0),
        );
        let nextId = 1;
        while (used.has(nextId)) {
            nextId++;
        }
        setDesktopState({
            desktopWsId: nextId,
            returnWsId: curId,
            closedSpecial: hasSpecial ? specialName : null,
        });
        focusWorkspace(nextId);
    } else if (hasSpecial && curId > 0) {
        setDesktopState({
            desktopWsId: curId,
            returnWsId: curId,
            closedSpecial: specialName,
        });
    } else {
        setDesktopState(null);
    }
}

export const ShowDesktop = () => {
    const compositor = Compositor.getDefault();
    const focusedWs = createBinding(compositor, "focusedWorkspace");
    const clients = createBinding(compositor, "clients");

    const isActive = createComputed(
        [desktopState, focusedWs, clients],
        (state, fws) => {
            if (!state || !fws || fws.id !== state.desktopWsId) {
                return false;
            }
            return !hasNonPinnedClients(state.desktopWsId);
        },
    );

    const tooltip = createComputed([desktopState, isActive], (state, active) =>
        active && state
            ? `元のワークスペース (${state.returnWsId}) に戻る`
            : "デスクトップを表示",
    );

    return (
        <Gtk.Button
            class={isActive((active) =>
                active ? "show-desktop active" : "show-desktop",
            )}
            iconName="user-desktop-symbolic"
            halign={Gtk.Align.CENTER}
            tooltipText={tooltip}
            onClicked={() => toggleShowDesktop()}
        />
    );
};
