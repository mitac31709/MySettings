# Customizes upstream Colorshell with MySettings native integrations:
# - 1-1: Flake / .deb updates indicator (bar Updates widget watching XDG_RUNTIME_DIR/flake-update-status)
# - 1-2: Multi-timezone + GPST (tzdata leap-seconds) + UNIX clock tooltip, CenterWindow world clocks & NTP sync
# - 1-3: Direct sysfs battery telemetry (voltage / Wh / health / W / ETA / 0% gauge anomaly detection) in Bar & Control Center
# - 2-1: Restic backup live progress pill (bar ResticBackup widget watching XDG_RUNTIME_DIR/restic-home-status)
# - 2-2: Background daemons (6 services) bar health pill + Control Center PageServices
# - 2-3: JQuake live status indicator (systemd units + Hyprland open-window detection)
# - 2-4: Unified Keep Screen On + Capsomnia (bar KeepAwake pill + Control Center TileKeepAwake & PageKeepAwake)
# - 2-8: Power-save mode (bar PowerSave pill + Control Center TilePowerSave & PagePowerSave)
# - 2-5: Startup sound bar indicator (state watcher + menu / toggle / play)
# - 2-6: Direct bar launchers (Cheatsheet `?`, CPU/Mem -> btop, Network right-click & PageNetwork -> nmtui)
# - 2-7: T3 Code agent-run pill + card (watches XDG_RUNTIME_DIR/agent-run-status.json)
# - 2-9: Left vertical side-bar window (Updates / StartupSound / JQuake / Services / Tray)
# - 2-10: X-likes wallpaper ON/OFF pill (hidden unless COLORSHELL_X_LIKES_CMD is set; vaio)
# - 2-11: povo Data Oasis / data management launcher pill + Control Center PageNetwork button
# - 2-12: Mobile network (WWAN/USB/BT) cellular icon & status in bar Status, TileNetwork, PageNetwork
# - 2-13: Apple iCloud Calendar (CalDAV) event marks & daily agenda in CenterWindow
# - 2-14: Mobile hotspot toggle, client count & QR launcher in bar Status and Control Center PageNetwork
# - 2-15: MySettings applied-state pill under Updates (watches XDG_RUNTIME_DIR/my-settings-status.json; right-click re-check, left-click rebuild)
# - 2-16: Show Desktop toggle button at the right end of top bar
{
  baseColorshell,
  glib,
}:

baseColorshell.overrideAttrs (old: {
  postPatch = (old.postPatch or "") + ''
    cp ${./src/modules/worldclock.ts} src/modules/worldclock.ts
    cp ${./src/modules/sysfs-battery.ts} src/modules/sysfs-battery.ts
    cp ${./src/modules/updates.ts} src/modules/updates.ts
    cp ${./src/modules/my-settings.ts} src/modules/my-settings.ts
    cp ${./src/modules/cc-nav.ts} src/modules/cc-nav.ts
    cp ${./src/modules/keep-awake.ts} src/modules/keep-awake.ts
    cp ${./src/modules/power-save.ts} src/modules/power-save.ts
    cp ${./src/modules/overlay.ts} src/modules/overlay.ts
    cp ${./src/modules/restic.ts} src/modules/restic.ts
    cp ${./src/modules/services.ts} src/modules/services.ts
    cp ${./src/modules/jquake.ts} src/modules/jquake.ts
    cp ${./src/modules/startup-sound.ts} src/modules/startup-sound.ts
    cp ${./src/modules/sysstats.ts} src/modules/sysstats.ts
    cp ${./src/modules/agent-run.ts} src/modules/agent-run.ts
    cp ${./src/modules/x-likes-wallpaper.ts} src/modules/x-likes-wallpaper.ts
    cp ${./src/modules/calendar.ts} src/modules/calendar.ts
    cp ${./src/modules/mobile-network.ts} src/modules/mobile-network.ts
    cp ${./src/modules/hotspot.ts} src/modules/hotspot.ts

    cp ${./src/window/bar/widgets/Cheatsheet.tsx} src/window/bar/widgets/Cheatsheet.tsx
    cp ${./src/window/bar/widgets/Clock.tsx} src/window/bar/widgets/Clock.tsx
    cp ${./src/window/bar/widgets/JQuake.tsx} src/window/bar/widgets/JQuake.tsx
    cp ${./src/window/bar/widgets/KeepAwake.tsx} src/window/bar/widgets/KeepAwake.tsx
    cp ${./src/window/bar/widgets/PowerSave.tsx} src/window/bar/widgets/PowerSave.tsx
    cp ${./src/window/bar/widgets/Overlay.tsx} src/window/bar/widgets/Overlay.tsx
    cp ${./src/window/bar/widgets/ResticBackup.tsx} src/window/bar/widgets/ResticBackup.tsx
    cp ${./src/window/bar/widgets/Services.tsx} src/window/bar/widgets/Services.tsx
    cp ${./src/window/bar/widgets/StartupSound.tsx} src/window/bar/widgets/StartupSound.tsx
    cp ${./src/window/bar/widgets/Status.tsx} src/window/bar/widgets/Status.tsx
    cp ${./src/window/bar/widgets/SystemStats.tsx} src/window/bar/widgets/SystemStats.tsx
    cp ${./src/window/bar/widgets/Updates.tsx} src/window/bar/widgets/Updates.tsx
    cp ${./src/window/bar/widgets/MySettings.tsx} src/window/bar/widgets/MySettings.tsx
    cp ${./src/window/bar/widgets/AgentRun.tsx} src/window/bar/widgets/AgentRun.tsx
    cp ${./src/window/bar/widgets/XLikes.tsx} src/window/bar/widgets/XLikes.tsx
    cp ${./src/window/bar/widgets/PovoOasis.tsx} src/window/bar/widgets/PovoOasis.tsx
    cp ${./src/window/bar/widgets/ShowDesktop.tsx} src/window/bar/widgets/ShowDesktop.tsx
    mkdir -p src/window/agent-run
    cp ${./src/window/agent-run/index.tsx} src/window/agent-run/index.tsx
    mkdir -p src/window/side-bar
    cp ${./src/window/side-bar/index.tsx} src/window/side-bar/index.tsx
    mkdir -p src/window/battery-alert
    cp ${./src/window/battery-alert/index.tsx} src/window/battery-alert/index.tsx

    cp ${./src/window/center-window/index.tsx} src/window/center-window/index.tsx

    cp ${./src/window/control-center/widgets/BatteryInfo.tsx} src/window/control-center/widgets/BatteryInfo.tsx
    cp ${./src/window/control-center/widgets/tiles/KeepAwake.tsx} src/window/control-center/widgets/tiles/KeepAwake.tsx
    cp ${./src/window/control-center/widgets/tiles/PowerSave.tsx} src/window/control-center/widgets/tiles/PowerSave.tsx
    cp ${./src/window/control-center/widgets/tiles/Overlay.tsx} src/window/control-center/widgets/tiles/Overlay.tsx
    cp ${./src/window/control-center/widgets/tiles/Network.tsx} src/window/control-center/widgets/tiles/Network.tsx
    cp ${./src/window/control-center/widgets/pages/KeepAwake.tsx} src/window/control-center/widgets/pages/KeepAwake.tsx
    cp ${./src/window/control-center/widgets/pages/PowerSave.tsx} src/window/control-center/widgets/pages/PowerSave.tsx
    cp ${./src/window/control-center/widgets/pages/Overlay.tsx} src/window/control-center/widgets/pages/Overlay.tsx
    cp ${./src/window/control-center/widgets/pages/Network.tsx} src/window/control-center/widgets/pages/Network.tsx
    cp ${./src/window/control-center/widgets/pages/Services.tsx} src/window/control-center/widgets/pages/Services.tsx

    # Prevent pywal16 from broadcasting OSC 4/10/11 sequences to open PTYs (/dev/pts/*),
    # which overwrote Ghostty's Nocturne Slate palette with low-contrast dark blue whenever
    # colorshell restarted (e.g. during `rebuild`) or switched wallpapers. Also skip wal's
    # redundant wallpaper setter (-n; hyprpaper manages it) and unrelated app reloads (-e).
    substituteInPlace src/modules/color/engine/pywal16.ts \
      --replace-fail \
        '}" -t --cols16 ' \
        '}" -s -t -n -e --cols16 '

    substituteInPlace src/windows.ts \
      --replace-fail \
        'import { Bar } from "./window/bar";' \
        $'import { Bar } from "./window/bar";\nimport { SideBar } from "./window/side-bar";\nimport { BatteryAlertBanner, initBatteryAlert } from "./window/battery-alert";' \
      --replace-fail \
        'import { OSD } from "./window/osd";' \
        $'import { OSD } from "./window/osd";\nimport { AgentRunCard } from "./window/agent-run";' \
      --replace-fail \
        '"bar": Bar,' \
        $'"bar": Bar,\n    "side-bar": SideBar,\n    "battery-alert": BatteryAlertBanner,' \
      --replace-fail \
        '"osd": OSD,' \
        $'"osd": OSD,\n    "agent-run": AgentRunCard,' \
      --replace-fail \
        $'    if(!Windows.getDefault().isOpen("bar"))\n        Windows.getDefault().open("bar");' \
        $'    if(!Windows.getDefault().isOpen("bar"))\n        Windows.getDefault().open("bar");\n\n    if(!Windows.getDefault().isOpen("side-bar"))\n        Windows.getDefault().open("side-bar");\n\n    initBatteryAlert();'

    substituteInPlace src/window/bar/widgets/Tray.tsx \
      --replace-fail \
        'export const Tray = () => {' \
        'export const Tray = ({ orientation = Gtk.Orientation.HORIZONTAL }: { orientation?: Gtk.Orientation } = {}) => {' \
      --replace-fail \
        'return <Gtk.Box class={"tray transparent"} visible={variableToBoolean(items)} spacing={10}>' \
        'return <Gtk.Box class={"tray transparent"} orientation={orientation} halign={Gtk.Align.CENTER} visible={variableToBoolean(items)} spacing={orientation === Gtk.Orientation.VERTICAL ? 8 : 10}>'

    substituteInPlace src/window/bar/index.tsx \
      --replace-fail \
        'heightRequest={46}' \
        'heightRequest={42}' \
      --replace-fail \
        'import { Tray } from "./widgets/Tray";' \
        $'import { Cheatsheet } from "./widgets/Cheatsheet";\nimport { ResticBackup } from "./widgets/ResticBackup";\nimport { SystemStats } from "./widgets/SystemStats";\nimport { KeepAwake } from "./widgets/KeepAwake";\nimport { PowerSave } from "./widgets/PowerSave";\nimport { Overlay } from "./widgets/Overlay";\nimport { AgentRun } from "./widgets/AgentRun";\nimport { XLikes } from "./widgets/XLikes";\nimport { PovoOasis } from "./widgets/PovoOasis";\nimport { ShowDesktop } from "./widgets/ShowDesktop";' \
      --replace-fail \
        '<Apps />' \
        $'<Apps />\n                    <Cheatsheet />' \
      --replace-fail \
        '<Tray />' \
        $'<AgentRun />\n                    <ResticBackup />\n                    <SystemStats />\n                    <Overlay />\n                    <PowerSave />\n                    <KeepAwake />\n                    <XLikes />\n                    <PovoOasis />' \
      --replace-fail \
        '<Status />' \
        $'<Status />\n                    <ShowDesktop />'

    # Collapse newlines and enforce single-line mode on top-bar Media & FocusedClient labels.
    # Multi-line MPRIS titles (e.g. X/Twitter video posts via browser) otherwise expand the
    # top-bar Gtk.Window vertically (~85px) and gtk4-layer-shell keeps the enlarged height.
    substituteInPlace src/window/bar/widgets/Media.tsx \
      --replace-fail \
        'title => title ?? tr("media.no_title")' \
        'title => (title ?? tr("media.no_title")).replace(/\s+/g, " ").trim()' \
      --replace-fail \
        'maxWidthChars={20} ellipsize={Pango.EllipsizeMode.END}' \
        'maxWidthChars={20} ellipsize={Pango.EllipsizeMode.END} singleLineMode' \
      --replace-fail \
        'artist => artist ?? tr("media.no_artist")' \
        'artist => (artist ?? tr("media.no_artist")).replace(/\s+/g, " ").trim()' \
      --replace-fail \
        'maxWidthChars={18} ellipsize={Pango.EllipsizeMode.END}' \
        'maxWidthChars={18} ellipsize={Pango.EllipsizeMode.END} singleLineMode'

    substituteInPlace src/window/bar/widgets/FocusedClient.tsx \
      --replace-fail \
        'label={createBinding(focusedClient, "class")}' \
        'label={createBinding(focusedClient, "class").as((s) => (s ?? "").replace(/\s+/g, " ").trim())} singleLineMode' \
      --replace-fail \
        'label={createBinding(focusedClient, "title")}' \
        'label={createBinding(focusedClient, "title").as((s) => (s ?? "").replace(/\s+/g, " ").trim())} singleLineMode'

    substituteInPlace src/widget/Notification.tsx \
      --replace-fail \
        '@register({ GTypeName: "ClshNotification" })' \
        $'function safeNotificationMarkup(raw: string | null): string {\n    const text = raw ?? "";\n    if (!text) return "";\n    try {\n        Pango.parse_markup(text, -1, String.fromCharCode(0));\n        return text;\n    } catch {\n        return GLib.markup_escape_text(text, -1);\n    }\n}\n\n@register({ GTypeName: "ClshNotification" })' \
      --replace-fail \
        'label={createBinding(this, "body").as(s => s ?? "")} useMarkup' \
        'label={createBinding(this, "body").as(safeNotificationMarkup)} useMarkup'

    substituteInPlace src/window/control-center/index.tsx \
      --replace-fail \
        'import { Sliders } from "./widgets/Sliders";' \
        $'import { Sliders } from "./widgets/Sliders";\nimport { BatteryInfo } from "./widgets/BatteryInfo";\nimport { PageKeepAwake } from "./widgets/pages/KeepAwake";\nimport { PagePowerSave } from "./widgets/pages/PowerSave";\nimport { PageOverlay } from "./widgets/pages/Overlay";\nimport { PageServices } from "./widgets/pages/Services";\nimport { registerControlCenterPages } from "../../modules/cc-nav";' \
      --replace-fail \
        '<PageMicrophone $type="page" />' \
        $'<PageMicrophone $type="page" />\n                                <PageKeepAwake $type="page" />\n                                <PagePowerSave $type="page" />\n                                <PageOverlay $type="page" />\n                                <PageServices $type="page" />' \
      --replace-fail \
        '<Sliders ccWindow={this as ControlCenterWindow} />' \
        $'<Sliders ccWindow={this as ControlCenterWindow} />\n                                    <BatteryInfo />' \
      --replace-fail \
        '        );' \
        $'        );\n\n        const unregisterPages = registerControlCenterPages(this.#pages);\n        this.connect("destroy", () => unregisterPages());'

    substituteInPlace src/window/control-center/widgets/tiles/index.tsx \
      --replace-fail \
        'import { TileNightLight } from "./NightLight";' \
        $'import { TileNightLight } from "./NightLight";\nimport { TileKeepAwake } from "./KeepAwake";\nimport { TilePowerSave } from "./PowerSave";\nimport { TileOverlay } from "./Overlay";' \
      --replace-fail \
        '    TileNightLight' \
        $'    TileNightLight,\n    TileKeepAwake,\n    TilePowerSave,\n    TileOverlay'

    # Fix Control Center sub-page overlay sizing so tall pages (e.g. Network Wi-Fi list)
    # scroll inside the card instead of pushing the header out of view.
    substituteInPlace src/window/control-center/widgets/pages/index.tsx \
      --replace-fail \
        $'        this.#stack = new Gtk.Stack({\n            visible: true,' \
        $'        this.#stack = new Gtk.Stack({\n            visible: true,\n            vhomogeneous: false,' \
      --replace-fail \
        $'            vexpand: false,\n            hexpand: false,\n            valign: Gtk.Align.CENTER,' \
        $'            vexpand: true,\n            hexpand: false,\n            valign: Gtk.Align.FILL,'

    substituteInPlace src/window/control-center/widgets/Page.tsx \
      --replace-fail \
        'id, title, description, headerButtons, bottomButtons, ...props' \
        'id, title, description, headerButtons, bottomButtons, overlay, ...props' \
      --replace-fail \
        $'                <Gtk.ScrolledWindow hscrollbarPolicy={Gtk.PolicyType.NEVER} propagateNaturalHeight\n                  vscrollbarPolicy={Gtk.PolicyType.AUTOMATIC}>\n\n                    <This this={this.#container} class="content" \n                      hexpand={false} orientation={Gtk.Orientation.VERTICAL}\n                      {...props} \n                    />\n                </Gtk.ScrolledWindow>' \
        $'                <Gtk.Overlay hexpand vexpand $={(self: Gtk.Overlay) => {\n                    if (overlay instanceof Gtk.Widget) {\n                        self.add_overlay(overlay);\n                        self.set_measure_overlay(overlay, false);\n                    }\n                }}>\n                    <Gtk.ScrolledWindow hscrollbarPolicy={Gtk.PolicyType.NEVER} propagateNaturalHeight={false} vexpand\n                      vscrollbarPolicy={Gtk.PolicyType.AUTOMATIC}>\n\n                        <This this={this.#container} class="content" \n                          hexpand={false} orientation={Gtk.Orientation.VERTICAL}\n                          {...props} \n                        />\n                    </Gtk.ScrolledWindow>\n                </Gtk.Overlay>' \
      --replace-fail \
        'spacing={2} valign={Gtk.Align.END} vexpand>' \
        'spacing={2} valign={Gtk.Align.END} vexpand={false}>' \
      --replace-fail \
        '        bottomButtons?: Array<Page.Button>;' \
        $'        bottomButtons?: Array<Page.Button>;\n        overlay?: Gtk.Widget | JSX.Element;'

    # Fix Hyprland 0.57+ workspace/client desync in Colorshell's compositor adapter:
    # - Guard against findIndex === -1 in workspace-removed / client-removed / monitor-removed
    #   (without it, splice(-1, 1) deletes the last valid workspace when a special workspace
    #   without a numeric id emits workspace-removed with id 0).
    # - Self-heal missing focused workspace in notify::focused-workspace.
    # - Guard against null client.workspace on client-added / client-moved and undefined lastFocusedClient.
    substituteInPlace src/compositor/interface/hyprland/compositor.ts \
      --replace-fail \
        'this.hyprctl(`dispatch hl.dsp.exec_cmd("''${cmd}")`);' \
        'this.hyprctl(`dispatch hl.dsp.exec_cmd(''${JSON.stringify(cmd)})`);' \
      --replace-fail \
        'ws.id === this.#inst.get_focused_workspace().get_id()' \
        'ws.id === this.#inst.get_focused_workspace()?.get_id()' \
      --replace-fail \
        $'        this.#inst.connect("client-removed", (_, addr) => {\n            const i = this._clients.findIndex(cl => cl.address === addr);\n            const client = this._clients.splice(i, 1)[0];\n\n            (client as Client).run_dispose();\n            this.emit("client-removed", client);\n            this.notify("clients");\n        });' \
        $'        this.#inst.connect("client-removed", (_, addr) => {\n            const i = this._clients.findIndex(cl => cl.address === addr);\n            if(i < 0)\n                return;\n            const client = this._clients.splice(i, 1)[0];\n\n            this.emit("client-removed", client);\n            this.notify("clients");\n            (client as Client).run_dispose();\n        });' \
      --replace-fail \
        $'        this.#inst.connect("workspace-removed", (_, id) => {\n            const i = this._workspaces.findIndex(w => w.id === id);\n            const workspace = this._workspaces.splice(i, 1)[0];\n\n            (workspace as Workspace).run_dispose();\n            this.emit("workspace-removed", workspace);\n            this.notify("workspaces");\n        });\n        this.#inst.connect("notify::focused-workspace", () => {\n            const focused = this.#inst.get_focused_workspace();\n\n            if(!focused) {\n                this._focusedWorkspace &&= null;\n                this.notify("focused-workspace");\n                return;\n            }\n\n            this._focusedWorkspace = this.workspaces.find(ws =>\n                ws.id === focused.get_id()\n            )!;\n            this.notify("focused-workspace");\n        });' \
        $'        this.#inst.connect("workspace-removed", (_, id) => {\n            const i = this._workspaces.findIndex(w => w.id === id);\n            if(i < 0)\n                return;\n            const workspace = this._workspaces.splice(i, 1)[0];\n\n            this.emit("workspace-removed", workspace);\n            this.notify("workspaces");\n            (workspace as Workspace).run_dispose();\n        });\n        this.#inst.connect("notify::focused-workspace", () => {\n            const focused = this.#inst.get_focused_workspace();\n\n            if(!focused) {\n                this._focusedWorkspace &&= null;\n                this.notify("focused-workspace");\n                return;\n            }\n\n            let ws = this.workspaces.find(w => w.id === focused.get_id()) ?? null;\n            if(!ws) {\n                ws = new Workspace(this, focused);\n                this._workspaces.push(ws);\n                this.notify("workspaces");\n            }\n            this._focusedWorkspace = ws;\n            this.notify("focused-workspace");\n        });' \
      --replace-fail \
        $'        this.#inst.connect("monitor-removed", (_, id) => {\n            const i = this._monitors.findIndex(m => m.id === id);\n            const monitor = this._monitors.splice(i, 1)[0];\n\n            (monitor as Monitor).run_dispose();\n            this.notify("monitors");\n            this.emit("monitor-removed", monitor);\n        });' \
        $'        this.#inst.connect("monitor-removed", (_, id) => {\n            const i = this._monitors.findIndex(m => m.id === id);\n            if(i < 0)\n                return;\n            const monitor = this._monitors.splice(i, 1)[0];\n\n            this.notify("monitors");\n            this.emit("monitor-removed", monitor);\n            (monitor as Monitor).run_dispose();\n        });'

    substituteInPlace src/compositor/interface/hyprland/client.ts \
      --replace-fail \
        'const workspace = this.compositor.workspaces.find(ws => ws.id === this.client.workspace.id);' \
        $'const wsId = this.client.workspace?.id;\n        const workspace = wsId !== undefined ? this.compositor.workspaces.find(ws => ws.id === wsId) : undefined;' \
      --replace-fail \
        'if(c.get_address() !== this.address)' \
        'if(c.get_address() !== this.address || !ws)'

    substituteInPlace src/compositor/interface/hyprland/workspace.ts \
      --replace-fail \
        'this._lastFocusedClient = this.compositor.clients.find(cl => cl.address === client.address)!;' \
        'this._lastFocusedClient = this.compositor.clients.find(cl => cl.address === client.address) ?? null;'

    substituteInPlace src/widget/BackgroundWindow.tsx \
      --replace-fail \
        $'                    setTimeout(() => { // just in case (gtk can freeze when doing this too fast)\n                        if(this.attachedLayer)\n                            this.attachedLayer.visible = true;\n                    }, 50);' \
        $'                    setTimeout(() => { // just in case (gtk can freeze when doing this too fast)\n                        if(this.visible && this.attachedLayer)\n                            this.attachedLayer.visible = true;\n                    }, 50);' \
      --replace-fail \
        $'    /** attach a main window to this background layer */' \
        $'    on_close_request(): boolean {\n        const layer = this.attachedLayer;\n        this.deattach();\n        layer?.close();\n        return false;\n    }\n\n    /** attach a main window to this background layer */'

    printf '\n' >> data/css/main.css
    cat ${./css/main-extra.css} >> data/css/main.css
    printf '\n' >> data/css/main.css
    cat ${./css/agent-run-extra.css} >> data/css/main.css
    printf '\n' >> data/css/main.css
    cat ${./css/battery-alert-extra.css} >> data/css/main.css

    printf '\n' >> data/css/osd.css
    cat ${./css/osd-extra.css} >> data/css/osd.css

    substituteInPlace data/config/hyprland/rules.lua \
      --replace-fail \
        'floating-notifications|top-bar)$' \
        'floating-notifications|top-bar|side-bar|battery-alert)$'

    substituteInPlace data/config/hyprland/rules.conf \
      --replace-fail \
        'match:namespace = top-bar|control-center|center-window|runner|floating-notifications' \
        'match:namespace = top-bar|side-bar|battery-alert|control-center|center-window|runner|floating-notifications'

    printf '\n' >> data/css/bar.css
    cat ${./css/bar-extra.css} >> data/css/bar.css
    printf '\n' >> data/css/bar.css
    cat ${./css/side-bar-extra.css} >> data/css/bar.css

    printf '\n' >> data/css/center-window.css
    cat ${./css/center-window-extra.css} >> data/css/center-window.css

    printf '\n' >> data/css/control-center.css
    cat ${./css/control-center-extra.css} >> data/css/control-center.css
  '';

  postBuild = (old.postBuild or "") + ''
    ${glib.dev}/bin/glib-compile-resources data/io.github.retrozinndev.Colorshell.gresource.xml \
      --sourcedir ./data \
      --target ./build/resources.gresource
  '';

  postInstall = (old.postInstall or "") + ''
    cp -f ./build/resources.gresource "$out/share/colorshell/resources.gresource"
  '';
})
