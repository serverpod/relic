// Builds librelic_native for one target per invocation:
//
//   zig build -Dtarget=aarch64-macos --release=fast
//
// hook/build.dart and tool/build_binaries.dart drive this for every
// supported target. The library links libc. The Dart DL API is C, and zio
// uses the C allocator for what Dart frees.
const std = @import("std");

/// The connection core the library is built from: coroutines on zio's
/// std.Io runtime in src/fiber.zig, or state machines on a zio.ev loop in
/// src/state_machine.zig. Both export the same C ABI.
const Core = enum { fiber, state_machine };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{
        .preferred_optimize_mode = .ReleaseFast,
    });
    const strip = b.option(bool, "strip", "Strip debug info (used for published binaries)") orelse false;
    const sanitize_thread = b.option(bool, "sanitize-thread", "Build the unit tests under ThreadSanitizer") orelse false;
    const with_tests = b.option(bool, "tests", "Define the test step, which fetches tls.zig (default true)") orelse true;
    // epoll on Linux, where zio's own choice is its linux backend, which
    // runs on io_uring when it can set up a ring. A completion's task
    // work runs on the thread that armed the request, which sleeps in
    // the Dart VM's event loop, so a request at a low rate wakes one
    // thread more on io_uring. epoll took 11 to 40 us off the median
    // there and 17% off the CPU a request in the sweep of 2026-11-29.
    const backend: ?[]const u8 = b.option([]const u8, "backend", "zio's event loop backend: poll, linux, epoll, kqueue, io_uring or iocp (default: epoll on Linux, else the platform's)") orelse
        if (target.result.os.tag == .linux) "epoll" else null;
    const core = b.option(Core, "core", "The connection core: fiber or state_machine (default state_machine)") orelse .state_machine;
    const root_source = b.path(switch (core) {
        .fiber => "src/fiber.zig",
        .state_machine => "src/state_machine.zig",
    });

    // zio makes an io_uring ring SINGLE_ISSUER unless told not to, and
    // only the thread that made such a ring may enter it. The Dart VM
    // moves an isolate between the threads of its pool, so the ring goes
    // without it.
    const zio = b.dependency("zio", .{
        .target = target,
        .optimize = optimize,
        .io_uring_single_issuer = false,
        .backend = backend,
        // Every runtime runs one executor, so its tasks never move between
        // threads. Windows shares one LoopGroup between the runtimes, which
        // zio allows only with more than one executor per group.
        .scheduling = if (target.result.os.tag == .windows) "pinned" else "single_executor",
    });
    // Both cores speak TLS through ztls, which builds AWS-LC: the fiber
    // core through ztls's protocol in Zig, and the state machine core
    // through its session on AWS-LC's libssl. The state machine core's
    // tests reach it with tls.zig's client.
    const ztls = b.dependency("ztls", .{
        .target = target,
        .optimize = optimize,
        .impl = switch (core) {
            .fiber => "native",
            .state_machine => "libssl",
        },
    });

    // The Dart DL API header, translated once and imported as a module by
    // the library and the tests. @cImport is gone from the language as of
    // 0.17, and this is its replacement.
    const dart_dl = b.addTranslateC(.{
        .root_source_file = b.path("src/dart-dl/dart_api_dl.h"),
        .target = target,
        .optimize = optimize,
    });
    dart_dl.addIncludePath(b.path("src/dart-dl"));
    const dart_dl_module = dart_dl.createModule();

    // zlib, built from source for permessage-deflate on WebSockets, and
    // its header translated the same way.
    const zlib = b.dependency("zlib", .{});
    const zlib_h = b.addTranslateC(.{
        .root_source_file = zlib.path("zlib.h"),
        .target = target,
        .optimize = optimize,
    });
    const zlib_module = zlib_h.createModule();
    const zlib_sources = [_][]const u8{
        "adler32.c", "crc32.c",    "deflate.c", "inffast.c",
        "inflate.c", "inftrees.c", "trees.c",   "zutil.c",
    };
    const zlib_flags = [_][]const u8{ "-DHAVE_UNISTD_H", "-DHAVE_STDARG_H", "-DZ_HAVE_STDARG_H" };

    const module = b.createModule(.{
        .root_source_file = root_source,
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = true,
    });
    module.addImport("zio", zio.module("zio"));
    module.addImport("ztls", ztls.module("ztls"));
    module.addImport("dart_dl", dart_dl_module);
    module.addIncludePath(b.path("src/dart-dl"));
    module.addCSourceFile(.{ .file = b.path("src/dart-dl/dart_api_dl.c"), .flags = &.{} });
    module.addImport("zlib", zlib_module);
    module.addIncludePath(zlib.path(""));
    module.addCSourceFiles(.{ .root = zlib.path(""), .files = &zlib_sources, .flags = &zlib_flags });

    const lib = b.addLibrary(.{
        .name = "relic_native",
        .linkage = .dynamic,
        .root_module = module,
    });
    if (target.result.os.tag.isDarwin()) {
        // Leaves room for install_name_tool, which the Dart native asset
        // tooling runs on Apple dylibs.
        lib.headerpad_max_install_names = true;
    }
    b.installArtifact(lib);

    // The tests get their own module so the sanitizer never reaches the
    // library Dart loads. A sanitizer runtime must be in the process from
    // the start, which a dlopen into the Dart VM is not.
    const test_module = b.createModule(.{
        .root_source_file = root_source,
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .sanitize_thread = sanitize_thread,
    });
    test_module.addImport("zio", zio.module("zio"));
    test_module.addImport("ztls", ztls.module("ztls"));
    test_module.addImport("dart_dl", dart_dl_module);
    test_module.addIncludePath(b.path("src/dart-dl"));
    test_module.addCSourceFile(.{ .file = b.path("src/dart-dl/dart_api_dl.c"), .flags = &.{} });
    test_module.addImport("zlib", zlib_module);
    test_module.addIncludePath(zlib.path(""));
    test_module.addCSourceFiles(.{ .root = zlib.path(""), .files = &zlib_sources, .flags = &zlib_flags });
    // The TLS material in test/certs, which @embedFile cannot reach from
    // src.
    const test_certs = b.addWriteFiles();
    _ = test_certs.addCopyDirectory(b.path("test/certs"), "", .{ .include_extensions = &.{".pem"} });
    test_module.addAnonymousImport("test_certs", .{
        .root_source_file = test_certs.add("test_certs.zig",
            \\pub const ca = @embedFile("ca_cert.pem");
            \\pub const client_key = @embedFile("client_key.pem");
            \\pub const chain = @embedFile("localhost_cert.pem");
            \\pub const key = @embedFile("localhost_key.pem");
            \\pub const encrypted_key = @embedFile("localhost_encrypted_key.pem");
            \\pub const encrypted_aes128_key = @embedFile("localhost_encrypted_aes128_key.pem");
            \\pub const encrypted_des3_key = @embedFile("localhost_encrypted_des3_key.pem");
            \\pub const legacy_aes128_key = @embedFile("localhost_legacy_aes128_key.pem");
            \\pub const legacy_key = @embedFile("localhost_legacy_key.pem");
            \\pub const rsa_chain = @embedFile("localhost_rsa_cert.pem");
            \\pub const rsa_pkcs1_key = @embedFile("localhost_rsa_pkcs1_key.pem");
            \\pub const rsa_legacy_key = @embedFile("localhost_rsa_legacy_key.pem");
            \\pub const rsa2560_chain = @embedFile("localhost_rsa2560_cert.pem");
            \\pub const rsa2560_key = @embedFile("localhost_rsa2560_key.pem");
            \\pub const long_chain = @embedFile("localhost_long_cert.pem");
            \\
        ),
    });
    // tls.zig is the tests' alone. The hook builds the library with
    // -Dtests=false, which leaves it unfetched.
    if (with_tests) {
        if (b.lazyDependency("tls", .{ .target = target, .optimize = optimize })) |tls| {
            test_module.addImport("tls", tls.module("tls"));
            const tests = b.addTest(.{ .root_module = test_module });
            b.step("test", "Run the native unit tests").dependOn(&b.addRunArtifact(tests).step);
        }
    }

    // The hello route on zio alone, the baseline the adapter's cost is
    // measured against. Not part of the default build.
    const baseline = b.addExecutable(.{
        .name = "hello_zio",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tool/hello_zio.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "zio", .module = zio.module("zio") }},
        }),
    });
    b.step("baseline", "Build the zio-only hello server").dependOn(&b.addInstallArtifact(baseline, .{}).step);
}
