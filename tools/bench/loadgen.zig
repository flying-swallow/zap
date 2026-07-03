//! Minimal HTTP/1.1 keep-alive load generator for zap's backend benchmarks.
//!
//! Deliberately dependency-free so the same tool measures both the facil.io
//! and the native backend. Blocking request/response per connection; each
//! worker thread drives one connection as fast as the server allows.
//!
//!   loadgen --port 3000 --path / --connections 16 --duration-s 10
//!
//! Output: one summary line with total requests, req/s, and latency
//! percentiles (us).

const std = @import("std");
const net = std.Io.net;

const Args = struct {
    port: u16 = 3000,
    path: []const u8 = "/",
    connections: u32 = 16,
    duration_s: u32 = 10,
};

// log2-scale latency histogram in microseconds, bucket i covers [2^i, 2^(i+1))
const HIST_BUCKETS = 40;

const Worker = struct {
    args: *const Args,
    thread: std.Thread = undefined,
    requests: u64 = 0,
    errors: u64 = 0,
    hist: [HIST_BUCKETS]u64 = @splat(0),
    stop: *std.atomic.Value(bool),

    fn run(self: *Worker) void {
        self.runInner() catch |err| {
            std.debug.print("worker failed: {t}\n", .{err});
            self.errors += 1;
        };
    }

    fn runInner(self: *Worker) !void {
        var threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
        defer threaded.deinit();
        const io = threaded.io();

        var req_buf: [512]u8 = undefined;
        const request = try std.fmt.bufPrint(
            &req_buf,
            "GET {s} HTTP/1.1\r\nHost: bench\r\n\r\n",
            .{self.args.path},
        );

        const addr: net.IpAddress = .{ .ip4 = .loopback(self.args.port) };
        var stream = try addr.connect(io, .{ .mode = .stream });
        defer stream.close(io);

        var rbuf: [64 * 1024]u8 = undefined;

        while (!self.stop.load(.acquire)) {
            const req_start = std.Io.Timestamp.now(io, .awake);

            // send request
            {
                var wbuf: [512]u8 = undefined;
                var w = stream.writer(io, &wbuf);
                try w.interface.writeAll(request);
                try w.interface.flush();
            }

            // read exactly one response (headers + content-length body)
            var filled: usize = 0;
            const head_end = while (true) {
                if (std.mem.indexOf(u8, rbuf[0..filled], "\r\n\r\n")) |i| break i;
                var dest: [1][]u8 = .{rbuf[filled..]};
                const n = try stream.read(io, &dest);
                if (n == 0) return error.ServerClosed;
                filled += n;
            };
            const head = rbuf[0..head_end];
            const cl = blk: {
                var lines = std.mem.splitSequence(u8, head, "\r\n");
                while (lines.next()) |line| {
                    const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                    if (std.ascii.eqlIgnoreCase(line[0..colon], "content-length")) {
                        break :blk try std.fmt.parseInt(
                            usize,
                            std.mem.trim(u8, line[colon + 1 ..], " "),
                            10,
                        );
                    }
                }
                break :blk 0;
            };
            const total = head_end + 4 + cl;
            while (filled < total) {
                var dest: [1][]u8 = .{rbuf[filled..]};
                const n = try stream.read(io, &dest);
                if (n == 0) return error.ServerClosed;
                filled += n;
            }

            const req_end = std.Io.Timestamp.now(io, .awake);
            const us: u64 = @intCast(@max(0, @divTrunc(req_end.nanoseconds - req_start.nanoseconds, std.time.ns_per_us)));
            const bucket = if (us == 0) 0 else @min(std.math.log2_int(u64, us), HIST_BUCKETS - 1);
            self.hist[bucket] += 1;
            self.requests += 1;
        }
    }
};

fn percentile(hist: *const [HIST_BUCKETS]u64, total: u64, p: f64) u64 {
    const target: u64 = @intFromFloat(@as(f64, @floatFromInt(total)) * p);
    var seen: u64 = 0;
    for (hist, 0..) |count, i| {
        seen += count;
        if (seen >= target) return @as(u64, 1) << @intCast(i);
    }
    return 0;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    var args: Args = .{};

    var args_it: std.process.Args.Iterator = .init(init.minimal.args);
    _ = args_it.next(); // program name
    while (args_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--port")) {
            args.port = try std.fmt.parseInt(u16, args_it.next() orelse return error.BadArgs, 10);
        } else if (std.mem.eql(u8, arg, "--path")) {
            args.path = args_it.next() orelse return error.BadArgs;
        } else if (std.mem.eql(u8, arg, "--connections")) {
            args.connections = try std.fmt.parseInt(u32, args_it.next() orelse return error.BadArgs, 10);
        } else if (std.mem.eql(u8, arg, "--duration-s")) {
            args.duration_s = try std.fmt.parseInt(u32, args_it.next() orelse return error.BadArgs, 10);
        } else {
            std.debug.print("unknown arg: {s}\n", .{arg});
            return error.BadArgs;
        }
    }

    var main_threaded: std.Io.Threaded = .init(gpa, .{});
    defer main_threaded.deinit();
    const main_io = main_threaded.io();

    var stop = std.atomic.Value(bool).init(false);
    const workers = try gpa.alloc(Worker, args.connections);
    defer gpa.free(workers);
    for (workers) |*w| w.* = .{ .args = &args, .stop = &stop };

    const bench_start = std.Io.Timestamp.now(main_io, .awake);
    for (workers) |*w| w.thread = try std.Thread.spawn(.{}, Worker.run, .{w});

    try main_io.sleep(.fromSeconds(args.duration_s), .awake);
    stop.store(true, .release);
    for (workers) |*w| w.thread.join();
    const bench_end = std.Io.Timestamp.now(main_io, .awake);
    const elapsed_ns: u64 = @intCast(@max(1, bench_end.nanoseconds - bench_start.nanoseconds));

    var total: u64 = 0;
    var errors: u64 = 0;
    var hist: [HIST_BUCKETS]u64 = @splat(0);
    for (workers) |*w| {
        total += w.requests;
        errors += w.errors;
        for (w.hist, 0..) |count, b| hist[b] += count;
    }

    const elapsed_s = @as(f64, @floatFromInt(elapsed_ns)) / std.time.ns_per_s;
    const rps = @as(f64, @floatFromInt(total)) / elapsed_s;

    std.debug.print(
        "conns={d} duration={d:.1}s requests={d} errors={d} req/s={d:.0} p50={d}us p90={d}us p99={d}us\n",
        .{
            args.connections,       elapsed_s,
            total,                  errors,
            rps,                    percentile(&hist, total, 0.50),
            percentile(&hist, total, 0.90), percentile(&hist, total, 0.99),
        },
    );
}
