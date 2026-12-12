const std = @import("std");
const parser = @import("parser.zig");
const astcoder = @import("astcoder.zig");
const module = @import("module/loader.zig");
const LineMap = @import("LineMap.zig");

const Allocator = std.mem.Allocator;

const ErrorLogger = struct {
    const FileContext = struct {
        content: []const u8,
        line_map: LineMap,
    };
    const FileMap = std.StringHashMap(FileContext);

    const Colors = struct {
        bold_red: []const u8,
        bold_white: []const u8,
        bold_purple: []const u8,
        bold_blue: []const u8,
        bold_cyan: []const u8,
        reset: []const u8,

        const none: Colors = std.mem.zeroes(Colors);
        const terminal: Colors = .{
            .bold_white = "\x1b[1;37m",
            .bold_red = "\x1b[1;31m",
            .bold_purple = "\x1b[1;35m",
            .bold_blue = "\x1b[0;34m",
            .bold_cyan = "\x1b[0;36m",
            .reset = "\x1b[0m",
        };
    };

    files: FileMap,
    root: std.Io.Dir,
    io: std.Io,
    allocator: Allocator,
    writer: *std.Io.Writer,
    colors: Colors = .terminal,

    fn addFile(self: *ErrorLogger, path: []const u8) !*const FileContext {
        const entry = try self.files.getOrPut(path);
        if (!entry.found_existing) {
            entry.value_ptr.content = try self.root.readFileAlloc(self.io, path, self.allocator, .unlimited);
            entry.value_ptr.line_map = try LineMap.initSource(self.allocator, entry.value_ptr.content);
        }
        return entry.value_ptr;
    }

    fn writeSourceSpan(
        self: *const ErrorLogger,
        ctx: *const FileContext,
        loc: module.ModuleError.Location,
        start: LineMap.Position,
    ) !void {
        // FIX: here we should handle error.OutOfRange better.
        switch (loc) {
            .position => {
                const line = try ctx.line_map.getLine(start.line);
                try self.writer.print("{s}", .{ line });
                for (0..start.column) |idx| {
                    if (std.ascii.isWhitespace(line[idx])) {
                        try self.writer.writeByte(line[idx]);
                    } else {
                        try self.writer.writeByte(' ');
                    }
                }
                try self.write("^\n\n");
            },
            .range => |range| {
                const end = try ctx.line_map.resolveOffset(range.end);
                if (end.line != start.line) {
                    // TODO: we should actually just use color for these lines.
                    std.log.err("different", .{});
                    return;
                }
                const line = try ctx.line_map.getLine(start.line);
                try self.writer.print("{s}", .{ line });
                for (0..start.column) |idx| {
                    if (std.ascii.isWhitespace(line[idx])) {
                        try self.writer.writeByte(line[idx]);
                    } else {
                        try self.writer.writeByte(' ');
                    }
                }
                try self.write(self.colors.bold_purple);
                for (start.column..end.column) |_|
                    try self.writer.writeByte('~');
                
                try self.write(self.colors.reset);
                try self.write("\n\n");
            },
        }
    }

    inline fn write(self: *const ErrorLogger, content: []const u8) std.Io.Writer.Error!void {
        _ = try self.writer.write(content);
    }

    inline fn writeHelp(self: *ErrorLogger, content: []const u8) std.Io.Writer.Error!void {
        return self.writer.print("{s}help:{s} {s}\n\n", .{ self.colors.bold_cyan, self.colors.reset, content });
    }

    inline fn writeLocation(self: *const ErrorLogger, path: []const u8, start: LineMap.Position) std.Io.Writer.Error!void {
        try self.writer.print(
            "{s}{s}:{}:{}{s}",
            .{ self.colors.bold_white, path, start.line + 1, start.column + 1, self.colors.reset },
        );
    }

    /// Writes an end line char and resets colors.
    inline fn endLine(self: *const ErrorLogger) std.Io.Writer.Error!void {
        return self.writer.print("\n{s}", .{ self.colors.reset });
    }

    inline fn endLineAndWriteSourceSpan(
        self: *const ErrorLogger,
        ctx: *const FileContext,
        loc: module.ModuleError.Location,
        start: LineMap.Position,
    ) !void {
        try self.endLine();
        try self.writeSourceSpan(ctx, loc, start);
    }

    fn log(self: *ErrorLogger, load_error: module.ModuleError) !void {
        //
        // NOTE: RESUME 2. also support multilines and update cyclic dependency so that it contains the location
        //                 of the first cycle.
        //              3. The syntax that uses range for a single character should really be a position.
        //

        const ctx: *const FileContext = try self.addFile(load_error.path);
        if (load_error.location) |loc| {
            const header_offset: usize = switch (loc) { .position => |pos| pos, .range => |range| range.start };
            const start = try ctx.line_map.resolveOffset(header_offset);
            try self.writeLocation(load_error.path, start);
            try self.writer.print(": {s}error:{s} ", .{ self.colors.bold_red, self.colors.bold_white });

            switch (load_error.details) {
                .invalid_utf8 => try self.write("file content is not valid utf-8"),
                .parse_error => |x| try self.write(x.message),
                .redefined_symbol => |x| {
                    try self.writer.print("duplicated definition of '{s}'", .{ x.name });
                    try self.endLineAndWriteSourceSpan(ctx, loc, start);
                    const origin_ctx = try self.addFile(x.path);
                    const origin_start = try origin_ctx.line_map.resolveOffset(x.range.start);
                    try self.writer.print(
                        "{s}--> first defined at {s}",
                        .{ self.colors.bold_blue, self.colors.reset },
                    );
                    try self.writeLocation(x.path, origin_start);
                    try self.write(":");
                    try self.endLineAndWriteSourceSpan(origin_ctx, .{ .range = x.range }, origin_start);
                    try self.writeHelp("rename or reuse existing definition");
                    return;
                },
                .import_path_not_found => try self.write("could not resolve import path"),
                .import_needs_alias => {
                    try self.write("import statement needs an explicit name/alias");
                    try self.endLineAndWriteSourceSpan(ctx, loc, start);
                    try self.writeHelp(
                        "the last segment of the import makes for an invalid import alias/name, assign an explicit name",
                    );
                    return;
                },
                .import_redefined => |x| {
                    try self.write("import name/alias is already defined");
                    try self.endLineAndWriteSourceSpan(ctx, loc, start);
                    const origin_start = try ctx.line_map.resolveOffset(x.first_definition_range.start);
                    try self.writer.print("{s}--> first defined at {s}", .{ self.colors.bold_blue, self.colors.reset });
                    try self.writeLocation(load_error.path, origin_start);
                    try self.write(":");
                    try self.endLineAndWriteSourceSpan(ctx, .{ .range = x.first_definition_range }, origin_start);
                    try self.writeHelp("use an explicit name/alias that is unique");
                    return;
                },
                .import_alias_invalid => {
                    try self.write("import name/alias is invalid");
                    try self.endLineAndWriteSourceSpan(ctx, loc, start);
                    try self.writeHelp(
                        "use a unique name that is alphanumeric (and '_') and does not start with a number"
                    );
                    return;
                },
                .multiple_bare_imports => {
                    try self.write("multiple imports marked as bare");
                    try self.endLineAndWriteSourceSpan(ctx, loc, start);
                    try self.writeHelp("only one import can be marked as bare in each file");
                    return;
                },
                .unknown_member => try self.write("symbol not found"),
                .unexpected_module_as_symbol => try self.write("expected symbol but found module/package"),
                .unexpected_symbol => |x| {
                    try self.write("expected ");
                    var it = x.acceptable.iterator();
                    const count = x.acceptable.count();
                    var counter: u8 = 0;
                    while (it.next()) |y| : (counter += 1) {
                        const last_one = (count == counter + 1);
                        if (last_one and count > 1) {
                            try self.writer.print(" or `{s}`", .{ @tagName(y) });
                        } else if (counter != 0) {
                            try self.writer.print(", `{s}`", .{ @tagName(y) });
                        } else {
                            try self.writer.print("`{s}`", .{ @tagName(y) });
                        }
                    }
                    try self.writer.print(" symbols but found `{s}`", .{ @tagName(x.actual) });
                },
                .literal_too_nested => {
                    try self.write("literal is too deeply nested (>32)");
                    try self.endLineAndWriteSourceSpan(ctx, loc, start);
                    try self.writeHelp("for readability, consider using simpler literals or use @ref() if you really need this");
                    return;
                },
                .cyclic_dependency => |x| {
                    try self.writer.print(
                        "illegal cycle: {s} `{s}` contains itself and therefore cannot be constructed",
                        .{ @tagName(x.symbols[0].kind), x.symbols[0].name },
                    );
                    try self.endLine();

                    var idx: usize = 1;
                    while (idx <= x.symbols.len) : (idx += 1) {
                        const current = x.symbols[idx-1];
                        const next = x.symbols[if (idx == x.symbols.len) 0 else idx];
                        try self.writer.print(
                            "{s}--> `{s}` contains `{s}`{s}: ",
                            .{ self.colors.bold_blue, current.name, next.name, self.colors.reset },
                        );
                        const current_ctx = try self.addFile(current.path);
                        const current_start = try current_ctx.line_map.resolveOffset(current.range.start);
                        if (idx != 1) {
                            try self.writeLocation(current.path, current_start);
                        }
                        try self.endLineAndWriteSourceSpan(current_ctx, .{ .range = current.range }, current_start);
                    }
                    try self.writeHelp("consider using nullable fields and/or avoid cyclic embeds to break the cycle");
                    return;
                },
                .field_tag_conflict => |x| {
                    try self.writer.print(
                        "field tag conflict: tag {} is already assigned to another field",
                        .{ x.tag },
                    );
                    try self.endLineAndWriteSourceSpan(ctx, loc, start);

                    try self.writer.print(
                        "{s}--> first assigned at{s}: ",
                        .{ self.colors.bold_blue, self.colors.reset },
                    );

                    const first_assignment_start = try ctx.line_map.resolveOffset(x.first_assignment_range.start);
                    try self.writeLocation(load_error.path, first_assignment_start);
                    try self.endLineAndWriteSourceSpan(
                        ctx,
                        .{ .range = x.first_assignment_range },
                        first_assignment_start,
                    );
                    try self.writeHelp("change one of the tags so they do not overlap");
                    return;
                },
                .field_name_conflict => |x| {
                    try self.writer.print(
                        "field name conflict: '{s}' is already defined",
                        .{ x.name },
                    );
                    try self.endLineAndWriteSourceSpan(ctx, loc, start);

                    try self.writer.print(
                        "{s}--> first assigned at{s}: ",
                        .{ self.colors.bold_blue, self.colors.reset },
                    );

                    const first_assignment_start = try ctx.line_map.resolveOffset(x.first_assignment_range.start);
                    try self.writeLocation(load_error.path, first_assignment_start);
                    try self.endLineAndWriteSourceSpan(
                        ctx,
                        .{ .range = x.first_assignment_range },
                        first_assignment_start,
                    );
                    return;
                },
            }

            try self.endLineAndWriteSourceSpan(ctx, loc, start);
        } else {
            try self.write("no location information\n");
        }
    }
};

pub fn main(init: std.process.Init) !void {
    const r = try module.load(init.arena.allocator(), init.io, .{ .source = .{ .root_dir = "test/data/package" } });
    const root_dir: std.Io.Dir = try std.Io.Dir.cwd().openDir(init.io, "test/data/package", .{});

    var buffer: [1024]u8 = undefined;
    var error_writer = std.Io.File.stderr().writer(init.io, &buffer);

    var logger: ErrorLogger = .{
        .files = .init(init.arena.allocator()),
        .root = root_dir,
        .io = init.io,
        .allocator = init.arena.allocator(),
        .writer = &error_writer.interface,
    };
    for (r.errors) |e| {
        logger.log(e) catch |err| {
            std.log.err("log({s}) error: {s}", .{ e.path, @errorName(err) });
        };
        // const ctx = logger.addFile(init.io, init.arena.allocator(), e.path) catch |err| {
        //     std.log.err("addFile({s}) error: {s}", .{e.path, @errorName(err)});
        //     continue;
        // };
        //
        // std.log.err("ctx: {}", .{ ctx.content.len });
        // std.log.err("{s}: {s}", .{ @tagName(e.details), e.path });
    }
    try error_writer.flush();
}

// pub fn main(init: std.process.Init) !void {
//     const allocator = std.heap.page_allocator;
//
//     var it = try init.minimal.args.iterateAllocator(allocator);
//     _ = it.skip();
//
//     const fileName = it.next() orelse {
//         std.debug.print("no filename entered\n", .{});
//         return;
//     };
//
//     const quiet = if (it.next()) |x| std.mem.eql(u8, x, "-q") else false;
//
//     const data = try std.Io.Dir.cwd().readFileAlloc(init.io, fileName, allocator, std.Io.Limit.unlimited);
//
//     const now = std.Io.Timestamp.now(init.io, std.Io.Clock.awake);
//     const parseResult = try parser.parse(allocator, data, .{ .transient_allocator = std.heap.smp_allocator });
//     const diff = std.Io.Timestamp.untilNow(now, init.io, std.Io.Clock.awake);
//     if (quiet) {
//         std.debug.print("\ntook {}ms\n", .{diff.toMilliseconds()});
//         return;
//     }
//     const marshaler = astcoder.Options{};
//
//     var buffer: [2048]u8 = undefined;
//     var stdOutFile = std.Io.File.stdout();
//     var stdOutWriter = stdOutFile.writer(init.io, &buffer);
//
//     try marshaler.writeDocument(&stdOutWriter.interface, parseResult.document);
//     try stdOutWriter.interface.flush();
//     for (parseResult.errors) |err| {
//         std.debug.print("\nLiteral: {?s}, Message: {s}, Location: {?any}\n", .{
//             err.literal,
//             err.message,
//             err.location,
//         });
//     }
//     std.debug.print("\ntook {}ms\n", .{diff.toMilliseconds()});
// }
