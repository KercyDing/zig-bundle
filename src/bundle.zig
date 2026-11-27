//! Bundle orchestration and format dispatch.
const std = @import("std");

const app = @import("bundle/macos/app.zig");
const appimage = @import("bundle/linux/appimage.zig");
const capabilities = @import("capabilities.zig");
const deb = @import("bundle/linux/deb.zig");
const dmg = @import("bundle/macos/dmg.zig");
const icons = @import("bundle/common/icons.zig");
const nsis = @import("bundle/windows/nsis.zig");
const output = @import("bundle/common/output.zig");
const rpm = @import("bundle/linux/rpm.zig");
const manifest = @import("manifest.zig");
const sign = @import("bundle/macos/sign.zig");
const staging = @import("bundle/common/staging.zig");
const tar_gz = @import("bundle/common/tar_gz.zig");
const zip = @import("bundle/common/zip.zig");

const Io = std.Io;
const Manifest = manifest.Manifest;

/// Builds every configured bundle and returns the artifact paths.
pub fn project(
    io: Io,
    env_map: *const std.process.Environ.Map,
    config: *const Manifest,
    paths: []const []const u8,
    output_root: []const u8,
    allocator: std.mem.Allocator,
) ![]const []const u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The runner seeds an output directory that Zig may reuse across builds.
    // Clear it so artifacts from earlier versions do not linger.
    Io.Dir.cwd().deleteTree(io, output_root) catch {};
    try Io.Dir.cwd().createDirPath(io, output_root);

    var staged = try staging.prepare(io, config, paths, arena);
    defer staged.payload.deinit(arena);
    const payload = staged.payload;
    const png_icons = staged.png_icons;
    const ico_path = staged.ico_path;
    const icns_path = staged.icns_path;

    var artifacts: std.ArrayList([]const u8) = .empty;
    errdefer artifacts.deinit(allocator);

    if (config.formats.zip) |options| {
        const path = try output.artifactPath(io, arena, output_root, .zip, config.name, config.version, config.target_name);
        var file = try output.create(io, path);
        defer file.close(io);
        zip.write(io, file, payload.entries.items, arena, .{
            .compression = switch (options.compression) {
                .store => .store,
                .deflate => .deflate,
            },
            .level = options.level,
        }) catch |err| {
            return fail("failed to create '{s}': {t}", .{ path, err });
        };
        try artifacts.append(allocator, try allocator.dupe(u8, path));
    }

    if (config.formats.tar_gz) |options| {
        const path = try output.artifactPath(io, arena, output_root, .tar_gz, config.name, config.version, config.target_name);
        var file = try output.create(io, path);
        defer file.close(io);
        tar_gz.write(io, file, payload.entries.items, .{ .level = options.level, .mtime = config.mtime }) catch |err| {
            return fail("failed to create '{s}': {t}", .{ path, err });
        };
        try artifacts.append(allocator, try allocator.dupe(u8, path));
    }

    if (config.formats.deb) |options| {
        const dir = try output.formatDir(io, arena, output_root, .deb);

        const deb_version = if (options.revision) |revision|
            try std.fmt.allocPrint(arena, "{s}-{s}", .{ config.version, revision })
        else
            config.version;

        const package_basename = try std.fmt.allocPrint(arena, "{s}_{s}_{s}", .{
            config.name,
            deb_version,
            config.deb_arch.?,
        });
        const file_name = try std.fmt.allocPrint(arena, "{s}{s}", .{
            package_basename,
            capabilities.extension(.deb),
        });
        const path = try std.Io.Dir.path.join(arena, &.{ dir, file_name });

        const changelog_path: ?[]const u8 = if (options.changelog) |changelog|
            paths[changelog]
        else
            null;

        const license_path: ?[]const u8 = if (options.license_file) |license|
            paths[license]
        else
            null;

        const maintainer_scripts_path: ?[]const u8 = if (options.maintainer_scripts) |scripts|
            paths[scripts]
        else
            null;

        const triggers_path: ?[]const u8 = if (options.triggers) |triggers|
            paths[triggers]
        else
            null;

        const deb_assets = try arena.alloc(deb.Asset, options.assets.len);
        for (options.assets, deb_assets) |asset, *dest| {
            dest.* = .{
                .source_path = paths[asset.path],
                .dest = asset.dest,
                .mode = asset.mode,
            };
        }

        var file = try output.create(io, path);
        defer file.close(io);

        deb.bundle(io, file, .{
            .name = config.name,
            .identifier = config.identifier,
            .version = deb_version,
            .maintainer = options.maintainer orelse config.publisher,
            .description = config.description,
            .license = config.license,
            .categories = config.categories,
            .copyright = options.copyright orelse config.copyright,
            .executable_name = config.executable_name,
            .payload = payload.entries.items,
            .icons = png_icons,
            .changelog_path = changelog_path,
            .license_path = license_path,
            .license_skip_lines = options.license_file_skip_lines,
            .assets = deb_assets,
            .maintainer_scripts_path = maintainer_scripts_path,
            .triggers_path = triggers_path,
            .mtime = config.mtime,
            .options = .{
                .depends = options.depends,
                .pre_depends = options.pre_depends,
                .recommends = options.recommends,
                .suggests = options.suggests,
                .enhances = options.enhances,
                .conflicts = options.conflicts,
                .breaks = options.breaks,
                .replaces = options.replaces,
                .provides = options.provides,
                .section = options.section,
                .priority = options.priority,
                .homepage = options.homepage,
                .multi_arch = options.multi_arch,
                .conf_files = options.conf_files,
            },
        }, config.deb_arch.?, dir, package_basename, arena) catch |err| {
            return fail("failed to create '{s}': {t}", .{ path, err });
        };

        try artifacts.append(allocator, try allocator.dupe(u8, path));
    }

    if (config.formats.rpm) |options| {
        const dir = try output.formatDir(io, arena, output_root, .rpm);
        const package = try deb.toKebabCase(arena, config.name);
        const package_version = rpm.packageVersion(arena, config.version) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return fail("invalid rpm version '{s}'", .{config.version}),
        };
        rpm.validateRelease(options.release) catch {
            return fail("invalid rpm release '{s}'", .{options.release});
        };
        const package_basename = try std.fmt.allocPrint(arena, "{s}-{s}-{s}.{s}.rpm", .{
            package,
            package_version,
            options.release,
            config.rpm_arch.?,
        });
        const path = try std.Io.Dir.path.join(arena, &.{ dir, package_basename });

        const rpm_scripts: ?[]const u8 = if (options.maintainer_scripts) |scripts|
            paths[scripts]
        else
            null;

        const rpm_assets = try arena.alloc(rpm.Asset, options.assets.len);
        for (options.assets, rpm_assets) |asset, *dest| {
            dest.* = .{
                .source_path = paths[asset.path],
                .dest = asset.dest,
                .mode = asset.mode,
            };
        }

        var file = try output.create(io, path);
        defer file.close(io);

        rpm.bundle(io, file, .{
            .name = config.name,
            .version = package_version,
            .packager = config.publisher,
            .description = config.description,
            .license = config.license,
            .categories = config.categories,
            .arch = config.rpm_arch.?,
            .executable_name = config.executable_name,
            .payload = payload.entries.items,
            .icons = png_icons,
            .assets = rpm_assets,
            .maintainer_scripts_path = rpm_scripts,
            .mtime = config.mtime,
            .options = .{
                .release = options.release,
                .epoch = options.epoch,
                .group = options.group,
                .url = options.url,
                .license = options.license,
                .requires = options.requires,
                .provides = options.provides,
                .conflicts = options.conflicts,
                .obsoletes = options.obsoletes,
            },
        }, arena) catch |err| {
            return fail("failed to create '{s}': {t}", .{ path, err });
        };

        try artifacts.append(allocator, try allocator.dupe(u8, path));
    }

    if (config.formats.appimage) |options| {
        const dir = try output.formatDir(io, arena, output_root, .appimage);
        const package = try deb.toKebabCase(arena, config.name);
        const file_name = try std.fmt.allocPrint(arena, "{s}-{s}-{s}.AppImage", .{
            package,
            config.version,
            config.appimage_arch.?,
        });
        const path = try std.Io.Dir.path.join(arena, &.{ dir, file_name });

        appimage.bundle(io, env_map, .{
            .name = config.name,
            .version = config.version,
            .executable_name = config.executable_name,
            .description = config.description,
            .categories = config.categories,
            .arch = config.appimage_arch.?,
            .payload = payload.entries.items,
            .icons = png_icons,
            .appimagetool = options.appimagetool,
        }, dir, path, arena) catch |err| switch (err) {
            error.AppImageToolNotFound => return fail(
                "appimagetool not found; install it or set appimage.appimagetool",
                .{},
            ),
            error.MissingIcon => return fail(
                "appimage requires at least one square PNG icon",
                .{},
            ),
            else => return fail("failed to create '{s}': {t}", .{ path, err }),
        };

        try artifacts.append(allocator, try allocator.dupe(u8, path));
    }

    if (config.formats.app) |options| {
        const dir = try output.formatDir(io, arena, output_root, .app);
        const app_dir = try std.fmt.allocPrint(arena, "{s}/{s}.app", .{ dir, config.name });

        app.bundle(io, app_dir, .{
            .name = config.name,
            .identifier = config.identifier,
            .version = config.version,
            .executable_name = config.executable_name,
            .payload = payload.entries.items,
            .icons = png_icons,
            .icns_path = icns_path,
            .plist_entries = options.plist_entries,
            .sign = signConfig(options.sign, paths),
        }, arena) catch |err| switch (err) {
            error.MissingIcon => return fail(
                "macOS app requires an ICNS or at least one square PNG icon",
                .{},
            ),
            error.CodesignNotFound => return fail(
                "codesign not found; signing the macOS app requires a macOS host",
                .{},
            ),
            error.CodesignFailed => return fail("failed to sign '{s}'", .{app_dir}),
            else => return fail("failed to create '{s}': {t}", .{ app_dir, err }),
        };

        try artifacts.append(allocator, try allocator.dupe(u8, app_dir));
    }

    if (config.formats.dmg) |options| {
        const dir = try output.formatDir(io, arena, output_root, .dmg);
        const file_name = try std.fmt.allocPrint(arena, "{s}_{s}_{s}.dmg", .{
            config.name,
            config.version,
            config.target_arch,
        });
        const path = try std.Io.Dir.path.join(arena, &.{ dir, file_name });

        dmg.bundle(io, .{
            .name = config.name,
            .identifier = config.identifier,
            .version = config.version,
            .executable_name = config.executable_name,
            .payload = payload.entries.items,
            .icons = png_icons,
            .icns_path = icns_path,
            .plist_entries = if (config.formats.app) |app_options| app_options.plist_entries else &.{},
            .sign = signConfig(options.sign, paths),
            .volume_name = options.volume_name,
            .compression = switch (options.compression) {
                .udzo => .udzo,
                .udbz => .udbz,
                .ulfo => .ulfo,
            },
            .applications_link = options.applications_link,
            .layout = if (options.layout) |layout| dmg.Layout{
                .background = if (layout.background) |index| paths[index] else null,
                .window_size = .{
                    .width = layout.window_width,
                    .height = layout.window_height,
                },
                .icon_size = layout.icon_size,
                .app_position = .{ .x = layout.app_x, .y = layout.app_y },
                .applications_position = .{ .x = layout.applications_x, .y = layout.applications_y },
            } else null,
        }, dir, path, arena) catch |err| switch (err) {
            error.DmgToolNotFound => return fail(
                "hdiutil not found; dmg packaging requires a macOS host",
                .{},
            ),
            error.CodesignNotFound => return fail(
                "codesign not found; dmg packaging requires a macOS host",
                .{},
            ),
            error.CodesignFailed => return fail("failed to sign the app inside '{s}'", .{path}),
            else => return fail("failed to create '{s}': {t}", .{ path, err }),
        };

        try artifacts.append(allocator, try allocator.dupe(u8, path));
    }

    if (config.formats.nsis) |options| {
        const dir = try output.formatDir(io, arena, output_root, .nsis);

        const file_name = try std.fmt.allocPrint(arena, "{s}_{s}_{s}-setup{s}", .{
            config.name,
            config.version,
            config.target_arch,
            capabilities.extension(.nsis),
        });
        const path = try std.Io.Dir.path.join(arena, &.{ dir, file_name });

        var setup_icon_path: ?[]const u8 = ico_path;
        var generated_icon_path: ?[]const u8 = null;
        const icon_name: ?[]const u8 = if (ico_path != null or png_icons.len > 0)
            try std.fmt.allocPrint(arena, "{s}.ico", .{config.name})
        else
            null;

        if (setup_icon_path == null and png_icons.len > 0) {
            const generated = try std.fmt.allocPrint(arena, "{s}.generated.ico", .{config.name});
            setup_icon_path = try std.Io.Dir.path.join(arena, &.{ dir, generated });
            generated_icon_path = setup_icon_path;
            {
                var icon_file = try Io.Dir.cwd().createFile(io, setup_icon_path.?, .{ .truncate = true });
                defer icon_file.close(io);
                icons.writeIco(io, icon_file, png_icons, arena) catch |err| {
                    return fail("cannot build Windows icon: {t}", .{err});
                };
            }
        }
        defer if (generated_icon_path) |generated_path| Io.Dir.cwd().deleteFile(io, generated_path) catch {};

        const makensis_path: ?[]const u8 = if (options.makensis) |index| paths[index] else null;
        const nsis_dir: ?[]const u8 = if (makensis_path) |tool| std.Io.Dir.path.dirname(tool) else null;

        nsis.bundle(io, env_map, .{
            .name = config.name,
            .identifier = config.identifier,
            .version = config.version,
            .publisher = config.publisher orelse "",
            .copyright = config.copyright orelse "",
            .scope = switch (options.install_scope) {
                .current_user => .current_user,
                .all_users => .all_users,
            },
            .arch = config.target_arch,
            .executable_name = config.executable_name,
            .start_menu = options.start_menu,
            .desktop = options.desktop,
            .launch = options.launch_app,
            .data_dirs = options.data_dirs,
            .payload = payload.entries.items,
            .icon_path = setup_icon_path,
            .icon_name = icon_name,
            .makensis = makensis_path,
            .nsis_dir = nsis_dir,
        }, dir, path, arena) catch |err| switch (err) {
            error.MakensisNotFound => return fail(
                "makensis not found; configure nsis.nsis_dir",
                .{},
            ),
            else => return fail("failed to create '{s}': {t}", .{ path, err }),
        };

        try artifacts.append(allocator, try allocator.dupe(u8, path));
    }

    if (artifacts.items.len == 0) {
        return fail("no bundle formats were configured", .{});
    }

    return artifacts.toOwnedSlice(allocator);
}

fn signConfig(options: ?manifest.Sign, paths: []const []const u8) ?sign.Config {
    const value = options orelse return null;
    return .{
        .identity = value.identity,
        .runtime = value.runtime,
        .timestamp = value.timestamp,
        .entitlements = if (value.entitlements) |index| paths[index] else null,
    };
}

fn fail(comptime fmt: []const u8, args: anytype) error{BundleFailed} {
    std.debug.print("zig-bundle: " ++ fmt ++ "\n", args);
    return error.BundleFailed;
}
