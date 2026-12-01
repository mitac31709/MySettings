import Page from "../Page";
import { Gtk } from "ags/gtk4";
import { createBinding, createComputed } from "ags";
import OverlayModule, {
    FG_ALPHA_PRESETS,
    TYPING_DELTA_PRESETS,
    TYPING_IDLE_PRESETS,
} from "../../../../modules/overlay";

function ToggleRow(props: {
    title: string;
    subtitle: string;
    active: ReturnType<typeof createBinding<OverlayModule, any>>;
    onToggle: (next: boolean) => void;
}) {
    return (
        <Gtk.Box class="ov-row" spacing={8} hexpand>
            <Gtk.Box orientation={Gtk.Orientation.VERTICAL} hexpand valign={Gtk.Align.CENTER}>
                <Gtk.Label class="ov-row-title" label={props.title} xalign={0} wrap />
                <Gtk.Label class="ov-row-sub" label={props.subtitle} xalign={0} wrap />
            </Gtk.Box>
            <Gtk.Switch
                valign={Gtk.Align.CENTER}
                active={props.active}
                onStateSet={(_sw, state) => {
                    props.onToggle(state);
                    return false;
                }}
            />
        </Gtk.Box>
    );
}

export const PageOverlay = () => {
    const ov = OverlayModule.getDefault();

    const statusHeadline = createComputed(
        [
            createBinding(ov, "active"),
            createBinding(ov, "hidden"),
            createBinding(ov, "effectiveAlpha"),
            createBinding(ov, "typing"),
        ],
        (active, hidden, eff, typing) => {
            if (!active) return "OFF（Super+O でアクティブ窓を背面配置）";
            if (hidden) return "一時退避中（Super+Shift+O で復帰）";
            return typing ? `ON · 入力中 ${eff}%` : `ON · 作業窓 ${eff}%`;
        },
    );

    const statusMeta = createComputed(
        [
            createBinding(ov, "title"),
            createBinding(ov, "fgAlpha"),
            createBinding(ov, "typingDelta"),
            createBinding(ov, "typingIdleMs"),
            createBinding(ov, "autofade"),
        ],
        (title, fg, delta, idleMs, autofade) => {
            const target = Math.min(95, fg + delta);
            const fadeInfo = autofade
                ? `Auto-fade: ON（${fg}% → ${target}% / ${(idleMs / 1000).toFixed(1)}秒）`
                : `Auto-fade: OFF（${fg}% 固定）`;
            return title ? `対象: ${title}\n${fadeInfo}` : fadeInfo;
        },
    );

    const typingTargetLabel = createComputed(
        [createBinding(ov, "fgAlpha"), createBinding(ov, "typingDelta")],
        (fg, delta) => `入力時の作業窓不透明度: ${Math.min(95, fg + delta)}%`,
    );

    return (
        <Page
            id="overlay"
            title="背面オーバーレイ"
            description="全画面背面表示・作業窓透過・タイピング中自動くっきり"
        >
            <Gtk.Box class="ov-hero" orientation={Gtk.Orientation.VERTICAL} spacing={8} hexpand>
                <Gtk.Box spacing={8} hexpand>
                    <Gtk.Box class={createBinding(ov, "dotClass")} valign={Gtk.Align.CENTER} />
                    <Gtk.Box orientation={Gtk.Orientation.VERTICAL} hexpand>
                        <Gtk.Label class="ov-headline" label={statusHeadline} xalign={0} wrap />
                        <Gtk.Label class="ov-meta" label={statusMeta} xalign={0} wrap />
                    </Gtk.Box>
                </Gtk.Box>

                <Gtk.Box spacing={6} hexpand homogeneous visible={createBinding(ov, "active")}>
                    <Gtk.Button
                        class="ov-action active"
                        label="解除 (Super+O)"
                        onClicked={() => ov.toggle()}
                    />
                    <Gtk.Button
                        class="ov-action"
                        label={createBinding(ov, "hidden").as((h) =>
                            h ? "復帰 (Super+Shift+O)" : "一時退避 (Super+Shift+O)",
                        )}
                        onClicked={() => ov.toggleHide()}
                    />
                </Gtk.Box>
            </Gtk.Box>

            <Gtk.Label class="sub-header" label="機能設定" xalign={0} />
            <Gtk.Box class="ov-section" orientation={Gtk.Orientation.VERTICAL} spacing={6} hexpand>
                <ToggleRow
                    title="タイピング中自動くっきり (Auto-fade)"
                    subtitle="キー入力中だけ作業窓を濃くし、停止後に元の透過度へ復帰 (Super+Ctrl+O)"
                    active={createBinding(ov, "autofade")}
                    onToggle={(next) => {
                        if (next !== ov.autofade) {
                            ov.setAutofade(next);
                        }
                    }}
                />
                <ToggleRow
                    title="バーにインジケーター常時表示"
                    subtitle="OFF でもオーバーレイ稼働中は自動で表示されます"
                    active={createBinding(ov, "showBarIcon")}
                    onToggle={(next) => {
                        if (next !== ov.showBarIcon) {
                            ov.setShowBarIcon(next);
                        }
                    }}
                />
            </Gtk.Box>

            <Gtk.Label class="sub-header" label="通常時の作業窓不透明度" xalign={0} />
            <Gtk.Box class="ov-section" orientation={Gtk.Orientation.VERTICAL} spacing={6} hexpand>
                <Gtk.Box spacing={6} hexpand homogeneous>
                    <Gtk.Button
                        class="ov-action"
                        label="−5%（背面を濃く）"
                        onClicked={() => ov.adjustAlpha(-5)}
                    />
                    <Gtk.Button
                        class="ov-action"
                        label="+5%（文字を濃く）"
                        onClicked={() => ov.adjustAlpha(5)}
                    />
                </Gtk.Box>
                <Gtk.FlowBox
                    class="ov-presets"
                    minChildrenPerLine={3}
                    maxChildrenPerLine={3}
                    rowSpacing={4}
                    columnSpacing={4}
                    homogeneous
                    selectionMode={Gtk.SelectionMode.NONE}
                >
                    {FG_ALPHA_PRESETS.map((pct) => (
                        <Gtk.Button
                            class={createBinding(ov, "fgAlpha").as((cur) =>
                                cur === pct ? "ov-chip selected" : "ov-chip",
                            )}
                            label={`${pct}%`}
                            onClicked={() => ov.setFgAlpha(pct)}
                        />
                    ))}
                </Gtk.FlowBox>
            </Gtk.Box>

            <Gtk.Label class="sub-header" label="タイピング時の自動くっきり設定" xalign={0} />
            <Gtk.Box class="ov-section" orientation={Gtk.Orientation.VERTICAL} spacing={6} hexpand>
                <Gtk.Label class="ov-row-sub" label={typingTargetLabel} xalign={0} />
                <Gtk.FlowBox
                    class="ov-presets"
                    minChildrenPerLine={5}
                    maxChildrenPerLine={5}
                    rowSpacing={4}
                    columnSpacing={4}
                    homogeneous
                    selectionMode={Gtk.SelectionMode.NONE}
                >
                    {TYPING_DELTA_PRESETS.map((delta) => (
                        <Gtk.Button
                            class={createBinding(ov, "typingDelta").as((cur) =>
                                cur === delta ? "ov-chip selected" : "ov-chip",
                            )}
                            label={`+${delta}%`}
                            onClicked={() => ov.setTypingDelta(delta)}
                        />
                    ))}
                </Gtk.FlowBox>

                <Gtk.Label class="ov-row-sub" label="入力停止から元に戻るまでの時間" xalign={0} />
                <Gtk.FlowBox
                    class="ov-presets"
                    minChildrenPerLine={5}
                    maxChildrenPerLine={5}
                    rowSpacing={4}
                    columnSpacing={4}
                    homogeneous
                    selectionMode={Gtk.SelectionMode.NONE}
                >
                    {TYPING_IDLE_PRESETS.map((preset) => (
                        <Gtk.Button
                            class={createBinding(ov, "typingIdleMs").as((cur) =>
                                cur === preset.ms ? "ov-chip selected" : "ov-chip",
                            )}
                            label={preset.label}
                            onClicked={() => ov.setTypingIdleMs(preset.ms)}
                        />
                    ))}
                </Gtk.FlowBox>
            </Gtk.Box>

            <Gtk.Label class="sub-header" label="ショートカット" xalign={0} />
            <Gtk.Box class="ov-section" orientation={Gtk.Orientation.VERTICAL} spacing={4} hexpand>
                <Gtk.Label
                    class="ov-meta"
                    label={
                        "Super+O : 背面オーバーレイ ON / 解除\n" +
                        "Super+Shift+O : 一時退避 / 復帰\n" +
                        "Super+Ctrl+O : Auto-fade ON / OFF\n" +
                        "Super+Alt+↑/↓ / ホイール : 不透明度 ±5%"
                    }
                    xalign={0}
                    wrap
                />
            </Gtk.Box>
        </Page>
    );
};
