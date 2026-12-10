const std = @import("std");
const Build = std.Build;
const Dir = std.Io.Dir;

const log = std.log.scoped(.@"build.zig");
const Crypto = enum {
    aws_lc,
    openssl,
    platform,
};

pub fn build(b: *Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const tls = b.option(
        Crypto,
        "crypto",
        "supported s2n crypto options (Default .aws_lc)",
    ) orelse .aws_lc;

    const upstream = b.dependency("s2n_tls", .{
        .target = target,
        .optimize = optimize,
    });

    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    mod.addCSourceFiles(.{
        .root = upstream.path("crypto/"),
        .files = crypto_src,
    });

    mod.addCSourceFiles(.{
        .root = upstream.path("error/"),
        .files = error_src,
    });

    mod.addCSourceFiles(.{
        .root = upstream.path("stuffer/"),
        .files = stuffer_src,
    });

    // FIXME(bernardassan): https://codeberg.org/ziglang/zig/issues/30718
    // A dirty hack to be able to use `-include` for now till the build
    // system supports it
    const s2n_hash = @import("build.zig.zon").dependencies.s2n_tls.hash;
    const s2n_prelude_h = std.fmt.allocPrint(
        b.allocator,
        "zig-pkg/{[s2n_hash]s}/utils/s2n_prelude.h",
        .{
            .s2n_hash = s2n_hash,
        },
    ) catch unreachable;

    mod.addCSourceFiles(.{
        .root = upstream.path("tls/"),
        .flags = &.{ "-include", s2n_prelude_h },
        .files = tls_src,
    });

    mod.addCSourceFiles(.{
        .root = upstream.path("tls/extensions/"),
        .files = tls_extensions_src,
    });

    mod.addCSourceFiles(.{
        .root = upstream.path("tls/policy/"),
        .files = tls_policy_src,
    });

    mod.addCSourceFiles(.{
        .root = upstream.path("utils/"),
        .files = utils_src,
    });

    mod.addIncludePath(upstream.path("./"));

    mod.addIncludePath(upstream.path("api/"));

    const s2n = b.addLibrary(.{
        .name = "s2n",
        .linkage = .static,
        .root_module = mod,
    });
    configureLib(s2n);

    switch (tls) {
        .aws_lc => {
            const aws_lc = try b.dependencyLazy("aws_lc", .{
                .target = target,
                .optimize = optimize,
            });
            const aws_lc_lib = aws_lc.artifact("crypto");
            configureLib(aws_lc_lib);
            mod.linkLibrary(aws_lc_lib);
            mod.linkLibrary(aws_lc.artifact("ssl"));
        },
        .openssl => {
            const openssl = try b.dependencyLazy("openssl", .{
                .target = target,
                .optimize = optimize,
            });
            const openssl_lib = openssl.artifact("crypto");
            configureLib(openssl_lib);
            mod.linkLibrary(openssl_lib);
            mod.linkLibrary(openssl.artifact("ssl"));
        },
        .platform => {
            log.warn("Support for OpenSSL 4.0 will be limited in the future https://github.com/aws/s2n-tls/issues/5783", .{});
            log.err(
                \\TODO: update to s2n v1.7.11 to get temporary OpenSSL 4.0 working"
            , .{});

            const sys_crypto = b.systemIntegrationOption(
                "crypto",
                .{},
            );
            const sys_ssl = b.systemIntegrationOption("ssl", .{});
            if (sys_crypto and sys_ssl) {
                mod.linkSystemLibrary("ssl", .{});
                mod.linkSystemLibrary("crypto", .{});
            } else {
                std.process.fatal("To use platform systems integration for crypto use `-Dcrypto=platform -fsys=crypto -fsys=ssl`", .{});
            }
        },
    }

    s2n.installHeader(upstream.path("api/s2n.h"), "s2n.h");

    b.installArtifact(s2n);

    const check = b.addLibrary(.{
        .name = "s2n",
        .linkage = .static,
        .root_module = mod,
    });
    const check_step = b.step(
        "check",
        "check s2n for compile errors",
    );
    check_step.dependOn(&check.step);

    const generate_module = b.step(
        "generate-module",
        "generate/update api/s2n.zig module to latest",
    );
    b.declareDependencyStep(generate_module, "translate_c");

    if (b.dependencyStep(
        generate_module,
        "translate_c",
        .{
            .target = target,
            .optimize = .debug,
        },
    )) |translate_c| blk: {
        _ = Dir.statFile(
            b.root().root_dir.handle,
            b.graph.io,
            "api/s2n.zig",
            .{ .follow_symlinks = false },
        ) catch |err| switch (err) {
            error.FileNotFound => {
                if (lazyImport(
                    b,
                    @This(),
                    "translate_c",
                )) |translate_build| {
                    const t: translate_build.Translator = .init(b, translate_c, .{
                        .c_source_file = upstream.path("api/s2n.h"),
                        .target = target,
                        .optimize = .debug,
                    });

                    const s2n_h = b.addUpdateSourceFiles();
                    s2n_h.addCopyFileToSource(
                        t.output_file,
                        "api/s2n.zig",
                    );
                    generate_module.dependOn(&s2n_h.step);
                    b.dependOnDirectoryContents(b.path("api/"));
                    break :blk;
                }
            },
            else => |e| {
                log.err("Error: {t}", .{e});
                std.process.exit(2);
            },
        };
        b.dependOnFileContents(b.path("api/s2n.zig"));
    }
    _ = b.addModule("s2n.h", .{
        .root_source_file = b.path("api/s2n.zig"),
        .target = target,
        .optimize = optimize,
    });
}

pub fn configureLib(lib: *Build.Step.Compile) void {
    lib.function_sections = true;
    lib.data_sections = true;
    lib.link_gc_sections = true;
    lib.compress_debug_sections = .zstd;
    lib.incremental = true;
    lib.pie = true;
    lib.use_new_linker = false;
}

const crypto_src: []const []const u8 = &.{
    "s2n_aead_cipher_aes_gcm.c",
    "s2n_aead_cipher_chacha20_poly1305.c",
    "s2n_cbc_cipher_3des.c",
    "s2n_cbc_cipher_aes.c",
    "s2n_certificate.c",
    "s2n_cipher.c",
    "s2n_composite_cipher_aes_sha.c",
    "s2n_crypto.c",
    "s2n_dhe.c",
    "s2n_ecc_evp.c",
    "s2n_evp_kem.c",
    "s2n_fips.c",
    "s2n_fips_rules.c",
    "s2n_hash.c",
    "s2n_hkdf.c",
    "s2n_hmac.c",
    "s2n_libcrypto.c",
    "s2n_locking.c",
    "s2n_mldsa.c",
    "s2n_openssl_x509.c",
    "s2n_pkey.c",
    "s2n_pkey_evp.c",
    "s2n_pq.c",
    "s2n_prf_libcrypto.c",
    "s2n_rsa_pss.c",
    "s2n_sequence.c",
    "s2n_stream_cipher_null.c",
    "s2n_stream_cipher_rc4.c",
    "s2n_tls13_keys.c",
};

const error_src: []const []const u8 = &.{
    "s2n_errno.c",
};

const stuffer_src: []const []const u8 = &.{
    "s2n_stuffer.c",
    "s2n_stuffer_base64.c",
    "s2n_stuffer_file.c",
    "s2n_stuffer_hex.c",
    "s2n_stuffer_network_order.c",
    "s2n_stuffer_pem.c",
    "s2n_stuffer_text.c",
};

const tls_src: []const []const u8 = &.{
    "s2n_aead.c",
    "s2n_alerts.c",
    "s2n_async_offload.c",
    "s2n_async_pkey.c",
    "s2n_auth_selection.c",
    "s2n_cbc.c",
    "s2n_certificate_keys.c",
    "s2n_change_cipher_spec.c",
    "s2n_cipher_preferences.c",
    "s2n_cipher_suites.c",
    "s2n_client_cert.c",
    "s2n_client_cert_verify.c",
    "s2n_client_finished.c",
    "s2n_client_hello.c",
    "s2n_client_hello_request.c",
    "s2n_client_key_exchange.c",
    "s2n_config.c",
    "s2n_connection.c",
    "s2n_connection_serialize.c",
    "s2n_crl.c",
    "s2n_crypto.c",
    "s2n_early_data.c",
    "s2n_early_data_io.c",
    "s2n_ecc_preferences.c",
    "s2n_encrypted_extensions.c",
    "s2n_establish_session.c",
    "s2n_fingerprint.c",
    "s2n_fingerprint_ja3.c",
    "s2n_fingerprint_ja4.c",
    "s2n_handshake.c",
    "s2n_handshake_hashes.c",
    "s2n_handshake_io.c",
    "s2n_handshake_transcript.c",
    "s2n_handshake_type.c",
    "s2n_kem.c",
    "s2n_kem_preferences.c",
    "s2n_kex.c",
    "s2n_key_log.c",
    "s2n_key_update.c",
    "s2n_ktls.c",
    "s2n_ktls_io.c",
    "s2n_next_protocol.c",
    "s2n_ocsp_stapling.c",
    "s2n_post_handshake.c",
    "s2n_prf.c",
    "s2n_protocol_preferences.c",
    "s2n_psk.c",
    "s2n_quic_support.c",
    "s2n_record_read.c",
    "s2n_record_read_aead.c",
    "s2n_record_read_cbc.c",
    "s2n_record_read_composite.c",
    "s2n_record_read_stream.c",
    "s2n_record_write.c",
    "s2n_recv.c",
    "s2n_renegotiate.c",
    "s2n_resume.c",
    "s2n_security_policies.c",
    "s2n_security_rules.c",
    "s2n_send.c",
    "s2n_server_cert.c",
    "s2n_server_cert_request.c",
    "s2n_server_done.c",
    "s2n_server_extensions.c",
    "s2n_server_finished.c",
    "s2n_server_hello.c",
    "s2n_server_hello_retry.c",
    "s2n_server_key_exchange.c",
    "s2n_server_new_session_ticket.c",
    "s2n_shutdown.c",
    "s2n_signature_algorithms.c",
    "s2n_signature_scheme.c",
    "s2n_supported_group_preferences.c",
    "s2n_tls.c",
    "s2n_tls13.c",
    "s2n_tls13_certificate_verify.c",
    "s2n_tls13_handshake.c",
    "s2n_tls13_key_schedule.c",
    "s2n_tls13_secrets.c",
    "s2n_x509_validator.c",
};

const tls_extensions_src: []const []const u8 = &.{
    "s2n_cert_authorities.c",
    "s2n_cert_status.c",
    "s2n_cert_status_response.c",
    "s2n_client_alpn.c",
    "s2n_client_cert_status_request.c",
    "s2n_client_cookie.c",
    "s2n_client_early_data_indication.c",
    "s2n_client_ems.c",
    "s2n_client_key_share.c",
    "s2n_client_max_frag_len.c",
    "s2n_client_pq_kem.c",
    "s2n_client_psk.c",
    "s2n_client_renegotiation_info.c",
    "s2n_client_sct_list.c",
    "s2n_client_server_name.c",
    "s2n_client_session_ticket.c",
    "s2n_client_signature_algorithms.c",
    "s2n_client_supported_groups.c",
    "s2n_client_supported_versions.c",
    "s2n_ec_point_format.c",
    "s2n_extension_list.c",
    "s2n_extension_type.c",
    "s2n_extension_type_lists.c",
    "s2n_key_share.c",
    "s2n_npn.c",
    "s2n_nst_early_data_indication.c",
    "s2n_psk_key_exchange_modes.c",
    "s2n_quic_transport_params.c",
    "s2n_server_alpn.c",
    "s2n_server_cert_status_request.c",
    "s2n_server_cookie.c",
    "s2n_server_early_data_indication.c",
    "s2n_server_ems.c",
    "s2n_server_key_share.c",
    "s2n_server_max_fragment_length.c",
    "s2n_server_psk.c",
    "s2n_server_renegotiation_info.c",
    "s2n_server_sct_list.c",
    "s2n_server_server_name.c",
    "s2n_server_session_ticket.c",
    "s2n_server_signature_algorithms.c",
    "s2n_server_supported_versions.c",
    "s2n_supported_versions.c",
};

const tls_policy_src: []const []const u8 = &.{
    "s2n_policy_defaults.c",
    "s2n_policy_writer.c",
};

const utils_src: []const []const u8 = &.{
    "s2n_array.c",
    "s2n_atomic.c",
    "s2n_blob.c",
    "s2n_ensure.c",
    "s2n_events.c",
    "s2n_init.c",
    "s2n_io.c",
    "s2n_map.c",
    "s2n_mem.c",
    "s2n_random.c",
    "s2n_rfc5952.c",
    "s2n_safety.c",
    "s2n_socket.c",
    "s2n_timer.c",
};

pub inline fn lazyImport(
    b: *std.Build,
    /// The build.zig struct of the package importing the dependency.
    /// When calling this function from the `build` function of a build.zig file's, you normally
    /// pass `@This()`.
    comptime asking_build_zig: type,
    comptime dep_name: []const u8,
) ?type {
    const build_runner = @import("root");
    const deps = build_runner.dependencies;

    if (asking_build_zig == build_runner.root) {
        inline for (deps.root_deps) |root_dep| {
            if (comptime std.mem.eql(u8, root_dep[0], dep_name)) {
                const pkg = @field(deps.packages, root_dep[1]);
                return lazyImportPkg(b, pkg, dep_name);
            }
        }
        @compileError("bad @dependencies source");
    }

    inline for (@typeInfo(deps.packages).@"struct".decl_names) |decl_name| {
        const pkg = @field(deps.packages, decl_name);
        if (@hasDecl(pkg, "build_zig") and
            pkg.build_zig == asking_build_zig)
        {
            inline for (pkg.deps) |d| {
                if (comptime std.mem.eql(u8, d[0], dep_name)) {
                    const dep_pkg = @field(deps.packages, d[1]);
                    return lazyImportPkg(b, dep_pkg, d[1]);
                }
            }
        }
    }
    @compileError("bad @dependencies source");
}

inline fn lazyImportPkg(
    b: *std.Build,
    comptime pkg: anytype,
    comptime pkg_hash: []const u8,
) ?type {
    // Presence of `available` field indicates laziness.
    const available = !@hasDecl(pkg, "available") or
        pkg.available;

    if (!available) {
        const interned_hash = b.graph.wip_configuration.addString(pkg_hash) catch @panic("OOM");
        b.graph.unlazy_deps.put(b.graph.arena, interned_hash, {}) catch @panic("OOM");

        return null;
    }

    return if (@hasDecl(pkg, "build_zig"))
        pkg.build_zig
    else
        @compileError("dependency " ++ pkg_hash ++ " does not have a build.zig");
}
