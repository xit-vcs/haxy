//! start a server with some fake data and then launch
//! the TUI. this provides a nice way to test things
//! out safely.

const std = @import("std");
const builtin = @import("builtin");
const hx = @import("./lib.zig");
const SmpAllocator = @import("./SmpAllocator.zig");
const srv = hx.serve;
const evt = hx.event;
const xit = hx.xit;
const rp = xit.repo;
const hash = xit.hash;
const obj = xit.object;
const rf = xit.ref;
const bch = xit.branch;
const ui = hx.ui;
const find = hx.find;
const torrent = hx.torrent;
const srch_cmmt = hx.search_commit;
const fork = hx.fork;
const pch = hx.pch;
const push = hx.push;
const notify = hx.notify;

// cook the terminal before a panic/segfault trace is printed, so the trace
// isn't mangled by raw mode and the alternate buffer
pub const std_options_debug_io = xit.xitui.terminal.crash_debug_io;

pub fn main(init: std.process.Init) !void {
    const allocator: std.mem.Allocator = .{ .ptr = undefined, .vtable = &SmpAllocator.vtable };

    var threaded = std.Io.Threaded.init(allocator, .{
        .environ = init.minimal.environ,
    });
    defer threaded.deinit();
    const io = threaded.io();
    const now: u64 = @intCast(std.Io.Timestamp.now(io, .real).toSeconds());

    const temp_dir_name = "temp-try";

    // create the temp dir
    const cwd = std.Io.Dir.cwd();
    var temp_dir_or_err = cwd.openDir(io, temp_dir_name, .{});
    if (temp_dir_or_err) |*temp_dir| {
        temp_dir.close(io);
        try cwd.deleteTree(io, temp_dir_name);
    } else |_| {}
    var temp_dir = try cwd.createDirPathOpen(io, temp_dir_name, .{});
    defer cwd.deleteTree(io, temp_dir_name) catch {};
    defer temp_dir.close(io);

    // write the dev SSH private key so pushes can authenticate against the
    // matching public key seeded on the admin account below
    {
        const priv_key_file = try temp_dir.createFile(io, "key", .{});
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

    const cwd_path = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd_path);
    const key_path = try std.Io.Dir.path.join(allocator, &.{ cwd_path, temp_dir_name, "key" });
    defer allocator.free(key_path);

    var cli = false;
    var serve_args: std.ArrayList([]const u8) = .empty;
    defer serve_args.deinit(allocator);
    var arg_it = try init.minimal.args.iterateAllocator(allocator);
    defer arg_it.deinit();
    _ = arg_it.skip();
    while (arg_it.next()) |arg| {
        if (std.mem.eql(u8, "--cli", arg)) {
            cli = true;
        } else {
            try serve_args.append(allocator, arg);
        }
    }
    var serve_options = try hx.command.parseServeOptions(allocator, serve_args.items);
    const git_ssh_prefix = if (builtin.mode == .debug)
        try allocator.print("GIT_SSH_COMMAND='ssh -i \"{s}\" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR' \\\r\n", .{key_path})
    else
        "";
    defer if (git_ssh_prefix.len != 0) allocator.free(git_ssh_prefix);
    serve_options.git_ssh_prefix = git_ssh_prefix;
    serve_options.fallback_on_address_in_use = true;

    const server_path = if (std.mem.eql(u8, serve_options.data_path, "."))
        try std.Io.Dir.path.join(allocator, &.{ cwd_path, temp_dir_name, "server" })
    else
        try std.Io.Dir.path.resolveAlloc(allocator, &.{ cwd_path, serve_options.data_path });
    defer allocator.free(server_path);
    serve_options.data_path = server_path;

    const work_path = try std.Io.Dir.path.join(allocator, &.{ server_path, "admin" });
    defer allocator.free(work_path);

    const Repo = rp.Repo(.xit, evt.admin_repo_opts);
    var repo = try evt.initAdminRepo(io, allocator, work_path);
    defer repo.deinit(io, allocator);

    var session_arena = std.heap.ArenaAllocator.init(allocator);
    defer session_arena.deinit();

    // the seeded admin's event id, so both uis start logged in as them
    var admin_user_id: [evt.event_id_size]u8 = undefined;

    var session: ui.Session = blk: {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();

        // define test events

        var prng = std.Random.DefaultPrng.init(std.testing.random_seed);

        const user_data = [_]struct {
            name: []const u8,
            email: []const u8,
        }{
            .{ .name = "admin", .email = "admin@example.test" },
            .{ .name = "alice", .email = "alice@example.test" },
            .{ .name = "bobby", .email = "bobby@example.test" },
            .{ .name = "carol", .email = "carol@example.test" },
            .{ .name = "david", .email = "david@example.test" },
            .{ .name = "evelyn", .email = "evelyn@example.test" },
            .{ .name = "frank", .email = "frank@example.test" },
            .{ .name = "grace", .email = "grace@example.test" },
            .{ .name = "henry", .email = "henry@example.test" },
            .{ .name = "irene", .email = "irene@example.test" },
            .{ .name = "jacob", .email = "jacob@example.test" },
            .{ .name = "katie", .email = "katie@example.test" },
            .{ .name = "logan", .email = "logan@example.test" },
            .{ .name = "molly", .email = "molly@example.test" },
            .{ .name = "nolan", .email = "nolan@example.test" },
            .{ .name = "olivia", .email = "olivia@example.test" },
            .{ .name = "peter", .email = "peter@example.test" },
            .{ .name = "quinn", .email = "quinn@example.test" },
            .{ .name = "rachel", .email = "rachel@example.test" },
            .{ .name = "simon", .email = "simon@example.test" },
            .{ .name = "tessa", .email = "tessa@example.test" },
        };

        const repo_data = [_]struct {
            user_index: usize,
            name: []const u8,
            description: []const u8,
            read_access: evt.Repo.Access = .public,
        }{
            .{ .user_index = 1, .name = "ziglings", .description = "Learn the Zig programming language by fixing tiny broken programs" },
            .{ .user_index = 2, .name = "linux", .description = "Linux kernel source tree" },
            .{ .user_index = 3, .name = "kubernetes", .description = "Production-grade container orchestration" },
            .{ .user_index = 4, .name = "react", .description = "A declarative, efficient, and flexible JavaScript library for building user interfaces" },
            .{ .user_index = 5, .name = "typescript", .description = "TypeScript is a superset of JavaScript that compiles to clean JavaScript output" },
            .{ .user_index = 6, .name = "rust", .description = "Empowering everyone to build reliable and efficient software" },
            .{ .user_index = 7, .name = "go", .description = "The Go programming language" },
            .{ .user_index = 8, .name = "nodejs", .description = "Node.js JavaScript runtime" },
            .{ .user_index = 9, .name = "cpython", .description = "The Python programming language" },
            .{ .user_index = 10, .name = "docker", .description = "Container platform for developing, shipping, and running applications" },
            .{ .user_index = 1, .name = "vim", .description = "The ubiquitous text editor" },
            // private, so only bobby and admin can see it
            .{ .user_index = 2, .name = "neovim", .description = "Hyperextensible Vim-based text editor", .read_access = .private },
            // private and owned by admin
            .{ .user_index = 0, .name = "dotfiles", .description = "Shell, editor, and terminal configuration", .read_access = .private },
            .{ .user_index = 3, .name = "emacs", .description = "GNU Emacs source code mirror" },
            .{ .user_index = 4, .name = "tmux", .description = "Terminal multiplexer" },
            .{ .user_index = 5, .name = "zsh", .description = "Mirror of the Z shell source code repository" },
            .{ .user_index = 6, .name = "git", .description = "Distributed version control system" },
            .{ .user_index = 7, .name = "mercurial", .description = "Source-control management tool" },
            .{ .user_index = 8, .name = "tensorflow", .description = "An end-to-end open source machine learning platform" },
            .{ .user_index = 9, .name = "pytorch", .description = "Tensors and dynamic neural networks in Python with strong GPU acceleration" },
            .{ .user_index = 10, .name = "numpy", .description = "The fundamental package for scientific computing with Python" },
            .{ .user_index = 1, .name = "pandas", .description = "Flexible and powerful data analysis and manipulation library for Python" },
            .{ .user_index = 2, .name = "scikit-learn", .description = "Machine learning in Python" },
            .{ .user_index = 3, .name = "nginx", .description = "High performance HTTP server and reverse proxy" },
            .{ .user_index = 4, .name = "redis", .description = "In-memory data structure store, used as a database, cache, and message broker" },
            .{ .user_index = 5, .name = "postgres", .description = "The world's most advanced open source relational database" },
            .{ .user_index = 6, .name = "sqlite", .description = "Self-contained, serverless, zero-configuration SQL database engine" },
            .{ .user_index = 7, .name = "mongodb", .description = "The MongoDB Database" },
            .{ .user_index = 8, .name = "elasticsearch", .description = "Free and open, distributed, RESTful search engine" },
            .{ .user_index = 9, .name = "kafka", .description = "Distributed event streaming platform" },
            .{ .user_index = 10, .name = "terraform", .description = "Infrastructure as code tool" },
            .{ .user_index = 11, .name = "svelte", .description = "Cybernetically enhanced web apps" },
            .{ .user_index = 12, .name = "vue", .description = "The progressive JavaScript framework" },
            .{ .user_index = 13, .name = "flask", .description = "The Python micro framework for building web applications" },
            .{ .user_index = 14, .name = "django", .description = "The web framework for perfectionists with deadlines" },
            .{ .user_index = 15, .name = "rails", .description = "Ruby on Rails web framework" },
            .{ .user_index = 16, .name = "phoenix", .description = "Peace of mind from prototype to production for Elixir web apps" },
            .{ .user_index = 17, .name = "laravel", .description = "The PHP framework for web artisans" },
            .{ .user_index = 18, .name = "prometheus", .description = "The Prometheus monitoring system and time series database" },
            .{ .user_index = 19, .name = "grafana", .description = "The open and composable observability and data visualization platform" },
            .{ .user_index = 20, .name = "ansible", .description = "Simple, agentless IT automation" },
            // public and owned by admin. the last repo is the one given patches
            .{ .user_index = 0, .name = "toolbox", .description = "Command line tools for inspecting and building workspaces" },
        };

        var user_ids: [user_data.len][evt.event_id_size]u8 = undefined;
        for (&user_ids) |*id| id.* = evt.EventWithId.randomId(prng.random());
        // admin is the first entry of user_data above
        admin_user_id = user_ids[0];

        var repo_event_ids: [repo_data.len][evt.event_id_size]u8 = undefined;
        for (&repo_event_ids) |*id| id.* = evt.EventWithId.randomId(prng.random());

        var password_hash_buf: [evt.User.password_hash_max_len]u8 = undefined;
        const password_hash = try evt.User.hashPassword("password", &password_hash_buf, io);

        // public key matching temp-try/key, given to admin so we can push as admin
        const admin_ssh_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKeIs8mJqigBZ5y84J4COgnAJJ5bHPKy+lM2SliMXbYm radar@roark";

        var events_to_consume: [user_data.len]evt.EventWithId = undefined;
        for (user_data, 0..) |u, i| {
            events_to_consume[i] = .{
                .id = std.fmt.bytesToHex(user_ids[i], .lower),
                // spread the accounts over the months before the repo activity
                .timestamp = seedTimestamp(now, i, user_data.len, 120 * std.time.s_per_day, 100 * std.time.s_per_day),
                .author = .{ .name = "admin", .email = "admin@example.test" },
                .event = .{
                    .user = .{
                        .name = u.name,
                        .email = u.email,
                        .password_hash = password_hash,
                        .ssh_keys = if (std.mem.eql(u8, "admin", u.name)) admin_ssh_key else "",
                    },
                },
            };
        }
        // commit the seed events and consume them into the database
        const users_path = try std.Io.Dir.path.join(arena.allocator(), &.{ server_path, "users" });
        try evt.consume(.{ .server = .{ .users_path = users_path } }, .admin, .xit, evt.admin_repo_opts, io, allocator, &repo, evt.events_ref, &events_to_consume);

        // admin is granted ownership of every repo, so it has full privileges
        // everywhere (including undo) while the other users only own their own
        var repo_events: [repo_data.len]evt.EventWithId = undefined;
        var grant_events: [repo_data.len]evt.EventWithId = undefined;
        for (repo_data, 0..) |r, i| {
            const author: evt.CommitAuthor = .{ .name = user_data[r.user_index].name, .email = user_data[r.user_index].email };
            repo_events[i] = .{
                .id = std.fmt.bytesToHex(repo_event_ids[i], .lower),
                .timestamp = seedTimestamp(now, i, repo_data.len, 90 * std.time.s_per_day, 70 * std.time.s_per_day),
                .author = author,
                .event = .{
                    .repo = .{
                        .user_id = std.fmt.bytesToHex(user_ids[r.user_index], .lower),
                        .name = r.name,
                        .description = r.description,
                        .read_access = r.read_access,
                        .discuss_role = .read,
                        .issue_role = .read,
                        .patch_role = .read,
                    },
                },
            };
            grant_events[i] = .{
                .id = std.fmt.bytesToHex(evt.Grant.idOf(&repo_event_ids[i], &admin_user_id), .lower),
                .timestamp = seedTimestamp(now, i, repo_data.len, 90 * std.time.s_per_day, 70 * std.time.s_per_day),
                .author = author,
                .event = .{ .grant = .{ .target_id = std.fmt.bytesToHex(repo_event_ids[i], .lower), .user_id = std.fmt.bytesToHex(admin_user_id, .lower), .role = .owner } },
            };
        }

        // each user's repo holds the repos they own and the grants on them
        for (user_ids, 0..) |user_id, user_index| {
            const user_repo_path = try evt.userRepoPath(arena.allocator(), users_path, &user_id);
            var user_repo = try evt.initUserRepo(io, allocator, user_repo_path);
            defer user_repo.deinit(io, allocator);
            var owned: std.ArrayList(evt.EventWithId) = .empty;
            for (repo_data, repo_events, grant_events) |r, repo_event, grant_event| {
                if (r.user_index != user_index) continue;
                try owned.append(arena.allocator(), repo_event);
                // admin already owns its own repos
                if (r.user_index != 0) try owned.append(arena.allocator(), grant_event);
            }
            if (owned.items.len > 0) try evt.consume(.{ .server = .{ .users_path = users_path } }, .user, .xit, evt.user_repo_opts, io, allocator, &user_repo, evt.events_ref, owned.items);
        }

        // the creation timestamps order the repos tabs
        for (repo_data, &repo_event_ids, repo_events) |r, *id_bytes, event| {
            try evt.bumpRepoActivity(io, allocator, users_path, &user_ids[r.user_index], id_bytes, event.timestamp);
        }

        // every repo gets the same generated history, so build it once into a
        // template repo and copy that to each repo's location below rather than
        // redoing the expensive commit work for every repo.
        const template_path = try std.Io.Dir.path.join(arena.allocator(), &.{ cwd_path, temp_dir_name, "template" });
        // the threads admin takes part in: its discussion, its assigned issue and its newest patch
        var admin_thread_ids: [3][evt.event_id_size]u8 = undefined;
        {
            var template_repo = try rp.Repo(.xit, .{}).init(io, allocator, .{ .path = template_path });
            defer template_repo.deinit(io, allocator);

            try template_repo.setMergeAlgorithm(io, allocator, .patch);
            try template_repo.addConfig(io, allocator, .{ .name = "user.name", .value = "haxy" });
            try template_repo.addConfig(io, allocator, .{ .name = "user.email", .value = "admin@example.test" });

            // a README plus a nested doc so the file tree has a directory to
            // descend into
            {
                var repo_dir = try cwd.openDir(io, template_path, .{});
                defer repo_dir.close(io);

                const readme = try repo_dir.createFile(io, "README.md", .{});
                defer readme.close(io);
                try readme.writeStreamingAll(io,
                    \\# Sample Repo
                    \\
                    \\A repository seeded with test data for exercising the UI. Text can be
                    \\*italic*, **bold**, ***both*** or ~~struck through~~, and links go to
                    \\[the contributing guide](docs/dev/contribute.md) or to
                    \\[an external site](https://github.com/xit-vcs/haxy).
                    \\
                    \\## Features
                    \\
                    \\- Fast and lightweight
                    \\- Zero configuration required
                    \\  - Sensible defaults
                    \\  - Nothing to edit
                    \\- Works out of the box
                    \\
                    \\## Roadmap
                    \\
                    \\- [x] Render markdown
                    \\- [ ] Render tables
                    \\
                    \\> Simplicity is prerequisite for reliability. A quote this long wraps
                    \\> onto more than one line in a narrow pane.
                    \\
                    \\---
                    \\
                    \\## Installation
                    \\
                    \\Clone the repository and build it from source:
                    \\
                    \\```sh
                    \\git clone https://example.test/sample-repo.git
                    \\cd sample-repo
                    \\make install
                    \\```
                    \\
                    \\## Usage
                    \\
                    \\Run the program with the `--help` flag to see all available
                    \\options:
                    \\
                    \\```sh
                    \\sample-repo --help
                    \\```
                    \\
                    \\| Option      | Description                    |
                    \\| ----------- | ------------------------------ |
                    \\| `--verbose` | Print extra diagnostic output  |
                    \\| `--quiet`   | Suppress all non-error output  |
                    \\| `--version` | Print the version and exit     |
                    \\
                    \\## Contributing
                    \\
                    \\Contributions are welcome! Please open an issue to discuss
                    \\any significant changes before submitting a pull request.
                    \\See the docs under `docs/dev` for more details.
                    \\
                    \\## A Heading Too Long To Fit On One Line In The Subtitle Font
                    \\
                    \\Long headings wrap onto more lines in their font.
                    \\
                    \\## License
                    \\
                    \\Released under the MIT License. See `LICENSE` for the full
                    \\text.
                    \\
                );

                try repo_dir.createDirPath(io, "docs/dev");
                const doc = try repo_dir.createFile(io, "docs/dev/contribute.md", .{});
                defer doc.close(io);
                try doc.writeStreamingAll(io, "To contribute, please make a pull request");

                // a file large enough for the files tab to offer its hf download. all zeroes, so
                // its chunks are the same one and each repo stores it in a few kilobytes.
                const model = try repo_dir.createFile(io, "model.bin", .{});
                defer model.close(io);
                try model.setLength(io, torrent.large_file_size + 1);
            }

            try template_repo.add(io, allocator, &.{ "README.md", "docs/dev/contribute.md", "model.bin" });
            _ = try template_repo.commit(io, allocator, .{ .message = "let there be light", .timestamp = now - 61 * std.time.s_per_day });

            // tag every commit in creation order, three versions at a time
            var tag_num: usize = 1;
            try addNextTags(&template_repo, io, allocator, &tag_num);

            // a batch of commits so the commits tab has more than one page to
            // paginate through. each rewrites a few files with scattered line
            // edits, so every commit is a multi-file diff with several separate
            // hunks to look at. stepped timestamps vary the date column.
            const base_ts = now - 60 * std.time.s_per_day;
            const edit_files = [_][]const u8{ "src/alpha.txt", "src/beta.txt", "src/gamma.txt" };
            // commit subjects, cycled then padded to a varying length.
            const subjects = [_][]const u8{
                "fix off-by-one in scatter loop",
                "encode and decode buffers",
                "tune kernel socket timeouts",
                "render matrix vector product",
                "gather falcon and otter stats",
                "refactor badger walrus module",
                "drop dead ferret marmot branch",
            };
            const commit_count = 30;
            var c: usize = 0;
            while (c < commit_count) : (c += 1) {
                {
                    var repo_dir = try cwd.openDir(io, template_path, .{});
                    defer repo_dir.close(io);
                    try repo_dir.createDirPath(io, "src");
                    for (edit_files, 0..) |path, fi| {
                        try writeScatterFile(io, allocator, repo_dir, path, fi, c);
                    }
                }
                try template_repo.add(io, allocator, &edit_files);
                // a cycling subject padded to a c-varying length so the commit
                // list shows messages of different widths, capped at 120.
                var msg_writer = std.Io.Writer.Allocating.init(allocator);
                defer msg_writer.deinit();
                try msg_writer.writer.print("{s}", .{subjects[c % subjects.len]});
                const msg_target = 16 + (c * 41) % 96;
                var mw = c;
                while (true) : (mw += 1) {
                    const word = scatter_words[mw % scatter_words.len];
                    const len = msg_writer.written().len;
                    if (len >= msg_target or len + 1 + word.len > 120) break;
                    try msg_writer.writer.print(" {s}", .{word});
                }
                // the newest commit's message links to the project and runs
                // past what the detail pane reads, so it shows the truncated
                // message and its link.
                if (c == commit_count - 1) {
                    try msg_writer.writer.writeAll("\n\nsee https://github.com/xit-vcs/haxy");
                    for (0..ui.detail_preview_lines) |line| {
                        try msg_writer.writer.print("\n{d} {s}", .{ line, scatter_words[line % scatter_words.len] });
                    }
                }
                const message = try arena.allocator().dupe(u8, msg_writer.written());
                // the newest commit was committed by someone other than its
                // author, so the detail pane shows a committer box.
                const committer: ?[]const u8 = if (c == commit_count - 1) "alice <alice@example.test>" else null;
                _ = try template_repo.commit(io, allocator, .{ .message = message, .committer = committer, .timestamp = base_ts + c * std.time.s_per_day });
                try addNextTags(&template_repo, io, allocator, &tag_num);
            }

            // two more branches forked off master, each adding a single commit
            // that makes a scattered edit to one file. tag each new commit too,
            // and switch back to master after each so the next branch also
            // forks from master and the template ends up back on master.
            const branch_data = [_]struct {
                name: []const u8,
                file: []const u8,
                fi: usize,
                message: []const u8,
                rev: usize,
            }{
                .{ .name = "extra", .file = "src/alpha.txt", .fi = 0, .message = "scatter alpha on the extra branch", .rev = 30 },
                .{ .name = "feature", .file = "src/beta.txt", .fi = 1, .message = "scatter beta on the feature branch", .rev = 31 },
            };
            for (branch_data) |b| {
                try template_repo.addBranch(io, .{ .name = b.name });
                {
                    var to_branch = try template_repo.switchDir(io, allocator, .{ .target = .{ .ref = .{ .kind = .head, .name = b.name } } });
                    defer to_branch.deinit();
                }

                {
                    var repo_dir = try cwd.openDir(io, template_path, .{});
                    defer repo_dir.close(io);
                    try writeScatterFile(io, allocator, repo_dir, b.file, b.fi, b.rev);
                }
                try template_repo.add(io, allocator, &.{b.file});
                _ = try template_repo.commit(io, allocator, .{ .message = b.message, .timestamp = base_ts + b.rev * std.time.s_per_day });
                try addNextTags(&template_repo, io, allocator, &tag_num);

                {
                    var to_master = try template_repo.switchDir(io, allocator, .{ .target = .{ .ref = .{ .kind = .head, .name = "master" } } });
                    defer to_master.deinit();
                }
            }

            // the timestamps issue's description, in paragraphs, so the
            // seeded conflict below can insert and delete among them
            const tz_p1 = "All timestamps in the activity feed render in `UTC` regardless of the system timezone.";
            const tz_p2 = "The tooltip on each entry repeats the same UTC value, so there is *no way* to see the local time without converting by hand.";
            const tz_p3 = "A quick survey of [other clients](https://github.com/xit-vcs/haxy) shows every one of them rendering local time by default.";
            const tz_p4 = "Convert to local time and include the **offset** in tooltips.";

            // the sync issue's description, in paragraphs, so each side of its
            // seeded conflict can rework a different one
            const sync_p1 = "The sync engine only has *unit tests* with mocked transports.";
            const sync_p2 = "Failures seen in production involve reconnects and **partial writes**, which the mocks can't reproduce.";
            const sync_p3 = "Add end-to-end tests that run two instances against a real local server.";

            // seed issues so every repo's issue tracker has content
            const issue_data = [_]struct {
                title: []const u8,
                description: []const u8,
                labels: []const u8,
                status: evt.Issue.Status = .open,
            }{
                .{
                    .title = "Crash on startup when config file is missing",
                    .description = "Running the program without a `config.toml` present dereferences a null pointer and segfaults. Fall back to the built-in defaults and log a **warning** instead.",
                    .labels = "bug priority-high crash",
                },
                .{
                    .title = "Support dark mode in the settings panel",
                    .description = "The settings panel is *always* rendered with the light palette even when the rest of the app is in dark mode. Read the active theme and pick colors accordingly.",
                    .labels = "enhancement ui theme",
                },
                .{
                    .title = "Memory leak when reconnecting after network failure",
                    .description = "Each reconnect allocates a new connection state without freeing the previous one.\n\n> After a flaky network session, memory usage grows by several megabytes per hour.",
                    .labels = "bug memory networking",
                    .status = .closed,
                },
                .{
                    .title = "Document the plugin API",
                    .description = "The plugin interface has no documentation beyond the header comments. Add a guide covering:\n\n- the lifecycle hooks\n- the event callbacks\n- a minimal working plugin",
                    .labels = "documentation plugins",
                },
                .{
                    .title = "Slow file indexing on large directories",
                    .description = "Indexing a directory with more than 100k files takes several minutes because every entry is `stat`'d twice. Cache the first stat result and batch the reads.",
                    .labels = "performance indexing",
                },
                .{
                    .title = "Add keyboard shortcut for quick search",
                    .description = "Opening the search box currently requires clicking the toolbar icon. Bind a shortcut and show it in the tooltip so **keyboard users** can search without the mouse.",
                    .labels = "enhancement ux keyboard",
                },
                .{
                    .title = "Unicode filenames are garbled in the export dialog",
                    .description = "Filenames containing non-ASCII characters display as replacement characters in the export dialog. The dialog decodes the path as *Latin-1* instead of *UTF-8*.",
                    .labels = "bug unicode i18n",
                },
                .{
                    .title = "Flaky test: integration suite times out on CI",
                    .description = "The integration suite intermittently exceeds the CI time limit because the server fixture waits for a fixed 30 seconds:\n\n```\nstd.Io.sleep(io, .fromSeconds(30), .awake);\n```\n\nPoll for readiness instead of sleeping.",
                    .labels = "bug testing ci",
                },
                .{
                    .title = "Upgrade bundled zlib to the latest release",
                    .description = "The vendored zlib is two major releases behind and misses several upstream fixes.\n\n- [ ] update the bundled copy\n- [ ] re-run the compression benchmarks",
                    .labels = "dependencies maintenance",
                },
                .{
                    .title = "Progress bar overshoots 100% during resumed downloads",
                    .description = "Resuming a partial download counts the already-downloaded bytes twice, so the progress bar reads up to **150%**. Subtract the resume offset from the total.",
                    .labels = "bug ui downloads",
                    .status = .closed,
                },
                .{
                    .title = "Config parser rejects trailing commas",
                    .description = "A trailing comma after the last entry in a config block is reported as a syntax error:\n\n```\n[server]\nport = 8080,\n```\n\nMost editors add one automatically, so accept it.",
                    .labels = "bug config parser",
                },
                .{
                    .title = "Add a --json flag to the status command",
                    .description = "Scripts currently scrape the human-readable `status` output, which breaks whenever the format changes. Emit a stable machine-readable JSON form behind a `--json` flag.",
                    .labels = "enhancement cli",
                },
                .{
                    .title = "Race condition between autosave and manual save",
                    .description = "Saving manually while an autosave is in flight can interleave the two writes and **corrupt the file**. Serialize saves through a single queue.",
                    .labels = "bug priority-high data-loss",
                },
                .{
                    .title = "Reduce binary size of release builds",
                    .description = "The release binary has grown past 40 MB, mostly from:\n\n1. debug info\n2. an unused bundled font\n\nStrip symbols and drop the font from the default build.",
                    .labels = "performance build",
                },
                .{
                    .title = "Tooltips flicker when the cursor moves between adjacent buttons",
                    .description = "Moving the cursor across a toolbar hides and re-shows the tooltip for *every* button. Keep the tooltip open with a short grace period between neighbors.",
                    .labels = "bug ui polish",
                },
                .{
                    .title = "Support environment variable expansion in config paths",
                    .description = "Paths in the config file are taken literally, so shared configs can't refer to `$HOME` portably. Expand environment variables when loading.",
                    .labels = "enhancement config",
                },
                .{
                    .title = "Log rotation deletes the newest file instead of the oldest",
                    .description = "When the log directory hits its size cap, the rotation logic sorts by name rather than `mtime` and removes the **most recent** log. Sort by modification time.",
                    .labels = "bug logging",
                    .status = .closed,
                },
                .{
                    .title = "Add man pages for all subcommands",
                    .description = "Only the top-level command has a man page. Generate one per subcommand from the existing `--help` text as part of the release build.",
                    .labels = "documentation cli",
                },
                .{
                    .title = "High CPU usage while idle in the background",
                    .description = "The main loop polls for file changes every 10 ms even when no window is visible.\n\n> Switch to native file watching and idle at zero CPU.",
                    .labels = "performance priority-high",
                },
                .{
                    .title = "Paste from clipboard drops the final newline",
                    .description = "Pasting text that ends with a newline silently trims it, which breaks pasted shell snippets. Preserve the clipboard content *exactly*.",
                    .labels = "bug editor clipboard",
                },
                .{
                    .title = "Improve error message for expired credentials",
                    .description = "## Problem\n\nAn expired token currently surfaces as a bare `401` with no guidance.\n\n## Fix\n\nDetect the expiry case and tell the user how to re-authenticate, linking to the [setup guide](https://github.com/xit-vcs/haxy).",
                    .labels = "enhancement ux auth",
                },
                .{
                    .title = "Crash when window is resized during startup animation",
                    .description = "Resizing the window while the splash animation is running dereferences a **freed** layout node. Cancel the animation before rebuilding the layout.",
                    .labels = "bug crash ui",
                },
                .{
                    .title = "Add integration tests for the sync engine",
                    .description = sync_p1 ++ "\n\n" ++ sync_p2 ++ "\n\n" ++ sync_p3,
                    .labels = "testing sync",
                },
                .{
                    .title = "Timestamps display in UTC instead of local time",
                    .description = tz_p1 ++ "\n\n" ++ tz_p2 ++ "\n\n" ++ tz_p3 ++ "\n\n" ++ tz_p4,
                    .labels = "bug i18n time",
                },
                .{
                    .title = "Deprecate the legacy plugin format",
                    .description = "Both plugin formats are currently loaded, doubling the maintenance surface.\n\n- [ ] warn on legacy plugins this release\n- [ ] drop support in the next",
                    .labels = "maintenance plugins",
                },
            };

            var issue_events: [issue_data.len]evt.EventWithId = undefined;
            for (issue_data, 0..) |issue, i| {
                // the fifth-newest issue's description runs past what the detail
                // pane shows, so it shows the truncated description and its
                // link.
                const description = if (i == issue_data.len - 5)
                    try longDescription(arena.allocator(), issue.description)
                else
                    issue.description;
                issue_events[i] = .{
                    .id = std.fmt.bytesToHex(evt.EventWithId.randomId(prng.random()), .lower),
                    // threads span several weeks, with time for replies on the newest one
                    .timestamp = seedTimestamp(now, i, issue_data.len, 25 * std.time.s_per_day, 3 * std.time.s_per_hour),
                    .author = .{ .name = user_data[i % user_data.len].name, .email = user_data[i % user_data.len].email },
                    .event = .{
                        .issue = .{
                            .title = issue.title,
                            .description = description,
                            .labels = issue.labels,
                            .status = issue.status,
                        },
                    },
                };
            }
            try evt.consume(.local, .repo, .xit, .{}, io, allocator, &template_repo, evt.events_ref, &issue_events);
            // the tip is the branch point for the conflicting edits below
            const seed_tip = (try template_repo.readRef(io, evt.events_ref)) orelse unreachable;

            // two divergent edits per conflicted issue: ours on the events
            // branch, theirs on a temp branch rooted at the seed tip, then a
            // merge. the 4th-newest issue conflicts on title and labels; the
            // 3rd-newest on its description with every hunk auto-resolving
            // (each side reworks a different paragraph); the 2nd-newest on
            // its description with a removal conflict (ours removes a
            // paragraph theirs rewords) and an insertion conflict (each side
            // appends a different closing paragraph).
            {
                const other_ref: xit.ref.Ref = .{ .kind = .head, .name = "haxy/other" };
                const title_issue = issue_data[issue_data.len - 4];
                const sync_issue = issue_data[issue_data.len - 3];
                const desc_issue = issue_data[issue_data.len - 2];

                const ours = [_]evt.EventWithId{ .{
                    .id = issue_events[issue_data.len - 4].id,
                    .timestamp = now - 120 * std.time.s_per_min,
                    .author = .{ .name = user_data[1].name, .email = user_data[1].email },
                    .event = .{ .issue = .{
                        .title = "Crash when resizing the window during the splash animation",
                        .description = title_issue.description,
                        .labels = "bug crash ui priority-high",
                    } },
                }, .{
                    .id = issue_events[issue_data.len - 3].id,
                    .timestamp = now - 115 * std.time.s_per_min,
                    .author = .{ .name = user_data[1].name, .email = user_data[1].email },
                    .event = .{ .issue = .{
                        .title = sync_issue.title,
                        .description = "The sync engine's coverage is *unit tests* only, with every transport mocked out." ++ "\n\n" ++
                            sync_p2 ++ "\n\n" ++ sync_p3,
                        .labels = sync_issue.labels,
                    } },
                }, .{
                    .id = issue_events[issue_data.len - 2].id,
                    .timestamp = now - 110 * std.time.s_per_min,
                    .author = .{ .name = user_data[1].name, .email = user_data[1].email },
                    .event = .{ .issue = .{
                        .title = desc_issue.title,
                        .description = tz_p1 ++ "\n\n" ++ tz_p2 ++ "\n\n" ++ tz_p4 ++ "\n\n" ++
                            "> The confusion is worst for teams spread across timezones, who each read a different wall-clock time from the same feed.",
                        .labels = desc_issue.labels,
                    } },
                } };
                const theirs = [_]evt.EventWithId{ .{
                    .id = issue_events[issue_data.len - 4].id,
                    .timestamp = now - 105 * std.time.s_per_min,
                    .author = .{ .name = user_data[2].name, .email = user_data[2].email },
                    .event = .{ .issue = .{
                        .title = "Segfault on early window resize",
                        .description = title_issue.description,
                        .labels = "bug crash rendering",
                    } },
                }, .{
                    .id = issue_events[issue_data.len - 3].id,
                    .timestamp = now - 100 * std.time.s_per_min,
                    .author = .{ .name = user_data[2].name, .email = user_data[2].email },
                    .event = .{ .issue = .{
                        .title = sync_issue.title,
                        .description = sync_p1 ++ "\n\n" ++ sync_p2 ++ "\n\n" ++
                            "Add end-to-end tests that drive two live instances against a local server on **every** CI run.",
                        .labels = sync_issue.labels,
                    } },
                }, .{
                    .id = issue_events[issue_data.len - 2].id,
                    .timestamp = now - 95 * std.time.s_per_min,
                    .author = .{ .name = user_data[2].name, .email = user_data[2].email },
                    .event = .{ .issue = .{
                        .title = desc_issue.title,
                        .description = tz_p1 ++ "\n\n" ++ tz_p2 ++ "\n\n" ++
                            "Most other clients already render local time by default, which makes our `UTC` output stand out as a bug." ++ "\n\n" ++ tz_p4 ++ "\n\n" ++
                            "Log exports inherit the same UTC rendering, so downstream tooling has to *guess* the source timezone.",
                        .labels = desc_issue.labels,
                    } },
                } };

                try evt.consume(.local, .repo, .xit, .{}, io, allocator, &template_repo, evt.events_ref, &ours);

                try commitEventsAtRef(io, allocator, &template_repo, other_ref, &theirs, seed_tip);

                {
                    var to_events = try template_repo.switchDir(io, allocator, .{ .target = .{ .ref = evt.events_ref } });
                    defer to_events.deinit();
                }
                {
                    var merge = try template_repo.merge(io, allocator, .{ .kind = .full, .action = .{ .new = .{ .source = &.{.{ .ref = other_ref }} } } }, null);
                    defer merge.deinit();
                    if (merge.result != .success) return error.MergeFailed;
                }
                {
                    var to_master = try template_repo.switchDir(io, allocator, .{ .target = .{ .ref = .{ .kind = .head, .name = "master" } } });
                    defer to_master.deinit();
                }
                try template_repo.removeBranch(io, .{ .name = other_ref.name });
            }

            try evt.consume(.local, .repo, .xit, .{}, io, allocator, &template_repo, evt.events_ref, &.{});

            // seed a small comment tree on the newest issue
            var comment_ids: [5][evt.event_id_size]u8 = undefined;
            for (&comment_ids) |*id| id.* = evt.EventWithId.randomId(prng.random());

            const comment_bodies = [_][]const u8{
                "I can take this. The compatibility scanner already reports which repositories still use the **legacy** format.",
                "Can we keep loading legacy plugins for *one release* after the warning lands? That would give downstream maintainers time to migrate.",
                "That sounds good. I'll include the scanner output in the warning so each affected plugin is named:\n\n```\nwarning: plugins/foo.so uses the legacy format\n```",
                "Please include the replacement manifest path too. That should make the warning actionable without opening the [migration guide](https://github.com/xit-vcs/haxy).",
                "I'll add release-note text once the warning format is settled:\n\n- [x] draft the summary\n- [ ] list the affected plugins",
            };

            var comment_events: [comment_ids.len]evt.EventWithId = undefined;
            for (&comment_events, 0..) |*event, i| {
                event.* = .{
                    .id = std.fmt.bytesToHex(comment_ids[i], .lower),
                    .timestamp = seedTimestamp(now, i, comment_events.len, 2 * std.time.s_per_hour, 45),
                    .author = .{ .name = user_data[(i + 1) % user_data.len].name, .email = user_data[(i + 1) % user_data.len].email },
                    .event = .{ .comment = .{
                        .thread_id = issue_events[issue_events.len - 1].id,
                        .parent_id = switch (i) {
                            0, 1 => issue_events[issue_events.len - 1].id,
                            2, 4 => std.fmt.bytesToHex(comment_ids[0], .lower),
                            3 => std.fmt.bytesToHex(comment_ids[2], .lower),
                            else => unreachable,
                        },
                        .body = comment_bodies[i],
                    } },
                };
            }
            try evt.consume(.local, .repo, .xit, .{}, io, allocator, &template_repo, evt.events_ref, &comment_events);

            // assign a few issues so the assignee filter has something to show:
            // alice and bobby share the newest issue, alice also holds the one
            // before it, and admin an older one
            const assignment_data = [_]struct { issue: usize, user: usize }{
                .{ .issue = issue_data.len - 1, .user = 1 },
                .{ .issue = issue_data.len - 1, .user = 2 },
                .{ .issue = issue_data.len - 2, .user = 1 },
                .{ .issue = issue_data.len - 5, .user = 0 },
            };
            var assignment_events: [assignment_data.len]evt.EventWithId = undefined;
            for (&assignment_events, assignment_data, 0..) |*event, assignment, i| {
                const thread_id = issue_events[assignment.issue].id;
                const email = user_data[assignment.user].email;
                event.* = .{
                    .id = std.fmt.bytesToHex(evt.Assignment.idOf(&try evt.parseEventId(&thread_id), email), .lower),
                    .timestamp = seedTimestamp(now, i, assignment_events.len, 90 * std.time.s_per_min, 20 * std.time.s_per_min),
                    .author = .{ .name = user_data[0].name, .email = user_data[0].email },
                    .event = .{ .assign = .{ .thread_id = thread_id, .email = email } },
                };
            }
            try evt.consume(.local, .repo, .xit, .{}, io, allocator, &template_repo, evt.events_ref, &assignment_events);

            // a comment on admin's assigned issue, which notifies admin as its assignee
            {
                const thread_id = issue_events[issue_data.len - 5].id;
                admin_thread_ids[1] = try evt.parseEventId(&thread_id);
                try evt.consume(.local, .repo, .xit, .{}, io, allocator, &template_repo, evt.events_ref, &.{.{
                    .id = std.fmt.bytesToHex(evt.EventWithId.randomId(prng.random()), .lower),
                    .timestamp = now - 15 * std.time.s_per_min,
                    .author = .{ .name = user_data[3].name, .email = user_data[3].email },
                    .event = .{ .comment = .{ .thread_id = thread_id, .parent_id = thread_id, .body = "Is this still on your list? I can pick it up if you're busy." } },
                }});
            }

            const discussion_data = [_]struct {
                title: []const u8,
                description: []const u8,
                labels: []const u8,
            }{
                .{
                    .title = "How should plugins declare capabilities?",
                    .description = "I'd like the manifest to make **privileged** capabilities explicit without making simple plugins verbose.",
                    .labels = "plugins design",
                },
                .{
                    .title = "Ideas for making large repositories faster",
                    .description = "This is a place to collect *profiling results* and discuss which indexing work is worth pursuing first.",
                    .labels = "performance indexing",
                },
                .{
                    .title = "What should the next release focus on?",
                    .description = "Let's compare the most important reliability fixes with the larger features already in progress, starting from https://github.com/xit-vcs/haxy.",
                    .labels = "release planning",
                },
                .{
                    .title = "Improving keyboard navigation",
                    .description = "Share workflows that still **require a mouse** and suggestions for making their focus behavior predictable.",
                    .labels = "ui keyboard accessibility",
                },
                .{
                    .title = "Configuration format discussion",
                    .description = "Should the next configuration format favor *strict validation* or accept common conveniences such as trailing commas?",
                    .labels = "config design",
                },
            };

            var discussion_events: [discussion_data.len]evt.EventWithId = undefined;
            for (discussion_data, 0..) |discussion, i| {
                discussion_events[i] = .{
                    .id = std.fmt.bytesToHex(evt.EventWithId.randomId(prng.random()), .lower),
                    .timestamp = seedTimestamp(now, i, discussion_data.len, 21 * std.time.s_per_day, 2 * std.time.s_per_hour),
                    .author = .{ .name = user_data[i % user_data.len].name, .email = user_data[i % user_data.len].email },
                    .event = .{ .discuss = .{
                        .title = discussion.title,
                        .description = discussion.description,
                        .labels = discussion.labels,
                    } },
                };
            }
            try evt.consume(.local, .repo, .xit, .{}, io, allocator, &template_repo, evt.events_ref, &discussion_events);
            admin_thread_ids[0] = try evt.parseEventId(&discussion_events[0].id);

            var discussion_comment_ids: [discussion_data.len][3][evt.event_id_size]u8 = undefined;
            for (&discussion_comment_ids) |*ids| {
                for (ids) |*id| id.* = evt.EventWithId.randomId(prng.random());
            }
            var discussion_comment_events: [discussion_data.len * 3]evt.EventWithId = undefined;
            for (&discussion_comment_events, 0..) |*event, i| {
                const discussion_index = i / 3;
                const comment_index = i % 3;
                event.* = .{
                    .id = std.fmt.bytesToHex(discussion_comment_ids[discussion_index][comment_index], .lower),
                    .timestamp = seedTimestamp(now, i, discussion_comment_events.len, 90 * std.time.s_per_min, 30),
                    .author = .{ .name = user_data[(i + 1) % user_data.len].name, .email = user_data[(i + 1) % user_data.len].email },
                    .event = .{ .comment = .{
                        .thread_id = discussion_events[discussion_index].id,
                        .parent_id = if (comment_index < 2)
                            discussion_events[discussion_index].id
                        else
                            std.fmt.bytesToHex(discussion_comment_ids[discussion_index][0], .lower),
                        .body = switch (comment_index) {
                            0 => "My preference is to start with the **smallest useful version** and expand it after we have real usage to learn from.",
                            1 => "It would help to *write down* the tradeoffs we are accepting so the decision is easy to revisit later.",
                            2 => "> A narrow first version\n\nAgreed. It should also make it easier to keep the implementation understandable.",
                            else => unreachable,
                        },
                    } },
                };
            }
            try evt.consume(.local, .repo, .xit, .{}, io, allocator, &template_repo, evt.events_ref, &discussion_comment_events);
            try template_repo.patchAll(io, allocator, null);
            try template_repo.addConfig(io, allocator, .{ .name = "core.bare", .value = "true" });
            try transaction(io, &template_repo, Reindex{ .io = io, .allocator = allocator, .core = &template_repo.core, .commits = true });
            // clear history only after indexing has written its transactions.
            {
                const moment = try evt.currentMoment(.{}, &template_repo);
                const roots = try evt.PatchRev.gcRoots(rp.Repo(.xit, .{}).DB, .sha1, allocator, moment);
                defer allocator.free(roots);
                _ = try template_repo.garbageCollect(io, allocator, .{ .extra_roots = roots }, null);
            }
        }

        // copy the template to each repo's on-disk location, named by its
        // hex-encoded event id. the template repo is deinitialized above, so its
        // db file is fully written before we copy it.
        {
            var template_dir = try cwd.openDir(io, template_path, .{});
            defer template_dir.close(io);
            var template_repo_dir = try template_dir.openDir(io, ".xit", .{ .iterate = true });
            defer template_repo_dir.close(io);

            for (repo_event_ids, 0..) |id_bytes, repo_index| {
                const repo_path = try evt.repoPath(arena.allocator(), users_path, &user_ids[repo_data[repo_index].user_index], &id_bytes);
                {
                    var dest_dir = try cwd.createDirPathOpen(io, repo_path, .{});
                    defer dest_dir.close(io);
                    var dest_repo_dir = try dest_dir.createDirPathOpen(io, ".xit", .{});
                    defer dest_repo_dir.close(io);
                    try copyDir(io, template_repo_dir, dest_repo_dir);
                }

                if (repo_index + 1 == repo_data.len) {
                    var target_repo = try rp.Repo(.xit, .{}).open(io, allocator, .{ .path = repo_path, .require_repo_root = true });
                    defer target_repo.deinit(io, allocator);
                    admin_thread_ids[2] = try seedPatches(io, allocator, server_path, &repo, &target_repo, &repo_event_ids[repo_index], repo_data[repo_index].name, &user_ids[repo_data[repo_index].user_index], &admin_user_id, prng.random(), now);
                }
            }
        }

        // seeding consumed locally, which notifies nobody, so involve admin in its threads as the
        // server would have, then deliver each transaction of its own repos
        for (repo_data, repo_event_ids, 0..) |r, id_bytes, repo_index| {
            if (r.user_index != 0) continue;
            const location: evt.RepoLocation = .{ .owner_id = user_ids[r.user_index], .repo_id = id_bytes };
            // only the last repo has patches
            const thread_ids: []const [evt.event_id_size]u8 = if (repo_index + 1 == repo_data.len) &admin_thread_ids else admin_thread_ids[0..2];
            for (thread_ids) |*thread_id| try notify.writeMode(io, allocator, users_path, &admin_user_id, &location, thread_id, .involved, .{ .name = user_data[0].name, .email = user_data[0].email });

            const repo_path = try evt.repoPath(arena.allocator(), users_path, &location.owner_id, &location.repo_id);
            var target_repo = try rp.Repo(.xit, .{}).open(io, allocator, .{ .path = repo_path, .require_repo_root = true });
            defer target_repo.deinit(io, allocator);
            const index_cursor = try (try evt.currentMoment(.{}, &target_repo)).getCursor(hash.hashInt(.sha1, evt.moment_index_key)) orelse return error.CursorNotFound;
            const current = try index_cursor.readUint();
            for (0..current + 1) |moment_index| {
                notify.deliverTransaction(io, allocator, .{ .users_path = users_path, .admin_repo_path = work_path }, .{}, &target_repo, moment_index, null, null);
            }
        }

        break :blk try ui.Session.init(&session_arena, &repo, .{ .user_id = &admin_user_id });
    };
    session.is_terminal = true;
    session.color = std.mem.eql(u8, init.environ_map.get("NO_COLOR") orelse "", "");
    session.data.git_ssh_prefix = git_ssh_prefix;

    // start the server

    // let the native TUI's page builders open the on-disk repos for the file tree
    session.io = io;
    session.users_path = try std.Io.Dir.path.join(session_arena.allocator(), &.{ server_path, "users" });

    // leave a one-shot session for the first browser to hit the web ui, so it
    // starts logged in as admin
    {
        var data_dir = try cwd.createDirPathOpen(io, server_path, .{});
        defer data_dir.close(io);
        const store = try hx.web.SessionStore.init(io, data_dir);
        defer store.deinit();
        const token = try store.create(&admin_user_id);
        try store.offerAutoLogin(&token);
    }

    if (cli) {
        var stdout_writer = std.Io.File.stdout().writerStreaming(io, &.{});
        var stderr_writer = std.Io.File.stderr().writerStreaming(io, &.{});
        const run_opts = hx.main.RunOpts{ .out = &stdout_writer.interface, .err = &stderr_writer.interface };

        const Runnable = struct {
            io: std.Io,
            key_path: []const u8,

            pub fn run(self: @This(), web_url: []const u8, ssh_url_maybe: ?[]const u8) !void {
                _ = web_url;
                const ssh_url = ssh_url_maybe orelse return error.SshDisabled;
                std.debug.print(
                    \\
                    \\connect to the TUI with:
                    \\  ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null {s}
                    \\
                    \\create a git repo and push over SSH:
                    \\  mkdir -p temp-try/client/test
                    \\  cd temp-try/client/test
                    \\  git init
                    \\  echo "hello" > hello.txt
                    \\  git add hello.txt
                    \\  git commit -m "let there be light"
                    \\  GIT_SSH_COMMAND='ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o IdentitiesOnly=yes -i {s}' git push {s}/admin:test HEAD:master
                    \\
                    \\to quit, press enter.
                    \\
                , .{ ssh_url, self.key_path, ssh_url });
                // portable stdin read via std.Io — equivalent to the
                // std.posix.read(STDIN_FILENO, ...) that doesn't compile
                // on windows.
                var buf: [1]u8 = undefined;
                var stdin_reader = std.Io.File.stdin().reader(self.io, &buf);
                _ = stdin_reader.interface.takeByte() catch {};
            }
        };

        try srv.run(.xit, .{}, io, allocator, cwd_path, serve_options, run_opts.err, Runnable{ .io = io, .key_path = key_path });
    } else {
        var null_writer = std.Io.Writer.Discarding.init(&.{});
        const run_opts = hx.main.RunOpts{ .out = &null_writer.writer, .err = &null_writer.writer };

        const Runnable = struct {
            io: std.Io,
            allocator: std.mem.Allocator,
            session: *ui.Session,
            repo: *Repo,

            pub fn run(self: @This(), web_url: []const u8, ssh_url: ?[]const u8) !void {
                // launch the TUI; the footer points at whatever port was bound
                self.session.web_url = web_url;
                self.session.data.git_http_url = web_url;
                self.session.data.git_ssh_url = ssh_url;
                try hx.ui.run(self.io, self.allocator, self.session, self.repo);
            }
        };

        try srv.run(.xit, .{}, io, allocator, cwd_path, serve_options, run_opts.err, Runnable{ .io = io, .allocator = allocator, .session = &session, .repo = &repo });
    }
}

// words cycled through to pad generated lines into prose-like content
const scatter_words = [_][]const u8{
    "lorem",   "ipsum",  "dolor",  "sit",    "amet",   "consectetur",
    "quantum", "vector", "matrix", "buffer", "kernel", "socket",
    "falcon",  "otter",  "badger", "walrus", "ferret", "marmot",
    "scatter", "gather", "encode", "decode", "render", "commit",
};

fn longDescription(allocator: std.mem.Allocator, initial: []const u8) ![]u8 {
    var writer = std.Io.Writer.Allocating.init(allocator);
    defer writer.deinit();
    try writer.writer.print("{s}\n", .{initial});
    for (0..ui.detail_preview_lines) |line|
        try writer.writer.print("\n- {d} {s}", .{ line, scatter_words[line % scatter_words.len] });
    return writer.toOwnedSlice();
}

// write `path` as 40 lines of mostly-stable filler. revision `c` and file
// index `fi` shift which lines change and the words used, so each (c, fi)
// yields a distinct multi-hunk diff against the previous revision. untouched
// lines stay byte-identical across revisions, so a bump in `c` is a scatter of
// small hunks rather than a full rewrite.
fn writeScatterFile(io: std.Io, allocator: std.mem.Allocator, repo_dir: std.Io.Dir, path: []const u8, fi: usize, c: usize) !void {
    const content = try scatterContent(allocator, fi, c, null);
    defer allocator.free(content);
    const file = try repo_dir.createFile(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, content);
}

const ScatterEdit = struct { line: usize, text: []const u8 };

fn scatterContent(allocator: std.mem.Allocator, fi: usize, c: usize, replacement: ?ScatterEdit) ![]u8 {
    var writer = std.Io.Writer.Allocating.init(allocator);
    defer writer.deinit();
    for (0..40) |line| {
        if (replacement) |edit| if (line == edit.line) {
            try writer.writer.print("{s}\n", .{edit.text});
            continue;
        };
        const start = writer.written().len;
        if ((line + fi + c) % 8 == 0) {
            const tag = scatter_words[(line + fi + c * 3) % scatter_words.len];
            try writer.writer.print("rev {d} {s}", .{ c, tag });
        }
        const target = 40 + (line * 17 + fi * 23) % 70;
        var w = line + fi;
        while (true) : (w += 1) {
            const word = scatter_words[w % scatter_words.len];
            const len = writer.written().len - start;
            if (len >= target or len + 1 + word.len > 120) break;
            if (len == 0)
                try writer.writer.print("{s}", .{word})
            else
                try writer.writer.print(" {s}", .{word});
        }
        try writer.writer.writeByte('\n');
    }
    return writer.toOwnedSlice();
}

// tag the current HEAD with the next three sequential versions, so the refs
// tab has enough tags to page through
fn addNextTags(repo: *rp.Repo(.xit, .{}), io: std.Io, allocator: std.mem.Allocator, n: *usize) !void {
    for (0..3) |_| {
        var buf: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "v{d}", .{n.*});
        _ = try repo.addTag(io, allocator, .{ .name = name });
        n.* += 1;
    }
}

fn commitTree(
    io: std.Io,
    allocator: std.mem.Allocator,
    repo: *rp.Repo(.xit, .{}),
    oid: *const [hash.hexLen(.sha1)]u8,
) ![hash.hexLen(.sha1)]u8 {
    var moment = try repo.core.latestMoment();
    const state = rp.Repo(.xit, .{}).State(.read_only){ .core = &repo.core, .extra = .{ .moment = &moment } };
    var object = try obj.Object(.xit, .{}).init(state, io, allocator, oid);
    defer object.deinit();
    return switch (object.content) {
        .commit => |commit| commit.tree,
        else => error.InvalidObject,
    };
}

// distribute a seed batch from oldest to newest relative to this run.
fn seedTimestamp(now: u64, index: usize, count: usize, oldest_age: u64, newest_age: u64) u64 {
    const age = if (count > 1) oldest_age - (oldest_age - newest_age) * index / (count - 1) else newest_age;
    return now - age;
}

fn seedPatchRevision(
    io: std.Io,
    allocator: std.mem.Allocator,
    users_path: []const u8,
    forker_id: *const [evt.event_id_size]u8,
    patch_id: *const [evt.event_id_size]u8,
    title: []const u8,
    author: evt.CommitAuthor,
    timestamp: u64,
    random: std.Random,
    base_oid: [hash.hexLen(.sha1)]u8,
    path: []const u8,
    contents: []const []const u8,
    // a base file the last commit removes
    removed_path: ?[]const u8,
) !void {
    const patch_hex = std.fmt.bytesToHex(patch_id.*, .lower);
    const fork_path = try fork.forkPath(allocator, users_path, forker_id, patch_id);
    defer allocator.free(fork_path);
    var fork_repo = try rp.Repo(.xit, .{}).open(io, allocator, .{ .path = fork_path, .require_repo_root = true });
    defer fork_repo.deinit(io, allocator);

    try fork_repo.addConfig(io, allocator, .{ .name = "core.bare", .value = "false" });
    {
        var reset = try fork_repo.reset(io, allocator, .{ .target = .{ .oid = &base_oid } });
        defer reset.deinit();
    }
    const base_tree_oid = try commitTree(io, allocator, &fork_repo, &base_oid);
    var source_oid = base_oid;
    var fork_dir = try std.Io.Dir.cwd().openDir(io, fork_path, .{});
    defer fork_dir.close(io);
    var writer = std.Io.Writer.Allocating.init(allocator);
    defer writer.deinit();
    if (std.Io.Dir.path.dirname(path)) |dir| try fork_dir.createDirPath(io, dir);
    const commit_count = contents.len + @intFromBool(removed_path != null);
    for (contents, 0..) |content, i| {
        {
            const file = try fork_dir.createFile(io, path, .{});
            defer file.close(io);
            try file.writeStreamingAll(io, content);
        }
        try fork_repo.add(io, allocator, &.{path});
        writer.clearRetainingCapacity();
        try writer.writer.print("{s} ({d}/{d})", .{ title, i + 1, commit_count });
        source_oid = try fork_repo.commit(io, allocator, .{ .message = writer.written(), .timestamp = timestamp + i });
    }
    if (removed_path) |removed| {
        // the bare fork never checked the base files out, so only the index drops it
        try fork_repo.remove(io, allocator, &.{removed}, .{ .update_work_dir = false });
        writer.clearRetainingCapacity();
        try writer.writer.print("{s} ({d}/{d})", .{ title, commit_count, commit_count });
        source_oid = try fork_repo.commit(io, allocator, .{ .message = writer.written(), .timestamp = timestamp + contents.len });
    }
    try fork_repo.patchAll(io, allocator, null);
    try fork_repo.addConfig(io, allocator, .{ .name = "core.bare", .value = "true" });
    try transaction(io, &fork_repo, Reindex{ .io = io, .allocator = allocator, .core = &fork_repo.core, .commits = false });
    _ = try fork_repo.garbageCollect(io, allocator, .{}, null);
    try fork_dir.deleteFile(io, path);
    const revision_id = evt.EventWithId.randomId(random);
    const head_tree_oid = try commitTree(io, allocator, &fork_repo, &source_oid);
    const revision: evt.PatchRev = .{
        .base_oid = &base_oid,
        .source_oid = &source_oid,
        .message = title,
    };
    const revision_timestamp = timestamp + 3;
    const tree_entries = [_]evt.EventTreeEntry{
        .{ .tree = .{ .name = "base", .oid = &base_tree_oid } },
        .{ .tree = .{ .name = "head", .oid = &head_tree_oid } },
    };
    try evt.consume(.{ .server = .{ .users_path = users_path } }, .fork, .xit, .{}, io, allocator, &fork_repo, evt.events_ref, &.{.{
        .id = std.fmt.bytesToHex(revision_id, .lower),
        .timestamp = revision_timestamp,
        .author = author,
        .tree_entries = &tree_entries,
        .event = .{ .patchrev = revision },
    }});

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const moment = try evt.currentMoment(.{}, &fork_repo);
    const revision_record = (try evt.PatchRev.readById(evt.EventDB(.sha1), .sha1, moment, &arena, &revision_id)) orelse return error.NotFound;
    const patch_record = (try evt.Patch.readById(evt.EventDB(.sha1), .sha1, moment, &arena, patch_id)) orelse return error.NotFound;
    var patch = patch_record.event;
    patch.revision = evt.Patch.Revision.fromRecord(revision_id, revision_record);
    try evt.consume(.{ .server = .{ .users_path = users_path } }, .fork, .xit, .{}, io, allocator, &fork_repo, evt.events_ref, &.{.{
        .id = patch_hex,
        .timestamp = revision_timestamp + 1,
        .author = author,
        .event = .{ .patch = patch },
    }});
}

// returns the newest patch, the one the seeded comments are on
fn seedPatches(
    io: std.Io,
    allocator: std.mem.Allocator,
    server_path: []const u8,
    admin_repo: *rp.Repo(.xit, evt.admin_repo_opts),
    target_repo: *rp.Repo(.xit, .{}),
    repo_id: *const [evt.event_id_size]u8,
    repo_name: []const u8,
    repo_user_id: *const [evt.event_id_size]u8,
    user_id: *const [evt.event_id_size]u8,
    random: std.Random,
    now: u64,
) ![evt.event_id_size]u8 {
    const patch_data = [_]struct {
        title: []const u8,
        description: []const u8,
        labels: []const u8,
        status: ?evt.Patch.StatusKind,
        alpha_edit: ?ScatterEdit = null,
        // based behind master, so merging it makes a merge commit
        behind_master: bool = false,
        // a base file the patch removes
        removed_path: ?[]const u8 = null,
    }{
        .{
            .title = "Draft a faster dependency scanner",
            .description = "Rework dependency discovery so a **large workspace** can be scanned without repeatedly opening the same manifests.",
            .labels = "performance build",
            .status = null,
        },
        .{
            .title = "Remove the legacy configuration loader",
            .description = "Delete the compatibility loader now that the replacement format has shipped and the migration warning has been available for a *full release*.",
            .labels = "cleanup config",
            .status = .merged,
            .behind_master = true,
        },
        .{
            .title = "Cache parsed manifests between commands",
            .description = "Keep parsed manifests in the command `Context` so consecutive operations do not repeat identical filesystem and parsing work.",
            .labels = "performance cache",
            .status = .closed,
        },
        .{
            .title = "Add structured output to the inspect command",
            .description = "Add a stable JSON representation of `inspect` results for scripts and editor integrations.",
            .labels = "enhancement cli",
            .status = .open,
            .removed_path = "docs/dev/contribute.md",
        },
        .{
            .title = "Edit an adjacent line in alpha.txt",
            .description = "This patch can be cleanly merged by haxy, while git throws a **merge conflict**!",
            .labels = "merge",
            .status = .open,
            .alpha_edit = .{ .line = 2, .text = "adjust alpha beside the latest scatter edit" },
        },
        .{
            .title = "Edit a conflicting line in alpha.txt",
            .description = "Both source and squash merges conflict with a different edit to the *same line* on master.",
            .labels = "merge",
            .status = .open,
            .alpha_edit = .{ .line = 3, .text = "replace alpha with a conflicting edit" },
        },
    };

    const users_path = try std.Io.Dir.path.join(allocator, &.{ server_path, "users" });
    defer allocator.free(users_path);
    const patch_author = evt.CommitAuthor{ .name = "admin", .email = "admin@example.test" };
    var patch_ids: [patch_data.len][evt.event_id_size]u8 = undefined;
    for (patch_data, 0..) |patch, i| {
        const timestamp = seedTimestamp(now, i, patch_data.len, 25 * std.time.s_per_day, 3 * std.time.s_per_hour);
        patch_ids[i] = evt.EventWithId.randomId(random);
        const patch_hex = std.fmt.bytesToHex(patch_ids[i], .lower);
        const path = try fork.create(.{}, io, allocator, users_path, .{
            .id = patch_hex,
            .user_id = user_id.*,
            .repo_id = repo_id.*,
            .repo_user_id = repo_user_id.*,
            .repo_name = repo_name,
            .title = patch.title,
            .description = patch.description,
            .labels = patch.labels,
            .target_branch = "master",
            .author = patch_author,
            .timestamp = timestamp,
        });
        allocator.free(path);

        // prepare the patch's base and file contents, then seed its commits and revision
        {
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const aa = arena.allocator();
            var base_oid = (try target_repo.readRef(io, .{ .kind = .head, .name = "master" })) orelse return error.NotFound;
            if (patch.alpha_edit != null or patch.behind_master) {
                // v30 precedes the last scatter commit, even after the sample merge
                const tag_oid = (try target_repo.readRef(io, .{ .kind = .tag, .name = "v30" })) orelse return error.NotFound;
                var moment = try target_repo.core.latestMoment();
                const state = rp.Repo(.xit, .{}).State(.read_only){ .core = &target_repo.core, .extra = .{ .moment = &moment } };
                var tag = try obj.Object(.xit, .{}).init(state, io, allocator, &tag_oid);
                defer tag.deinit();
                base_oid = switch (tag.content) {
                    .tag => |value| value.target,
                    else => return error.InvalidObject,
                };
            }
            var contents: [3][]const u8 = undefined;
            const file_path: []const u8, const count: usize = if (patch.alpha_edit) |edit| blk: {
                // rev 29 first changes line 4; edit that line or the one above it
                contents[0] = try scatterContent(aa, 0, 28, edit);
                break :blk .{ "src/alpha.txt", 1 };
            } else blk: {
                var writer = std.Io.Writer.Allocating.init(allocator);
                defer writer.deinit();
                for (&contents, 0..) |*content, part| {
                    try writer.writer.print("{s}: part {d}\n", .{ patch.title, part + 1 });
                    content.* = try aa.dupe(u8, writer.written());
                }
                break :blk .{ "patch.txt", contents.len };
            };
            try seedPatchRevision(io, allocator, users_path, user_id, &patch_ids[i], patch.title, patch_author, timestamp + 1, random, base_oid, file_path, contents[0..count], patch.removed_path);
        }
        const status = patch.status orelse continue;
        try pch.publish(.{}, io, allocator, .{ .users_path = users_path }, admin_repo, target_repo, .{
            .id = patch_hex,
            .user_id = user_id.*,
            .repo_id = repo_id.*,
            .author = patch_author,
            .timestamp = timestamp + 6,
        });

        if (status == .merged) {
            try pch.mergeAndRemoveFork(.{}, io, allocator, .{ .users_path = users_path }, target_repo, .{
                .id = patch_hex,
                .revision = .source,
                .author = patch_author,
                .timestamp = timestamp + 7,
            });
        } else if (status != .open) {
            try evt.Patch.update(.{ .server = .{ .users_path = users_path } }, .xit, .{}, io, allocator, target_repo, &patch_ids[i], .{ .status = status }, patch_author);
        }
    }

    // seed a small comment tree on the newest patch
    var comment_ids: [5][evt.event_id_size]u8 = undefined;
    for (&comment_ids) |*id| id.* = evt.EventWithId.randomId(random);
    const comment_bodies = [_][]const u8{
        "This also needs to preserve the **executable bit** for files nested inside generated directories.",
        "I tested both paths:\n\n- the archive path\n- the direct-copy path\n\nBoth currently lose the mode.",
        "The `ArchiveWriter` is the right place to centralize it, since every exporter already goes through that layer.",
        "Please include a regression fixture with a *mix* of executable and ordinary files.",
        "I'll add that fixture and cover both supported archive formats:\n\n1. tar\n2. zip",
    };
    var comments: [comment_ids.len]evt.EventWithId = undefined;
    for (&comments, 0..) |*comment, i| {
        comment.* = .{
            .id = std.fmt.bytesToHex(comment_ids[i], .lower),
            .timestamp = seedTimestamp(now, i, comments.len, 2 * std.time.s_per_hour, 45),
            .author = .{ .name = if (i % 2 == 0) "alice" else "bobby", .email = if (i % 2 == 0) "alice@example.test" else "bobby@example.test" },
            .event = .{ .comment = .{
                .thread_id = std.fmt.bytesToHex(patch_ids[patch_ids.len - 1], .lower),
                .parent_id = switch (i) {
                    0, 1 => std.fmt.bytesToHex(patch_ids[patch_ids.len - 1], .lower),
                    2, 4 => std.fmt.bytesToHex(comment_ids[0], .lower),
                    3 => std.fmt.bytesToHex(comment_ids[2], .lower),
                    else => unreachable,
                },
                .body = comment_bodies[i],
            } },
        };
    }
    try evt.consume(.{ .server = .{ .users_path = users_path } }, .repo, .xit, .{}, io, allocator, target_repo, evt.events_ref, &comments);

    // create divergent metadata edits on the next three patches
    var patch_arena = std.heap.ArenaAllocator.init(allocator);
    defer patch_arena.deinit();
    const moment = try evt.currentMoment(.{}, target_repo);
    var values: [3]evt.Patch = undefined;
    for (1..4) |i| {
        const record = (try evt.Patch.readById(evt.EventDB(.sha1), .sha1, moment, &patch_arena, &patch_ids[i])) orelse return error.NotFound;
        values[i - 1] = record.event;
    }
    var ours_values = values;
    ours_values[0].title = "Drop the legacy configuration loader";
    ours_values[0].labels = "cleanup config breaking";
    const closed_description = try longDescription(
        patch_arena.allocator(),
        "## Summary\n\nCache parsed manifests for the lifetime of a command invocation and invalidate entries when their files change.",
    );
    ours_values[1].description = closed_description;
    ours_values[2].description = "Add JSON output to `inspect` with versioned field names and deterministic object ordering.";
    var theirs_values = values;
    theirs_values[0].title = "Delete compatibility configuration support";
    theirs_values[0].labels = "config maintenance";
    theirs_values[1].description = "Keep a process-wide manifest cache shared by **every** command and refresh it after writes.";
    theirs_values[2].description = "Expose `inspect` results as newline-delimited JSON so callers can stream large repositories.";

    const seed_tip = (try target_repo.readRef(io, evt.events_ref)) orelse return error.NotFound;
    const other_ref = xit.ref.Ref{ .kind = .head, .name = "haxy/patch-other" };
    var ours = [_]evt.EventWithId{
        .{
            .id = std.fmt.bytesToHex(patch_ids[1], .lower),
            .timestamp = now - 30 * std.time.s_per_min,
            .author = .{ .name = "alice", .email = "alice@example.test" },
            .event = .{ .patch = ours_values[0] },
        },
        .{
            .id = std.fmt.bytesToHex(patch_ids[2], .lower),
            .timestamp = now - 29 * std.time.s_per_min,
            .author = .{ .name = "alice", .email = "alice@example.test" },
            .event = .{ .patch = ours_values[1] },
        },
        .{
            .id = std.fmt.bytesToHex(patch_ids[3], .lower),
            .timestamp = now - 28 * std.time.s_per_min,
            .author = .{ .name = "alice", .email = "alice@example.test" },
            .event = .{ .patch = ours_values[2] },
        },
    };

    var theirs = ours;
    theirs[0].timestamp = now - 25 * std.time.s_per_min;
    theirs[0].author = .{ .name = "bobby", .email = "bobby@example.test" };
    theirs[0].event.patch = theirs_values[0];
    theirs[1].timestamp = now - 24 * std.time.s_per_min;
    theirs[1].author = .{ .name = "bobby", .email = "bobby@example.test" };
    theirs[1].event.patch = theirs_values[1];
    theirs[2].timestamp = now - 23 * std.time.s_per_min;
    theirs[2].author = .{ .name = "bobby", .email = "bobby@example.test" };
    theirs[2].event.patch = theirs_values[2];

    try evt.consume(.{ .server = .{ .users_path = users_path } }, .repo, .xit, .{}, io, allocator, target_repo, evt.events_ref, &ours);
    try commitEventsAtRef(io, allocator, target_repo, other_ref, &theirs, seed_tip);
    {
        var merge = try target_repo.mergeAtRef(io, allocator, .{ .kind = .full, .action = .{ .new = .{ .source = &.{.{ .ref = other_ref }} } } }, evt.events_ref, null);
        defer merge.deinit();
        if (merge.result != .success) return error.MergeFailed;
    }
    try target_repo.removeBranch(io, .{ .name = other_ref.name });
    try evt.consume(.{ .server = .{ .users_path = users_path } }, .repo, .xit, .{}, io, allocator, target_repo, evt.events_ref, &.{});
    try pch.writeBranchPatch(.{ .server = .{ .users_path = users_path } }, .xit, .{}, io, allocator, target_repo, std.fmt.bytesToHex(evt.EventWithId.randomId(random), .lower), .{
        .title = "Merge the existing feature branch",
        .description = "This patch tracks the `feature` branch in this repo without creating a fork.",
        .labels = "feature",
        .source_branch = "feature",
        .target_branch = "master",
    }, null, patch_author);

    // a push onto the branch that patch tracks, so the undo tab shows the
    // action and the patch refresh it sets off
    try seedPush(io, allocator, target_repo, users_path, patch_author, now - 15);
    try pch.refreshBranches(.{ .server = .{ .users_path = users_path } }, .xit, .{}, io, allocator, target_repo, null);
    return patch_ids[patch_ids.len - 1];
}

// stand in for a client push, which the fixture has no server to receive: one
// transaction moves the branch, refreshes the patches tracking it and records
// the action, the way receive-pack does
fn seedPush(io: std.Io, allocator: std.mem.Allocator, repo: *rp.Repo(.xit, .{}), users_path: []const u8, author: evt.CommitAuthor, timestamp: u64) !void {
    const Repo = rp.Repo(.xit, .{});
    const DB = Repo.DB;
    const Ctx = struct {
        core: *Repo.Core,
        io: std.Io,
        allocator: std.mem.Allocator,
        users_path: []const u8,
        author: evt.CommitAuthor,
        timestamp: u64,
        before: DB.HashMap(.read_only),

        pub fn run(ctx: @This(), cursor: *DB.Cursor(.read_write)) !void {
            const opts: rp.RepoOpts(.xit) = .{};
            var moment = try DB.HashMap(.read_write).init(cursor.*);
            const state = Repo.State(.read_write){ .core = ctx.core, .extra = .{ .moment = &moment } };
            var arena = std.heap.ArenaAllocator.init(ctx.allocator);
            defer arena.deinit();
            const aa = arena.allocator();

            // a null tree keeps the parent's content, so the branch advances
            // without the fixture having to build one
            const author_line = try aa.print("{s} <{s}>", .{ ctx.author.name, ctx.author.email });
            const feature_old = (try rf.readRecur(.xit, opts, state.readOnly(), ctx.io, .{ .ref = .{ .kind = .head, .name = "feature" } })) orelse return error.NotFound;
            const feature_new = try obj.writeCommit(.xit, opts, state, ctx.io, ctx.allocator, .{
                .message = "Revise the feature branch",
                .author = author_line,
                .timestamp = ctx.timestamp,
            }, null, .{ .kind = .head, .name = "feature" });

            // a branch the push creates has no old tip, so its range is open
            try bch.add(.xit, opts, state, ctx.io, .{ .name = "docs" });
            const docs_new = (try rf.readRecur(.xit, opts, state.readOnly(), ctx.io, .{ .ref = .{ .kind = .head, .name = "docs" } })) orelse return error.NotFound;

            const updates = [_]xit.net_server_receive_pack.AppliedRefUpdate{
                .{
                    .ref_name = try aa.dupe(u8, "refs/heads/feature"),
                    .old_oid = try aa.dupe(u8, &feature_old),
                    .new_oid = try aa.dupe(u8, &feature_new),
                },
                .{
                    .ref_name = try aa.dupe(u8, "refs/heads/docs"),
                    .old_oid = try aa.dupe(u8, &@as([hash.hexLen(opts.hash)]u8, @splat('0'))),
                    .new_oid = try aa.dupe(u8, &docs_new),
                },
            };

            // receive-pack patches the new tips before the branches refresh
            try xit.patch.writePatches(opts, state, ctx.io, ctx.allocator, &.{ feature_new, docs_new }, null);
            _ = try pch.refreshBranchesInTransaction(.{ .server = .{ .users_path = ctx.users_path } }, opts, state, &moment, ctx.io, ctx.allocator, &updates, null, null);
            try push.writeUndo(opts, state, ctx.io, ctx.allocator, ctx.author, &updates, ctx.before);
        }
    };

    try transaction(io, repo, Ctx{ .core = &repo.core, .io = io, .allocator = allocator, .users_path = users_path, .author = author, .timestamp = timestamp, .before = try repo.core.latestMoment() });
}

// commit `events` onto `ref`, rooted at `parent`, as one transaction.
// consume always roots a new branch at nothing, so the divergent fixtures
// write their side branch here instead. nothing is consumed, so it records
// xit's own commit action rather than one of haxy's event actions
fn commitEventsAtRef(
    io: std.Io,
    allocator: std.mem.Allocator,
    repo: *rp.Repo(.xit, .{}),
    ref: xit.ref.Ref,
    events: []const evt.EventWithId,
    parent: [hash.hexLen(.sha1)]u8,
) !void {
    const Repo = rp.Repo(.xit, .{});
    const DB = Repo.DB;
    const Ctx = struct {
        core: *Repo.Core,
        io: std.Io,
        allocator: std.mem.Allocator,
        ref: xit.ref.Ref,
        events: []const evt.EventWithId,
        parent: [hash.hexLen(.sha1)]u8,

        pub fn run(ctx: @This(), cursor: *DB.Cursor(.read_write)) !void {
            const opts: rp.RepoOpts(.xit) = .{};
            var moment = try DB.HashMap(.read_write).init(cursor.*);
            const state = Repo.State(.read_write){ .core = ctx.core, .extra = .{ .moment = &moment } };
            try evt.commitEvents(.xit, opts, state, ctx.io, ctx.allocator, ctx.ref, ctx.events, .{ctx.parent});
            const tip = (try xit.ref.readRecur(.xit, opts, state.readOnly(), ctx.io, .{ .ref = ctx.ref })) orelse return error.NotFound;
            try xit.undo.write(opts, state, std.Io.Timestamp.now(ctx.io, .real).toSeconds(), .{
                .commit = try .init("seed conflicting events", tip, opts.max_read_size),
            });
        }
    };

    try transaction(io, repo, Ctx{
        .core = &repo.core,
        .io = io,
        .allocator = allocator,
        .ref = ref,
        .events = events,
        .parent = parent,
    });
}

// append `ctx` to the repo's history as one transaction. the fixtures write a
// few states the normal paths have no way to produce
// fixtures commit directly, so the ref tips are indexed by hand. a fork gets
// no commit index or torrent, as in production.
const Reindex = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    core: *rp.Repo(.xit, .{}).Core,
    commits: bool,

    pub fn run(ctx: @This(), cursor: *rp.Repo(.xit, .{}).DB.Cursor(.read_write)) !void {
        var moment = try rp.Repo(.xit, .{}).DB.HashMap(.read_write).init(cursor.*);
        const state = rp.Repo(.xit, .{}).State(.read_write){ .core = ctx.core, .extra = .{ .moment = &moment } };
        _ = try find.refreshInTransaction(.{}, state, &moment, ctx.io, ctx.allocator, null);
        if (ctx.commits) {
            _ = try srch_cmmt.refreshInTransaction(.{}, state, &moment, ctx.io, ctx.allocator, &.{}, null);
            _ = try torrent.refreshInTransaction(.{}, state, &moment, ctx.io, ctx.allocator, null);
        }
    }
};

fn transaction(io: std.Io, repo: *rp.Repo(.xit, .{}), ctx: anytype) !void {
    const DB = rp.Repo(.xit, .{}).DB;
    try repo.core.db_file.lock(io, .exclusive);
    defer repo.core.db_file.unlock(io);

    const history = try DB.ArrayList(.read_write).init(repo.core.db.rootCursor());
    try history.appendContext(.{ .slot = try history.getSlot(-1) }, ctx);
}

// recursively copy the contents of src_dir into dest_dir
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
