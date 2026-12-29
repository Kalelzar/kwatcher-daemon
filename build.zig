const std = @import("std");
const docgen = @import("kw_docgen").build_docgen;
const postgres_migrations = @import("kw_postgres").build_migrations;

fn wireApp(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    include_metrics: bool,
) *std.Build.Module {
    const app = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .dwarf_format = .@"64",
        .link_libc = null,
        .omit_frame_pointer = false,
    });

    const args = .{ .metrics = include_metrics, .target = target, .optimize = optimize };
    app.addImport("kw-core", b.dependency("kw_core", args).module("kw-core"));
    app.addImport("kwatcher", b.dependency("kwatcher", args).module("kwatcher"));
    app.addImport("kw-amqp", b.dependency("kw_amqp", args).module("kw-amqp"));
    app.addImport("kw-cron", b.dependency("kw_cron", args).module("kw-cron"));
    app.addImport("kw-protocol", b.dependency("kw_protocol", args).module("kw-protocol"));
    app.addImport("kw-http", b.dependency("kw_http", args).module("kw-http"));
    app.addImport("kw-http-client", b.dependency("kw_http_client", args).module("kw-http-client"));
    app.addImport("kw-auth-oidc", b.dependency("kw_auth_oidc", args).module("kw-auth-oidc"));
    app.addImport("kw-signal", b.dependency("kw_signal", args).module("kw-signal"));
    app.addImport("kw-postgres", b.dependency("kw_postgres", args).module("kw-postgres"));

    const about = b.addOptions();
    about.addOption([]const u8, "version", @import("build.zig.zon").version);
    app.addImport("about", about.createModule());
    postgres_migrations.wire(b, app, "migrations");
    app.addImport("daemon-schema", SchemaCompiler.init(b, b.dependency("kw_core", args)).module(.{
        .name = "daemon-schema",
        .root = "kwatcher:daemon",
        .dir = b.path("schema"),
        .lockfile = b.path("zettel.lock"),
        .target = target,
        .optimize = optimize,
    }));

    return app;
}

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Leave out the debug info, about a quarter of the compile time");

    // Options
    const openapi_version = b.option([]const u8, "openapi_version", "Target OpenAPI version for HTTP docgen") orelse "3.2.0";
    const include_metrics = b.option(bool, "metrics", "Include metrics generation in code.") orelse false;

    const app = wireApp(b, target, optimize, include_metrics);

    // Artifacts:
    const daemon = b.addExecutable(.{
        .name = "kwatcher-daemon",
        .root_module = app,
        .use_llvm = true, // Due to https://github.com/ziglang/zig/issues/24181
    });
    daemon.root_module.strip = strip;
    b.installArtifact(daemon);

    const fmt = b.addFmt(.{
        .paths = b.pathList(&.{
            "src/",
            "build.zig",
            "build.zig.zon",
        }),
        .check = true,
    });

    // Steps:
    const check = b.step("check", "Build without generating artifacts.");
    check.dependOn(&daemon.step);

    // - test
    const unit_tests = b.addTest(.{
        .root_module = app,
        .use_llvm = true, // Due to https://github.com/ziglang/zig/issues/24181
    });
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);

    // - fmt
    const fmt_step = b.step("fmt", "Check formatting");
    fmt_step.dependOn(&fmt.step);
    check.dependOn(fmt_step);
    b.getInstallStep().dependOn(fmt_step);

    // - docgen
    // The generator only runs while building, for a moment, so it is always built
    // in debug. It can use the app's own modules if those are native and in debug.
    const native = target.query.isNative() and optimize == .debug;
    const gen_target = if (native) target else b.graph.host;
    const gen_args = .{ .metrics = include_metrics, .target = gen_target, .optimize = .debug };

    const docs = docgen.wire(b, .{
        .metrics = include_metrics,
        .target = gen_target,
        .optimize = .debug,
        .consumer = app,
        .entrypoint = if (native) null else wireApp(b, b.graph.host, .debug, include_metrics),
        .backends = &.{
            .{ .kind = "http", .module = b.dependency("kw_docgen_http", .{
                .metrics = include_metrics,
                .target = gen_target,
                .optimize = .debug,
                .openapi_version = openapi_version,
            }).module("kw-docgen--http") },
            .{ .kind = "amqp", .module = b.dependency("kw_docgen_amqp", .{
                .metrics = include_metrics,
                .target = gen_target,
                .optimize = .debug,
                .asyncapi_version = @as([]const u8, "3.0.0"),
            }).module("kw-docgen--amqp") },
            .{ .kind = "postgres", .module = b.dependency("kw_docgen_postgres", .{ .target = gen_target, .optimize = .debug }).module("kw-docgen--postgres") },
            .{ .kind = "cron", .module = b.dependency("kw_docgen_cron", gen_args).module("kw-docgen--cron") },
            .{ .kind = "signal", .module = b.dependency("kw_docgen_signal", gen_args).module("kw-docgen--signal") },
            .{ .kind = "http_client", .module = b.dependency("kw_docgen_http_client", .{
                .target = gen_target,
                .optimize = .debug,
            }).module("kw-docgen--http_client") },
        },
    });

    test_step.dependOn(docs.docgen_tests);

    const migration_name = b.option([]const u8, "migration-name", "Name for the migration committed by `zig build commit-migration`") orelse "migration";
    const run_commit = b.addRunArtifact(b.dependency("kw_docgen_sqlite", gen_args).artifact("kw-sqlite-commit"));
    run_commit.has_side_effects = true;
    run_commit.addDirectoryArg(docs.docgen_path);
    run_commit.addArg((b.root.joinString(b.allocator, "migrations") catch @panic("OOM")));
    run_commit.addArgs(&.{ migration_name, "postgres" });
    const commit_step = b.step("commit-migration", "Promote the candidate migration to a committed migration");
    commit_step.dependOn(&run_commit.step);

    // ZPack layout locking (zettel docs/zpack.md §9): ztl-lock locks new
    // schema versions in zettel.lock; ztl-verify is the pre-push gate, the
    // strict check, which fails when a locked version's wire layout or closure
    // drifts from zettel.lock or a version is unlocked. Foreign schemas stay
    // their owners' to lock.
    const kw_core_dep = b.dependency("kw_core", .{ .metrics = include_metrics, .target = target, .optimize = optimize });
    const compiler = SchemaCompiler.init(b, kw_core_dep);
    const lock = compiler.check("kwatcher-daemon ztl-lock", "kwatcher:daemon");
    lock.has_side_effects = true;
    lock.addArg("--lock");
    lock.addPassthruArgs();
    b.step("ztl-lock", "Lock new schema versions in zettel.lock (-- --zettel:relock NAME:V republishes one)").dependOn(&lock.step);

    const verify = compiler.check("kwatcher-daemon ztl-verify", "kwatcher:daemon");
    verify.addArg("--zettel:check-locks");
    verify.expectExitCode(0);
    b.step("ztl-verify", "Check every schema version is locked in zettel.lock, with its layout and closure").dependOn(&verify.step);
}

/// Runs the project compiler of this DFL package (package.dfl) through
/// kw-core's zettel-compile tool. dfl is found when the build runs, in
/// `zig build --search-prefix DIR`'s DIR/bin, else on PATH.
const SchemaCompiler = struct {
    b: *std.Build,
    kw_core: *std.Build.Dependency,
    tool: *std.Build.Step.Compile,
    /// What `dfl compiler` prints: the command of the project compiler, whose
    /// path is keyed by Zettel's extension sources. pkgdfl.lock doesn't pin
    /// those (Zettel is a lazy dependency) and no other run has them as
    /// inputs, so a cached one sees them change by this file.
    lock_check: std.Build.LazyPath,

    const Schema = struct {
        name: []const u8,
        root: []const u8,
        dir: std.Build.LazyPath,
        lockfile: std.Build.LazyPath,
        target: std.Build.ResolvedTarget,
        optimize: std.lang.Optimize,
    };

    fn init(b: *std.Build, kw_core: *std.Build.Dependency) SchemaCompiler {
        const tool = b.addExecutable(.{
            .name = "zettel-compile",
            .root_module = b.createModule(.{
                .root_source_file = kw_core.namedLazyPath("zettel-compile"),
                .target = b.graph.host,
                .optimize = .debug,
            }),
        });
        const run = b.addRunArtifact(tool);
        run.setName("dfl compiler kwatcher-daemon (pkgdfl.lock)");
        run.has_side_effects = true;
        run.addArg("--command");
        const lock_check = run.addOutputFileArg("compiler-command");
        addPackageArgs(b, run);
        return .{ .b = b, .kw_core = kw_core, .tool = tool, .lock_check = lock_check };
    }

    fn addPackageArgs(b: *std.Build, run: *std.Build.Step.Run) void {
        run.addFileArg2(b.findProgramLazy(.{ .names = &.{"dfl"} }), .{ .make_absolute = true });
        run.addArg(b.graph.zig_exe);
        run.addDirectoryArg2(b.path("."), .{ .make_absolute = true });
    }

    fn compile(self: SchemaCompiler, name: []const u8) *std.Build.Step.Run {
        const b = self.b;
        const run = b.addRunArtifact(self.tool);
        run.setName(b.fmt("zettel-compile {s}", .{name}));
        addPackageArgs(b, run);
        run.addFileInput(b.path("package.dfl"));
        run.addFileInput(b.path("pkgdfl.lock"));
        run.addFileInput(self.lock_check);
        return run;
    }

    /// The module generated from the schemas of `options.dir`, checked
    /// against their lockfile.
    fn module(self: SchemaCompiler, options: Schema) *std.Build.Module {
        const b = self.b;
        const gen = self.compile(options.name);
        gen.addArgs(&.{ "--cache=off", "--root", options.root });
        gen.addDirectoryArg(b.addWriteFiles().addCopyDirectory(options.dir, "schema", .{}));
        gen.addArg("--import");
        gen.addPrefixedDirectoryArg("kw-core-schema=", self.kw_core.namedLazyPath("schema-dir"));
        gen.addArg("--zettel:lockfile");
        gen.addFileArg(options.lockfile);
        gen.addArg("-o");
        const generated = b.createModule(.{
            .root_source_file = gen.addOutputFileArg(b.fmt("{s}.zig", .{options.name})),
            .target = options.target,
            .optimize = options.optimize,
        });
        generated.addImport("kw-core-schema", self.kw_core.module("kw-core-schema"));
        generated.addImport("dfl_host", self.kw_core.module("dfl_host"));
        return generated;
    }

    /// A check of this package's own schemas and zettel.lock.
    fn check(self: SchemaCompiler, name: []const u8, root: []const u8) *std.Build.Step.Run {
        const b = self.b;
        const run = self.compile(name);
        run.addArgs(&.{ "--check", "--cache=off", "--root", root });
        run.addDirectoryArg(b.addWriteFiles().addCopyDirectory(b.path("schema"), "schema", .{}));
        run.addArg("--import");
        run.addPrefixedDirectoryArg("kw-core-schema=", self.kw_core.namedLazyPath("schema-dir"));
        run.addArg("--zettel:lockfile");
        run.addFileArg(b.path("zettel.lock"));
        return run;
    }
};
