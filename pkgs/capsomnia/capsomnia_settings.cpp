#include "capsomnia_core.hpp"

#include <gtk/gtk.h>

#include <algorithm>
#include <cstring>
#include <map>
#include <string>
#include <vector>

namespace {

const char* kAppCss = R"CSS(
window {
  background-color: #0b0f14;
  color: #e6edf3;
}
.card {
  background-color: #111822;
  border: 1px solid #1e2a38;
  border-radius: 10px;
  padding: 14px;
}
.led-dot {
  min-width: 18px;
  min-height: 18px;
  border-radius: 999px;
}
.led-on {
  background-color: #34c759;
  box-shadow: 0 0 12px #34c759;
}
.led-off {
  background-color: #55606e;
}
.led-err {
  background-color: #e06c75;
  box-shadow: 0 0 10px #e06c75;
}
.title-lbl {
  font-size: 18px;
  font-weight: 700;
  color: #e6edf3;
}
.sub-lbl {
  font-size: 12px;
  color: #9aa7b5;
}
.sec-lbl {
  font-size: 12px;
  font-weight: 700;
  color: #33c5c5;
}
.mono-big {
  font-family: monospace;
  font-size: 18px;
  font-weight: 700;
  color: #9fe7e7;
}
.badge {
  background-color: #15383a;
  color: #9fe7e7;
  border-radius: 6px;
  padding: 2px 8px;
  font-size: 11px;
}
button.chip {
  padding: 4px 10px;
  border-radius: 6px;
  background-color: #182230;
  color: #e6edf3;
  border: 1px solid #283648;
}
button.chip-active {
  background-color: #15383a;
  color: #9fe7e7;
  border: 1px solid #33c5c5;
}
button.primary-btn {
  background-color: #15383a;
  color: #e6edf3;
  border: 1px solid #33c5c5;
  border-radius: 8px;
  padding: 6px 14px;
  font-weight: 600;
}
)CSS";

struct CapsomniaUI {
    GtkWidget* window = nullptr;
    GtkWidget* root_stack = nullptr;
    bool updating_ui = false;
    bool welcome_mode = false;
    guint tick_source = 0;

    // Welcome view
    GtkWidget* w_title = nullptr;
    GtkWidget* w_body = nullptr;
    GtkWidget* w_lbl_menubar = nullptr;
    GtkWidget* w_sw_menubar = nullptr;
    GtkWidget* w_lbl_ded = nullptr;
    GtkWidget* w_sw_ded = nullptr;
    GtkWidget* w_lbl_lang = nullptr;
    GtkWidget* w_lang_combo = nullptr;
    GtkWidget* w_btn_start = nullptr;

    // Settings view
    GtkWidget* led_dot = nullptr;
    GtkWidget* lbl_title = nullptr;
    GtkWidget* lbl_lid_badge = nullptr;
    GtkWidget* lbl_subtitle = nullptr;
    GtkWidget* btn_power = nullptr;

    GtkWidget* lbl_sec_daily = nullptr;
    GtkWidget* lbl_keep_disp = nullptr;
    GtkWidget* lbl_keep_disp_desc = nullptr;
    GtkWidget* sw_keep_disp = nullptr;

    GtkWidget* lock_box = nullptr;
    GtkWidget* chk_lock_open = nullptr;
    GtkWidget* lbl_lock_open = nullptr;
    GtkWidget* lbl_lock_open_desc = nullptr;

    GtkWidget* lbl_lid_power_save = nullptr;
    GtkWidget* lbl_lid_power_save_desc = nullptr;
    GtkWidget* sw_lid_power_save = nullptr;

    GtkWidget* lbl_timer = nullptr;
    GtkWidget* lbl_timer_desc = nullptr;
    GtkWidget* lbl_countdown = nullptr;
    GtkWidget* btn_restart_timer = nullptr;
    std::map<int, GtkWidget*> timer_buttons;

    GtkWidget* lbl_custom = nullptr;
    GtkWidget* spin_hours = nullptr;
    GtkWidget* spin_mins = nullptr;
    GtkWidget* btn_custom_apply = nullptr;

    GtkWidget* expander = nullptr;
    GtkWidget* lbl_menubar = nullptr;
    GtkWidget* sw_menubar = nullptr;
    GtkWidget* lbl_ded = nullptr;
    GtkWidget* lbl_ded_desc = nullptr;
    GtkWidget* sw_ded = nullptr;
    GtkWidget* lbl_shortcut = nullptr;
    GtkWidget* entry_shortcut = nullptr;
    GtkWidget* btn_shortcut = nullptr;
    GtkWidget* lbl_ext_off = nullptr;
    GtkWidget* sw_ext_off = nullptr;
    GtkWidget* lbl_hotspot = nullptr;
    GtkWidget* lbl_hotspot_desc = nullptr;
    GtkWidget* sw_hotspot = nullptr;
    GtkWidget* lbl_lang = nullptr;
    GtkWidget* lang_combo = nullptr;
    GtkWidget* btn_welcome = nullptr;
    GtkWidget* lbl_ver = nullptr;
};

struct SwitchSettingCtx {
    CapsomniaUI* ui;
    const char* key;
};

struct PresetCtx {
    CapsomniaUI* ui;
    int mins;
};

void apply_language(CapsomniaUI* ui, const std::string& lang_pref) {
    std::string lang = capsomnia::resolve_language(lang_pref);
    auto t = [&](const char* k) { return capsomnia::tr(lang, k); };

    gtk_label_set_text(GTK_LABEL(ui->lbl_sec_daily), t("sec_daily").c_str());
    gtk_label_set_text(GTK_LABEL(ui->lbl_keep_disp), t("keep_display_awake").c_str());
    gtk_label_set_text(GTK_LABEL(ui->lbl_keep_disp_desc), t("keep_display_awake_desc").c_str());
    gtk_label_set_text(GTK_LABEL(ui->lbl_lock_open), t("lock_on_lid_open").c_str());
    gtk_label_set_text(GTK_LABEL(ui->lbl_lock_open_desc), t("lock_on_lid_open_desc").c_str());
    gtk_label_set_text(GTK_LABEL(ui->lbl_lid_power_save), t("power_save_on_lid_close").c_str());
    gtk_label_set_text(GTK_LABEL(ui->lbl_lid_power_save_desc), t("power_save_on_lid_close_desc").c_str());
    gtk_label_set_text(GTK_LABEL(ui->lbl_timer), t("auto_off_timer").c_str());
    gtk_label_set_text(GTK_LABEL(ui->lbl_timer_desc), t("auto_off_timer_desc").c_str());
    gtk_button_set_label(GTK_BUTTON(ui->btn_restart_timer), t("timer_restart").c_str());
    gtk_label_set_text(GTK_LABEL(ui->lbl_custom), (t("timer_custom") + ":").c_str());
    gtk_button_set_label(GTK_BUTTON(ui->btn_custom_apply), t("custom_apply").c_str());
    gtk_expander_set_label(GTK_EXPANDER(ui->expander), t("sec_advanced").c_str());
    gtk_label_set_text(GTK_LABEL(ui->lbl_menubar), t("show_menubar").c_str());
    gtk_label_set_text(GTK_LABEL(ui->lbl_ded), t("prevent_all_caps").c_str());
    gtk_label_set_text(GTK_LABEL(ui->lbl_ded_desc), t("prevent_all_caps_desc").c_str());
    gtk_label_set_text(GTK_LABEL(ui->lbl_shortcut), t("shortcut_label").c_str());
    gtk_label_set_text(GTK_LABEL(ui->lbl_ext_off), t("ignore_external_off").c_str());
    gtk_label_set_text(GTK_LABEL(ui->lbl_hotspot), t("keep_hotspot").c_str());
    gtk_label_set_text(GTK_LABEL(ui->lbl_hotspot_desc), t("keep_hotspot_desc").c_str());
    gtk_label_set_text(GTK_LABEL(ui->lbl_lang), t("language").c_str());
    gtk_button_set_label(GTK_BUTTON(ui->btn_welcome), t("show_welcome").c_str());
    gtk_label_set_text(GTK_LABEL(ui->w_title), t("welcome_title").c_str());
    gtk_label_set_text(GTK_LABEL(ui->w_body), t("welcome_body").c_str());
    gtk_label_set_text(GTK_LABEL(ui->w_lbl_menubar), t("show_menubar").c_str());
    gtk_label_set_text(GTK_LABEL(ui->w_lbl_ded), t("prevent_all_caps").c_str());
    gtk_label_set_text(GTK_LABEL(ui->w_lbl_lang), t("language").c_str());
    gtk_button_set_label(GTK_BUTTON(ui->w_btn_start), t("welcome_start").c_str());
}

void refresh_state(CapsomniaUI* ui) {
    auto resp = capsomnia::send_control({"status"});
    if (!resp.value("ok", false)) return;

    const auto& st = resp["result"];
    const auto& settings = st["settings"];
    std::string lang_pref = settings.value("language", "auto");
    std::string lang = capsomnia::resolve_language(lang_pref);

    ui->updating_ui = true;
    apply_language(ui, lang_pref);

    gtk_widget_remove_css_class(ui->led_dot, "led-on");
    gtk_widget_remove_css_class(ui->led_dot, "led-off");
    gtk_widget_remove_css_class(ui->led_dot, "led-err");
    if (st.value("status_error", false)) {
        gtk_widget_add_css_class(ui->led_dot, "led-err");
        std::string err_txt = capsomnia::tr(lang, "subtitle_err");
        if (st.contains("error_message") && st["error_message"].is_string() && !st["error_message"].get<std::string>().empty()) {
            err_txt += " (" + st["error_message"].get<std::string>() + ")";
        }
        gtk_label_set_text(GTK_LABEL(ui->lbl_subtitle), err_txt.c_str());
    } else if (st.value("awake_on", false)) {
        gtk_widget_add_css_class(ui->led_dot, "led-on");
        gtk_label_set_text(GTK_LABEL(ui->lbl_subtitle), capsomnia::tr(lang, "subtitle_on").c_str());
    } else {
        gtk_widget_add_css_class(ui->led_dot, "led-off");
        gtk_label_set_text(GTK_LABEL(ui->lbl_subtitle), capsomnia::tr(lang, "subtitle_off").c_str());
    }

    gtk_button_set_label(
        GTK_BUTTON(ui->btn_power),
        capsomnia::tr(lang, st.value("awake_on", false) ? "btn_turn_off" : "btn_turn_on").c_str()
    );

    const char* lid_key = "lid_unknown";
    if (st.contains("lid_closed") && st["lid_closed"].is_boolean()) {
        lid_key = st["lid_closed"].get<bool>() ? "lid_closed" : "lid_open";
    }
    gtk_label_set_text(GTK_LABEL(ui->lbl_lid_badge), capsomnia::tr(lang, lid_key).c_str());

    gtk_switch_set_active(GTK_SWITCH(ui->sw_keep_disp), settings.value("keep_display_awake", true));
    gtk_widget_set_visible(ui->lock_box, TRUE);
    gtk_check_button_set_active(GTK_CHECK_BUTTON(ui->chk_lock_open), settings.value("lock_on_lid_open", false));
    gtk_switch_set_active(GTK_SWITCH(ui->sw_lid_power_save), settings.value("power_save_on_lid_close", true));

    const auto& timer = st["timer"];
    int saved_mins = settings.value("auto_off_minutes", 0);
    if (st.value("awake_on", false) && timer.value("active", false) &&
        timer.contains("remaining_seconds") && timer["remaining_seconds"].is_number()) {
        gtk_label_set_text(GTK_LABEL(ui->lbl_countdown), capsomnia::format_countdown(timer["remaining_seconds"].get<double>()).c_str());
        gtk_widget_set_sensitive(ui->btn_restart_timer, TRUE);
    } else {
        gtk_label_set_text(GTK_LABEL(ui->lbl_countdown), capsomnia::format_compact_duration(saved_mins).c_str());
        gtk_widget_set_sensitive(ui->btn_restart_timer, FALSE);
    }

    for (auto& [mins, btn] : ui->timer_buttons) {
        if (mins == saved_mins) gtk_widget_add_css_class(btn, "chip-active");
        else gtk_widget_remove_css_class(btn, "chip-active");
    }

    bool show_mb = settings.value("show_menu_bar_icon", true);
    bool ded = settings.value("dedicated_caps_lock_mode", true);
    gtk_switch_set_active(GTK_SWITCH(ui->sw_menubar), show_mb);
    gtk_switch_set_active(GTK_SWITCH(ui->w_sw_menubar), show_mb);
    gtk_switch_set_active(GTK_SWITCH(ui->sw_ded), ded);
    gtk_switch_set_active(GTK_SWITCH(ui->w_sw_ded), ded);
    gtk_switch_set_active(GTK_SWITCH(ui->sw_ext_off), settings.value("ignore_external_caps_lock_off_while_lid_closed", false));
    gtk_switch_set_active(GTK_SWITCH(ui->sw_hotspot), settings.value("keep_hotspot_alive", false));

    if (!gtk_widget_has_focus(ui->entry_shortcut)) {
        gtk_editable_set_text(GTK_EDITABLE(ui->entry_shortcut), settings.value("shortcut", "").c_str());
    }

    guint idx = 0;
    if (lang_pref == "ja") idx = 1;
    else if (lang_pref == "en") idx = 2;
    gtk_drop_down_set_selected(GTK_DROP_DOWN(ui->lang_combo), idx);
    gtk_drop_down_set_selected(GTK_DROP_DOWN(ui->w_lang_combo), idx);

    ui->updating_ui = false;
}

gboolean on_tick(gpointer data) {
    refresh_state(static_cast<CapsomniaUI*>(data));
    return G_SOURCE_CONTINUE;
}

void on_toggle_power(GtkButton*, gpointer data) {
    capsomnia::send_control({"toggle", "--no-sleep"});
    refresh_state(static_cast<CapsomniaUI*>(data));
}

void on_switch_setting(GObject* obj, GParamSpec*, gpointer data) {
    auto* ctx = static_cast<SwitchSettingCtx*>(data);
    if (ctx->ui->updating_ui) return;
    bool active = gtk_switch_get_active(GTK_SWITCH(obj));
    capsomnia::send_control({"settings", "set", ctx->key, active ? "true" : "false"});
    refresh_state(ctx->ui);
}

void on_lock_open_toggled(GtkCheckButton* chk, gpointer data) {
    auto* ui = static_cast<CapsomniaUI*>(data);
    if (ui->updating_ui) return;
    bool active = gtk_check_button_get_active(chk);
    capsomnia::send_control({"settings", "set", "lock-on-lid-open", active ? "true" : "false"});
    refresh_state(ui);
}

void on_preset_clicked(GtkButton*, gpointer data) {
    auto* ctx = static_cast<PresetCtx*>(data);
    capsomnia::send_control({"settings", "set", "auto-off-minutes", std::to_string(ctx->mins)});
    refresh_state(ctx->ui);
}

void on_custom_apply(GtkButton*, gpointer data) {
    auto* ui = static_cast<CapsomniaUI*>(data);
    int h = static_cast<int>(gtk_spin_button_get_value(GTK_SPIN_BUTTON(ui->spin_hours)));
    int m = static_cast<int>(gtk_spin_button_get_value(GTK_SPIN_BUTTON(ui->spin_mins)));
    int total = std::clamp(h * 60 + m, 1, capsomnia::kMaxCustomMinutes);
    capsomnia::send_control({"settings", "set", "auto-off-minutes", std::to_string(total)});
    refresh_state(ui);
}

void on_restart_timer(GtkButton*, gpointer data) {
    capsomnia::send_control({"timer", "restart"});
    refresh_state(static_cast<CapsomniaUI*>(data));
}

void on_shortcut_apply(GtkButton*, gpointer data) {
    auto* ui = static_cast<CapsomniaUI*>(data);
    const char* raw = gtk_editable_get_text(GTK_EDITABLE(ui->entry_shortcut));
    std::string val = raw ? raw : "";
    while (!val.empty() && std::isspace(static_cast<unsigned char>(val.front()))) val.erase(val.begin());
    while (!val.empty() && std::isspace(static_cast<unsigned char>(val.back()))) val.pop_back();
    capsomnia::send_control({"settings", "set", "shortcut", val});
    refresh_state(ui);
}

void on_lang_changed(GObject* obj, GParamSpec*, gpointer data) {
    auto* ui = static_cast<CapsomniaUI*>(data);
    if (ui->updating_ui) return;
    guint idx = gtk_drop_down_get_selected(GTK_DROP_DOWN(obj));
    const char* val = (idx == 1) ? "ja" : ((idx == 2) ? "en" : "auto");
    capsomnia::send_control({"settings", "set", "language", val});
    refresh_state(ui);
}

void on_show_welcome(GtkButton*, gpointer data) {
    auto* ui = static_cast<CapsomniaUI*>(data);
    gtk_stack_set_visible_child_name(GTK_STACK(ui->root_stack), "welcome");
}

void on_welcome_finish(GtkButton*, gpointer data) {
    auto* ui = static_cast<CapsomniaUI*>(data);
    capsomnia::send_control({"settings", "set", "did-complete-initial-setup", "true"});
    ui->welcome_mode = false;
    gtk_stack_set_visible_child_name(GTK_STACK(ui->root_stack), "settings");
    refresh_state(ui);
}

GtkWidget* make_label(const char* text, bool wrap = false, bool hexpand = false, float xalign = 0.0f) {
    GtkWidget* lbl = gtk_label_new(text);
    gtk_label_set_xalign(GTK_LABEL(lbl), xalign);
    if (wrap) gtk_label_set_wrap(GTK_LABEL(lbl), TRUE);
    if (hexpand) gtk_widget_set_hexpand(lbl, TRUE);
    return lbl;
}

void connect_switch_setting(GtkWidget* sw, CapsomniaUI* ui, const char* key) {
    auto* ctx = new SwitchSettingCtx{ui, key};
    g_signal_connect_data(
        sw,
        "notify::active",
        G_CALLBACK(on_switch_setting),
        ctx,
        [](gpointer p, GClosure*) { delete static_cast<SwitchSettingCtx*>(p); },
        static_cast<GConnectFlags>(0)
    );
}

void build_welcome_view(CapsomniaUI* ui) {
    GtkWidget* box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 16);
    gtk_widget_set_margin_top(box, 24);
    gtk_widget_set_margin_bottom(box, 24);
    gtk_widget_set_margin_start(box, 24);
    gtk_widget_set_margin_end(box, 24);

    GtkWidget* head = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 12);
    GtkWidget* dot = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
    gtk_widget_add_css_class(dot, "led-dot");
    gtk_widget_add_css_class(dot, "led-on");
    gtk_widget_set_valign(dot, GTK_ALIGN_CENTER);
    ui->w_title = make_label("");
    gtk_widget_add_css_class(ui->w_title, "title-lbl");
    gtk_box_append(GTK_BOX(head), dot);
    gtk_box_append(GTK_BOX(head), ui->w_title);
    gtk_box_append(GTK_BOX(box), head);

    ui->w_body = make_label("", true);
    gtk_widget_add_css_class(ui->w_body, "sub-lbl");
    gtk_box_append(GTK_BOX(box), ui->w_body);

    GtkWidget* card = gtk_box_new(GTK_ORIENTATION_VERTICAL, 12);
    gtk_widget_add_css_class(card, "card");

    ui->w_lbl_menubar = make_label("", false, true);
    ui->w_sw_menubar = gtk_switch_new();
    gtk_widget_set_valign(ui->w_sw_menubar, GTK_ALIGN_CENTER);
    connect_switch_setting(ui->w_sw_menubar, ui, "show-menu-bar-icon");
    GtkWidget* row1 = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 12);
    gtk_box_append(GTK_BOX(row1), ui->w_lbl_menubar);
    gtk_box_append(GTK_BOX(row1), ui->w_sw_menubar);
    gtk_box_append(GTK_BOX(card), row1);

    ui->w_lbl_ded = make_label("", false, true);
    ui->w_sw_ded = gtk_switch_new();
    gtk_widget_set_valign(ui->w_sw_ded, GTK_ALIGN_CENTER);
    connect_switch_setting(ui->w_sw_ded, ui, "dedicated-caps-lock-mode");
    GtkWidget* row2 = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 12);
    gtk_box_append(GTK_BOX(row2), ui->w_lbl_ded);
    gtk_box_append(GTK_BOX(row2), ui->w_sw_ded);
    gtk_box_append(GTK_BOX(card), row2);

    const char* langs[] = {"Auto", "日本語", "English", nullptr};
    ui->w_lbl_lang = make_label("", false, true);
    ui->w_lang_combo = gtk_drop_down_new_from_strings(langs);
    g_signal_connect(ui->w_lang_combo, "notify::selected", G_CALLBACK(on_lang_changed), ui);
    GtkWidget* row3 = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 12);
    gtk_box_append(GTK_BOX(row3), ui->w_lbl_lang);
    gtk_box_append(GTK_BOX(row3), ui->w_lang_combo);
    gtk_box_append(GTK_BOX(card), row3);

    gtk_box_append(GTK_BOX(box), card);

    GtkWidget* spacer = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_widget_set_vexpand(spacer, TRUE);
    gtk_box_append(GTK_BOX(box), spacer);

    ui->w_btn_start = gtk_button_new();
    gtk_widget_add_css_class(ui->w_btn_start, "primary-btn");
    g_signal_connect(ui->w_btn_start, "clicked", G_CALLBACK(on_welcome_finish), ui);
    gtk_box_append(GTK_BOX(box), ui->w_btn_start);

    gtk_stack_add_named(GTK_STACK(ui->root_stack), box, "welcome");
}

void build_settings_view(CapsomniaUI* ui) {
    GtkWidget* scroll = gtk_scrolled_window_new();
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(scroll), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);

    GtkWidget* box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 14);
    gtk_widget_set_margin_top(box, 18);
    gtk_widget_set_margin_bottom(box, 18);
    gtk_widget_set_margin_start(box, 18);
    gtk_widget_set_margin_end(box, 18);
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(scroll), box);

    // Header card
    GtkWidget* hdr = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 12);
    gtk_widget_add_css_class(hdr, "card");
    ui->led_dot = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
    gtk_widget_add_css_class(ui->led_dot, "led-dot");
    gtk_widget_add_css_class(ui->led_dot, "led-off");
    gtk_widget_set_valign(ui->led_dot, GTK_ALIGN_CENTER);
    gtk_box_append(GTK_BOX(hdr), ui->led_dot);

    GtkWidget* titles = gtk_box_new(GTK_ORIENTATION_VERTICAL, 2);
    gtk_widget_set_hexpand(titles, TRUE);
    GtkWidget* top_row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    ui->lbl_title = make_label("Capsomnia");
    gtk_widget_add_css_class(ui->lbl_title, "title-lbl");
    ui->lbl_lid_badge = make_label("");
    gtk_widget_add_css_class(ui->lbl_lid_badge, "badge");
    gtk_box_append(GTK_BOX(top_row), ui->lbl_title);
    gtk_box_append(GTK_BOX(top_row), ui->lbl_lid_badge);
    gtk_box_append(GTK_BOX(titles), top_row);

    ui->lbl_subtitle = make_label("", true);
    gtk_widget_add_css_class(ui->lbl_subtitle, "sub-lbl");
    gtk_box_append(GTK_BOX(titles), ui->lbl_subtitle);
    gtk_box_append(GTK_BOX(hdr), titles);

    ui->btn_power = gtk_button_new();
    gtk_widget_add_css_class(ui->btn_power, "primary-btn");
    gtk_widget_set_valign(ui->btn_power, GTK_ALIGN_CENTER);
    g_signal_connect(ui->btn_power, "clicked", G_CALLBACK(on_toggle_power), ui);
    gtk_box_append(GTK_BOX(hdr), ui->btn_power);
    gtk_box_append(GTK_BOX(box), hdr);

    // Day-to-day card
    GtkWidget* daily = gtk_box_new(GTK_ORIENTATION_VERTICAL, 12);
    gtk_widget_add_css_class(daily, "card");
    ui->lbl_sec_daily = make_label("");
    gtk_widget_add_css_class(ui->lbl_sec_daily, "sec-lbl");
    gtk_box_append(GTK_BOX(daily), ui->lbl_sec_daily);

    GtkWidget* disp_row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 12);
    GtkWidget* disp_txt = gtk_box_new(GTK_ORIENTATION_VERTICAL, 2);
    gtk_widget_set_hexpand(disp_txt, TRUE);
    ui->lbl_keep_disp = make_label("", true);
    ui->lbl_keep_disp_desc = make_label("", true);
    gtk_widget_add_css_class(ui->lbl_keep_disp_desc, "sub-lbl");
    gtk_box_append(GTK_BOX(disp_txt), ui->lbl_keep_disp);
    gtk_box_append(GTK_BOX(disp_txt), ui->lbl_keep_disp_desc);
    ui->sw_keep_disp = gtk_switch_new();
    gtk_widget_set_valign(ui->sw_keep_disp, GTK_ALIGN_CENTER);
    connect_switch_setting(ui->sw_keep_disp, ui, "keep-display-awake");
    gtk_box_append(GTK_BOX(disp_row), disp_txt);
    gtk_box_append(GTK_BOX(disp_row), ui->sw_keep_disp);
    gtk_box_append(GTK_BOX(daily), disp_row);

    ui->lock_box = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10);
    gtk_widget_set_margin_start(ui->lock_box, 16);
    ui->chk_lock_open = gtk_check_button_new();
    g_signal_connect(ui->chk_lock_open, "toggled", G_CALLBACK(on_lock_open_toggled), ui);
    GtkWidget* lock_txt = gtk_box_new(GTK_ORIENTATION_VERTICAL, 2);
    gtk_widget_set_hexpand(lock_txt, TRUE);
    ui->lbl_lock_open = make_label("", true);
    ui->lbl_lock_open_desc = make_label("", true);
    gtk_widget_add_css_class(ui->lbl_lock_open_desc, "sub-lbl");
    gtk_box_append(GTK_BOX(lock_txt), ui->lbl_lock_open);
    gtk_box_append(GTK_BOX(lock_txt), ui->lbl_lock_open_desc);
    gtk_box_append(GTK_BOX(ui->lock_box), ui->chk_lock_open);
    gtk_box_append(GTK_BOX(ui->lock_box), lock_txt);
    gtk_box_append(GTK_BOX(daily), ui->lock_box);

    GtkWidget* ps_row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 12);
    GtkWidget* ps_txt = gtk_box_new(GTK_ORIENTATION_VERTICAL, 2);
    gtk_widget_set_hexpand(ps_txt, TRUE);
    ui->lbl_lid_power_save = make_label("", true);
    ui->lbl_lid_power_save_desc = make_label("", true);
    gtk_widget_add_css_class(ui->lbl_lid_power_save_desc, "sub-lbl");
    gtk_box_append(GTK_BOX(ps_txt), ui->lbl_lid_power_save);
    gtk_box_append(GTK_BOX(ps_txt), ui->lbl_lid_power_save_desc);
    ui->sw_lid_power_save = gtk_switch_new();
    gtk_widget_set_valign(ui->sw_lid_power_save, GTK_ALIGN_CENTER);
    connect_switch_setting(ui->sw_lid_power_save, ui, "power-save-on-lid-close");
    gtk_box_append(GTK_BOX(ps_row), ps_txt);
    gtk_box_append(GTK_BOX(ps_row), ui->sw_lid_power_save);
    gtk_box_append(GTK_BOX(daily), ps_row);

    gtk_box_append(GTK_BOX(daily), gtk_separator_new(GTK_ORIENTATION_HORIZONTAL));

    // Auto-off timer
    GtkWidget* tm_hdr = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10);
    GtkWidget* tm_txt = gtk_box_new(GTK_ORIENTATION_VERTICAL, 2);
    gtk_widget_set_hexpand(tm_txt, TRUE);
    ui->lbl_timer = make_label("");
    ui->lbl_timer_desc = make_label("", true);
    gtk_widget_add_css_class(ui->lbl_timer_desc, "sub-lbl");
    gtk_box_append(GTK_BOX(tm_txt), ui->lbl_timer);
    gtk_box_append(GTK_BOX(tm_txt), ui->lbl_timer_desc);
    ui->lbl_countdown = make_label("∞");
    gtk_widget_add_css_class(ui->lbl_countdown, "mono-big");
    ui->btn_restart_timer = gtk_button_new();
    gtk_widget_add_css_class(ui->btn_restart_timer, "chip");
    g_signal_connect(ui->btn_restart_timer, "clicked", G_CALLBACK(on_restart_timer), ui);
    gtk_box_append(GTK_BOX(tm_hdr), tm_txt);
    gtk_box_append(GTK_BOX(tm_hdr), ui->lbl_countdown);
    gtk_box_append(GTK_BOX(tm_hdr), ui->btn_restart_timer);
    gtk_box_append(GTK_BOX(daily), tm_hdr);

    GtkWidget* chips = gtk_flow_box_new();
    gtk_flow_box_set_selection_mode(GTK_FLOW_BOX(chips), GTK_SELECTION_NONE);
    gtk_flow_box_set_max_children_per_line(GTK_FLOW_BOX(chips), 4);
    gtk_flow_box_set_row_spacing(GTK_FLOW_BOX(chips), 6);
    gtk_flow_box_set_column_spacing(GTK_FLOW_BOX(chips), 6);
    std::vector<int> all_presets = {0};
    for (int m : capsomnia::kAutoOffPresets) all_presets.push_back(m);
    for (int mins : all_presets) {
        GtkWidget* btn = gtk_button_new_with_label(capsomnia::format_compact_duration(mins).c_str());
        gtk_widget_add_css_class(btn, "chip");
        auto* ctx = new PresetCtx{ui, mins};
        g_signal_connect_data(
            btn,
            "clicked",
            G_CALLBACK(on_preset_clicked),
            ctx,
            [](gpointer p, GClosure*) { delete static_cast<PresetCtx*>(p); },
            static_cast<GConnectFlags>(0)
        );
        ui->timer_buttons[mins] = btn;
        gtk_flow_box_append(GTK_FLOW_BOX(chips), btn);
    }
    gtk_box_append(GTK_BOX(daily), chips);

    GtkWidget* custom_row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    ui->lbl_custom = make_label("");
    gtk_widget_add_css_class(ui->lbl_custom, "sub-lbl");
    ui->spin_hours = gtk_spin_button_new_with_range(0, 24, 1);
    GtkWidget* lbl_h = make_label("h");
    ui->spin_mins = gtk_spin_button_new_with_range(0, 59, 5);
    GtkWidget* lbl_m = make_label("m");
    ui->btn_custom_apply = gtk_button_new();
    gtk_widget_add_css_class(ui->btn_custom_apply, "chip");
    g_signal_connect(ui->btn_custom_apply, "clicked", G_CALLBACK(on_custom_apply), ui);
    gtk_box_append(GTK_BOX(custom_row), ui->lbl_custom);
    gtk_box_append(GTK_BOX(custom_row), ui->spin_hours);
    gtk_box_append(GTK_BOX(custom_row), lbl_h);
    gtk_box_append(GTK_BOX(custom_row), ui->spin_mins);
    gtk_box_append(GTK_BOX(custom_row), lbl_m);
    gtk_box_append(GTK_BOX(custom_row), ui->btn_custom_apply);
    gtk_box_append(GTK_BOX(daily), custom_row);

    gtk_box_append(GTK_BOX(box), daily);

    // Advanced Settings Expander
    ui->expander = gtk_expander_new("");
    GtkWidget* adv_card = gtk_box_new(GTK_ORIENTATION_VERTICAL, 10);
    gtk_widget_add_css_class(adv_card, "card");
    gtk_widget_set_margin_top(adv_card, 6);

    GtkWidget* r_mb = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10);
    ui->lbl_menubar = make_label("", false, true);
    ui->sw_menubar = gtk_switch_new();
    connect_switch_setting(ui->sw_menubar, ui, "show-menu-bar-icon");
    gtk_box_append(GTK_BOX(r_mb), ui->lbl_menubar);
    gtk_box_append(GTK_BOX(r_mb), ui->sw_menubar);
    gtk_box_append(GTK_BOX(adv_card), r_mb);

    GtkWidget* r_ded = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10);
    GtkWidget* ded_txt = gtk_box_new(GTK_ORIENTATION_VERTICAL, 2);
    gtk_widget_set_hexpand(ded_txt, TRUE);
    ui->lbl_ded = make_label("");
    ui->lbl_ded_desc = make_label("", true);
    gtk_widget_add_css_class(ui->lbl_ded_desc, "sub-lbl");
    gtk_box_append(GTK_BOX(ded_txt), ui->lbl_ded);
    gtk_box_append(GTK_BOX(ded_txt), ui->lbl_ded_desc);
    ui->sw_ded = gtk_switch_new();
    gtk_widget_set_valign(ui->sw_ded, GTK_ALIGN_CENTER);
    connect_switch_setting(ui->sw_ded, ui, "dedicated-caps-lock-mode");
    gtk_box_append(GTK_BOX(r_ded), ded_txt);
    gtk_box_append(GTK_BOX(r_ded), ui->sw_ded);
    gtk_box_append(GTK_BOX(adv_card), r_ded);

    GtkWidget* r_sc = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    ui->lbl_shortcut = make_label("", false, true);
    ui->entry_shortcut = gtk_entry_new();
    gtk_editable_set_width_chars(GTK_EDITABLE(ui->entry_shortcut), 16);
    ui->btn_shortcut = gtk_button_new_with_label("Set");
    gtk_widget_add_css_class(ui->btn_shortcut, "chip");
    g_signal_connect(ui->btn_shortcut, "clicked", G_CALLBACK(on_shortcut_apply), ui);
    gtk_box_append(GTK_BOX(r_sc), ui->lbl_shortcut);
    gtk_box_append(GTK_BOX(r_sc), ui->entry_shortcut);
    gtk_box_append(GTK_BOX(r_sc), ui->btn_shortcut);
    gtk_box_append(GTK_BOX(adv_card), r_sc);

    GtkWidget* r_ext = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10);
    ui->lbl_ext_off = make_label("", true, true);
    ui->sw_ext_off = gtk_switch_new();
    connect_switch_setting(ui->sw_ext_off, ui, "ignore-external-caps-lock-off-while-lid-closed");
    gtk_box_append(GTK_BOX(r_ext), ui->lbl_ext_off);
    gtk_box_append(GTK_BOX(r_ext), ui->sw_ext_off);
    gtk_box_append(GTK_BOX(adv_card), r_ext);

    GtkWidget* r_hs = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10);
    GtkWidget* hs_txt = gtk_box_new(GTK_ORIENTATION_VERTICAL, 2);
    gtk_widget_set_hexpand(hs_txt, TRUE);
    ui->lbl_hotspot = make_label("");
    ui->lbl_hotspot_desc = make_label("", true);
    gtk_widget_add_css_class(ui->lbl_hotspot_desc, "sub-lbl");
    gtk_box_append(GTK_BOX(hs_txt), ui->lbl_hotspot);
    gtk_box_append(GTK_BOX(hs_txt), ui->lbl_hotspot_desc);
    ui->sw_hotspot = gtk_switch_new();
    gtk_widget_set_valign(ui->sw_hotspot, GTK_ALIGN_CENTER);
    connect_switch_setting(ui->sw_hotspot, ui, "keep-hotspot-alive");
    gtk_box_append(GTK_BOX(r_hs), hs_txt);
    gtk_box_append(GTK_BOX(r_hs), ui->sw_hotspot);
    gtk_box_append(GTK_BOX(adv_card), r_hs);

    const char* langs[] = {"Auto", "日本語", "English", nullptr};
    GtkWidget* r_lang = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10);
    ui->lbl_lang = make_label("", false, true);
    ui->lang_combo = gtk_drop_down_new_from_strings(langs);
    g_signal_connect(ui->lang_combo, "notify::selected", G_CALLBACK(on_lang_changed), ui);
    gtk_box_append(GTK_BOX(r_lang), ui->lbl_lang);
    gtk_box_append(GTK_BOX(r_lang), ui->lang_combo);
    gtk_box_append(GTK_BOX(adv_card), r_lang);

    GtkWidget* r_foot = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10);
    ui->btn_welcome = gtk_button_new();
    gtk_widget_add_css_class(ui->btn_welcome, "chip");
    g_signal_connect(ui->btn_welcome, "clicked", G_CALLBACK(on_show_welcome), ui);
    std::string ver_str = std::string("v") + capsomnia::kVersion;
    ui->lbl_ver = make_label(ver_str.c_str(), false, true, 1.0f);
    gtk_widget_add_css_class(ui->lbl_ver, "sub-lbl");
    gtk_box_append(GTK_BOX(r_foot), ui->btn_welcome);
    gtk_box_append(GTK_BOX(r_foot), ui->lbl_ver);
    gtk_box_append(GTK_BOX(adv_card), r_foot);

    gtk_expander_set_child(GTK_EXPANDER(ui->expander), adv_card);
    gtk_box_append(GTK_BOX(box), ui->expander);

    gtk_stack_add_named(GTK_STACK(ui->root_stack), scroll, "settings");
}

struct AppCtx {
    bool welcome_only = false;
    CapsomniaUI* ui = nullptr;
};

void on_window_destroy(GtkWidget*, gpointer data) {
    auto* ctx = static_cast<AppCtx*>(data);
    if (ctx->ui) {
        if (ctx->ui->tick_source != 0) {
            g_source_remove(ctx->ui->tick_source);
            ctx->ui->tick_source = 0;
        }
        delete ctx->ui;
        ctx->ui = nullptr;
    }
}

void on_activate(GtkApplication* app, gpointer data) {
    auto* ctx = static_cast<AppCtx*>(data);
    if (ctx->ui == nullptr) {
        auto* ui = new CapsomniaUI();
        ui->welcome_mode = ctx->welcome_only;
        ui->window = gtk_application_window_new(app);
        gtk_window_set_title(GTK_WINDOW(ui->window), "Capsomnia");
        gtk_window_set_default_size(GTK_WINDOW(ui->window), 520, 620);

        if (GdkDisplay* display = gdk_display_get_default()) {
            GtkCssProvider* provider = gtk_css_provider_new();
            gtk_css_provider_load_from_string(provider, kAppCss);
            gtk_style_context_add_provider_for_display(
                display,
                GTK_STYLE_PROVIDER(provider),
                GTK_STYLE_PROVIDER_PRIORITY_APPLICATION
            );
            g_object_unref(provider);
        }

        ui->root_stack = gtk_stack_new();
        gtk_stack_set_transition_type(GTK_STACK(ui->root_stack), GTK_STACK_TRANSITION_TYPE_CROSSFADE);
        gtk_window_set_child(GTK_WINDOW(ui->window), ui->root_stack);

        build_settings_view(ui);
        build_welcome_view(ui);
        gtk_stack_set_visible_child_name(
            GTK_STACK(ui->root_stack),
            ctx->welcome_only ? "welcome" : "settings"
        );

        refresh_state(ui);
        ui->tick_source = g_timeout_add(1000, on_tick, ui);
        g_signal_connect(ui->window, "destroy", G_CALLBACK(on_window_destroy), ctx);
        ctx->ui = ui;
    } else if (ctx->welcome_only) {
        gtk_stack_set_visible_child_name(GTK_STACK(ctx->ui->root_stack), "welcome");
    }
    gtk_window_present(GTK_WINDOW(ctx->ui->window));
}

} // namespace

int main(int argc, char** argv) {
    AppCtx ctx;
    for (int i = 1; i < argc; ++i) {
        if (std::strcmp(argv[i], "--welcome") == 0) {
            ctx.welcome_only = true;
        }
    }
    GtkApplication* app = gtk_application_new("io.github.fuji_mak.CapsomniaSettings", G_APPLICATION_DEFAULT_FLAGS);
    g_signal_connect(app, "activate", G_CALLBACK(on_activate), &ctx);
    char* clean_argv[] = {argv[0], nullptr};
    int status = g_application_run(G_APPLICATION(app), 1, clean_argv);
    g_object_unref(app);
    return status;
}
