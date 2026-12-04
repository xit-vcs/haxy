const std = @import("std");
const builtin = @import("builtin");
const hx = @import("haxy");
const xit = hx.xit;
const evt = hx.event;
const fork = hx.fork;
const pch = hx.pch;
const rp = xit.repo;
const rf = xit.ref;
const hash = xit.hash;
const net = xit.net;

test "fetch small" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    try testFetch(.xit, .{ .wire = .http }, .sha1, 3001, io, allocator);
    try testFetch(.xit, .{ .wire = .http }, .sha256, 3003, io, allocator);
    try testFetch(.xit, .{ .wire = .ssh }, .sha1, 3005, io, allocator);
    try testFetch(.xit, .{ .wire = .ssh }, .sha256, 3007, io, allocator);
}

test "push small" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    try testPush(.xit, .{ .wire = .ssh }, .sha1, 3101, io, allocator);
    try testPush(.xit, .{ .wire = .ssh }, .sha256, 3103, io, allocator);
}

test "push creates missing repo under serve" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    try testPushCreatesMissingRepo(.xit, .{ .wire = .ssh }, .sha1, 3201, io, allocator);
    try testPushCreatesMissingRepo(.xit, .{ .wire = .ssh }, .sha256, 3203, io, allocator);
}

test "push events" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    try testPushEvents(.xit, .{ .wire = .ssh }, .sha1, 3301, io, allocator);
    try testPushEvents(.xit, .{ .wire = .ssh }, .sha256, 3303, io, allocator);
}

test "clone small" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    try testClone(.xit, .{ .wire = .http }, false, .sha1, 3401, io, allocator);
    try testClone(.xit, .{ .wire = .http }, false, .sha256, 3403, io, allocator);
    try testClone(.xit, .{ .wire = .ssh }, false, .sha1, 3405, io, allocator);
    try testClone(.xit, .{ .wire = .ssh }, false, .sha256, 3407, io, allocator);
}

test "clone small subprocess" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    try testClone(.git, .{ .wire = .http }, true, .sha1, 3501, io, allocator);
    try testClone(.git, .{ .wire = .http }, true, .sha256, 3503, io, allocator);
    try testClone(.git, .{ .wire = .ssh }, true, .sha1, 3505, io, allocator);
    try testClone(.git, .{ .wire = .ssh }, true, .sha256, 3507, io, allocator);
}

test "fetch large subprocess" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    try testFetchLarge(.git, .{ .wire = .http }, true, .sha1, 3601, io, allocator);
    try testFetchLarge(.git, .{ .wire = .http }, true, .sha256, 3603, io, allocator);
    try testFetchLarge(.git, .{ .wire = .ssh }, true, .sha1, 3605, io, allocator);
    try testFetchLarge(.git, .{ .wire = .ssh }, true, .sha256, 3607, io, allocator);
}

test "push large subprocess" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    try testPushLarge(.git, .{ .wire = .ssh }, true, .sha1, 3701, io, allocator);
    try testPushLarge(.git, .{ .wire = .ssh }, true, .sha256, 3703, io, allocator);
}

test "push fork" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    try testPushFork(.sha1, 3801, io, allocator);
    try testPushFork(.sha256, 3803, io, allocator);
}

test "push clears undo history" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    try testPushClearUndo(.sha1, 3901, io, allocator);
    try testPushClearUndo(.sha256, 3903, io, allocator);
}

test "raw file HEAD, Range, and ETag" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const port: u16 = 3951;

    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const temp_path = try temp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(temp_path);

    var server_process = try runServer(io, allocator, temp_path, port);
    defer _ = server_process.kill(io);

    const server_path = (try repoOnDiskPath(io, allocator, temp_path, "testrepo", true)).?;
    defer allocator.free(server_path);
    var server_repo = try rp.Repo(.xit, .{ .hash = .sha1, .is_test = true }).init(io, allocator, .{ .bare = true, .path = server_path });
    defer server_repo.deinit(io, allocator);

    const content = try allocator.alloc(u8, 120_000);
    defer allocator.free(content);
    var prng = std.Random.DefaultPrng.init(99);
    prng.random().bytes(content);
    _ = try commitServer(&server_repo, io, allocator, .{ .files = &.{.{ .path = "data.bin", .content = content }} }, .{ .message = "add data" });

    var client: std.http.Client = .{ .io = io, .allocator = allocator };
    defer client.deinit();
    const uri = try std.Uri.parse(std.fmt.comptimePrint("http://127.0.0.1:{}/admin:testrepo/raw/branch:master/path:data.bin", .{port}));

    // HEAD returns full content-length + ETag with no body
    var etag_buf: [128]u8 = undefined;
    var etag: []const u8 = "";
    {
        var req = try client.request(.HEAD, uri, .{});
        defer req.deinit();
        try req.sendBodiless();
        var redirect_buf: [1024]u8 = undefined;
        var res = try req.receiveHead(&redirect_buf);
        try std.testing.expectEqual(std.http.Status.ok, res.head.status);
        try std.testing.expectEqual(@as(?u64, content.len), res.head.content_length);
        var it = res.head.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "etag")) {
                @memcpy(etag_buf[0..h.value.len], h.value);
                etag = etag_buf[0..h.value.len];
            }
        }
        try std.testing.expect(etag.len > 2);
    }

    // a resumed download gets the rest of the file
    var partial: std.Io.Writer.Allocating = .init(allocator);
    defer partial.deinit();
    const partial_res = try client.fetch(.{
        .location = .{ .uri = uri },
        .extra_headers = &.{
            .{ .name = "range", .value = "bytes=50000-" },
            .{ .name = "if-range", .value = etag },
        },
        .response_writer = &partial.writer,
    });
    try std.testing.expectEqual(std.http.Status.partial_content, partial_res.status);
    try std.testing.expectEqualSlices(u8, content[50000..], partial.written());

    // matching If-None-Match returns 304
    const not_mod = try client.fetch(.{ .location = .{ .uri = uri }, .extra_headers = &.{.{ .name = "if-none-match", .value = etag }} });
    try std.testing.expectEqual(std.http.Status.not_modified, not_mod.status);
}

fn runServer(
    io: std.Io,
    allocator: std.mem.Allocator,
    temp_path: []const u8,
    comptime port: u16,
) !std.process.Child {
    {
        const priv_key_path = try std.Io.Dir.path.join(allocator, &.{ temp_path, "key" });
        defer allocator.free(priv_key_path);
        const priv_key_file = try std.Io.Dir.cwd().createFile(io, priv_key_path, .{});
        defer priv_key_file.close(io);
        try priv_key_file.writeStreamingAll(io,
            \\-----BEGIN OPENSSH PRIVATE KEY-----
            \\b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW
            \\QyNTUxOQAAACCniLPJiaooAWecvOCeAjoJwCSeWxzysvpTNkpYjF22JgAAAJA+7hikPu4Y
            \\pAAAAAtzc2gtZWQyNTUxOQAAACCniLPJiaooAWecvOCeAjoJwCSeWxzysvpTNkpYjF22Jg
            \\AAAEDVlopOMnKt/7by/IA8VZvQXUS/O6VLkixOqnnahUdPCKeIs8mJqigBZ5y84J4COgnA
            \\JJ5bHPKy+lM2SliMXbYmAAAAC3JhZGFyQHJvYXJrAQI=
            \\-----END OPENSSH PRIVATE KEY-----
            \\
        );
        if (.windows != builtin.target.os.tag) {
            try priv_key_file.setPermissions(io, @fromBackingInt(@intCast(0o600)));
        }
    }

    if (builtin.target.os.tag == .windows) {
        // openssh needs an acl granting access only to the current user.
        // use cwd so the temp path doesn't need powershell quoting.
        var permissions_process = try std.process.spawn(io, .{
            .argv = &.{
                "powershell.exe", "-NoProfile", "-NonInteractive", "-Command",
                \\$ErrorActionPreference = 'Stop'
                \\$user = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
                \\$acl = [System.Security.AccessControl.FileSecurity]::new()
                \\$acl.SetOwner($user)
                \\$acl.SetAccessRuleProtection($true, $false)
                \\$rule = [System.Security.AccessControl.FileSystemAccessRule]::new($user, 'FullControl', 'Allow')
                \\$acl.AddAccessRule($rule)
                \\Set-Acl -LiteralPath .\key -AclObject $acl
                ,
            },
            .cwd = .{ .path = temp_path },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .inherit,
        });
        defer permissions_process.kill(io);
        const term = try permissions_process.wait(io);
        if (term != .exited or term.exited != 0) return error.SshKeyPermissionsFailed;
    }

    // seed the admin event store so the server can resolve <owner>/<repo> paths
    // and authenticate pushes from the dev key above
    try setupAdmin(io, allocator, temp_path);

    const cwd_path = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd_path);
    const haxy_path = try std.Io.Dir.path.join(allocator, &.{ cwd_path, "zig-out/bin/haxy" });
    defer allocator.free(haxy_path);

    const web_listen_arg = std.fmt.comptimePrint("127.0.0.1:{}", .{port});
    const ssh_listen_arg = std.fmt.comptimePrint("127.0.0.1:{}", .{port + 1});

    const process = try std.process.spawn(io, .{
        .argv = &.{ haxy_path, "serve", "--web-listen", web_listen_arg, "--ssh-listen", ssh_listen_arg, "--data-dir", temp_path },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });

    const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
    for (0..50) |_| {
        const stream = address.connect(io, .{ .mode = .stream }) catch {
            try std.Io.sleep(io, .fromMilliseconds(100), .real);
            continue;
        };
        stream.close(io);
        break;
    }

    return process;
}

fn testFetch(
    comptime repo_kind: rp.RepoKind,
    comptime transport_def: net.TransportDefinition,
    comptime hash_kind: hash.HashKind,
    comptime port: u16,
    io: std.Io,
    allocator: std.mem.Allocator,
) !void {
    // create the temp dir
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const temp_path = try temp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(temp_path);

    // init server
    var server_process = try runServer(io, allocator, temp_path, port);
    defer _ = server_process.kill(io);

    // register the repo under admin and locate its on-disk directory
    const server_path = (try repoOnDiskPath(io, allocator, temp_path, "testrepo", true)).?;
    defer allocator.free(server_path);

    var server_repo = try rp.Repo(.xit, .{ .hash = hash_kind, .is_test = true }).init(io, allocator, .{ .bare = true, .path = server_path });
    defer server_repo.deinit(io, allocator);

    // make a commit
    const commit1 = try commitServer(&server_repo, io, allocator, .{ .files = &.{.{ .path = "hello.txt", .content = "hello, world!" }} }, .{ .message = "let there be light" });

    // export server repo
    {
        const export_file = try server_repo.core.repo_dir.createFile(io, "git-daemon-export-ok", .{});
        defer export_file.close(io);

        try server_repo.addConfig(io, allocator, .{ .name = "uploadpack.allowAnySHA1InWant", .value = "true" });
    }

    // add a tag
    _ = try server_repo.addTag(io, allocator, .{ .name = "1.0.0", .message = "hi" });

    const client_path = try std.Io.Dir.path.join(allocator, &.{ temp_path, "client" });
    defer allocator.free(client_path);

    var client_repo = try rp.Repo(repo_kind, .{ .hash = hash_kind, .is_test = true }).init(io, allocator, .{ .path = client_path });
    defer client_repo.deinit(io, allocator);

    // add remote
    {
        const remote_url = try remoteUrl(transport_def, allocator, "testrepo", port);
        defer allocator.free(remote_url);

        try client_repo.addRemote(io, allocator, .{ .name = "origin", .value = remote_url });
        try client_repo.addConfig(io, allocator, .{ .name = "branch.master.remote", .value = "origin" });
    }

    // create refspec with oid as a test
    const oid_refspec = try allocator.print("+{s}:refs/heads/foo", .{&commit1});
    defer allocator.free(oid_refspec);

    const refspecs = &.{
        "+refs/heads/master:refs/heads/master",
        oid_refspec,
    };

    const is_ssh = switch (transport_def) {
        .file => false,
        .wire => |wire_kind| .ssh == wire_kind,
    };
    const ssh_cmd_maybe = try sshCommand(is_ssh, allocator, temp_path, port);
    defer if (ssh_cmd_maybe) |ssh_cmd| allocator.free(ssh_cmd);

    try client_repo.fetch(
        io,
        allocator,
        "origin",
        .{ .refspecs = refspecs, .wire = .{ .ssh = .{
            .command = ssh_cmd_maybe,
        } } },
    );

    // update the working dir
    try client_repo.restore(io, allocator, ".");

    // make sure fetch was successful
    {
        const hello_txt = try temp.dir.openFile(io, "client/hello.txt", .{});
        defer hello_txt.close(io);

        try std.testing.expect(null != try client_repo.readRef(io, .{ .kind = .tag, .name = "1.0.0" }));
        try std.testing.expect(null != try client_repo.readRef(io, .{ .kind = .head, .name = "foo" }));

        const oid_master = (try client_repo.readRef(io, .{ .kind = .head, .name = "master" })).?;
        try std.testing.expectEqualStrings(&commit1, &oid_master);
    }

    // make another commit
    const commit2 = try commitServer(&server_repo, io, allocator, .{ .files = &.{.{ .path = "goodbye.txt", .content = "goodbye, world!" }} }, .{ .message = "goodbye" });

    try client_repo.fetch(
        io,
        allocator,
        "origin",
        .{ .refspecs = refspecs, .wire = .{ .ssh = .{
            .command = ssh_cmd_maybe,
        } } },
    );

    // update the working dir
    try client_repo.restore(io, allocator, ".");

    // make sure fetch was successful
    {
        const goodbye_txt = try temp.dir.openFile(io, "client/goodbye.txt", .{});
        defer goodbye_txt.close(io);

        const oid_master = (try client_repo.readRef(io, .{ .kind = .head, .name = "master" })).?;
        try std.testing.expectEqualStrings(&commit2, &oid_master);
    }
}

fn testPush(
    comptime repo_kind: rp.RepoKind,
    comptime transport_def: net.TransportDefinition,
    comptime hash_kind: hash.HashKind,
    comptime port: u16,
    io: std.Io,
    allocator: std.mem.Allocator,
) !void {
    // create the temp dir
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const temp_path = try temp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(temp_path);

    // init server
    var server_process = try runServer(io, allocator, temp_path, port);
    defer _ = server_process.kill(io);

    // register the repo under admin and locate its on-disk directory
    const server_path = (try repoOnDiskPath(io, allocator, temp_path, "testrepo", true)).?;
    defer allocator.free(server_path);

    var server_repo = try rp.Repo(.xit, .{ .hash = hash_kind, .is_test = true }).init(io, allocator, .{ .bare = true, .path = server_path });
    defer server_repo.deinit(io, allocator);

    // add config
    try server_repo.addConfig(io, allocator, .{ .name = "http.receivepack", .value = "true" });

    // export server repo
    {
        const export_file = try server_repo.core.repo_dir.createFile(io, "git-daemon-export-ok", .{});
        defer export_file.close(io);
    }

    const client_path = try std.Io.Dir.path.join(allocator, &.{ temp_path, "client" });
    defer allocator.free(client_path);

    var client_repo = try rp.Repo(repo_kind, .{ .hash = hash_kind, .is_test = true }).init(io, allocator, .{ .path = client_path });
    defer client_repo.deinit(io, allocator);

    // make a commit
    const commit1 = blk: {
        const hello_txt = try client_repo.core.work_dir.createFile(io, "hello.txt", .{ .truncate = true });
        defer hello_txt.close(io);
        try hello_txt.writeStreamingAll(io, "hello, world!");
        try client_repo.add(io, allocator, &.{"hello.txt"});
        break :blk try client_repo.commit(io, allocator, .{ .message = "let there be light" });
    };

    // add a tag
    _ = try client_repo.addTag(io, allocator, .{ .name = "1.0.0", .message = "hi" });

    // add remote
    {
        const remote_url = try remoteUrl(transport_def, allocator, "testrepo", port);
        defer allocator.free(remote_url);

        try client_repo.addRemote(io, allocator, .{ .name = "origin", .value = remote_url });
        try client_repo.addConfig(io, allocator, .{ .name = "branch.master.remote", .value = "origin" });
    }

    const refspecs = &.{
        "refs/tags/1.0.0:refs/tags/1.0.0",
    };

    const is_ssh = switch (transport_def) {
        .file => false,
        .wire => |wire_kind| .ssh == wire_kind,
    };
    const ssh_cmd_maybe = try sshCommand(is_ssh, allocator, temp_path, port);
    defer if (ssh_cmd_maybe) |ssh_cmd| allocator.free(ssh_cmd);

    try client_repo.push(
        io,
        allocator,
        "origin",
        "master",
        false,
        .{ .refspecs = refspecs, .wire = .{ .ssh = .{
            .command = ssh_cmd_maybe,
        } } },
    );

    // make sure push was successful
    {
        try std.testing.expect(null != try server_repo.readRef(io, .{ .kind = .tag, .name = "1.0.0" }));

        const oid_master = (try server_repo.readRef(io, .{ .kind = .head, .name = "master" })).?;
        try std.testing.expectEqualStrings(&commit1, &oid_master);
    }

    // make a commit on the server
    _ = try commitServer(&server_repo, io, allocator, .{ .files = &.{.{ .path = "hello.txt", .content = "hello, world from the server!" }} }, .{ .message = "new commit from the server" });

    // make another commit, with a file long enough that the server stores it
    // in a segment
    const commit2 = blk: {
        var goodbye: [200_000]u8 = undefined;
        var prng = std.Random.DefaultPrng.init(0);
        prng.random().bytes(&goodbye);
        const goodbye_txt = try client_repo.core.work_dir.createFile(io, "goodbye.txt", .{ .truncate = true });
        defer goodbye_txt.close(io);
        try goodbye_txt.writeStreamingAll(io, &goodbye);
        try client_repo.add(io, allocator, &.{"goodbye.txt"});
        break :blk try client_repo.commit(io, allocator, .{ .message = "goodbye" });
    };

    // can't push because server has commit not found locally
    try std.testing.expectError(error.RemoteRefContainsCommitsNotFoundLocally, client_repo.push(
        io,
        allocator,
        "origin",
        "master",
        false,
        .{ .wire = .{ .ssh = .{
            .command = ssh_cmd_maybe,
        } } },
    ));

    // make a commit on the server with no parents, thus creating an incompatible git history
    _ = try commitServer(&server_repo, io, allocator, .{ .files = &.{.{ .path = "hello.txt", .content = "hello, world from the server again!" }} }, .{ .message = "new git history on the server", .parent_oids = &.{} });

    // can't push because commit doesn't exist locally
    try std.testing.expectError(error.RemoteRefContainsCommitsNotFoundLocally, client_repo.push(
        io,
        allocator,
        "origin",
        "master",
        false,
        .{ .wire = .{ .ssh = .{
            .command = ssh_cmd_maybe,
        } } },
    ));

    // retrieve the commit object
    try client_repo.fetch(
        io,
        allocator,
        "origin",
        .{ .wire = .{ .ssh = .{
            .command = ssh_cmd_maybe,
        } } },
    );

    // can't push because server's history is incompatible
    try std.testing.expectError(error.RemoteRefContainsIncompatibleHistory, client_repo.push(
        io,
        allocator,
        "origin",
        "master",
        false,
        .{ .wire = .{ .ssh = .{
            .command = ssh_cmd_maybe,
        } } },
    ));

    // test denyNonFastForwards
    {
        // set denyNonFastForwards on server
        try server_repo.addConfig(io, allocator, .{ .name = "receive.denynonfastforwards", .value = "true" });

        // save the server's current master ref
        const oid_before_denied_push = (try server_repo.readRef(io, .{ .kind = .head, .name = "master" })).?;
        const db_size_before_denied_push = try server_repo.core.db_file.length(io);

        // force push should be rejected by server due to denyNonFastForwards
        try std.testing.expectError(error.RemoteRejectedRef, client_repo.push(
            io,
            allocator,
            "origin",
            "master",
            true,
            .{ .wire = .{ .ssh = .{
                .command = ssh_cmd_maybe,
            } } },
        ));

        // verify the server ref was not updated (push was denied)
        {
            const oid_master = (try server_repo.readRef(io, .{ .kind = .head, .name = "master" })).?;
            try std.testing.expectEqualStrings(&oid_before_denied_push, &oid_master);
        }

        // the server gives back what the denied push's pack stored, in the
        // database and in the segments
        try std.testing.expectEqual(db_size_before_denied_push, try server_repo.core.db_file.length(io));
        try std.testing.expectError(error.FileNotFound, server_repo.core.repo_dir.access(io, "segments/0", .{}));

        // remove denyNonFastForwards from server
        try server_repo.removeConfig(io, allocator, .{ .name = "receive.denynonfastforwards" });
    }

    // force push
    try client_repo.push(
        io,
        allocator,
        "origin",
        "master",
        true,
        .{ .wire = .{ .ssh = .{
            .command = ssh_cmd_maybe,
        } } },
    );

    // make sure push was successful
    {
        const oid_master = (try server_repo.readRef(io, .{ .kind = .head, .name = "master" })).?;
        try std.testing.expectEqualStrings(&commit2, &oid_master);
        try server_repo.core.repo_dir.access(io, "segments/0", .{});
    }

    // remove the remote tag
    try client_repo.push(
        io,
        allocator,
        "origin",
        ":refs/tags/1.0.0",
        false,
        .{ .wire = .{ .ssh = .{
            .command = ssh_cmd_maybe,
        } } },
    );

    // make sure push was successful
    try std.testing.expect(null == try server_repo.readRef(io, .{ .kind = .tag, .name = "1.0.0" }));
}

fn testPushFork(
    comptime hash_kind: hash.HashKind,
    comptime port: u16,
    io: std.Io,
    allocator: std.mem.Allocator,
) !void {
    const repo_opts: rp.RepoOpts(.xit) = .{ .hash = hash_kind };

    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const temp_path = try temp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(temp_path);

    var server_process = try runServer(io, allocator, temp_path, port);
    defer _ = server_process.kill(io);

    const target_path = (try repoOnDiskPath(io, allocator, temp_path, "target", true)).?;
    defer allocator.free(target_path);
    const base_oid = blk: {
        var target_repo = try rp.Repo(.xit, repo_opts).init(io, allocator, .{ .bare = true, .path = target_path });
        defer target_repo.deinit(io, allocator);
        // the large file has more than one chunk, so the fork copies a segment
        break :blk try commitServer(&target_repo, io, allocator, .{ .files = &.{ .{ .path = "main.txt", .content = "base contents\n" }, .{ .path = "large.bin", .content = &@as([70000]u8, @splat('x')) } } }, .{ .author = "admin <admin@example.test>", .message = "initial code" });
    };

    const other_path = (try repoOnDiskPath(io, allocator, temp_path, "other", true)).?;
    defer allocator.free(other_path);

    const admin_path = try std.Io.Dir.path.join(allocator, &.{ temp_path, "admin" });
    defer allocator.free(admin_path);
    const users_path = try std.Io.Dir.path.join(allocator, &.{ temp_path, "users" });
    defer allocator.free(users_path);

    var prng = std.Random.DefaultPrng.init(std.testing.random_seed);
    const fork_id = evt.EventWithId.randomId(prng.random());
    const fork_id_hex = std.fmt.bytesToHex(fork_id, .lower);
    var user_id: [evt.event_id_size]u8 = undefined;
    var repo_id: [evt.event_id_size]u8 = undefined;
    const draft_path = blk: {
        var admin = try rp.Repo(.xit, evt.admin_repo_opts).open(io, allocator, .{ .path = admin_path });
        defer admin.deinit(io, allocator);
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const moment = try evt.currentMoment(evt.admin_repo_opts, &admin);
        const target = (try evt.readRepoByOwnerAndName(io, allocator, &arena, moment, users_path, "admin", "target", null)) orelse return error.NotFound;
        repo_id = target.event_id;
        user_id = try evt.parseEventId(&target.repo.event.user_id);
        // patches are off on a new repo
        try evt.updateRepo(io, allocator, users_path, &user_id, .{ .name = "admin", .email = "admin@example.test" }, "target", "target", target.repo.event.description, target.repo.event.read_access, .read, .read, .read);
        var user_repo = (try evt.openUserRepo(io, allocator, users_path, &user_id)) orelse return error.NotFound;
        defer user_repo.deinit(io, allocator);
        break :blk try fork.create(.{}, io, allocator, users_path, .{
            .id = fork_id_hex,
            .user_id = user_id,
            .repo_id = repo_id,
            .repo_user_id = user_id,
            .repo_name = "target",
            .title = "add a feature",
            .description = "a draft patch",
            .labels = "enhancement",
            .target_branch = "master",
            .author = .{ .name = "admin", .email = "admin@example.test" },
            .timestamp = 1,
        });
    };
    defer allocator.free(draft_path);

    const client_path = try std.Io.Dir.path.join(allocator, &.{ temp_path, "client" });
    defer allocator.free(client_path);
    const ssh_cmd = (try sshCommand(true, allocator, temp_path, port)).?;
    defer allocator.free(ssh_cmd);
    var client = try rp.Repo(.xit, .{ .hash = hash_kind, .is_test = true }).clone(
        io,
        allocator,
        "git@localhost:admin:target",
        client_path,
        client_path,
        null,
        .{ .transport = .{ .wire = .{ .ssh = .{ .command = ssh_cmd } } } },
    );
    defer client.deinit(io, allocator);

    const source_oid = blk: {
        const file = try client.core.work_dir.createFile(io, "feature.txt", .{ .truncate = true });
        defer file.close(io);
        try file.writeStreamingAll(io, "fork contents\n");
        try client.add(io, allocator, &.{"feature.txt"});
        break :blk try client.commit(io, allocator, .{ .message = "add feature" });
    };

    const remote_url = try allocator.print("git@localhost:admin:target+{s}", .{&fork_id_hex});
    defer allocator.free(remote_url);
    try client.addRemote(io, allocator, .{ .name = "patch", .value = remote_url });
    try client.push(io, allocator, "patch", "master:patch", false, .{ .wire = .{ .ssh = .{ .command = ssh_cmd } } });

    var first_revision_id: [evt.event_id_size]u8 = undefined;
    {
        var draft = try rp.Repo(.xit, repo_opts).open(io, allocator, .{ .path = draft_path });
        defer draft.deinit(io, allocator);
        try std.testing.expect(try draft.isBare(io, allocator));
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const moment = try evt.currentMoment(repo_opts, &draft);
        const patch = (try evt.Patch.readById(evt.EventDB(hash_kind), hash_kind, moment, &arena, &fork_id)) orelse return error.NotFound;
        try std.testing.expect(!patch.removed);
        try std.testing.expectEqualStrings(&source_oid, &(try draft.readRef(io, fork.ref) orelse return error.NotFound));
        const selected = patch.event.revision orelse return error.NotFound;
        try std.testing.expectEqualStrings("master", patch.event.target_branch);
        try std.testing.expectEqualStrings(&source_oid, selected.source_oid);
        try std.testing.expectEqual(@as(?u64, 1), selected.commit_count);
        first_revision_id = try evt.parseEventId(&selected.id);
        const revision = (try evt.PatchRev.readById(evt.EventDB(hash_kind), hash_kind, moment, &arena, &first_revision_id)) orelse return error.NotFound;
        try std.testing.expectEqualStrings(&source_oid, revision.event.source_oid);
    }

    //
    // publish, then push another revision
    //

    {
        var admin = try rp.Repo(.xit, evt.admin_repo_opts).open(io, allocator, .{ .path = admin_path });
        defer admin.deinit(io, allocator);
        var user_repo = (try evt.openUserRepo(io, allocator, users_path, &user_id)) orelse return error.NotFound;
        defer user_repo.deinit(io, allocator);
        var target = try rp.Repo(.xit, repo_opts).open(io, allocator, .{ .path = target_path });
        defer target.deinit(io, allocator);
        // pushing a draft does not create haxy state or a mergeability cache
        try std.testing.expectError(error.NotFound, evt.currentMoment(repo_opts, &target));
        try std.testing.expectEqual(null, try (try target.core.latestMoment()).getCursor(hash.hashInt(hash_kind, evt.Patch.patch_id_to_mergeability_key)));
        try target.addBranch(io, .{ .name = "feature" });
        try pch.publish(repo_opts, io, allocator, .{ .users_path = users_path }, &admin, &target, .{
            .id = fork_id_hex,
            .user_id = user_id,
            .repo_id = repo_id,
            .author = .{ .name = "admin", .email = "admin@example.test" },
            .timestamp = 2,
        });
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const moment = try evt.currentMoment(repo_opts, &target);
        const patch = (try evt.Patch.readById(evt.EventDB(hash_kind), hash_kind, moment, &arena, &fork_id)) orelse return error.NotFound;
        try evt.Patch.update(.{ .server = .{ .users_path = users_path } }, .xit, repo_opts, io, allocator, &target, &fork_id, .{ .fields = .{
            .title = "edited feature",
            .description = patch.event.description,
            .labels = patch.event.labels,
            .target_branch = "feature",
        } }, .{ .name = "admin", .email = "admin@example.test" });
    }

    const feature_remote_url = try allocator.print("git@localhost:admin:target+{s}", .{&fork_id_hex});
    defer allocator.free(feature_remote_url);
    try client.addRemote(io, allocator, .{ .name = "patch-to-feature", .value = feature_remote_url });

    const second_source_oid = blk: {
        const file = try client.core.work_dir.createFile(io, "feature.txt", .{ .truncate = true });
        defer file.close(io);
        try file.writeStreamingAll(io, "updated fork contents\n");
        try client.add(io, allocator, &.{"feature.txt"});
        break :blk try client.commit(io, allocator, .{ .message = "revise feature" });
    };
    try client.push(io, allocator, "patch-to-feature", "master:patch", false, .{ .wire = .{ .ssh = .{ .command = ssh_cmd } } });

    var second_revision_id: [evt.event_id_size]u8 = undefined;
    var second_patch_oid: [hash.hexLen(hash_kind)]u8 = undefined;
    {
        var draft = try rp.Repo(.xit, repo_opts).open(io, allocator, .{ .path = draft_path });
        defer draft.deinit(io, allocator);
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const moment = try evt.currentMoment(repo_opts, &draft);
        const patch = (try evt.Patch.readById(evt.EventDB(hash_kind), hash_kind, moment, &arena, &fork_id)) orelse return error.NotFound;
        try std.testing.expect(patch.removed);
        const newest = (try evt.PatchRev.readNewest(evt.EventDB(hash_kind), hash_kind, moment, &arena)) orelse return error.NotFound;
        second_revision_id = newest.id;
        @memcpy(&second_patch_oid, newest.record.patch_oid);
        try std.testing.expect(!std.mem.eql(u8, &first_revision_id, &second_revision_id));
        try std.testing.expectEqualStrings(&second_source_oid, newest.record.event.source_oid);
        try std.testing.expectEqualStrings("edited feature", newest.record.event.message);
    }
    {
        var target = try rp.Repo(.xit, repo_opts).open(io, allocator, .{ .path = target_path });
        defer target.deinit(io, allocator);
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const moment = try evt.currentMoment(repo_opts, &target);
        const patch = (try evt.Patch.readById(evt.EventDB(hash_kind), hash_kind, moment, &arena, &fork_id)) orelse return error.NotFound;
        try std.testing.expectEqualStrings("edited feature", patch.event.title);
        const selected = patch.event.revision orelse return error.NotFound;
        try std.testing.expectEqualStrings(&std.fmt.bytesToHex(second_revision_id, .lower), &selected.id);
        try std.testing.expectEqualStrings(&second_source_oid, selected.source_oid);
        try std.testing.expectEqual(@as(?u64, 2), selected.commit_count);
        try std.testing.expectEqualStrings("feature", patch.event.target_branch);
    }

    //
    // reject extra refs without applying the patch update
    //

    const third_source_oid = blk: {
        const file = try client.core.work_dir.createFile(io, "feature.txt", .{ .truncate = true });
        defer file.close(io);
        try file.writeStreamingAll(io, "rejected fork contents\n");
        try client.add(io, allocator, &.{"feature.txt"});
        break :blk try client.commit(io, allocator, .{ .message = "rejected revision" });
    };
    const extra_ref_rejected = if (client.push(io, allocator, "patch-to-feature", "master:patch", false, .{
        .refspecs = &.{"refs/heads/master:refs/heads/extra"},
        .wire = .{ .ssh = .{ .command = ssh_cmd } },
    })) |_| false else |_| true;
    try std.testing.expect(extra_ref_rejected);
    {
        var draft = try rp.Repo(.xit, repo_opts).open(io, allocator, .{ .path = draft_path });
        defer draft.deinit(io, allocator);
        try std.testing.expectEqualStrings(&second_source_oid, &(try draft.readRef(io, fork.ref) orelse return error.NotFound));
        try std.testing.expectEqual(null, try draft.readRef(io, .{ .kind = .head, .name = "extra" }));
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const moment = try evt.currentMoment(repo_opts, &draft);
        const newest = (try evt.PatchRev.readNewest(evt.EventDB(hash_kind), hash_kind, moment, &arena)) orelse return error.NotFound;
        try std.testing.expectEqualSlices(u8, &second_revision_id, &newest.id);
    }

    //
    // a removed target patch stays removed after another push
    //

    {
        var target = try rp.Repo(.xit, repo_opts).open(io, allocator, .{ .path = target_path });
        defer target.deinit(io, allocator);
        try evt.remove(.{ .server = .{ .users_path = users_path } }, .repo, .xit, repo_opts, io, allocator, &target, &fork_id, .patch, .{ .name = "admin", .email = "admin@example.test" });
    }
    try client.push(io, allocator, "patch-to-feature", "master:patch", false, .{ .wire = .{ .ssh = .{ .command = ssh_cmd } } });
    {
        var target = try rp.Repo(.xit, repo_opts).open(io, allocator, .{ .path = target_path });
        defer target.deinit(io, allocator);
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const moment = try evt.currentMoment(repo_opts, &target);
        const patch = (try evt.Patch.readById(evt.EventDB(hash_kind), hash_kind, moment, &arena, &fork_id)) orelse return error.NotFound;
        try std.testing.expect(patch.removed);
    }

    //
    // restore the patch, merge a descendant of its source oid, and push the merge
    //

    {
        var target = try rp.Repo(.xit, repo_opts).open(io, allocator, .{ .path = target_path });
        defer target.deinit(io, allocator);
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const moment = try evt.currentMoment(repo_opts, &target);
        const removed = (try evt.Patch.readById(evt.EventDB(hash_kind), hash_kind, moment, &arena, &fork_id)) orelse return error.NotFound;
        try evt.consume(.{ .server = .{ .users_path = users_path } }, .repo, .xit, repo_opts, io, allocator, &target, evt.events_ref, &.{.{
            .id = fork_id_hex,
            .timestamp = 4,
            .author = .{ .name = "admin", .email = "admin@example.test" },
            .event = .{ .patch = removed.event },
        }});
    }
    const merge_parents = [_][hash.hexLen(hash_kind)]u8{ base_oid, third_source_oid };
    const merge_oid = try client.commit(io, allocator, .{ .message = "merge patch", .parent_oids = &merge_parents });
    // later commits in the push must not be mistaken for the merge itself
    _ = try client.commit(io, allocator, .{ .message = "after merge", .allow_empty = true });
    try client.push(io, allocator, "origin", "master:feature", false, .{ .wire = .{ .ssh = .{ .command = ssh_cmd } } });
    {
        var target = try rp.Repo(.xit, repo_opts).open(io, allocator, .{ .path = target_path });
        defer target.deinit(io, allocator);
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const moment = try evt.currentMoment(repo_opts, &target);
        const patch = (try evt.Patch.readById(evt.EventDB(hash_kind), hash_kind, moment, &arena, &fork_id)) orelse return error.NotFound;
        try std.testing.expectEqual(.merged, patch.event.status.kind());
        const merged_status = switch (patch.event.status) {
            .merged => |value| value,
            else => return error.InvalidPatch,
        };
        try std.testing.expectEqual(.source, merged_status.revision);
        const result_id = try evt.parseEventId(&merged_status.patchrev_id);
        const result = (try evt.PatchRev.readById(evt.EventDB(hash_kind), hash_kind, moment, &arena, &result_id)) orelse return error.NotFound;
        try std.testing.expectEqualStrings(&base_oid, result.event.base_oid);
        try std.testing.expectEqualStrings(&merge_oid, result.event.source_oid);
        const imported = (try evt.PatchRev.readById(evt.EventDB(hash_kind), hash_kind, moment, &arena, &second_revision_id)) orelse return error.NotFound;
        try std.testing.expectEqualStrings(&second_patch_oid, imported.patch_oid);
    }

    const other_url = try allocator.print("git@localhost:admin:other+{s}", .{&fork_id_hex});
    defer allocator.free(other_url);
    try client.addRemote(io, allocator, .{ .name = "other", .value = other_url });
    // early rejections need no input. give ssh eof so windows openssh
    // doesn't hang closing stdin before forwarding the error.
    const reject_ssh_cmd = try allocator.print("{s} -n", .{ssh_cmd});
    defer allocator.free(reject_ssh_cmd);
    try std.testing.expectError(error.ServerReportedError, client.push(io, allocator, "other", "master:patch", false, .{ .wire = .{ .ssh = .{ .command = reject_ssh_cmd } } }));

    //
    // the fork remains cloneable after the target repo is removed
    //

    {
        var user_repo = (try evt.openUserRepo(io, allocator, users_path, &user_id)) orelse return error.NotFound;
        defer user_repo.deinit(io, allocator);
        try evt.remove(.{ .server = .{ .users_path = users_path } }, .user, .xit, evt.user_repo_opts, io, allocator, &user_repo, &repo_id, .repo, .{ .name = "admin", .email = "admin@example.test" });
    }
    const clone_path = try std.Io.Dir.path.join(allocator, &.{ temp_path, "fork-clone" });
    defer allocator.free(clone_path);
    var fork_clone = try rp.Repo(.xit, .{ .hash = hash_kind, .is_test = true }).clone(
        io,
        allocator,
        remote_url,
        clone_path,
        clone_path,
        null,
        .{ .transport = .{ .wire = .{ .ssh = .{ .command = ssh_cmd } } } },
    );
    defer fork_clone.deinit(io, allocator);
    try std.testing.expectEqualStrings(&third_source_oid, &(try fork_clone.readRef(io, fork.ref) orelse return error.NotFound));

    {
        var user_repo = (try evt.openUserRepo(io, allocator, users_path, &user_id)) orelse return error.NotFound;
        defer user_repo.deinit(io, allocator);
        try evt.consume(.{ .server = .{ .users_path = users_path } }, .user, .xit, evt.user_repo_opts, io, allocator, &user_repo, evt.events_ref, &.{
            .{
                .id = std.fmt.bytesToHex(repo_id, .lower),
                .timestamp = 2,
                .author = .{ .name = "admin", .email = "admin@example.test" },
                .event = .{ .repo = .{
                    .user_id = std.fmt.bytesToHex(user_id, .lower),
                    .name = "target",
                    .description = "",
                    .patch_role = .read,
                } },
            },
        });
        var admin = try rp.Repo(.xit, evt.admin_repo_opts).open(io, allocator, .{ .path = admin_path });
        defer admin.deinit(io, allocator);
        try evt.consume(.{ .server = .{ .users_path = users_path } }, .admin, .xit, evt.admin_repo_opts, io, allocator, &admin, evt.events_ref, &.{
            .{
                .id = std.fmt.bytesToHex(user_id, .lower),
                .timestamp = 2,
                .author = .{ .name = "admin", .email = "admin@example.test" },
                .event = .{ .user = .{
                    .name = "admin",
                    .email = "admin@example.test",
                    .password_hash = "",
                    .ssh_keys = "",
                } },
            },
        });
    }

    const denied_url = try allocator.print("git@localhost:admin:target+{s}", .{&fork_id_hex});
    defer allocator.free(denied_url);
    try client.addRemote(io, allocator, .{ .name = "denied", .value = denied_url });
    try std.testing.expectError(error.ServerReportedError, client.push(io, allocator, "denied", "master:patch", false, .{ .wire = .{ .ssh = .{ .command = reject_ssh_cmd } } }));
    // a fork is as readable as its private target, so a key nobody holds can't fetch it
    try std.testing.expectError(error.ServerReportedError, client.fetch(io, allocator, "denied", .{ .wire = .{ .ssh = .{ .command = reject_ssh_cmd } } }));

    // once the target is gone, only the forker's key may fetch the fork
    {
        var user_repo = (try evt.openUserRepo(io, allocator, users_path, &user_id)) orelse return error.NotFound;
        defer user_repo.deinit(io, allocator);
        try evt.remove(.{ .server = .{ .users_path = users_path } }, .user, .xit, evt.user_repo_opts, io, allocator, &user_repo, &repo_id, .repo, .{ .name = "admin", .email = "admin@example.test" });
    }
    try std.testing.expectError(error.ServerReportedError, client.fetch(io, allocator, "denied", .{ .wire = .{ .ssh = .{ .command = reject_ssh_cmd } } }));
}

fn testPushCreatesMissingRepo(
    comptime repo_kind: rp.RepoKind,
    comptime transport_def: net.TransportDefinition,
    comptime hash_kind: hash.HashKind,
    comptime port: u16,
    io: std.Io,
    allocator: std.mem.Allocator,
) !void {
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const temp_path = try temp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(temp_path);

    var server_process = try runServer(io, allocator, temp_path, port);
    defer _ = server_process.kill(io);

    const client_path = try std.Io.Dir.path.join(allocator, &.{ temp_path, "client" });
    defer allocator.free(client_path);

    var client_repo = try rp.Repo(repo_kind, .{ .is_test = true, .hash = hash_kind }).init(io, allocator, .{ .path = client_path });
    defer client_repo.deinit(io, allocator);

    const commit1 = blk: {
        const hello_txt = try client_repo.core.work_dir.createFile(io, "hello.txt", .{ .truncate = true });
        defer hello_txt.close(io);
        try hello_txt.writeStreamingAll(io, "hello, world!");
        try client_repo.add(io, allocator, &.{"hello.txt"});
        break :blk try client_repo.commit(io, allocator, .{ .message = "let there be light" });
    };

    _ = try client_repo.addTag(io, allocator, .{ .name = "1.0.0", .message = "hi" });

    // the repo is not pre-registered; the push should mint the repo event under
    // admin and create the repo on disk
    {
        const remote_url = try remoteUrl(transport_def, allocator, "testrepo", port);
        defer allocator.free(remote_url);

        try client_repo.addRemote(io, allocator, .{ .name = "origin", .value = remote_url });
        try client_repo.addConfig(io, allocator, .{ .name = "branch.master.remote", .value = "origin" });
    }

    const is_ssh = switch (transport_def) {
        .file => false,
        .wire => |wire_kind| .ssh == wire_kind,
    };
    const ssh_cmd_maybe = try sshCommand(is_ssh, allocator, temp_path, port);
    defer if (ssh_cmd_maybe) |ssh_cmd| allocator.free(ssh_cmd);

    try client_repo.push(
        io,
        allocator,
        "origin",
        "master",
        false,
        .{ .refspecs = &.{"refs/tags/1.0.0:refs/tags/1.0.0"}, .wire = .{ .ssh = .{
            .command = ssh_cmd_maybe,
        } } },
    );

    // the push registered admin:testrepo in the client's hash format; resolve its on-disk directory
    const server_path = (try repoOnDiskPath(io, allocator, temp_path, "testrepo", false)).?;
    defer allocator.free(server_path);

    var server_repo = try rp.Repo(.xit, .{ .is_test = true, .hash = hash_kind }).open(io, allocator, .{ .path = server_path });
    defer server_repo.deinit(io, allocator);
    try std.testing.expect(try server_repo.isBare(io, allocator));

    try std.testing.expect(null != try server_repo.readRef(io, .{ .kind = .tag, .name = "1.0.0" }));

    const oid_master = (try server_repo.readRef(io, .{ .kind = .head, .name = "master" })).?;
    try std.testing.expectEqualStrings(&commit1, &oid_master);
}

fn testPushEvents(
    comptime repo_kind: rp.RepoKind,
    comptime transport_def: net.TransportDefinition,
    comptime hash_kind: hash.HashKind,
    comptime port: u16,
    io: std.Io,
    allocator: std.mem.Allocator,
) !void {
    // create the temp dir
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const temp_path = try temp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(temp_path);

    // init server
    var server_process = try runServer(io, allocator, temp_path, port);
    defer _ = server_process.kill(io);

    // register the repo under admin and locate its on-disk directory
    const server_path = (try repoOnDiskPath(io, allocator, temp_path, "testrepo", true)).?;
    defer allocator.free(server_path);

    const repo_opts: rp.RepoOpts(.xit) = .{ .hash = hash_kind, .is_test = true };
    const ServerRepo = rp.Repo(.xit, repo_opts);
    var server_repo = try ServerRepo.init(io, allocator, .{ .bare = true, .path = server_path });
    defer server_repo.deinit(io, allocator);

    const client_path = try std.Io.Dir.path.join(allocator, &.{ temp_path, "client" });
    defer allocator.free(client_path);

    var client_repo = try rp.Repo(repo_kind, .{ .hash = hash_kind, .is_test = true }).init(io, allocator, .{ .path = client_path });
    defer client_repo.deinit(io, allocator);

    // add remote
    {
        const remote_url = try remoteUrl(transport_def, allocator, "testrepo", port);
        defer allocator.free(remote_url);

        try client_repo.addRemote(io, allocator, .{ .name = "origin", .value = remote_url });
    }

    const is_ssh = switch (transport_def) {
        .file => false,
        .wire => |wire_kind| .ssh == wire_kind,
    };
    const ssh_cmd_maybe = try sshCommand(is_ssh, allocator, temp_path, port);
    defer if (ssh_cmd_maybe) |ssh_cmd| allocator.free(ssh_cmd);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    //
    // define test events
    //

    var prng = std.Random.DefaultPrng.init(std.testing.random_seed);
    const issue_event_id = evt.EventWithId.randomId(prng.random());

    const events_to_push = [_]evt.EventWithId{
        .{
            .id = std.fmt.bytesToHex(issue_event_id, .lower),
            .author = .{ .name = "haxy", .email = "user@haxy" },
            .event = .{
                .issue = .{
                    .title = "Login form clears password on validation error",
                    .description = "Submitting an invalid email address resets the password field. Preserve the field value and show an inline validation message.",
                    .labels = "bug priority-high ui",
                },
            },
        },
    };

    // commit the issue on the client and push it to the server
    try evt.consume(.local, .repo, repo_kind, .{ .hash = hash_kind, .is_test = true }, io, allocator, &client_repo, evt.events_ref, &events_to_push);
    try client_repo.push(
        io,
        allocator,
        "origin",
        "haxy/events",
        false,
        .{ .wire = .{ .ssh = .{
            .command = ssh_cmd_maybe,
        } } },
    );

    // the push consumed the issue into the server repo's db
    {
        const haxy_moment = try evt.currentMoment(repo_opts, &server_repo);
        const records_cursor = try haxy_moment.getCursor(hash.hashInt(repo_opts.hash, evt.Issue.record_map_key)) orelse return error.NotFound;
        const records = try ServerRepo.DB.HashMap(.read_only).init(records_cursor);
        const issue_cursor = try records.getCursor(hash.hashInt(repo_opts.hash, &issue_event_id)) orelse return error.NotFound;
        const issue = try evt.read(evt.Issue.Record, ServerRepo.DB, repo_opts.hash, &arena, try ServerRepo.DB.HashMap(.read_only).init(issue_cursor));

        try std.testing.expectEqualStrings(events_to_push[0].event.issue.?.description, issue.event.description);
        try std.testing.expectEqualStrings(events_to_push[0].event.issue.?.labels, issue.event.labels);
    }

    //
    // edit the issue
    //

    // this event edits the previous one because it has the same id
    const events_to_push2 = [_]evt.EventWithId{
        .{
            .id = std.fmt.bytesToHex(issue_event_id, .lower),
            .author = .{ .name = "haxy", .email = "user@haxy" },
            .event = .{
                .issue = .{
                    .title = "Login form clears password on validation error",
                    .description = "Submitting an invalid email address resets the password field and removes typed input. Preserve the field value and show an inline validation message.",
                    .labels = "bug priority-low ui",
                },
            },
        },
    };

    // commit the edit on the client and push it to the server
    try evt.consume(.local, .repo, repo_kind, .{ .hash = hash_kind, .is_test = true }, io, allocator, &client_repo, evt.events_ref, &events_to_push2);
    try client_repo.push(
        io,
        allocator,
        "origin",
        "haxy/events",
        false,
        .{ .wire = .{ .ssh = .{
            .command = ssh_cmd_maybe,
        } } },
    );

    // the push consumed the edit into the server repo's db
    {
        const haxy_moment = try evt.currentMoment(repo_opts, &server_repo);
        const records_cursor = try haxy_moment.getCursor(hash.hashInt(repo_opts.hash, evt.Issue.record_map_key)) orelse return error.NotFound;
        const records = try ServerRepo.DB.HashMap(.read_only).init(records_cursor);
        const issue_cursor = try records.getCursor(hash.hashInt(repo_opts.hash, &issue_event_id)) orelse return error.NotFound;
        const issue = try evt.read(evt.Issue.Record, ServerRepo.DB, repo_opts.hash, &arena, try ServerRepo.DB.HashMap(.read_only).init(issue_cursor));

        // the description and labels were correctly edited
        try std.testing.expectEqualStrings(events_to_push2[0].event.issue.?.description, issue.event.description);
        try std.testing.expectEqualStrings(events_to_push2[0].event.issue.?.labels, issue.event.labels);
    }
}

fn testClone(
    comptime repo_kind: rp.RepoKind,
    comptime transport_def: net.TransportDefinition,
    comptime shell_out_to_git: bool,
    comptime hash_kind: hash.HashKind,
    comptime port: u16,
    io: std.Io,
    allocator: std.mem.Allocator,
) !void {
    // create the temp dir
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const temp_path = try temp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(temp_path);

    // init server
    var server_process = try runServer(io, allocator, temp_path, port);
    defer _ = server_process.kill(io);

    // register the repo under admin and locate its on-disk directory
    const server_path = (try repoOnDiskPath(io, allocator, temp_path, "testrepo", true)).?;
    defer allocator.free(server_path);

    // init server repo with default branch name as main
    // is_test must be false when shell_out_to_git so commits get real timestamps (needed for --shallow-since)
    var server_repo = try rp.Repo(.xit, .{ .hash = hash_kind, .is_test = !shell_out_to_git }).init(io, allocator, .{ .bare = true, .path = server_path, .create_default_branch = "main" });
    defer server_repo.deinit(io, allocator);

    if (shell_out_to_git) {
        try server_repo.addConfig(io, allocator, .{ .name = "user.name", .value = "test" });
        try server_repo.addConfig(io, allocator, .{ .name = "user.email", .value = "test@test" });
        try server_repo.addConfig(io, allocator, .{ .name = "uploadpack.allowfilter", .value = "true" });
    }

    // make a commit
    _ = try commitServer(&server_repo, io, allocator, .{ .files = &.{.{ .path = "hello.txt", .content = "hello, world!" }} }, .{ .message = "let there be light" });

    // tag first commit
    _ = try server_repo.addTag(io, allocator, .{ .name = "v1", .message = "first" });

    // make a commit
    _ = try commitServer(&server_repo, io, allocator, .{ .files = &.{.{ .path = "goodbye.txt", .content = "goodbye, world!" }} }, .{ .message = "add goodbye file" });

    // export server repo
    {
        const export_file = try server_repo.core.repo_dir.createFile(io, "git-daemon-export-ok", .{});
        defer export_file.close(io);
    }

    const client_path = try std.Io.Dir.path.join(allocator, &.{ temp_path, "client" });
    defer allocator.free(client_path);

    // get remote url
    const remote_url = try remoteUrl(transport_def, allocator, "testrepo", port);
    defer allocator.free(remote_url);

    const is_ssh = switch (transport_def) {
        .file => false,
        .wire => |wire_kind| .ssh == wire_kind,
    };

    if (shell_out_to_git) {
        const ssh_cmd = (try sshCommand(true, allocator, temp_path, port)).?;
        defer allocator.free(ssh_cmd);
        const ssh_config_arg = try allocator.print("core.sshCommand={s}", .{ssh_cmd});
        defer allocator.free(ssh_config_arg);

        {
            var process = try std.process.spawn(io, .{
                .argv = if (is_ssh)
                    &.{ "git", "-c", ssh_config_arg, "clone", "--quiet", "--depth", "1", remote_url, "client" }
                else
                    &.{ "git", "clone", "--quiet", "--depth", "1", remote_url, "client" },
                .cwd = .{ .path = temp_path },
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .inherit,
            });
            defer process.kill(io);
            const term = try process.wait(io);
            if (term != .exited or term.exited != 0) return error.GitCommandFailed;
        }

        // make sure shallow clone was successful
        {
            const hello_txt = try temp.dir.openFile(io, "client/hello.txt", .{});
            hello_txt.close(io);
        }

        // make a third commit on the server
        _ = try commitServer(&server_repo, io, allocator, .{ .files = &.{.{ .path = "extra.txt", .content = "extra content" }} }, .{ .message = "add extra file" });

        // pull --unshallow to deepen the clone and get the new commit
        {
            var process = try std.process.spawn(io, .{
                .argv = if (is_ssh)
                    &.{ "git", "-c", ssh_config_arg, "pull", "--quiet", "--unshallow" }
                else
                    &.{ "git", "pull", "--quiet", "--unshallow" },
                .cwd = .{ .path = client_path },
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .inherit,
            });
            defer process.kill(io);
            const term = try process.wait(io);
            if (term != .exited or term.exited != 0) return error.GitCommandFailed;
        }

        // make sure unshallow pull was successful
        {
            const extra_txt = try temp.dir.openFile(io, "client/extra.txt", .{});
            extra_txt.close(io);
        }

        // delete client and clone again with --shallow-since
        try temp.dir.deleteTree(io, "client");

        {
            var process = try std.process.spawn(io, .{
                .argv = if (is_ssh)
                    &.{ "git", "-c", ssh_config_arg, "clone", "--quiet", "--shallow-since=2000-01-01", remote_url, "client" }
                else
                    &.{ "git", "clone", "--quiet", "--shallow-since=2000-01-01", remote_url, "client" },
                .cwd = .{ .path = temp_path },
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .inherit,
            });
            defer process.kill(io);
            const term = try process.wait(io);
            if (term != .exited or term.exited != 0) return error.GitCommandFailed;
        }

        // make sure shallow clone was successful
        {
            const hello_txt = try temp.dir.openFile(io, "client/hello.txt", .{});
            hello_txt.close(io);
        }

        // delete client and clone again with --shallow-exclude
        try temp.dir.deleteTree(io, "client");

        {
            var process = try std.process.spawn(io, .{
                .argv = if (is_ssh)
                    &.{ "git", "-c", ssh_config_arg, "clone", "--quiet", "--shallow-exclude=v1", remote_url, "client" }
                else
                    &.{ "git", "clone", "--quiet", "--shallow-exclude=v1", remote_url, "client" },
                .cwd = .{ .path = temp_path },
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .inherit,
            });
            defer process.kill(io);
            const term = try process.wait(io);
            if (term != .exited or term.exited != 0) return error.GitCommandFailed;
        }

        // make sure shallow clone was successful
        {
            const hello_txt = try temp.dir.openFile(io, "client/hello.txt", .{});
            hello_txt.close(io);
        }

        // delete client and clone again with --filter=blob:none
        try temp.dir.deleteTree(io, "client");

        {
            var process = try std.process.spawn(io, .{
                .argv = if (is_ssh)
                    &.{ "git", "-c", ssh_config_arg, "clone", "--quiet", "--filter=blob:none", remote_url, "client" }
                else
                    &.{ "git", "clone", "--quiet", "--filter=blob:none", remote_url, "client" },
                .cwd = .{ .path = temp_path },
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .inherit,
            });
            defer process.kill(io);
            const term = try process.wait(io);
            if (term != .exited or term.exited != 0) return error.GitCommandFailed;
        }

        // make sure partial clone was successful
        {
            const hello_txt = try temp.dir.openFile(io, "client/hello.txt", .{});
            hello_txt.close(io);
        }

        // delete client and clone again with --filter=tree:0
        try temp.dir.deleteTree(io, "client");

        {
            var process = try std.process.spawn(io, .{
                .argv = if (is_ssh)
                    &.{ "git", "-c", ssh_config_arg, "clone", "--quiet", "--filter=tree:0", remote_url, "client" }
                else
                    &.{ "git", "clone", "--quiet", "--filter=tree:0", remote_url, "client" },
                .cwd = .{ .path = temp_path },
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .inherit,
            });
            defer process.kill(io);
            const term = try process.wait(io);
            if (term != .exited or term.exited != 0) return error.GitCommandFailed;
        }

        // make sure treeless clone was successful
        {
            const goodbye_txt = try temp.dir.openFile(io, "client/goodbye.txt", .{});
            goodbye_txt.close(io);
        }
    } else {
        const ssh_cmd_maybe = try sshCommand(is_ssh, allocator, temp_path, port);
        defer if (ssh_cmd_maybe) |ssh_cmd| allocator.free(ssh_cmd);

        // clone repo
        var clone_result = try rp.AnyRepo(repo_kind, .{ .is_test = true }).clone(
            io,
            allocator,
            remote_url,
            temp_path,
            client_path,
            null,
            .{ .transport = .{ .wire = .{ .ssh = .{
                .command = ssh_cmd_maybe,
            } } } },
        );
        defer clone_result.deinit(io, allocator);
        const client_repo = &@field(clone_result, @tagName(hash_kind));

        // make sure HEAD points to the right default branch
        var current_branch_buffer: [rf.MAX_REF_CONTENT_SIZE]u8 = @splat(0);
        const head = try client_repo.head(io, &current_branch_buffer);
        try std.testing.expectEqualStrings("main", head.ref.name);

        // make sure clone was successful
        const hello_txt = try temp.dir.openFile(io, "client/hello.txt", .{});
        defer hello_txt.close(io);
    }
}

fn testFetchLarge(
    comptime repo_kind: rp.RepoKind,
    comptime transport_def: net.TransportDefinition,
    comptime shell_out_to_git: bool,
    comptime hash_kind: hash.HashKind,
    comptime port: u16,
    io: std.Io,
    allocator: std.mem.Allocator,
) !void {
    // create the temp dir
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const temp_path = try temp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(temp_path);

    // init server
    var server_process = try runServer(io, allocator, temp_path, port);
    defer _ = server_process.kill(io);

    // register the repo under admin and locate its on-disk directory
    const server_path = (try repoOnDiskPath(io, allocator, temp_path, "testrepo", true)).?;
    defer allocator.free(server_path);

    var server_repo = try rp.Repo(.xit, .{ .hash = hash_kind, .is_test = true }).init(io, allocator, .{ .bare = true, .path = server_path });
    defer server_repo.deinit(io, allocator);

    // make a commit with files from the current repo
    const commit1 = try commitServer(&server_repo, io, allocator, .{ .dirs = &.{"src"} }, .{ .message = "let there be light" });

    // export server repo
    {
        const export_file = try server_repo.core.repo_dir.createFile(io, "git-daemon-export-ok", .{});
        defer export_file.close(io);
    }

    if (shell_out_to_git) {
        try server_repo.addConfig(io, allocator, .{ .name = "uploadpack.allowrefinwant", .value = "true" });
    }

    const client_path = try std.Io.Dir.path.join(allocator, &.{ temp_path, "client" });
    defer allocator.free(client_path);

    var client_repo = try rp.Repo(repo_kind, .{ .hash = hash_kind, .is_test = true }).init(io, allocator, .{ .path = client_path });
    defer client_repo.deinit(io, allocator);

    // add remote
    {
        const remote_url = try remoteUrl(transport_def, allocator, "testrepo", port);
        defer allocator.free(remote_url);

        try client_repo.addRemote(io, allocator, .{ .name = "origin", .value = remote_url });
        try client_repo.addConfig(io, allocator, .{ .name = "branch.master.remote", .value = "origin" });
    }

    const is_ssh = switch (transport_def) {
        .file => false,
        .wire => |wire_kind| .ssh == wire_kind,
    };

    if (shell_out_to_git) {
        const ssh_cmd = (try sshCommand(true, allocator, temp_path, port)).?;
        defer allocator.free(ssh_cmd);
        const ssh_config_arg = try allocator.print("core.sshCommand={s}", .{ssh_cmd});
        defer allocator.free(ssh_config_arg);

        {
            var process = try std.process.spawn(io, .{
                .argv = if (is_ssh)
                    &.{ "git", "-c", ssh_config_arg, "pull", "--quiet", "origin", "master" }
                else
                    &.{ "git", "pull", "--quiet", "origin", "master" },
                .cwd = .{ .path = client_path },
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .inherit,
            });
            defer process.kill(io);
            const term = try process.wait(io);
            if (term != .exited or term.exited != 0) return error.GitCommandFailed;
        }

        // make sure pull was successful
        {
            const oid_master = (try client_repo.readRef(io, .{ .kind = .head, .name = "master" })).?;
            try std.testing.expectEqualStrings(&commit1, &oid_master);
        }

        // make another commit on the server
        const commit2 = try commitServer(&server_repo, io, allocator, .{ .files = &.{.{ .path = "extra.txt", .content = "extra content" }} }, .{ .message = "add extra file" });

        // fetch with ref-in-want (git uses want-ref in protocol v2 when fetching named refs)
        {
            var process = try std.process.spawn(io, .{
                .argv = if (is_ssh)
                    &.{ "git", "-c", ssh_config_arg, "fetch", "--quiet", "origin", "master" }
                else
                    &.{ "git", "fetch", "--quiet", "origin", "master" },
                .cwd = .{ .path = client_path },
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .inherit,
            });
            defer process.kill(io);
            const term = try process.wait(io);
            if (term != .exited or term.exited != 0) return error.GitCommandFailed;
        }

        // make sure fetch with want-ref was successful
        {
            const oid_remote_master = (try client_repo.readRef(io, .{ .kind = .{ .remote = "origin" }, .name = "master" })).?;
            try std.testing.expectEqualStrings(&commit2, &oid_remote_master);
        }
    } else {
        const refspecs = &.{
            "+refs/heads/master:refs/heads/master",
        };

        const ssh_cmd_maybe = try sshCommand(is_ssh, allocator, temp_path, port);
        defer if (ssh_cmd_maybe) |ssh_cmd| allocator.free(ssh_cmd);

        try client_repo.fetch(
            io,
            allocator,
            "origin",
            .{ .refspecs = refspecs, .wire = .{ .ssh = .{
                .command = ssh_cmd_maybe,
            } } },
        );

        // update the working dir
        try client_repo.restore(io, allocator, ".");
    }

    // make sure fetch was successful
    {
        const oid_master = (try client_repo.readRef(io, .{ .kind = .head, .name = "master" })).?;
        try std.testing.expectEqualStrings(&commit1, &oid_master);
    }
}

fn testPushLarge(
    comptime repo_kind: rp.RepoKind,
    comptime transport_def: net.TransportDefinition,
    comptime shell_out_to_git: bool,
    comptime hash_kind: hash.HashKind,
    comptime port: u16,
    io: std.Io,
    allocator: std.mem.Allocator,
) !void {
    // create the temp dir
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const temp_path = try temp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(temp_path);

    // init server
    var server_process = try runServer(io, allocator, temp_path, port);
    defer _ = server_process.kill(io);

    // register the repo under admin and locate its on-disk directory
    const server_path = (try repoOnDiskPath(io, allocator, temp_path, "testrepo", true)).?;
    defer allocator.free(server_path);

    var server_repo = try rp.Repo(.xit, .{ .hash = hash_kind, .is_test = true }).init(io, allocator, .{ .bare = true, .path = server_path });
    defer server_repo.deinit(io, allocator);

    // add config
    try server_repo.addConfig(io, allocator, .{ .name = "http.receivepack", .value = "true" });

    // export server repo
    {
        const export_file = try server_repo.core.repo_dir.createFile(io, "git-daemon-export-ok", .{});
        defer export_file.close(io);
    }

    const client_path = try std.Io.Dir.path.join(allocator, &.{ temp_path, "client" });
    defer allocator.free(client_path);

    var client_repo = try rp.Repo(repo_kind, .{ .hash = hash_kind, .is_test = true }).init(io, allocator, .{ .path = client_path });
    defer client_repo.deinit(io, allocator);

    var client_dir = try temp.dir.openDir(io, "client", .{});
    defer client_dir.close(io);

    {
        const hello_txt = try client_repo.core.work_dir.createFile(io, "hello.txt", .{ .truncate = true });
        defer hello_txt.close(io);
        try hello_txt.writeStreamingAll(io, "hello, world!");
        try client_repo.add(io, allocator, &.{"hello.txt"});
    }

    // copy files from current repo into client dir
    const cwd = std.Io.Dir.cwd();
    for (&[_][]const u8{"src"}) |dir_name| {
        var src_repo_dir = try cwd.openDir(io, dir_name, .{ .iterate = true });
        defer src_repo_dir.close(io);

        var dest_repo_dir = try client_dir.createDirPathOpen(io, dir_name, .{});
        defer dest_repo_dir.close(io);

        try copyDir(io, src_repo_dir, dest_repo_dir);

        try client_repo.add(io, allocator, &.{dir_name});
    }

    _ = try client_repo.commit(io, allocator, .{ .message = "let there be light" });

    // change the files so git will send them as delta objects
    for (&[_][]const u8{"src"}) |dir_name| {
        var dest_repo_dir = try client_dir.createDirPathOpen(io, dir_name, .{ .open_options = .{ .iterate = true } });
        defer dest_repo_dir.close(io);

        {
            var iter = dest_repo_dir.iterate();
            while (try iter.next(io)) |entry| {
                switch (entry.kind) {
                    .file => {
                        const file = try dest_repo_dir.openFile(io, entry.name, .{ .mode = .read_write });
                        defer file.close(io);
                        var writer = file.writer(io, &.{});
                        try writer.interface.writeAll("EDIT");
                    },
                    else => {},
                }
            }
        }

        try client_repo.add(io, allocator, &.{dir_name});
    }

    const commit2 = try client_repo.commit(io, allocator, .{ .message = "more stuff" });

    // add remote
    {
        const remote_url = try remoteUrl(transport_def, allocator, "testrepo", port);
        defer allocator.free(remote_url);

        try client_repo.addRemote(io, allocator, .{ .name = "origin", .value = remote_url });
        try client_repo.addConfig(io, allocator, .{ .name = "branch.master.remote", .value = "origin" });
    }

    const is_ssh = switch (transport_def) {
        .file => false,
        .wire => |wire_kind| .ssh == wire_kind,
    };

    if (shell_out_to_git) {
        const ssh_cmd = (try sshCommand(true, allocator, temp_path, port)).?;
        defer allocator.free(ssh_cmd);
        const ssh_config_arg = try allocator.print("core.sshCommand={s}", .{ssh_cmd});
        defer allocator.free(ssh_config_arg);

        // shell out to git so it will send delta objects
        var process = try std.process.spawn(io, .{
            .argv = if (is_ssh)
                &.{ "git", "-c", ssh_config_arg, "push", "--quiet", "origin", "master" }
            else
                &.{ "git", "push", "--quiet", "origin", "master" },
            .cwd = .{ .path = client_path },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .inherit,
        });
        defer process.kill(io);
        const term = try process.wait(io);
        if (term != .exited or term.exited != 0) return error.GitCommandFailed;
    } else {
        const ssh_cmd_maybe = try sshCommand(is_ssh, allocator, temp_path, port);
        defer if (ssh_cmd_maybe) |ssh_cmd| allocator.free(ssh_cmd);

        try client_repo.push(
            io,
            allocator,
            "origin",
            "master",
            false,
            .{ .wire = .{ .ssh = .{
                .command = ssh_cmd_maybe,
            } } },
        );
    }

    // make sure push was successful
    {
        const oid_master = (try server_repo.readRef(io, .{ .kind = .head, .name = "master" })).?;
        try std.testing.expectEqualStrings(&commit2, &oid_master);

        try std.testing.expectError(error.FileNotFound, server_repo.core.work_dir.openFile(io, "hello.txt", .{}));
    }
}

fn testPushClearUndo(
    comptime hash_kind: hash.HashKind,
    comptime port: u16,
    io: std.Io,
    allocator: std.mem.Allocator,
) !void {
    const repo_opts: rp.RepoOpts(.xit) = .{ .hash = hash_kind, .is_test = true };

    // create the temp dir
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const temp_path = try temp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(temp_path);

    // init server
    var server_process = try runServer(io, allocator, temp_path, port);
    defer _ = server_process.kill(io);

    // register the repo under admin and locate its on-disk directory
    const server_path = (try repoOnDiskPath(io, allocator, temp_path, "testrepo", true)).?;
    defer allocator.free(server_path);
    {
        var server_repo = try rp.Repo(.xit, repo_opts).init(io, allocator, .{ .bare = true, .path = server_path });
        defer server_repo.deinit(io, allocator);
    }

    // a git client with one commit to push
    const client_path = try std.Io.Dir.path.join(allocator, &.{ temp_path, "client" });
    defer allocator.free(client_path);
    const commit = blk: {
        var client_repo = try rp.Repo(.git, .{ .hash = hash_kind, .is_test = true }).init(io, allocator, .{ .path = client_path });
        defer client_repo.deinit(io, allocator);
        const hello_txt = try client_repo.core.work_dir.createFile(io, "hello.txt", .{ .truncate = true });
        defer hello_txt.close(io);
        try hello_txt.writeStreamingAll(io, "hello, world!");
        try client_repo.add(io, allocator, &.{"hello.txt"});
        const remote_url = try remoteUrl(.{ .wire = .ssh }, allocator, "testrepo", port);
        defer allocator.free(remote_url);
        try client_repo.addRemote(io, allocator, .{ .name = "origin", .value = remote_url });
        break :blk try client_repo.commit(io, allocator, .{ .message = "let there be light" });
    };

    const ssh_cmd = (try sshCommand(true, allocator, temp_path, port)).?;
    defer allocator.free(ssh_cmd);
    const ssh_config_arg = try allocator.print("core.sshCommand={s}", .{ssh_cmd});
    defer allocator.free(ssh_config_arg);

    {
        const result = try gitPush(io, allocator, client_path, ssh_config_arg, &.{"master"});
        defer allocator.free(result.stderr);
        try std.testing.expect(result.ok);
    }
    const pushed_count = try historyCount(repo_opts, io, allocator, server_path);
    try std.testing.expect(pushed_count > 1);

    // the clear ref can only be deleted
    {
        const result = try gitPush(io, allocator, client_path, ssh_config_arg, &.{"master:refs/haxy/undo"});
        defer allocator.free(result.stderr);
        try std.testing.expect(!result.ok);
        try std.testing.expect(std.mem.indexOf(u8, result.stderr, "can only be deleted") != null);
    }

    // and only alone, refusing the whole push
    {
        const result = try gitPush(io, allocator, client_path, ssh_config_arg, &.{ "master:refs/heads/other", ":refs/haxy/undo" });
        defer allocator.free(result.stderr);
        try std.testing.expect(!result.ok);
        try std.testing.expect(std.mem.indexOf(u8, result.stderr, "must be deleted alone") != null);
    }

    // a refused push leaves no transaction behind
    try std.testing.expectEqual(pushed_count, try historyCount(repo_opts, io, allocator, server_path));

    {
        const result = try gitPush(io, allocator, client_path, ssh_config_arg, &.{":refs/haxy/undo"});
        defer allocator.free(result.stderr);
        try std.testing.expect(result.ok);
        try std.testing.expect(std.mem.indexOf(u8, result.stderr, "Compacting database") != null);
    }

    // one transaction is left, and it still holds the pushed branch
    try std.testing.expectEqual(1, try historyCount(repo_opts, io, allocator, server_path));
    {
        var server_repo = try rp.Repo(.xit, repo_opts).open(io, allocator, .{ .path = server_path });
        defer server_repo.deinit(io, allocator);
        try std.testing.expectEqualStrings(&commit, &(try server_repo.readRef(io, .{ .kind = .head, .name = "master" })).?);
        try std.testing.expectEqual(null, try server_repo.readRef(io, .{ .kind = .head, .name = "other" }));
    }
}

// whether a git push from the client succeeded, and what it printed. progress
// is forced on, since git hides it when stderr isn't a terminal.
fn gitPush(io: std.Io, allocator: std.mem.Allocator, client_path: []const u8, ssh_config_arg: []const u8, refspecs: []const []const u8) !struct { ok: bool, stderr: []u8 } {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{ "git", "-c", ssh_config_arg, "push", "--progress", "origin" });
    try argv.appendSlice(allocator, refspecs);
    const result = try std.process.run(allocator, io, .{ .argv = argv.items, .cwd = .{ .path = client_path } });
    allocator.free(result.stdout);
    return .{ .ok = result.term == .exited and result.term.exited == 0, .stderr = result.stderr };
}

// the number of transactions in a repo's history. opened afresh each time,
// since gc replaces the database file.
fn historyCount(comptime repo_opts: rp.RepoOpts(.xit), io: std.Io, allocator: std.mem.Allocator, path: []const u8) !u64 {
    var repo = try rp.Repo(.xit, repo_opts).open(io, allocator, .{ .path = path });
    defer repo.deinit(io, allocator);
    const history = try rp.Repo(.xit, repo_opts).DB.ArrayList(.read_only).init(repo.core.db.rootCursor().readOnly());
    return try history.count();
}

fn copyDir(io: std.Io, src_dir: std.Io.Dir, dest_dir: std.Io.Dir) !void {
    var iter = src_dir.iterate();
    while (try iter.next(io)) |entry| {
        switch (entry.kind) {
            .file => try src_dir.copyFile(entry.name, dest_dir, entry.name, io, .{}),
            .directory => {
                try dest_dir.createDirPath(io, entry.name);
                var dest_entry_dir = try dest_dir.openDir(io, entry.name, .{ .access_sub_paths = true, .iterate = true, .follow_symlinks = false });
                defer dest_entry_dir.close(io);
                var src_entry_dir = try src_dir.openDir(io, entry.name, .{ .access_sub_paths = true, .iterate = true, .follow_symlinks = false });
                defer src_entry_dir.close(io);
                try copyDir(io, src_entry_dir, dest_entry_dir);
            },
            else => {},
        }
    }
}

// the dev SSH public key matching the private key written by runServer
const admin_ssh_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKeIs8mJqigBZ5y84J4COgnAJJ5bHPKy+lM2SliMXbYm radar@roark";

// create the admin event repo with a user holding the dev SSH public key, plus
// that user's repo
fn setupAdmin(io: std.Io, allocator: std.mem.Allocator, data_path: []const u8) !void {
    const admin_repo_path = try std.Io.Dir.path.join(allocator, &.{ data_path, "admin" });
    defer allocator.free(admin_repo_path);

    var repo = try rp.Repo(.xit, evt.admin_repo_opts).init(io, allocator, .{ .bare = true, .path = admin_repo_path });
    defer repo.deinit(io, allocator);

    try repo.addConfig(io, allocator, .{ .name = "user.name", .value = "haxy" });
    try repo.addConfig(io, allocator, .{ .name = "user.email", .value = "admin@haxy" });

    var prng = std.Random.DefaultPrng.init(std.testing.random_seed);
    const user_id = evt.EventWithId.randomId(prng.random());

    var password_hash_buf: [evt.User.password_hash_max_len]u8 = undefined;
    const password_hash = try evt.User.hashPassword("password", &password_hash_buf, io);

    const users_path = try std.Io.Dir.path.join(allocator, &.{ data_path, "users" });
    defer allocator.free(users_path);
    try evt.consume(.{ .server = .{ .users_path = users_path } }, .admin, .xit, evt.admin_repo_opts, io, allocator, &repo, evt.events_ref, &[_]evt.EventWithId{.{
        .id = std.fmt.bytesToHex(user_id, .lower),
        .author = .{ .name = "admin", .email = "admin@example.test" },
        .event = .{ .user = .{
            .name = "admin",
            .email = "admin@example.test",
            .password_hash = password_hash,
            .ssh_keys = admin_ssh_key,
        } },
    }});

    const user_repo_path = try evt.userRepoPath(allocator, users_path, &user_id);
    defer allocator.free(user_repo_path);
    var user_repo = try evt.initUserRepo(io, allocator, user_repo_path);
    defer user_repo.deinit(io, allocator);
}

// resolve admin:<repo_name> to its on-disk directory under <data_path>/users via
// the event store
fn repoOnDiskPath(
    io: std.Io,
    allocator: std.mem.Allocator,
    data_path: []const u8,
    repo_name: []const u8,
    create: bool,
) !?[]u8 {
    const admin_repo_path = try std.Io.Dir.path.join(allocator, &.{ data_path, "admin" });
    defer allocator.free(admin_repo_path);
    const users_path = try std.Io.Dir.path.join(allocator, &.{ data_path, "users" });
    defer allocator.free(users_path);

    const location = (try evt.resolveOrCreateRepo(
        io,
        allocator,
        users_path,
        admin_repo_path,
        "admin",
        repo_name,
        if (create) .{ .read_access = .public } else null,
    )) orelse return null;
    return try evt.repoPath(allocator, users_path, &location.owner_id, &location.repo_id);
}

// build the remote URL addressing admin:<repo_name> over the given transport
fn remoteUrl(
    comptime transport_def: net.TransportDefinition,
    allocator: std.mem.Allocator,
    repo_name: []const u8,
    port: u16,
) ![]u8 {
    return switch (transport_def) {
        .file => unreachable,
        .wire => |wire_kind| switch (wire_kind) {
            .http => try allocator.print("http://localhost:{}/admin:{s}", .{ port, repo_name }),
            .raw => try allocator.print("git://localhost:{}/admin:{s}", .{ port, repo_name }),
            .ssh => try allocator.print("git@localhost:admin:{s}", .{repo_name}),
        },
    };
}

// the ssh command the haxy git client should invoke, or null when not using
// ssh. haxy generates a fresh host key on every run, so accept the unknown host
// and skip writing to known_hosts.
fn sshCommand(
    is_ssh: bool,
    allocator: std.mem.Allocator,
    temp_path: []const u8,
    port: u16,
) !?[]u8 {
    if (!is_ssh) return null;

    const priv_key_path = try std.Io.Dir.path.join(allocator, &.{ temp_path, "key" });
    defer allocator.free(priv_key_path);

    if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, priv_key_path, '\\', '/');
    const null_path = if (builtin.target.os.tag == .windows) "NUL" else "/dev/null";
    return try allocator.print("ssh -p {} -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile={s} -o LogLevel=ERROR -o IdentitiesOnly=yes -i \"{s}\"", .{ port + 1, null_path, priv_key_path });
}

const ServerFiles = union(enum) {
    files: []const struct { path: []const u8, content: []const u8 },
    dirs: []const []const u8,
};

/// commit files without writing the server's index or worktree.
fn commitServer(repo: anytype, io: std.Io, allocator: std.mem.Allocator, files: ServerFiles, metadata: xit.object.CommitMetadata(repo.self_repo_opts.hash)) ![xit.hash.hexLen(repo.self_repo_opts.hash)]u8 {
    const R = @TypeOf(repo.*);
    const opts = repo.self_repo_opts;
    const Index = xit.index.Index(.xit, opts);
    var result: [xit.hash.hexLen(opts.hash)]u8 = undefined;
    const Ctx = struct {
        core: *R.Core,
        io: std.Io,
        allocator: std.mem.Allocator,
        files: ServerFiles,
        metadata: xit.object.CommitMetadata(opts.hash),
        result: *[xit.hash.hexLen(opts.hash)]u8,

        fn addFile(ctx: @This(), state: R.State(.read_write), index: *Index, path: []const u8, content: []const u8) !void {
            var reader = std.Io.Reader.fixed(content);
            var oid: [xit.hash.byteLen(opts.hash)]u8 = undefined;
            try xit.object.writeObject(.xit, opts, state, ctx.io, ctx.allocator, &reader, .{ .kind = .blob, .size = content.len }, &oid);
            const path_parts = try xit.fs.splitPath(ctx.allocator, path);
            defer ctx.allocator.free(path_parts);
            try index.addTreeEntryFile(&.{ .oid = oid, .mode = @bitCast(@as(u32, 0o100644)) }, path_parts, content.len, 0);
        }

        fn addDir(ctx: @This(), state: R.State(.read_write), index: *Index, path: []const u8) anyerror!void {
            var dir = try std.Io.Dir.cwd().openDir(ctx.io, path, .{ .iterate = true });
            defer dir.close(ctx.io);
            var entries = dir.iterate();
            while (try entries.next(ctx.io)) |entry| {
                const child = try std.Io.Dir.path.join(ctx.allocator, &.{ path, entry.name });
                defer ctx.allocator.free(child);
                switch (entry.kind) {
                    .directory => try ctx.addDir(state, index, child),
                    .file => {
                        const content = try dir.readFileAlloc(ctx.io, entry.name, ctx.allocator, .unlimited);
                        defer ctx.allocator.free(content);
                        try ctx.addFile(state, index, child, content);
                    },
                    else => {},
                }
            }
        }

        pub fn run(ctx: @This(), cursor: *R.DB.Cursor(.read_write)) !void {
            var moment = try R.DB.HashMap(.read_write).init(cursor.*);
            const state = R.State(.read_write){ .core = ctx.core, .extra = .{ .moment = &moment } };
            const head_oid = try rf.readHeadRecurMaybe(.xit, opts, state.readOnly(), ctx.io);
            var index = if (head_oid) |oid| try Index.initFromCommit(state.readOnly(), ctx.io, ctx.allocator, &oid) else try Index.init(state.readOnly(), ctx.io, ctx.allocator);
            defer index.deinit();
            switch (ctx.files) {
                .files => |updates| for (updates) |file| try ctx.addFile(state, &index, file.path, file.content),
                .dirs => |dirs| for (dirs) |dir| try ctx.addDir(state, &index, dir),
            }
            var tree = try xit.object.Tree.initFromIndex(.xit, opts, state, ctx.io, ctx.allocator, &index);
            defer tree.deinit();
            var head_buffer: [rf.MAX_REF_CONTENT_SIZE]u8 = undefined;
            const head = try rf.readHead(.xit, opts, state.readOnly(), ctx.io, &head_buffer) orelse return error.HeadNotFound;
            ctx.result.* = try xit.object.writeCommit(.xit, opts, state, ctx.io, ctx.allocator, ctx.metadata, &tree, head.ref);
            try xit.undo.write(opts, state, std.Io.Timestamp.now(ctx.io, .real).toSeconds(), .{ .commit = try .init(ctx.metadata.message, ctx.result.*, opts.max_read_size) });
        }
    };
    try repo.core.db_file.lock(io, .exclusive);
    defer repo.core.db_file.unlock(io);
    const history = try R.DB.ArrayList(.read_write).init(repo.core.db.rootCursor());
    try history.appendContext(.{ .slot = try history.getSlot(-1) }, Ctx{
        .core = &repo.core,
        .io = io,
        .allocator = allocator,
        .files = files,
        .metadata = metadata,
        .result = &result,
    });
    return result;
}
