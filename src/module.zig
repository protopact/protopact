//! Schema modules are composed of children schema modules and a container for symbols.
const std = @import("std");

const parser = @import("parser.zig");
const ast = @import("ast.zig");
const LineMap = @import("LineMap.zig");

const Allocator = std.mem.Allocator;

// VirtualSourceLoader is an abstraction to allow iteration over
pub const VirtualSourceLoader = struct {
    pub const Error = error {
        /// Returned when end of the iteration is reached.
        EndOfIteration,
        /// Returned when an internal error is encountered during file entry listing, this would immediately
        /// abort the module loading.
        Abort,
    };
    pub const Entry = struct {
        path: []const u8,
        content: []const u8,
    };

    pub const VTable = struct {
        next: *const fn (ptr: *anyopaque) Error!Entry,
        readAll: *const fn (
            ptr: *anyopaque,
            allocator: Allocator,
            path: []const u8,
        ) error{ReadFailed, OutOfMemory}![]const u8,
    };

    ptr: *anyopaque,
    vtable: *const VTable,
};

pub const BuildOpts = struct {
    source: union(enum) {
        /// The path to the directory that should be used for the root module.
        module_root: []const u8,
        /// Use a virtual source loader to iterate over all of the pragma files and their content.
        /// Module building and merging files into the module is still handled automatically.
        virtual_source: VirtualSourceLoader,
    },
    allocator_transient: ?Allocator = null,
};

pub const SymbolKind = enum(u8) {
    @"struct",
    @"enum",
    protocol,
    @"const",

    const Mask = std.EnumSet(SymbolKind);
};

pub const LoadError = struct {
    pub const Details = union(enum) {
        pub const Dependency = struct {
            kind: SymbolKind,
            name: []const u8,
            path: []const u8,
            range: ast.Range,
        };

        invalid_utf8,
        parse_error: struct {
            message: []const u8,
            code: parser.PragmaError.Code,
        },
        redefined_symbol: struct {
            name: []const u8,
            path: []const u8,
            range: ast.Range,
        },
        import_path_not_found,
        import_needs_alias,
        import_alias_invalid,
        import_redefined: struct {
            first_definition_range: ast.Range,
        },
        multiple_bare_imports,
        unknown_member,
        unexpected_module_as_symbol,
        unexpected_symbol: struct {
            actual: SymbolKind,
            acceptable: SymbolKind.Mask,
        },
        literal_too_nested,
        cyclic_dependency: struct {
            symbols: []const Dependency
        },
    };

    pub const Location = union(enum) {
        position: usize,
        range: ast.Range,
    };

    details: Details,
    path: []const u8,
    location: ?Location,
};

pub const BuildError = error{ VirtualSourceError, DirListError } || Allocator.Error;
pub const BuildResult = struct {
    errors: []const LoadError,
};


const ModuleBuilder = struct {
    io: std.Io,
    allocator_output: Allocator,
    allocator_transient: Allocator,
    opts: BuildOpts,

    errors: std.ArrayList(LoadError) = .empty,

    symbols: std.ArrayList(Symbol) = .empty,
    symbols_cache: std.HashMapUnmanaged(SymbolKey, u32, SymbolKey.Context, 80) = .empty,
    modules: Node = std.mem.zeroes(Node), // root module is always available!
    next_module_id: ModuleId = 1,
    files: std.ArrayList(File) = .empty,
    types: TypeArray = .{},

    dependencies: SymbolDependencies = .{}, // prepared in phase 2
    output: Output = .{}, // prepared in phases 3 and 4

    const SymbolId = u31;
    const TypeId = u31;
    const ModuleId = u32;
    const AnnotationId = enum (u32) { zero = 0, _ };
    const StringId = u32;

    const Output = struct {
        const Symbol = struct {
            name: StringId,
            kind: SymbolKind,
            annotations: AnnotationId,
            data: Data.Slice,
        };

        const MemberData = struct {
            const Tag = struct {
                const Style = enum { assigned, explicit };

                value: u16,
                style: Style,
            };

            name: StringId,
            tag: Tag,
            data_type: Type.Ref,
            annotation_id: AnnotationId,
        };

        const Data = struct {
            payload: []const u32,

            const Slice = struct {
                start: usize,
                len: u32,
            };

            fn assertType(comptime T: type) void {
                if (@alignOf(T) != 4) {
                    @compileError("only types with alignment of 4 bytes can be used in data section");
                }
            }

            /// returns the number of payload blocks it takes to represent T.
            fn blockCount(comptime T: type) usize {
                comptime assertType(T);
                return @sizeOf(T) / 4;
            }

            /// return a data slice that can be used to append to a payload writer for the value.
            inline fn payloadFromValue(value: anytype) []const u32 {
                return std.mem.bytesAsSlice(u32, std.mem.asBytes(value));
            }

            fn read(self: *const Data, comptime T: type, index: usize) struct { data: *const T, next: usize } {
                const n = comptime blockCount(T);
                return .{ .data = @ptrCast(&self.payload[index..][0..n]), .next = index + n };
            }
        };

        symbols: []const Output.Symbol = &.{},
        data: Data = .{},
        annotations: []const struct {} = &.{},
    };

    const SymbolDependencies = struct {

        //
        // Dependency adjacency vector for symbol id S is targets[edges[S]..edges[S+1]]
        // If the dependency is a member, index_member_source points to the index from the
        // referrer's members.
        //

        const MemberIndex = enum(u16) {
            none = std.math.maxInt(u16),
            _,

            fn unwrap(self: MemberIndex) ?u16 {
                return if (self == .none) null else @intFromEnum(self);
            }
        };

        const Dependency = packed struct (u48) {
            index_member_source: MemberIndex,
            strong: bool,
            symbol_id: SymbolId,
        };

        const Compare = struct {
            pub fn inner(_: void, a: SymbolDependencies.Dependency, b: SymbolDependencies.Dependency) bool {
                return @backingInt(a) > @backingInt(b);
            }
        };

        symbols: std.ArrayList(u32) = .empty,
        targets: std.ArrayList(Dependency) = .empty,
        index: usize = 0,

        fn recordNextSymbol(self: *SymbolDependencies) void {
            self.symbols.items[self.index] = @intCast(self.targets.items.len);
            // sort the dependencies written for the previous symbol.
            if (self.index != 0) {
                const index_start = self.symbols.items[self.index-1];
                const index_end = self.symbols.items[self.index];
                const deps = self.targets.items[index_start..index_end];
                std.sort.heap(SymbolDependencies.Dependency, deps, {}, Compare.inner);
            }
            self.index += 1;
        }

        fn symbolCount(self: *const SymbolDependencies) u32 {
            return @intCast(self.symbols.items.len - 1);
        }

        fn getDependencies(self: *const SymbolDependencies, symbol_id: SymbolId) []const Dependency {
            std.debug.assert(symbol_id < self.symbolCount());
            const index_start = self.symbols.items[@intCast(symbol_id)];
            const index_end = self.symbols.items[@intCast(symbol_id + 1)];
            return self.targets.items[index_start..index_end];
        }
    };

    const Type = union(enum) {
        const ids = struct {
            const unknown: TypeId = 0;
            const string: TypeId = 1;
            const boolean: TypeId = 2;
            const bytes: TypeId = 3;
            const uint8: TypeId = 4;
            const uint16: TypeId = 5;
            const uint32: TypeId = 6;
            const uint64: TypeId = 7;
            const uint128: TypeId = 8;
            const int8: TypeId = 9;
            const int16: TypeId = 10;
            const int32: TypeId = 11;
            const int64: TypeId = 12;
            const int128: TypeId = 13;
            const float16: TypeId = 14;
            const float32: TypeId = 15;
            const float64: TypeId = 16;
        };

        const Ref = packed struct(u32) { id: TypeId, nullable: bool };
        const Integer = struct { bits: u8, signed: bool };
        const Float = enum { float16, float32, float64 };
        const Primitive = union(enum) {
            integer: Integer,
            float: Float,
            string,
            bytes,
            boolean,
        };
        const Map = struct { key: TypeId, value: Ref };

        primitive: Primitive,
        named: SymbolId,
        list: Ref,
        map: Map,
        unknown,
    };

    const TypeArray = struct {
        map: std.array_hash_map.Custom(Type, void, TypeArray.Context, false) = .empty,

        const Context = struct {
            pub fn hash(_: Context, a: Type) u32 {
                var hasher: std.hash.Wyhash = .init(0);
                std.hash.autoHash(&hasher, a);
                return @truncate(hasher.final());
            }
            pub fn eql(_: Context, a: Type, b: Type, _: usize) bool {
                return std.meta.eql(a, b);
            }
        };

        fn putAssumeCapacity(self: *TypeArray, key: Type) void {
            self.map.putAssumeCapacity(key, {});
        }

        fn addType(self: *TypeArray, allocator: Allocator, key: Type) Allocator.Error!TypeId {
            const result = try self.map.getOrPut(allocator, key);
            return @intCast(result.index);
        }

        fn getTypeAssumeSafe(self: *const TypeArray, type_id: TypeId) Type {
            return self.map.keys()[type_id];
        }
    };

    const File = struct {
        path: []const u8,
        document: ast.Document,
        imports: std.ArrayList(Import), // prepared in phase 2
        bare_import: ?*const Import,

        inline fn findImport(self: *File, name: []const u8) ?*Import {
            for (self.imports.items) |*import| if (std.mem.eql(u8, import.name, name)) {
                return import;
            };
            
            return null;
        }
    };

    const Import = struct {
        name: []const u8,
        module: *Node,
        used: bool,

        fn isValidName(name: []const u8) bool {
            if (name.len == 0) {
                return false;
            }
            if (name[0] != '_' and !std.ascii.isAlphabetic(name[0])) {
                return false;
            }
            for (name[1..]) |char| switch (char) {
                '_', 'a' ... 'z', 'A' ... 'Z', '0' ... '9' => {},
                else => return false,
            };
            return true;
        }
    };

    // TODO: add import not used errors

    const Symbol = struct {
        const Decl = union(enum) {
            struct_def: *const ast.Struct,
            enum_def: *const ast.Enum,
            protocol_def: *const ast.Protocol,
            constant_def: *const ast.Constant,

            fn rangeOfName(self: *const Decl) ast.Range {
                return switch (self.*) {
                    .struct_def => |v| v.name.range,
                    .enum_def => |v| v.name.range, 
                    .protocol_def => |v| v.name.range, 
                    .constant_def => |v| v.name.range, 
                };
            }

            inline fn kind(self: *const Decl) SymbolKind {
                return switch (self.*) {
                    .struct_def => .@"struct",
                    .enum_def => .@"enum", 
                    .protocol_def => .protocol, 
                    .constant_def => .@"const", 
                };
            }
        };

        const FieldLayout = enum {
            skip,
            inlined,
            indirect,
        };

        const Member = struct {
            ref: Type.Ref,
            layout: FieldLayout,
        };

        name: []const u8,
        module: *Node,
        file_index: u32,
        decl: Decl,
        members: []Member = &.{},
    };

    const SymbolKey = struct {
        module_id: ModuleId,
        name: []const u8,

        const Context = struct {
            pub fn hash(_: Context, key: SymbolKey) u64 {
                var hasher = std.hash.Wyhash.init(0);
                hasher.update(std.mem.asBytes(&key.module_id));
                hasher.update(key.name);
                return hasher.final();
            }

            pub fn eql(_: Context, one: SymbolKey, another: SymbolKey) bool {
                return one.module_id == another.module_id and std.mem.eql(u8, one.name, another.name);
            }
        };
    };

    const StringContext = struct {
        pub fn hash(_: @This(), key: []const u8) u64 {
            var hasher = std.hash.Wyhash.init(0);
            hasher.update(key);
            return hasher.final();
        }

        pub fn eql(_: @This(), one: []const u8, another: []const u8) bool {
            return std.mem.eql(u8, one, another);
        }
    };

    const Node = struct {
        id: ModuleId,
        name: []const u8,
        parent: ?*Node,
        first_child: ?*Node,
        next_sibling: ?*Node,
        symbols: std.ArrayList(SymbolId),
        documentation: ?[]const u8,
        // TODO: I should register the annotations here as well.

        fn resolveModule(self: *Node, name: []const u8) ?*Node {
            var cursor: *Node = self.first_child orelse return null;

            while (true) {
                if (std.mem.eql(u8, name, cursor.name)) {
                    return cursor;
                }
                cursor = cursor.next_sibling orelse return null;
            }
        }
    };

    fn init(allocator: Allocator, io: std.Io, opts: BuildOpts) ModuleBuilder {
        return .{
            .allocator_output = allocator,
            .allocator_transient = opts.allocator_transient orelse allocator,
            .io = io,
            .opts = opts,
        };
    }

    const SymbolRegisterResult = struct {
        symbol: *Symbol,
        found_existing: bool,
    };

    fn registerSymbol(
        self: *ModuleBuilder,
        module: *Node,
        name: []const u8,
        file_index: u32,
        decl: Symbol.Decl,
    ) BuildError!SymbolRegisterResult {
        // TODO: Make sure we return an error on conflict
        // First make sure the symbol is not already registered.
        const result = try self.symbols_cache.getOrPut(
            self.allocator_transient,
            SymbolKey{ .module_id = module.id, .name = name },
        );
        if (result.found_existing) {
            const existing_symbol_index: usize = @intCast(result.value_ptr.*);
            const existing_symbol: *Symbol = &self.symbols.items[existing_symbol_index];
            const existing_file: *File = &self.files.items[existing_symbol.file_index];

            const new_file: *File = &self.files.items[file_index];

            const load_error: LoadError = .{
                .path = new_file.path,
                .details = .{
                    .redefined_symbol = .{
                        .name = name,
                        .path = existing_file.path,
                        .range = existing_symbol.decl.rangeOfName(),
                    },
                },
                .location = .{ .range = decl.rangeOfName() }
            };
            try self.addError(load_error);

            // Issue an error indicating that this symbol is a duplicate and is already defined elsewhere.
            return .{ .symbol = existing_symbol, .found_existing = true };
        }

        // Allocate the symbol and insert it to the module.
        const symbol_ptr: *Symbol = try self.symbols.addOne(self.allocator_transient);
        symbol_ptr.name = name;
        symbol_ptr.decl = decl;
        symbol_ptr.file_index = file_index;
        symbol_ptr.module = module;

        const symbol_id: SymbolId = @intCast(self.symbols.items.len - 1);
        result.value_ptr.* = symbol_id;
        try module.symbols.append(self.allocator_transient, symbol_id);
        return .{ .symbol = symbol_ptr, .found_existing = false };
    }

    inline fn createModule(self: *ModuleBuilder, name: []const u8) Allocator.Error!*Node {
        var new_node: *Node = try self.allocator_transient.create(Node);
        new_node.* = std.mem.zeroes(Node);
        new_node.name = name;
        new_node.id = self.next_module_id;
        self.next_module_id += 1;
        return new_node;
    }

    fn resolveModule(self: *ModuleBuilder, module_path: []const u8) ?*Node {
        std.debug.assert(module_path.len != 0);

        var cursor: *Node = &self.modules;
        var it = std.Io.Dir.path.componentIterator(module_path);
        while (it.next()) |segment| {
            cursor = cursor.first_child orelse return null;

            while (true) {
                if (std.mem.eql(u8, segment.name, cursor.name)) {
                    break;
                }
                cursor = cursor.next_sibling orelse return null;
            }
        }
        return cursor;
    }

    const SymbolResolutionOpts = struct {
        /// Only accept these kinds of symbols or else add an error and return null.
        accepted_kinds: SymbolKind.Mask,
        /// Accept segments after accepted symbol kinds if there are any (useful for @ref resolution).
        accept_superfluous_segments: bool = false,
    };

    fn resolveSymbolAtKeyPath(
        self: *ModuleBuilder,
        symbol: *Symbol,
        keypath: ast.KeyPath,
        comptime opts: SymbolResolutionOpts,
    ) Allocator.Error!?SymbolId {
        //
        // Need to resolve a keypath relative to symbol.
        // If keypath is made up of a single segment, then look into the symbol's module to resolve
        // the symbol.
        //
        // If keypath has multiple segments, then it is resolving a symbol from an import statement.
        // In this case, use the first segment to find the related import and derive the starting module
        // and then keep iterating the modules until no module can be found. Then resolve the symbol in
        // the last module, ensuring that no more segments are remaining.
        //
        const util = struct {
            inline fn err(
                s: *ModuleBuilder, file: *const File, details: LoadError.Details, range: ast.Range
            ) Allocator.Error!?SymbolId {
                try s.addError(.{
                    .details = details,
                    .path = file.path,
                    .location = .{ .range = range },
                });
                return null;
            }

            inline fn ensureKind(
                s: *ModuleBuilder, file: *const File, symbol_id: SymbolId, range: ast.Range
            ) Allocator.Error!?SymbolId {
                const target: *const Symbol = &s.symbols.items[symbol_id];
                const actual_kind = target.decl.kind();
                if (!opts.accepted_kinds.contains(actual_kind)) {
                    const details: LoadError.Details = .{
                        .unexpected_symbol = .{ .acceptable = opts.accepted_kinds, .actual = actual_kind },
                    };
                    return err(s, file, details, range);
                }
                return symbol_id;
            }

            inline fn findSymbol(s: *ModuleBuilder, items: []const SymbolId, name: []const u8) ?SymbolId {
                for (items) |id| if (std.mem.eql(u8, s.symbols.items[id].name, name)) {
                    return id;
                };
                return null;
            }
        };

        const file: *File = &self.files.items[symbol.file_index];
        if (keypath.markers.len == 0) {
            // Local search only
            if (util.findSymbol(self, symbol.module.symbols.items, keypath.content)) |symbol_id| {
                return util.ensureKind(self, file, symbol_id, keypath.range);
            }

            // No symbol matching the name is found, see if there exists an import matching the same name.
            if (file.findImport(keypath.content) != null) {
                return util.err(self, file, .unexpected_module_as_symbol, keypath.range);
            }

            return util.err(self, file, .unknown_member, keypath.range);
        }

        // Module resolution necessary: resolve the import to find the starting module.
        var keypath_it = keypath.iterator();
        var node: *Node = blk: {
            const first_segment = keypath_it.next() orelse @panic("non-zero marker length keypath yields no segment");
            if (comptime opts.accept_superfluous_segments) {
                if (util.findSymbol(self, symbol.module.symbols.items, first_segment.content)) |symbol_id| {
                    return util.ensureKind(self, file, symbol_id, first_segment.range);
                }
            }
            if (file.findImport(first_segment.content)) |import| {
                break :blk import.module;
            }
            return util.err(self, file, .unknown_member, first_segment.range);
        };

        while (keypath_it.next()) |segment| {
            node = node.resolveModule(segment.content) orelse  {
                // either find a symbol or return an error.
                if (util.findSymbol(self, node.symbols.items, segment.content)) |symbol_id| {
                    if (comptime !opts.accept_superfluous_segments) {
                        if (keypath_it.next()) |next_segment| {
                            return util.err(self, file, .unknown_member, next_segment.range);
                        }
                    }
                    return util.ensureKind(self, file, symbol_id, segment.range);
                }
                return util.err(self, file, .unknown_member, segment.range);
            };
        }

        return util.err(self, file, .unexpected_module_as_symbol, keypath.range);
    }

    inline fn addError(self: *ModuleBuilder, err: LoadError) Allocator.Error!void {
        try self.errors.append(self.allocator_transient, err);
    }

    // Create module nodes in the trie for the given source file path.
    fn getOrCreateModule(self: *ModuleBuilder, filepath: []const u8) Allocator.Error!*Node {
        // TODO: the name of the module has to get sanitized?
        const module_path = filepath[0..std.mem.lastIndexOfScalar(u8, filepath, '/') orelse filepath.len];
        var it = std.Io.Dir.path.componentIterator(module_path);
        var cursor: *Node = &self.modules;
        while (it.next()) |segment| {
            // Find the segment and if it does not exist, create it!
            cursor = cursor.first_child orelse {
                const new_node: *Node = try self.createModule(segment.name);
                cursor.first_child = new_node;
                cursor = new_node;
                continue;
            };

            while (true) {
                if (std.mem.eql(u8, segment.name, cursor.name)) {
                    break;
                }
                cursor = cursor.next_sibling orelse {
                    const new_node: *Node = try self.createModule(segment.name);
                    cursor.next_sibling = new_node;
                    cursor = new_node;
                    break;
                };
            }
        }
        return cursor;
    }

    fn registerAllSymbols(self: *ModuleBuilder) BuildError!void {
        switch (self.opts.source) {
            .module_root => |root| {
                var dir = std.Io.Dir.cwd().openDir(self.io, root, .{
                    .iterate = true,
                    .access_sub_paths = true,
                    .follow_symlinks = true,
                }) catch |err| {
                    std.log.err("dir read error: {s}", .{ @errorName(err) });
                    return BuildError.DirListError;
                };
                var it = try dir.walk(self.allocator_transient);
                defer it.deinit();
                while (true) {
                    const entry = it.next(self.io) catch |err| {
                        std.log.err("dir read error: {s}", .{ @errorName(err) });
                        return BuildError.DirListError;
                    };
                    if (entry) |item| {
                        if (item.kind != .file) {
                            continue;
                        }
                        if (!std.mem.endsWith(u8, item.basename, ".pragma")) {
                            continue;
                        }

                        const content = dir.readFileAlloc(
                            self.io,
                            item.path,
                            self.allocator_transient,
                            .unlimited,
                        ) catch |err| {
                            std.log.err("dir read error({s}): {s}", .{ item.path, @errorName(err) });
                            return BuildError.DirListError;
                        };
                        defer self.allocator_transient.free(content);
                        try self.addFile(item.path, content);
                    } else break;
                }
            },
            .virtual_source => |virtual_it| {
                while (virtual_it.vtable.next(virtual_it.ptr)) |entry| {
                    try self.addFile(entry.path, entry.content);
                } else |err| switch (err) {
                    VirtualSourceLoader.Error.EndOfIteration => return,
                    VirtualSourceLoader.Error.Abort => return BuildError.VirtualSourceError,
                }
            },
        }
    }

    fn resolveImports(self: *ModuleBuilder) BuildError!void {
        // Store used for duplication checks. Maps the first definition to its range.
        var store: std.StringHashMap(ast.Range) = .init(self.allocator_transient);
        defer store.deinit();

        for (self.files.items) |*file| {
            defer store.clearRetainingCapacity();

            for (file.document.imports) |import_spec| {
                // Resolve the module!
                const node = self.resolveModule(import_spec.path.value) orelse {
                    try self.addError(.{
                        .details = .import_path_not_found,
                        .path = file.path,
                        .location = .{ .range = import_spec.path.range },
                    });
                    continue;
                };
                const name = blk: {
                    if (import_spec.alias) |alias| {
                        if (!Import.isValidName(alias.value)) {
                            try self.addError(.{
                                .details = .import_alias_invalid,
                                .path = file.path,
                                .location = .{ .range = alias.range },
                            });
                            continue;
                        }
                        break :blk alias.value;
                    } else if (!Import.isValidName(node.name)) {
                        try self.addError(.{
                            .details = .import_needs_alias,
                            .path = file.path,
                            .location = .{ .range = import_spec.path.range },
                        });
                        continue;
                    }

                    break :blk node.name;
                };
                if (store.get(name)) |first_definition_range| {
                    try self.addError(.{
                        .details = .{ .import_redefined = .{ .first_definition_range = first_definition_range } },
                        .path = file.path,
                        .location = .{ .range = import_spec.range },
                    });
                    continue;
                }
                const import = try file.imports.addOne(self.allocator_transient);
                import.name = name;
                import.module = node;
                import.used = false;
                try store.put(name, import_spec.range);
                if (import_spec.bare) {
                    if (file.bare_import != null) {
                        try self.addError(.{
                            .details = .multiple_bare_imports,
                            .path = file.path,
                            .location = .{ .range = import_spec.range },
                        });
                        continue;
                    }
                    file.bare_import = import;
                }
            }
        }
    }

    const TypeInterner = struct {
        builder: *ModuleBuilder,
        document: *const ast.Document,
        symbol: *Symbol,
        index_member: SymbolDependencies.MemberIndex,

        fn resolveType(
            self: *TypeInterner, field_type: *const ast.Field.RangedType, strong: bool
        ) Allocator.Error!Type.Ref {
            switch (field_type.value.kind) {
                .name => |x| return self.resolveTypePtr(x, strong and !field_type.value.nullable, field_type.value.nullable),
                .map => |x| {
                    const type_id = try self.builder.types.addType(
                        self.builder.allocator_transient,
                        .{
                            .map = .{
                                .key = try self.resolveKeyPath(x.key, false),
                                .value = try self.resolveTypePtr(x.value, false, false),
                            }
                        },
                    );
                    return .{ .id = type_id, .nullable = field_type.value.nullable };
                },
                .list => |x| {
                    const type_id = try self.builder.types.addType(
                        self.builder.allocator_transient,
                        .{ .list = try self.resolveTypePtr(x, false, false) },
                    );
                    return .{ .id = type_id, .nullable = field_type.value.nullable };
                },
                .oneof => @panic("this is not supported because we are going to change it"),
                .invalid => return .{ .id = Type.ids.unknown, .nullable = false },
            }
        }

        fn resolveTypePtr(
            self: *TypeInterner, field_type_ptr: ast.Field.TypePtr, strong: bool, nullable: bool
        ) Allocator.Error!Type.Ref {
            switch (field_type_ptr) {
                .ref => |keypath| return .{ .id = try self.resolveKeyPath(keypath, strong), .nullable = nullable },
                .ptr => |ptr| return self.resolveType(&self.document.field_types[ptr], strong),
            }
        }

        fn resolveKeyPath(self: *TypeInterner, keypath: ast.KeyPath, strong: bool) Allocator.Error!TypeId {
            const resolution_opts: SymbolResolutionOpts = comptime .{
                .accepted_kinds = .initMany(&.{ .@"struct", .@"enum" })
            };

            // Is it a primitive/built-in types?
            // FIX: if we have u1 or i1 we should intern them but not add dependency.
            if (keypath.markers.len == 0 and keypath.content.len > 0) {
                // starts with i? starts with u? starts with f?
                switch (keypath.content[0]) {
                    'i' => if (std.fmt.parseInt(u8, keypath.content[1..], 10)) |value| switch (value) {
                        8 => return Type.ids.int8,
                        16 => return Type.ids.int16,
                        32 => return Type.ids.int32,
                        64 => return Type.ids.int64,
                        else => return self.builder.types.addType(
                            self.builder.allocator_transient,
                            .{ .primitive = .{ .integer = .{ .bits = value, .signed = true } } },
                        )
                    } else |_| {},
                    'u' => if (std.fmt.parseInt(u8, keypath.content[1..], 10)) |value| switch (value) {
                        8 => return Type.ids.uint8,
                        16 => return Type.ids.uint16,
                        32 => return Type.ids.uint32,
                        64 => return Type.ids.uint64,
                        else => return self.builder.types.addType(
                            self.builder.allocator_transient,
                            .{ .primitive = .{ .integer = .{ .bits = value, .signed = false } } },
                        )
                    } else |_| {},
                    'f' => if (std.fmt.parseInt(u8, keypath.content[1..], 10)) |value| switch (value) {
                        16 => return Type.ids.float16,
                        32 => return Type.ids.float32,
                        64 => return Type.ids.float64,
                        else => {},
                    } else |_| {},
                    's' => if (keypath.content.len == 6 and std.mem.eql(u8, keypath.content, "string")) {
                        return Type.ids.string;
                    },
                    'b' => {
                        if (keypath.content.len == 4 and std.mem.eql(u8, keypath.content, "bool")) {
                            return Type.ids.boolean;
                        }
                        if (keypath.content.len == 5 and std.mem.eql(u8, keypath.content, "bytes")) {
                            return Type.ids.bytes;
                        }
                    },
                    else => {},
                }
            }

            const id = try self.builder.resolveSymbolAtKeyPath(self.symbol, keypath, resolution_opts) orelse
                return Type.ids.unknown;
            try self.builder.dependencies.targets.append(
                self.builder.allocator_transient,
                .{ .symbol_id = id, .strong = strong, .index_member_source = self.index_member },
            );
            return self.builder.types.addType(self.builder.allocator_transient, .{ .named = id });
        }
    };

    fn bindStruct(
        self: *ModuleBuilder, symbol: *Symbol, x: *const ast.Struct
    ) BuildError!void {
        const document: *const ast.Document = &self.files.items[symbol.file_index].document;

        if (x.members.len >= std.math.maxInt(u16)) {
            // FIX: write an error here and give up!
            return;
        }

        symbol.members = try self.allocator_transient.alloc(Symbol.Member, x.members.len);

        const resolution_opts: SymbolResolutionOpts = comptime .{ .accepted_kinds = .initOne(.@"struct") };

        for (x.members, 0..) |member, idx| switch (member) {
            .embed => |y| if (try self.resolveSymbolAtKeyPath(symbol, y, resolution_opts)) |id| {
                try self.dependencies.targets.append(
                    self.allocator_transient,
                    .{ .symbol_id = id, .strong = true, .index_member_source = @fromBackingInt(@intCast(idx)) }
                );
            },
            .field => |y| {
                var interner: TypeInterner = .{
                    .symbol = symbol,
                    .builder = self,
                    .document = document,
                    .index_member = @fromBackingInt(@intCast(idx)),
                };
                symbol.members[idx] = .{
                    .ref = try interner.resolveType(&y.data_type, true),
                    .layout = .inlined
                };
            },
        };
    }

    fn bindConstant(
        self: *ModuleBuilder, symbol: *Symbol, x: *const ast.Constant
    ) BuildError!void {
        const resolution_opts: SymbolResolutionOpts = comptime .{
            .accepted_kinds = .full,
            .accept_superfluous_segments = true,
        };

        // for the constants, we really only care about the refs.
        // iteratively scan the values and if you come across a ref.
        // add dependency for the ref.
        var it: ConstantRefIterator = .init(&x.value.literal);
        while (true) {
            const value = it.next() catch {
                return try self.addError(.{
                    .path = self.files.items[symbol.file_index].path,
                    .details = .literal_too_nested,
                    .location = .{ .position = x.value.range.start },
                });
            } orelse break;

            if (try self.resolveSymbolAtKeyPath(symbol, value, resolution_opts)) |id| {
                try self.dependencies.targets.append(
                    self.allocator_transient,
                    .{ .symbol_id = id, .strong = true, .index_member_source = .none },
                );
            }
        }
    }

    fn bindProtocol(
        self: *ModuleBuilder, symbol: *Symbol, x: *const ast.Protocol
    ) BuildError!void {
        const resolution_opts: SymbolResolutionOpts = comptime .{ .accepted_kinds = .initOne(.@"struct") };

        for (x.funcs) |*y| {
            const args: [2]?ast.FuncArg = .{ y.input, y.output };
            inline for (args) |z| if (z) |arg| {
                if (try self.resolveSymbolAtKeyPath(symbol, arg.name, resolution_opts)) |id| {
                    try self.dependencies.targets.append(
                        self.allocator_transient,
                        .{ .symbol_id = id, .strong = false, .index_member_source = .none },
                    );
                }
            };
        }
    }

    // FIX: Maybe we need a binder struct as well.
    fn bindSymbols(self: *ModuleBuilder) BuildError!void {
        // In this phase, we must build the adjacency vector.
        // Let L represent the number of symbols registered.
        // We must prepare an array that holds L+1 which holds the
        // start & end indices into the adjacency data vector.
        // We should also reserve at least L/2 entries for this
        // adjacency data vector to ensure we don't allocate too
        // frequently.
        // TODO: Maybe we should be a bit more eager in case we have minted types?
        try self.dependencies.symbols.resize(self.allocator_transient, self.symbols.items.len + 1);
        try self.dependencies.targets.ensureTotalCapacity(self.allocator_transient, self.symbols.items.len / 2);

        // Insert reserved primitives.
        try self.types.map.ensureTotalCapacity(self.allocator_transient, 128);
        self.types.putAssumeCapacity(.unknown);
        self.types.putAssumeCapacity(.{ .primitive = .string });
        self.types.putAssumeCapacity(.{ .primitive = .boolean });
        self.types.putAssumeCapacity(.{ .primitive = .bytes });
        self.types.putAssumeCapacity(.{ .primitive = .{ .integer = .{ .bits = 8, .signed = false } } });
        self.types.putAssumeCapacity(.{ .primitive = .{ .integer = .{ .bits = 16, .signed = false } } });
        self.types.putAssumeCapacity(.{ .primitive = .{ .integer = .{ .bits = 32, .signed = false } } });
        self.types.putAssumeCapacity(.{ .primitive = .{ .integer = .{ .bits = 64, .signed = false } } });
        self.types.putAssumeCapacity(.{ .primitive = .{ .integer = .{ .bits = 128, .signed = false } } });
        self.types.putAssumeCapacity(.{ .primitive = .{ .integer = .{ .bits = 8, .signed = true } } });
        self.types.putAssumeCapacity(.{ .primitive = .{ .integer = .{ .bits = 16, .signed = true } } });
        self.types.putAssumeCapacity(.{ .primitive = .{ .integer = .{ .bits = 32, .signed = true } } });
        self.types.putAssumeCapacity(.{ .primitive = .{ .integer = .{ .bits = 64, .signed = true } } });
        self.types.putAssumeCapacity(.{ .primitive = .{ .integer = .{ .bits = 128, .signed = true } } });
        self.types.putAssumeCapacity(.{ .primitive = .{ .float = .float16 } });
        self.types.putAssumeCapacity(.{ .primitive = .{ .float = .float32 } });
        self.types.putAssumeCapacity(.{ .primitive = .{ .float = .float64 } });

        // Prepare the import space in each file.
        try self.resolveImports();

        for (self.symbols.items) |*symbol| {
            // TODO: allow plug-ins to load modules here, say for reading a proto file or an open API doc.
            // FIX: update this with the new dependency code.
            self.dependencies.recordNextSymbol();
            switch (symbol.decl) {
                .struct_def => |x| try self.bindStruct(symbol, x),
                .enum_def => {},
                .constant_def => |x| try self.bindConstant(symbol, x),
                .protocol_def => |x| try self.bindProtocol(symbol, x),
            }
        }
        self.dependencies.recordNextSymbol();
    }

    ///
    /// Iterates all symbols by sub graphs where in each sub graph, every node depends (strongly or weakly)
    /// on every other symbol. In other words, this returns a dependency cycle. Since this includes weak
    /// dependencies as well, the cycle may or may not be legal.
    ///
    const SymbolCycleIterator = struct {
        const Index = u32;
        const State = struct {
            on_stack: bool,
            low_value: Index,
            discovery_index: ?Index,
        };
        const Frame = struct {
            // symbol id that needs to get looked at.
            symbol_id: SymbolId,

            // remaining list of dependencies.
            dependencies: []const SymbolDependencies.Dependency,
        };

        dependencies: *const SymbolDependencies,
        states: []State,
        stack: std.ArrayList(SymbolId),
        scc_of: []Index, // scc for any given symbol by id.
        next_index: Index = 0,
        frames: std.ArrayList(Frame),
        current_symbol_id: SymbolId = 0,
        current_scc_id: Index = 0,
        members: std.ArrayList(SymbolId) = .empty,

        fn init(allocator: Allocator, dependencies: *const SymbolDependencies) Allocator.Error!SymbolCycleIterator {
            const states = try allocator.alloc(State, dependencies.symbols.items.len-1); // FIX: good doc here.
            @memset(states, std.mem.zeroes(State));
            
            return .{
                .dependencies = dependencies,
                .states = states,
                .stack = try .initCapacity(allocator, dependencies.symbols.items.len),
                .scc_of = try allocator.alloc(u32, dependencies.symbols.items.len-1), // FIX: good doc here.
                .frames = try .initCapacity(allocator, 64),
                .members = try .initCapacity(allocator, 8),
            };
        }

        fn deinit(self: *SymbolCycleIterator, allocator: Allocator) void {
            self.stack.deinit(allocator);
            self.frames.deinit(allocator);
            allocator.free(self.states);
            allocator.free(self.scc_of);
        }

        fn pushFrame(self: *SymbolCycleIterator, allocator: Allocator, symbol_id: SymbolId) Allocator.Error!void {
            const next_frame = try self.frames.addOne(allocator);
            next_frame.symbol_id = symbol_id;
            next_frame.dependencies = self.dependencies.getDependencies(symbol_id);

            const state: *State = &self.states[symbol_id];
            state.discovery_index = self.next_index;
            state.low_value = self.next_index;
            state.on_stack = true;
            self.next_index += 1;
            self.stack.appendAssumeCapacity(symbol_id);
        }

        fn handleFrame(self: *SymbolCycleIterator, allocator: Allocator, frame: *Frame) Allocator.Error!bool {
            // process the frame!
            const state: *State = &self.states[frame.symbol_id];
            
            while (frame.dependencies.len != 0) {
                // process
                const symbol_id_dep: SymbolId = frame.dependencies[0].symbol_id;

                // Find the next dependency.
                var skip: usize = 1;
                while (skip < frame.dependencies.len and frame.dependencies[skip].symbol_id == symbol_id_dep) {
                    skip += 1;
                }
                frame.dependencies = frame.dependencies[skip..];

                const state_dep: *State = &self.states[symbol_id_dep];
                if (state_dep.discovery_index) |discovery_index| {
                    if (state_dep.on_stack) {
                        state.low_value = @min(state.low_value, discovery_index);
                    }
                } else {
                    try self.pushFrame(allocator, symbol_id_dep);
                    return false;
                }
            }

            const frame_symbol_id: SymbolId = frame.symbol_id;
            _ = self.frames.pop();
            if (self.frames.lastPtr()) |parent_frame| {
                const parent_state: *State = &self.states[parent_frame.symbol_id];
                parent_state.low_value = @min(parent_state.low_value, state.low_value);
            }

            // Perhaps check if there is a parent frame and if there is, update its low value!
            if (state.low_value == state.discovery_index) {
                while (true) {
                    const front: SymbolId = self.stack.pop() orelse @panic("Popped every element without reaching root");
                    self.states[front].on_stack = false;

                    try self.members.append(allocator, front);
                    self.scc_of[front] = self.current_scc_id;

                    if (front == frame_symbol_id)
                        return true;
                }
            }

            return false;
        }

        /// Returns the next cycle if any is available.
        fn next(self: *SymbolCycleIterator, allocator: Allocator) Allocator.Error!?[]const SymbolId {
            self.members.items.len = 0;
            while (true) {
                // First drain the frames!
                while (self.frames.lastPtr()) |frame| {
                    if (try self.handleFrame(allocator, frame)) {
                        self.current_scc_id += 1;
                        return self.members.items;
                    }
                }

                for (self.current_symbol_id..self.dependencies.symbolCount()) |idx| {
                    if (self.states[idx].discovery_index != null)
                        continue;
                    
                    try self.pushFrame(allocator, @intCast(idx));
                    self.current_symbol_id = @intCast(idx + 1);
                    break;
                } else return null;
            }
        }
    };

    // TODO : Use a scratch buffer to avoid memory allocations and use a fixed buffer and THEN copy what is needed.

    fn buildSymbols(self: *ModuleBuilder) BuildError!void {
        //
        // In this step, we want to find the correct order to resolve dependencies so that
        // each symbol has all of its strong dependencies resolved aside from illegal cyclic
        // dependencies (made of only strong links such as embeds).
        //
        // To do this, use an iterative tarjan iterator that finds sub-graphs of dependencies
        // in topological order and then within each subgraph, use a small recursive depth-first
        // search to start from the leaves.
        //

        const Context = struct {
            builder: *ModuleBuilder,
            cycle: []const SymbolId,
            visited: []u16,
            stack: std.ArrayList(u16),

            fn addCycleError(it: *@This(), symbol_id: SymbolId, dep: *const SymbolDependencies.Dependency) Allocator.Error!void {
                const symbol: *const Symbol = &it.builder.symbols.items[symbol_id];
                const file: *const File = &it.builder.files.items[symbol.file_index];
                if (dep.index_member_source.unwrap()) |index_member| {
                    it.builder.symbols.items[symbol_id].members[index_member].layout = .skip;
                } else {
                    // FIX: for the constants, we need to mark the entire symbol as not redemable.
                }
                const errors = try it.builder.allocator_output.alloc(
                    LoadError.Details.Dependency,
                    it.stack.items.len,
                );
                for (it.stack.items, 0..) |stack_index, error_index| {
                    const id: SymbolId = it.cycle[stack_index];
                    const dep_symbol: *const Symbol = &it.builder.symbols.items[id];
                    const dep_file: *const File = &it.builder.files.items[dep_symbol.file_index];
                    const range: ast.Range = blk: {
                        if (dep.index_member_source.unwrap()) |member_index| {
                            switch (dep_symbol.decl) {
                                .struct_def => |def| switch (def.members[member_index]) {
                                    .embed => |keypath| break :blk keypath.range,
                                    .field => |field| break :blk field.range,
                                },
                                else => @panic("received member index on an unsupported type"),
                            }
                        } else break :blk symbol.decl.rangeOfName();
                    };
                    errors[error_index] = .{
                        .kind = dep_symbol.decl.kind(),
                        .name = dep_symbol.name,
                        .range = range,
                        .path = dep_file.path,
                    };
                }
                try it.builder.addError(.{
                    .path = file.path,
                    .details = .{ .cyclic_dependency = .{ .symbols = errors } },
                    .location = .{ .range = errors[0].range },
                });
            }

            fn visit(it: *@This(), index: u16, gen: u16) BuildError!void {
                it.stack.appendAssumeCapacity(index);
                defer it.stack.items.len -= 1;

                const symbol_id: SymbolId = it.cycle[index];
                const deps = it.builder.dependencies.getDependencies(symbol_id);
                it.visited[index] = gen;
                for (deps) |dep| {
                    const index_next = std.mem.findScalar(SymbolId, it.cycle, dep.symbol_id) orelse continue;
                    if (!dep.strong) {
                        if (dep.index_member_source.unwrap()) |index_member| {
                            it.builder.symbols.items[symbol_id].members[index_member].layout = .indirect;
                        }
                        continue;
                    }
                    const value = it.visited[index_next];
                    if (value == gen) {
                        try it.addCycleError(symbol_id, &dep);
                        continue;
                    } else if (value == 0) {
                        try it.visit(@intCast(index_next), gen);
                    }
                }
                try it.builder.buildSymbol(symbol_id);
            }
        };

        var tarjan: SymbolCycleIterator = try .init(self.allocator_transient, &self.dependencies);

        const initial_size: usize = 64;
        var memory: []u16 = try self.allocator_transient.alloc(u16,initial_size * 2);
        defer self.allocator_transient.free(memory);

        var visited: []u16 = memory[0..initial_size];
        var stack: []u16 = memory[initial_size..];

        while (try tarjan.next(self.allocator_transient)) |symbols| {
            if (symbols.len >= std.math.maxInt(u16)) {
                // FIX: Create an error for this and stop the world because we can't really process this.
            }

            if (visited.len < symbols.len) {
                memory = try self.allocator_transient.realloc(memory, symbols.len * 2);
                visited = memory[0..symbols.len];
                stack = memory[symbols.len..];
            }
            @memset(visited[0..symbols.len], 0);

            var ctx: Context = .{
                .builder = self,
                .cycle = symbols,
                .visited = visited,
                .stack = .initBuffer(stack),
            };

            for (0..symbols.len) |index| {
                if (visited[index] == 0) {
                    try ctx.visit(@intCast(index), @intCast(index+1));
                }
            }
        }
    }

    fn buildSymbol(self: *ModuleBuilder, symbol_id: SymbolId) BuildError!void {
        // NOTE: RESUME here.
        //       1. Here we want to completely build the symbol aside from the annotations.
        //       2. Then we build the annotations, the structs are all ready we go to the final phase.
        //       3. Now check the annotations of each symbol, validate them against the source and
        //          once build, finalize the type in some output format.
        //       4. Once this is done, we are going to drop everything and work on the wasi system.
        //       5. Once the wasi system is explored and I have a clear plan of action I start with the
        //          language changes, finalize the tree-sitter and work on the LSP.
        //       6. Then proceed on the wasi plug-ins.
        //       7. Then come back and build modules and the module editor and C API.
        //

        // var tag_store: std.AutoHashMap(u16, void) = .init(self.allocator_transient);
        // var annotation_id: AnnotationId = 1;

        // If we pre-allocate the symbols, we can use the position of the type to refer to it.
        // We can build the symbol content, then prepare package with symbols table where each symbol
        // points to an object that has a name, data_id and annotation_id. Following those keys gives you
        // access to the symbol information. We, then, hand this to the 

        //
        // NOTE: RESUME HERE: we can definitely calculate the tag on the self.symbol.members
        //
        const symbol: *const Symbol = &self.symbols.items[symbol_id];
        switch (symbol.decl) {
            // .struct_def => |x| {
                // annotation_id += @intFromBool(x.annotations.len != 0);
                // for (symbol.members) |member| {
                //
                // }
            // },
            else => {
                std.log.info("Skipping {s} `{s}` for now", .{ @tagName(symbol.decl.kind()), symbol.name });
            }
        }
    }

    fn start(self: *ModuleBuilder) BuildError!void {
        // Phase 1: Load all of the files, insert all symbols into the symbol registry.
        //          Prepare all of the modules and register them in the module trie.
        //          At the end of the phase, we should have a record of all modules
        //          and all of the symbols.
        try self.registerAllSymbols();

        // Phase 2: Bind all of the symbols and hold add strong and weak references between types.
        //          Every symbol gets an adjacency vector where A -> B means A depends on B.
        try self.bindSymbols();

        // Phase 3: Sort all of the symbols in order of their processing and ensure no
        //          illegal cycles exist. This order determines what symbols should get
        //          processed first in order to ensure every referenced symbol is already
        //          available.
        try self.buildSymbols();
    }

    // Add a file in the module trie.
    // The file gets parsed, all of its symbols registered in the module trie and the symbol registry.
    fn addFile(self: *ModuleBuilder, path: []const u8, content: []const u8) BuildError!void {
        const result = parser.parse(self.allocator_transient, content, .{}) catch |err| switch (err) {
            error.InvalidUtf8 => {
                try self.addError(.{ .path = path, .location = null, .details = .invalid_utf8 });
                return;
            },
            error.OutOfMemory => |e| return e,
        };

        const file = try self.files.addOne(self.allocator_transient);
        file.path = try self.allocator_transient.dupe(u8, path);
        file.document = result.document;
        file.bare_import = null;
        file.imports = .empty;
        const file_index: u32 = @intCast(self.files.items.len - 1);

        if (!result.ok()) {
            // TODO: use a config to limit the number of errors per file and the number of files before giving up.
            for (result.errors) |parse_err| {
                const err_location: ?LoadError.Location = blk: {
                    if (parse_err.location) |loc| switch (loc) {
                        .position => |pos| break :blk .{ .position = pos },
                        .range => |range| break :blk .{ .range = range },
                    } else break :blk null;
                };
                try self.addError(.{
                    .path = file.path,
                    .location = err_location,
                    .details = .{
                        .parse_error = .{
                            .code = parse_err.code,
                            .message = parse_err.message,
                        },
                    },
                });
            }
        }

        // Create the module entry and go over the symbols and register all of them.
        const module: *Node = try self.getOrCreateModule(file.path);
        for (result.document.structs) |*struct_def| {
            _ = try self.registerSymbol(module, struct_def.name.value, file_index, .{ .struct_def = struct_def });
        }
        for (result.document.enums) |*enum_def| {
            _ = try self.registerSymbol(module, enum_def.name.value, file_index, .{ .enum_def = enum_def });
        }
        for (result.document.protocols) |*protocol_def| {
            _ = try self.registerSymbol(module, protocol_def.name.value, file_index, .{ .protocol_def = protocol_def });
        }
        for (result.document.constants) |*constant_def| {
            _ = try self.registerSymbol(module, constant_def.name.value, file_index, .{ .constant_def = constant_def });
        }
    }
};

const ConstantRefIterator = struct {
    const Frame = struct {
        value: *const ast.LiteralValue,
        index: u16,

        fn init(value: *const ast.LiteralValue) Frame {
            return .{ .value = value, .index = 0 };
        }
    };
    const MaxDepth = 32;

    frames: [MaxDepth]Frame = undefined,
    len: usize,

    fn init(value: *const ast.LiteralValue) ConstantRefIterator {
        var it: ConstantRefIterator = .{ .len = 1, };
        it.frames[0] = .init(value);
        return it;
    }

    inline fn popAssumeSafe(self: *ConstantRefIterator) void {
        self.len -= 1;
    }

    inline fn push(self: *ConstantRefIterator, frame: Frame) error{TooNested}!void {
        if (self.len == MaxDepth) {
            return error.TooNested;
        }
        self.frames[self.len] = frame;
        self.len += 1;
    }

    fn next(self: *ConstantRefIterator) error{TooNested}!?ast.KeyPath {
        while (self.len != 0) {
            const frame: *Frame = &self.frames[self.len - 1];
            switch (frame.value.*) {
                .array => |x| while (frame.index < x.len) {
                    defer frame.index += 1;
                    const value: *const ast.LiteralValue = &x[frame.index].literal;
                    switch (value.*) {
                        .array, .object => {
                            try self.push(.init(value));
                            break;
                        },
                        .ref => |y| return y,
                        else => {}
                    }
                } else self.popAssumeSafe(),
                .object => |x| while (frame.index < x.len) {
                    defer frame.index += 1;
                    const pair: *const ast.Pair = &x[frame.index];

                    if (pair.key == .ref) {
                        try self.push(.init(&pair.value.literal));
                        return pair.key.ref;
                    }

                    switch (pair.value.literal) {
                        .array, .object => {
                            try self.push(.init(&pair.value.literal));
                            break;
                        },
                        .ref => |y| return y,
                        else => {}
                    }
                } else self.popAssumeSafe(),
                .ref => |x| {
                    self.popAssumeSafe();
                    return x;
                },
                else => self.popAssumeSafe(),
            }
        }
        return null;
    }
};

pub fn build(allocator: Allocator, io: std.Io, opts: BuildOpts) BuildError!BuildResult {
    // TODO : Figure out the allocators here, do we use transient? do we use arena? page allocator?
    //        How do we deinit?

    // TODO : find the module file, if you can't find it, return an error.
    //        once you find it, load it. For the time being, you can ignore this.
    var loader: ModuleBuilder = .init(allocator, io, opts);
    try loader.start();

    return BuildResult{ .errors = loader.errors.items };
}

test "Data Access" {
    const t = std.testing;

    var writer: std.ArrayList(u32) = .empty;
    defer writer.deinit(t.allocator);

    {
        const value: ModuleBuilder.Output.MemberData = .{
            .annotation_id = @fromBackingInt(1),
            .data_type = .{ .id = 2, .nullable = true },
            .name = 3,
            .tag = .{ .value = 4, .style = .explicit },
        };
        _ = try writer.appendSlice(t.allocator, ModuleBuilder.Output.Data.payloadFromValue(&value));
    }

    const data: ModuleBuilder.Output.Data = .{ .payload = writer.items };
    const result = data.read(ModuleBuilder.Output.MemberData, 0);
    try t.expectEqual(@sizeOf(ModuleBuilder.Output.MemberData) / 4, result.next);
}

test "Constant Ref Iterator" {
    const t = std.testing;

    const value_int: ast.LiteralValue = .{ .number = 21 };
    const value_string: ast.LiteralValue = .{ .string = "pragma is pancake" };
    const value_ref: ast.LiteralValue = .{ .ref = .init("keypath", .zero) };

    {
        var it: ConstantRefIterator = .init(&value_int);
        try t.expectEqual(null, it.next());
    }

    {
        const value_array: ast.LiteralValue = .{
            .array = &.{
                .{ .literal = value_int, .range = .zero },
                .{ .literal = value_string, .range = .zero },
            },
        };
        var it: ConstantRefIterator = .init(&value_array);
        try t.expectEqual(null, it.next());
    }

    const value_array: ast.LiteralValue = .{
        .array = &.{
            .{ .literal = value_int, .range = .zero },
            .{ .literal = value_string, .range = .zero },
            .{ .literal = value_ref, .range = .zero },
        },
    };

    {
        var it: ConstantRefIterator = .init(&value_array);
        try t.expectEqual(value_ref.ref, it.next());
        try t.expectEqual(null, it.next());
    }

    const key_ref2: ast.LiteralValue = .{ .ref = .init("key2", .zero) };
    const key_ref4: ast.LiteralValue = .{ .ref = .init("key4", .zero) };
    const value_object: ast.LiteralValue = .{
        .object = &.{
            .{ .key = .{ .string = "key1" }, .value = .{ .literal = value_int, .range = .zero } },
            .{ .key = .{ .ref = key_ref2.ref }, .value = .{ .literal = value_string, .range = .zero } },
            .{ .key = .{ .string = "key3" }, .value = .{ .literal = value_ref, .range = .zero } },
            .{ .key = .{ .ref = key_ref4.ref }, .value = .{ .literal = value_ref, .range = .zero } },
        },
    };

    {
        var it: ConstantRefIterator = .init(&value_object);
        try t.expectEqual(key_ref2.ref, it.next());
        try t.expectEqual(value_ref.ref, it.next());
        try t.expectEqual(key_ref4.ref, it.next());
        try t.expectEqual(value_ref.ref, it.next());
        try t.expectEqual(null, it.next());
    }

    {
        const key_ref_arr: ast.LiteralValue = .{ .ref = .init("key_arr", .zero) };
        const value_object2: ast.LiteralValue = .{
            .object = &.{
                .{ .key = .{ .string = "key1" }, .value = .{ .literal = value_array, .range = .zero } },
                .{ .key = .{ .ref = key_ref_arr.ref }, .value = .{ .literal = value_object, .range = .zero } },
            },
        };
        var it: ConstantRefIterator = .init(&value_object2);
        try t.expectEqual(value_ref.ref, it.next());
        try t.expectEqual(key_ref_arr.ref, it.next());
        try t.expectEqual(key_ref2.ref, it.next());
        try t.expectEqual(value_ref.ref, it.next());
        try t.expectEqual(key_ref4.ref, it.next());
        try t.expectEqual(value_ref.ref, it.next());
        try t.expectEqual(null, it.next());
    }
}
