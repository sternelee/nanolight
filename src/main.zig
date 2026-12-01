//! Nanolight, after Peekalight: a launcher that opens over everything on
//! ⌘Space, or the key picked in its welcome (onboard.zig), or from its
//! menu bar icon; finds apps as you type (initials
//! too: "ss" is System Settings), answers math, and hands anything else to
//! Grok, X or Google, with Google's completions of it (suggest.zig) and its
//! results in the panel (preview.zig). Its panel is the system's vibrancy
//! (NSVisualEffectView, as launchers use), nanoui drawing on it.
//! It lives in the menu bar: no Dock icon, nothing drawn while idle.
//! `zig build run`, or `zig build app` and open zig-out/Nanolight.app.
const std = @import("std");
const builtin = @import("builtin");
const nanoui = @import("nanoui");
const mac = builtin.os.tag == .macos;
const apps = @import("apps.zig");
const Index = apps.Index;
const view = @import("view.zig");
const Nanolight = view.Nanolight;
const hotkey = @import("hotkey.zig");
const shortcut = @import("shortcut.zig");
const Onboard = @import("onboard.zig").Onboard;
const suggest = @import("suggest.zig");
/// The panel's window, the page in it and clicks through it: the Mac's own,
/// or Windows' and Linux's (panel_pc.zig, pc_stubs.zig).
const panel = if (mac) @import("panel_mac.zig") else @import("panel_pc.zig");
const preview_mod = if (mac) @import("preview.zig") else @import("pc_stubs.zig");
const Preview = preview_mod.Preview;
const single = @import("single.zig");
const ClickThrough = if (mac) @import("clickthrough.zig").ClickThrough else @import("pc_stubs.zig").ClickThrough;
const Recorder = if (mac) @import("recorder.zig").Recorder else @import("pc_stubs.zig").Recorder;
const account = @import("account.zig");
const rc = @import("raycast_live.zig");
const browse = @import("browse.zig");
const browse_install = @import("browse_install.zig");
const Settings = @import("settings.zig").Settings;
const suggest_key = "nanolight.suggest";
/// "1": Return opens searches in the browser (issue #10).
const searches_out_key = "nanolight.searches_out";
/// "0": no menu bar icon (issue #8).
const menu_bar_key = "nanolight.menu_bar";

pub fn applyChoice(ctx: *anyopaque, choice: shortcut.Choice) void {
    Live.apply(ctx, choice);
}

pub fn recordKey(ctx: *anyopaque, on: bool) void {
    Live.record(ctx, on);
}

pub fn loginItem(ctx: *anyopaque, set: ?bool) bool {
    return Live.login(ctx, set);
}
/// The version 0.1.6 and before left when they restarted into an update
/// themselves (nanoui's updater does it now, `autoRestart`).
pub const updated_key = "nanolight.updated";
/// When this Mac last changed its key or suggestions (settings.zig's `at`).
const sync_at_key = "nanolight.sync.at";

/// The app around the panel: its window, shown and hidden (panel_mac.zig,
/// panel_pc.zig), its key, its menu, its updates and its account.
pub const WelcomeFiles = struct {
    on: bool,
    scope: @import("files_scope.zig").Scope,
};
pub const Live = struct {
    app: *nanoui.App,
    s: *Nanolight,
    o: *Onboard,
    kv: nanoui.kv.Store,
    choice: shortcut.Choice = .cmd_space,
    window: ?*nanoui.Window = null,
    preview: Preview = .{},
    /// Clicks outside the panel go to what is under it (clickthrough.zig).
    through: ClickThrough = .{},
    /// A key of one's own, being recorded in Settings (recorder.zig).
    recorder: Recorder = .{},
    /// The words Google is to be asked about once typing pauses, and how
    /// many pauses are still being waited out (only the last one asks).
    asking: [suggest.max_len]u8 = undefined,
    asking_len: usize = 0,
    waiting: u32 = 0,
    files: @import("files_live.zig").State = .{},
    /// Updates from GitHub's releases (a signed build only), and the menu
    /// bar icon whose menu offers one once it's ready.
    updater: ?*nanoui.Updater = null,
    tray: ?*nanoui.Tray = null,
    update_label: [64]u8 = undefined,
    /// Signed in to Codegraff, settings synced between Macs (account.zig).
    /// Null in headless runs.
    acct: ?account.Account = null,
    account_label: [192]u8 = undefined,
    /// Raycast extensions: the command running in the panel (raycast_live.zig).
    ext_ui: @import("raycast_view.zig").Ext = undefined,
    runner: @import("raycast.zig").Runner = undefined,
    /// Raycast script commands, run by Nanolight itself (script_run.zig).
    scripts: @import("script_run.zig").Runner = undefined,
    env: ?*const std.process.Environ.Map = null,
    /// browse companion integration (`browse.zig`, `browse_install.zig`).
    browse_idx: browse.Index,
    browse_installer: browse_install.State = .{},
    browse_path_buf: [std.fs.max_path_bytes]u8 = undefined,
    browse_path_len: usize = 0,
    /// The next `hide` is skipped: a command just took the panel.
    keep_open: bool = false,
    /// File search as it was before a first run's welcome showed it: put
    /// back when the welcome is left before its file step keeps anything.
    welcome_files: ?WelcomeFiles = null,

    fn host(l: *Live) view.Host {
        const bind = @import("settings_bind.zig");
        bind.box.ctx = l;
        return .{ .ctx = l, .open = open, .hide = hide, .resize = resize, .suggest = ask, .rates = askRates, .files = if (mac) @import("files_live.zig").askFiles else null, .preview = if (mac) showPage else null, .install_browse = if (mac) installBrowseHook else null, .settings = &bind.box };
    }

    fn installBrowseHook(ctx: *anyopaque) void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        l.startInstallBrowse();
    }

    fn open(ctx: *anyopaque, target: []const u8) void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        if (apps.isUrl(target)) {
            _ = nanoui.shell.openUrl(target);
        } else if (rc.isCommand(target)) {
            rc.start(l, target);
        } else if (single.isSelf(target)) {
            // Nanolight is already open: the panel comes back, empty,
            // rather than macOS starting a second copy.
            l.s.query.clear();
            nanoui.App.after(60, l, struct {
                fn f(c: ?*anyopaque) callconv(.c) void {
                    toggle(c.?);
                }
            }.f);
        } else {
            _ = apps.launch(l.app.io, target);
            // Its count went up: the other Macs suggest it too.
            if (l.acct) |*a| a.changed();
        }
    }

    // ----- sync (account.zig) -----

    fn accountHooks(l: *Live) account.Hooks {
        return .{ .ctx = l, .snapshot = snapshot, .apply = applySynced, .changed = accountChanged };
    }

    fn snapshot(ctx: *anyopaque, arena: std.mem.Allocator) Settings {
        const l: *Live = @ptrCast(@alignCast(ctx));
        const ix = l.s.index;
        var list: std.ArrayList(@import("settings.zig").Launch) = .empty;
        for (ix.apps.items, ix.launches.items) |a, n| if (n > 0) list.append(arena, .{ .name = a.name, .path = a.path, .count = n }) catch break;
        var at: i64 = 0;
        if (l.kv.get(arena, sync_at_key) catch null) |v| at = std.fmt.parseInt(i64, v, 10) catch 0;
        const name = arena.create([32]u8) catch return .{ .hotkey = "cmd_space", .suggest = l.s.suggest_on, .at = at, .launches = list.items };
        return .{ .hotkey = l.choice.name(name), .suggest = l.s.suggest_on, .at = at, .launches = list.items };
    }

    /// The account's settings, merged: the key, the suggestions, the counts.
    fn applySynced(ctx: *anyopaque, st: Settings) void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        var at: [24]u8 = undefined;
        l.kv.set(sync_at_key, std.fmt.bufPrint(&at, "{d}", .{st.at}) catch "0") catch {};
        if (shortcut.Choice.parse(st.hotkey)) |c| if (!c.eql(l.choice)) {
            shortcut.save(l.kv, c);
            l.useKey(c);
        };
        if (st.suggest != l.s.suggest_on) {
            l.s.suggest_on = st.suggest;
            l.kv.set(suggest_key, if (st.suggest) "1" else "0") catch {};
        }
        const ix = l.s.index;
        for (st.launches) |la| {
            const i = if (la.path.len > 0)
                ix.findPath(la.path) orelse ix.find(la.name)
            else
                ix.find(la.name);
            if (i) |idx| ix.launches.items[idx] = @max(ix.launches.items[idx], la.count);
        }
        ix.save(l.kv);
        l.s.built = 1;
        l.menu();
        if (l.window) |w| w.redraw();
    }

    fn accountChanged(ctx: *anyopaque) void {
        menu(@ptrCast(@alignCast(ctx)));
    }

    /// This Mac chose its key or turned suggestions on or off, just now.
    fn touched(l: *Live) void {
        var at: [24]u8 = undefined;
        l.kv.set(sync_at_key, std.fmt.bufPrint(&at, "{d}", .{account.now()}) catch "0") catch {};
        if (l.acct) |*a| a.changed();
    }

    fn accountClick(l: *Live, _: *nanoui.menu.Item) void {
        const a = if (l.acct) |*x| x else return;
        switch (a.state) {
            .signed_out => a.signIn(),
            .starting => {},
            .waiting, .signed_in => a.signOut(),
        }
    }

    fn openTerms(_: *Live, _: *nanoui.menu.Item) void {
        _ = nanoui.shell.openUrl(account.terms_url);
    }

    fn accountItems(l: *Live) [2]nanoui.menu.MenuItem {
        return @import("account_menu.zig").items(if (l.acct) |*x| x else null, &l.account_label, .of(l, Live.accountClick), .of(l, Live.openTerms));
    }

    /// Google is asked once typing pauses (`suggest.pause_ms`).
    fn ask(ctx: *anyopaque, query: []const u8) void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        const q = std.mem.trim(u8, query, " ");
        if (q.len > suggest.max_len) return;
        @memcpy(l.asking[0..q.len], q);
        l.asking_len = q.len;
        l.waiting += 1;
        nanoui.App.after(suggest.pause_ms, l, struct {
            fn f(c: ?*anyopaque) callconv(.c) void {
                const live: *Live = @ptrCast(@alignCast(c.?));
                live.waiting -= 1;
                if (live.waiting == 0) live.send();
            }
        }.f);
    }

    fn send(l: *Live) void {
        const q = l.asking[0..l.asking_len];
        // Typed on, or turned off, while it waited.
        if (!l.s.suggest_on or !suggest.same(q, l.s.query.text())) return;
        const a = l.app.gpa.create(Ask) catch return l.s.unanswered(q);
        a.* = .{ .live = l, .len = q.len };
        @memcpy(a.text[0..q.len], q);
        var buf: [512]u8 = undefined;
        nanoui.http.fetch(l.app.gpa, .{
            .url = suggest.url(&buf, q),
            .headers = &.{.{ .name = "Accept", .value = "application/json" }},
            .timeout = 4,
        }, a, Ask.done);
    }
    /// Currency is asked once typing pauses, as Google's completions are.
    fn askRates(ctx: *anyopaque, amount: f64, from: []const u8, to: []const u8) void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        if (from.len != 3 or to.len != 3) return;
        const job = l.app.gpa.create(AskRates) catch return l.s.ratesFailed(amount, from, to);
        job.* = .{ .live = l, .amount = amount };
        @memcpy(job.from[0..3], from[0..3]);
        @memcpy(job.to[0..3], to[0..3]);
        nanoui.App.after(@import("currency.zig").pause_ms, job, struct {
            fn f(c: ?*anyopaque) callconv(.c) void {
                const pending: *AskRates = @ptrCast(@alignCast(c.?));
                pending.send();
            }
        }.f);
    }


    /// A search's page in the panel, or (null) not.
    fn showPage(ctx: *anyopaque, url: ?[]const u8) void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        const w = l.window orelse return;
        if (url) |u| panel.showPage(&l.preview, w, u, l.s.last_h) else panel.hidePage(&l.preview, w);
    }

    /// Escape or ⌘↩ while the page has the keys.
    fn pageKey(ctx: *anyopaque, key: preview_mod.Key) void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        switch (key) {
            .escape => l.s.back(),
            .open_out => {
                var buf: [2048]u8 = undefined;
                var bbuf: [browse.max_url_len]u8 = undefined;
                const raw = l.preview.current(&buf) orelse l.s.preview_url;
                const target = if (l.s.useBrowse()) browse.openUrl(&bbuf, raw) else raw;
                open(l, target);
                hide(l);
            },
        }
        if (l.window) |w| w.redraw();
    }

    pub fn refreshBrowse(l: *Live) void {
        if (comptime !mac) return;
        const io = l.app.io;
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (browse.detectInstalledPath(io, l.env, &path_buf)) |p| {
            const n = @min(p.len, l.browse_path_buf.len);
            @memcpy(l.browse_path_buf[0..n], p[0..n]);
            l.browse_path_len = n;
            l.s.browse_installed = true;
            var idx_buf: [std.fs.max_path_bytes]u8 = undefined;
            if (browse.defaultIndexPath(l.env, &idx_buf)) |ixp| {
                l.browse_idx.reloadIfChanged(io, ixp);
            }
        } else {
            l.browse_path_len = 0;
            l.s.browse_installed = false;
            l.browse_idx.clear();
        }
        l.s.built = 1;
    }

    pub fn setUseBrowse(l: *Live, on: bool) void {
        l.s.browse_on = on;
        l.kv.set(browse.enabled_key, if (on) "1" else "0") catch {};
        l.refreshBrowse();
        if (l.window) |w| w.redraw();
    }

    pub fn startInstallBrowse(l: *Live) void {
        if (comptime !mac) return;
        if (l.s.browse_installed and l.browse_path_len > 0) {
            _ = apps.launch(l.app.io, l.browse_path_buf[0..l.browse_path_len]);
            hide(l);
            return;
        }
        _ = browse_install.start(l.app.gpa, l.app.io, l.env, &l.browse_installer, .{
            .ctx = l,
            .on_progress = onBrowseProgress,
            .on_done = onBrowseInstalled,
        });
        if (l.window) |w| w.redraw();
    }

    fn onBrowseProgress(ctx: *anyopaque) void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        if (l.window) |w| w.redraw();
    }

    fn onBrowseInstalled(ctx: *anyopaque, ok: bool) void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        if (ok) {
            const p = l.browse_installer.installedPath();
            if (p.len > 0) {
                if (l.s.index.findPath(p) == null) {
                    l.s.index.add("browse", p) catch {};
                }
                _ = apps.launch(l.app.io, p);
            }
            l.s.browse_installed = true;
            l.s.browse_on = true;
            l.kv.set(browse.enabled_key, "1") catch {};
            l.refreshBrowse();
            l.s.rebuild();
        }
        if (l.window) |w| w.redraw();
    }

    pub fn toggleSuggest(l: *Live, item: *nanoui.menu.Item) void {
        l.s.suggest_on = item.checked;
        l.kv.set(suggest_key, if (item.checked) "1" else "0") catch {};
        l.touched();
        // The rows again, with or without them.
        l.s.built = 1;
        if (l.window) |w| w.redraw();
    }

    pub fn setSearchesOut(l: *Live, on: bool) void {
        l.s.searches_out = on;
        l.kv.set(searches_out_key, if (on) "1" else "0") catch {};
    }

    /// Whether the menu bar icon shows; `set` shows or hides it. Hidden,
    /// Nanolight is its key alone: Settings stays in the panel (⌘,), and
    /// opening the app again shows the panel. The status item stays, only
    /// unseen (nanoui's App keeps its trays until it quits).
    pub fn menuBar(l: *Live, set: ?bool) bool {
        if (comptime !mac) return false;
        const objc = nanoui.objc;
        const t = l.tray orelse return false;
        if (set) |on| {
            l.kv.set(menu_bar_key, if (on) "1" else "0") catch {};
            objc.msg(void, t.item, "setVisible:", .{if (on) objc.YES else objc.NO});
        }
        return objc.msg(objc.BOOL, t.item, "isVisible", .{});
    }

    /// The menu bar icon's menu, with the update waiting, if one is.
    fn menu(l: *Live) void {
        // No tray icon in nanoui on Windows and Linux yet: Settings has it all.
        if (comptime !mac) return;
        const t = l.tray orelse return;
        const ready = if (l.updater) |u| u.ready() else null;
        const label = if (ready) |v| std.fmt.bufPrint(&l.update_label, "Restart to Update to {s}", .{v}) catch "Restart to Update" else "Check for Updates";
        const acc = l.accountItems();
        t.setMenu("Nanolight", &.{
            .{ .label = "Settings…", .accelerator = "Cmd+,", .click = .of(l, Live.menuSettings) },
            .{ .label = "Open Nanolight", .click = .of(l, Live.menuShow) },
            .{ .label = "Welcome…", .click = .of(l, Live.welcome) },
            .{ .label = "Google Suggestions", .kind = .checkbox, .checked = l.s.suggest_on, .click = .of(l, Live.toggleSuggest) },
            .separator,
            acc[0],
            acc[1],
            .separator,
            .{ .label = label, .disabled = l.updater == null, .click = .of(l, Live.updateNow) },
            .{ .label = "Quit Nanolight", .role = .quit },
        }) catch {};
    }

    fn updateNow(l: *Live, _: *nanoui.menu.Item) void {
        const u = l.updater orelse return;
        if (u.ready() != null) {
            if (u.restart()) l.app.quit();
        } else u.checkNow();
    }

    fn updated(ctx: *anyopaque) void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        menu(l);
        if (!mac) @import("update_pc.zig").away(l);
    }

    /// The panel became, or stopped being, the key window (it hides as it
    /// stops): an "Updated" note is done. (An update waiting goes in once
    /// the panel has been away a while: nanoui's `autoRestart`.)
    fn keyChanged(ctx: *anyopaque, w: *nanoui.Window) void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        if (w.isFocused()) return;
        if (l.recorder.active()) record(l, false);
        l.through.stop();
        l.s.note = "";
        // The Mac's popover hides itself; elsewhere the panel goes as
        // another window takes the keys.
        if (!mac and w.isVisible()) w.hide();
        if (!mac) @import("update_pc.zig").away(l);
    }

    fn hide(ctx: *anyopaque) void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        if (l.keep_open) {
            l.keep_open = false;
            return;
        }
        if (l.window) |w| w.hide();
    }

    /// The window (or the Mac's glass under the panel) to its height.
    fn resize(ctx: *anyopaque, h: f32) void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        // The panel grew or shrank under a still pointer.
        l.through.update();
        if (l.window) |w| panel.resize(w, h, &l.preview);
    }

    fn toggle(ctx: *anyopaque) void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        const w = l.window orelse return;
        const showing = w.isVisible() and panel.focused(w);
        l.o.pressed(showing);
        if (showing) return w.hide();
        // Freed a key in System Settings, quit a launcher: look again.
        if (l.o.active) l.o.refresh();
        panel.place(w);
        l.refreshBrowse();
        rc.refresh(l);
        l.s.reveal();
        w.show();
        panel.shown(w);
        l.through.start();
        if (l.acct) |*a| a.maybePull();
        w.redraw();
    }

    fn hooks(l: *Live) @import("onboard.zig").Hooks {
        return .{ .ctx = l, .apply = apply, .fix = fix, .login = login, .files = filesSet, .folders = foldersPick, .done = done };
    }

    fn useKey(l: *Live, choice: shortcut.Choice) void {
        l.choice = choice;
        hotkey.register(choice, .{ .ctx = l, .func = toggle }) catch |e|
            std.log.warn("nanolight: {f} can't be registered ({s}); open it from the menu bar", .{ choice, @errorName(e) });
    }

    /// Settings records a key: until it has one, keys pressed go to it,
    /// and the current key is let go (pressed, it is recorded too).
    pub fn record(ctx: *anyopaque, on: bool) void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        if (on) {
            hotkey.unregister();
            l.recorder.start(.{ .ctx = l, .func = recorded });
            return;
        }
        l.recorder.stop();
        l.s.settings_ui.recording = false;
        l.useKey(l.choice);
    }

    fn recorded(ctx: *anyopaque, r: shortcut.Recorded) void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        l.s.settings_ui.took(l.s, r);
        if (l.window) |w| w.redraw();
    }

    pub fn apply(ctx: *anyopaque, choice: shortcut.Choice) void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        shortcut.save(l.kv, choice);
        l.useKey(choice);
        l.touched();
    }

    fn fix(ctx: *anyopaque, clash: shortcut.Clash) void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        if (clash.system != null) {
            _ = nanoui.shell.openUrl("x-apple.systempreferences:com.apple.Keyboard-Settings.extension");
        } else for (clash.launchers) |name| shortcut.quit(name);
        // A launcher takes a moment to quit: then the panel looks again.
        nanoui.App.after(900, l, struct {
            fn f(c: ?*anyopaque) callconv(.c) void {
                const live: *Live = @ptrCast(@alignCast(c.?));
                live.o.refresh();
                if (live.window) |w| w.redraw();
            }
        }.f);
    }

    /// Open at login (login.zig).
    pub fn login(_: *anyopaque, set: ?bool) bool {
        return @import("login.zig").login(set);
    }

    /// File search, as the welcome's step and Settings leave it: kept.
    pub fn filesSet(ctx: *anyopaque, on: bool, locations: []const u8) void {
        @import("files_live.zig").set(ctx, on, locations);
    }

    /// The system's folder picker, adding what is chosen to the scope.
    pub fn foldersPick(ctx: *anyopaque, scope: *@import("files_scope.zig").Scope) void {
        @import("files_live.zig").choose(ctx, scope);
    }

    /// `nanolight --toggle`, or a newer copy starting (single.zig).
    fn command(ctx: *anyopaque, cmd: single.Command) void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        switch (cmd) {
            .toggle => toggle(l),
            .quit => l.app.quit(),
        }
    }

    fn done(ctx: *anyopaque) void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        // A welcome left before its file step searched nothing: file search
        // goes back to what it was, rather than staying on for this run.
        if (l.welcome_files) |prev| {
            l.welcome_files = null;
            if (!l.o.files_saved) {
                l.s.files_on = prev.on;
                l.s.files_scope = prev.scope;
                l.s.built = 1;
                l.s.rebuild();
                if (l.window) |w| w.redraw();
            }
        }
        shortcut.setOnboarded(l.kv);
    }

    fn welcome(l: *Live, item: *nanoui.menu.Item) void {
        l.o.start(l.choice);
        if (l.window) |w| if (w.isVisible()) w.hide();
        l.menuShow(item);
    }

    /// The menu opens the panel straight into Settings.
    fn menuSettings(l: *Live, _: *nanoui.menu.Item) void {
        nanoui.App.after(50, l, struct {
            fn f(ctx: ?*anyopaque) callconv(.c) void {
                const live: *Live = @ptrCast(@alignCast(ctx.?));
                const w = live.window orelse return;
                if (!(w.isVisible() and w.isFocused())) toggle(live);
                live.o.active = false;
                live.s.openSettings();
                w.redraw();
            }
        }.f);
    }

    fn menuShow(l: *Live, _: *nanoui.menu.Item) void {
        // The menu closes first; then the panel takes the keys.
        nanoui.App.after(50, l, struct {
            fn f(ctx: ?*anyopaque) callconv(.c) void {
                toggle(ctx.?);
            }
        }.f);
    }
};

/// A question to Google on its way: the words it is about.
const Ask = struct {
    live: *Live,
    text: [suggest.max_len]u8 = undefined,
    len: usize,

    fn done(a: *Ask, r: nanoui.http.Response) void {
        const l = a.live;
        defer l.app.gpa.destroy(a);
        defer if (l.window) |w| w.redraw();
        var arena: std.heap.ArenaAllocator = .init(l.app.gpa);
        defer arena.deinit();
        var list: suggest.List = .{};
        if (r.status != 200 or !suggest.decode(arena.allocator(), r.body, a.text[0..a.len], &list)) return l.s.unanswered(a.text[0..a.len]);
        l.s.answered(a.text[0..a.len], &list);
    }
};

/// A currency conversion on its way: amount and the two codes.
const AskRates = struct {
    live: *Live,
    amount: f64,
    from: [3]u8 = undefined,
    to: [3]u8 = undefined,

    fn send(a: *AskRates) void {
        const l = a.live;
        const currency = @import("currency.zig");
        const q = currency.parse(l.s.query.text()) orelse {
            l.app.gpa.destroy(a);
            return;
        };
        if (q.amount != a.amount or !std.mem.eql(u8, q.fromSlice(), a.from[0..3]) or !std.mem.eql(u8, q.toSlice(), a.to[0..3])) {
            l.app.gpa.destroy(a);
            return;
        }
        var buf: [256]u8 = undefined;
        const u = currency.url(&buf, a.amount, a.from[0..3], a.to[0..3]);
        if (u.len == 0) {
            l.app.gpa.destroy(a);
            return l.s.ratesFailed(a.amount, a.from[0..3], a.to[0..3]);
        }
        nanoui.http.fetch(l.app.gpa, .{
            .url = u,
            .headers = &.{.{ .name = "Accept", .value = "application/json" }},
            .timeout = 6,
        }, a, AskRates.done);
    }

    fn done(a: *AskRates, r: nanoui.http.Response) void {
        const l = a.live;
        defer l.app.gpa.destroy(a);
        defer if (l.window) |w| w.redraw();
        const currency = @import("currency.zig");
        var ans: currency.Answer = .{};
        if (r.status != 200 or !currency.decode(r.body, .{ .amount = a.amount, .from = a.from, .to = a.to }, &ans)) {
            return l.s.ratesFailed(a.amount, a.from[0..3], a.to[0..3]);
        }
        l.s.ratesAnswered(a.amount, a.from[0..3], a.to[0..3], ans);
    }
};

/// This platform's archive in each release (macos/package.sh, pc/package.sh).
const asset = switch (builtin.os.tag) {
    .macos => "nanolight-macos-arm64.zip",
    .windows => "nanolight-windows-x86_64.zip",
    else => "nanolight-linux-" ++ @tagName(builtin.cpu.arch) ++ ".tar.gz",
};
const version = @import("build_options").version;
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

pub fn main(init: std.process.Init) !void {
    // `nanolight --toggle`: the running copy's panel (Wayland's shortcut);
    // `--version`: what the updater asks a downloaded copy.
    var arena: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena.deinit();
    for (try init.minimal.args.toSlice(arena.allocator())) |arg| {
        if (std.mem.eql(u8, arg, "--version")) {
            var out: [64]u8 = undefined;
            var w = std.Io.File.stdout().writer(init.io, &out);
            try w.interface.print("nanolight {s}\n", .{version});
            return w.interface.flush();
        }
        if (std.mem.eql(u8, arg, "--toggle")) {
            if (single.send(.toggle)) return;
            break;
        }
    }
    // Linux: GTK 3, where a window can be put somewhere (GTK 4 lets only
    // the compositor place one), unless the user asked for another.
    if (builtin.os.tag == .linux and std.c.getenv("NANOUI_GTK") == null) _ = setenv("NANOUI_GTK", "3", 0);
    const app = try nanoui.App.create(init, .{ .name = "Nanolight", .quit_on_last_window_closed = false });
    defer app.destroy();
    var index: Index = .init(init.gpa);
    defer index.deinit();
    apps.scanSystem(&index, init.io, init.environ_map);
    const kv = nanoui.kv.standard();
    index.load(kv);
    var o: Onboard = .{};
    var s: Nanolight = .{ .index = &index, .kv = kv, .onboard = &o };
    defer s.query.deinit();
    defer s.found.deinit();
    var live: Live = .{
        .app = app,
        .s = &s,
        .o = &o,
        .kv = kv,
        .choice = shortcut.load(kv, init.gpa),
        .env = init.environ_map,
        .browse_idx = .init(init.gpa),
    };
    defer live.browse_idx.deinit();
    s.host = live.host();
    s.browse_index = &live.browse_idx;
    s.browse_installer = &live.browse_installer;
    @import("files_live.zig").load(&live);
    // Google's completions are on unless turned off in Settings.
    if (kv.get(init.gpa, suggest_key) catch null) |v| {
        defer init.gpa.free(v);
        s.suggest_on = !std.mem.eql(u8, v, "0");
    }
    if (kv.get(init.gpa, searches_out_key) catch null) |v| {
        defer init.gpa.free(v);
        s.searches_out = std.mem.eql(u8, v, "1");
    }
    @import("settings_bind.zig").load(&s, kv, init.gpa);
    live.refreshBrowse();
    s.reveal();
    // The rows first, so a snapshot is as tall as the panel.
    s.rebuild();
    var options: nanoui.WindowOptions = .{
        .title = "Nanolight",
        .resizable = false,
        .visible = false,
        .on_key = .{ .ctx = &live, .func = Live.keyChanged },
        .content = .{ .view = .init(&s, Nanolight.view) },
    };
    panel.adjust(&options, app.flags.hidden, s.height());
    live.window = try app.newWindow(options);
    if (app.flags.hidden) return app.run();
    // Raycast extensions' commands among the apps (never in headless runs:
    // they're this machine's).
    rc.init(&live, init.environ_map);
    defer rc.deinit(&live);
    rc.rescan(&live);
    // The newest launch is the one that stays; it hears `--toggle` (single.zig).
    if (single.claim(.{ .ctx = &live, .func = Live.command }) > 0) std.log.info("nanolight: asked an older copy to quit", .{});
    panel.setup(app, live.window.?, &s, if (o.active) o.height(&s) else s.height());
    live.useKey(live.choice);
    live.through = .{ .window = live.window, .height = &s.last_h };
    live.preview.watch(.{ .ctx = &live, .func = Live.pageKey });
    o.hooks = live.hooks();
    // The first run: the welcome, in the panel, with file search on and the
    // folders it would search already shown (its step keeps them, or turns
    // it off; skipping the welcome leaves it off).
    if (!shortcut.onboarded(kv)) {
        live.welcome_files = .{ .on = s.files_on, .scope = s.files_scope };
        s.files_on = @import("files.zig").available();
        s.files_scope = @import("files_scope.zig").Scope.withDefaults();
        o.start(live.choice);
    }
    if (mac) live.tray = try app.newTray(.{ .symbol = s.theme.glyph(), .tooltip = "Nanolight" });
    // The menu bar icon, unless Settings took it away.
    if (kv.get(init.gpa, menu_bar_key) catch null) |v| {
        defer init.gpa.free(v);
        if (std.mem.eql(u8, v, "0")) _ = live.menuBar(false);
    }
    // A release build checks its GitHub releases; one run from zig-out
    // can't replace itself, and leaves the item off.
    const updater = nanoui.Updater.start(init, .{
        .repo = "justrach/nanolight",
        .asset = asset,
        .version = version,
        .name = "Nanolight",
        .changed = .{ .ctx = &live, .func = Live.updated },
    }) catch null;
    defer if (updater) |u| u.deinit();
    if (updater) |u| if (u.phase.load(.acquire) != .off) {
        live.updater = u;
        // A launcher almost never quits, so installing at quit would mean
        // never: it restarts into an update once the panel has been away
        // 10 s, unseen, and comes back as it was (update_pc.zig off the Mac).
        u.autoRestart(app, .{ .idle_ms = 10 * 1000 });
    };
    // Signed in before: synced now. Signing in is from the menu.
    live.acct = .{ .gpa = init.gpa, .kv = kv, .hooks = live.accountHooks() };
    live.acct.?.load();
    live.menu();
    // Restarted by an automatic update: quietly, the panel saying so the
    // next time it opens. Otherwise launching shows the panel.
    var note_buf: [64]u8 = undefined;
    const old = kv.get(init.gpa, updated_key) catch null;
    defer if (old) |v| init.gpa.free(v);
    if (old != null) kv.remove(updated_key);
    const restarted = if (live.updater) |u| u.updatedFrom() != null else false;
    if (restarted or old != null) {
        const now = if (live.updater) |u| u.current else old.?;
        s.note = std.fmt.bufPrint(&note_buf, "Updated to {s}", .{now}) catch "Updated";
    } else Live.toggle(&live);
    try app.run();
}
