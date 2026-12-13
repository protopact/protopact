const std = @import("std");

const ast = @import("../ast.zig");
const parser = @import("../parser.zig");
const types = @import("types.zig");

const Pir = @import("Pir.zig");
const ConstantRefIterator = @import("ConstantRefIterator.zig");

const Allocator = std.mem.Allocator;

const SymbolKind = types.SymbolKind;
const SymbolIndex = types.SymbolIndex;
const TypeIndex = types.TypeIndex;
const PackageIndex = types.PackageIndex;
const AnnotationIndex = types.AnnotationIndex;
const StringIndex = types.StringIndex;
const Type = types.Type;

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

pub const LoadOpts = struct {
    source: union(enum) {
        /// The path to the directory that should be used for the root module.
        root_dir: []const u8,
        /// Use a virtual source loader to iterate over all of the pragma files and their content.
        /// Module building and merging files into the module is still handled automatically.
        virtual_source: VirtualSourceLoader,
    },
    allocator_scratch: ?Allocator = null,
};

pub const ModuleError = struct {
    pub const Details = union(enum) {
        pub const Dependency = struct {
            kind: types.SymbolKind,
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
            actual: types.SymbolKind,
            acceptable: types.SymbolKind.Mask,
        },
        literal_too_nested,
        cyclic_dependency: struct {
            symbols: []const Dependency
        },
        field_tag_conflict: struct {
            tag: u32,
            first_assignment_range: ast.Range, // field or embed that contains this explicit assignment
            symbol_index: types.SymbolIndex,
        },
        field_name_conflict: struct {
            // TODO: This is a very low quality error, once we have the spans in the Pir
            //       we should definitely show better error message by showing the chain
            //       of embeds if necessary to show exactly what field in what embed is responsible.
            name: []const u8,
            first_assignment_range: ast.Range,
            symbol_index: types.SymbolIndex,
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

pub const LoadError = error{ VirtualSourceError, DirListError } || Allocator.Error;
pub const LoadResult = struct {
    errors: []const ModuleError,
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
        source_member_index: MemberIndex,
        strong: bool,
        symbol_index: SymbolIndex,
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

    fn getDependencies(self: *const SymbolDependencies, symbol_index: SymbolIndex) []const Dependency {
        std.debug.assert(symbol_index < self.symbolCount());
        const index_start = self.symbols.items[@intCast(symbol_index)];
        const index_end = self.symbols.items[@intCast(symbol_index + 1)];
        return self.targets.items[index_start..index_end];
    }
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

    fn addType(self: *TypeArray, allocator: Allocator, key: Type) Allocator.Error!TypeIndex {
        const result = try self.map.getOrPut(allocator, key);
        return @fromBackingInt(@intCast(result.index));
    }

    fn getTypeAssumeSafe(self: *const TypeArray, type_index: TypeIndex) Type {
        return self.map.keys()[@backingInt(type_index)];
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

const Symbol = struct {
    const Decl = union(enum) {
        container: struct {
            def: *const ast.Struct,
            members: []Member,
        },
        enum_def: *const ast.Enum,
        protocol: struct {
            def: *const ast.Protocol,
            funcs: []Func,
        },
        constant_def: *const ast.Constant,

        fn rangeOfName(self: *const Decl) ast.Range {
            return switch (self.*) {
                .container => |v| v.def.name.range,
                .enum_def => |v| v.name.range, 
                .protocol => |v| v.def.name.range, 
                .constant_def => |v| v.name.range, 
            };
        }

        inline fn kind(self: *const Decl) SymbolKind {
            return switch (self.*) {
                .container => .@"struct",
                .enum_def => .@"enum", 
                .protocol => .protocol, 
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

    const Func = struct {
        input: Pir.FuncData.Arg,
        output: Pir.FuncData.Arg,
    };

    name: []const u8,
    module: *Node,
    file_index: u32,
    decl: Decl,
};

const SymbolKey = struct {
    module_id: PackageIndex,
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
    id: PackageIndex,
    name: []const u8,
    parent: ?*Node,
    first_child: ?*Node,
    next_sibling: ?*Node,
    symbols: std.ArrayList(SymbolIndex),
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

const Loader = struct {
    io: std.Io,
    allocator_output: Allocator,
    allocator_scratch: Allocator,
    opts: LoadOpts,

    errors: std.ArrayList(ModuleError) = .empty,

    symbols: std.ArrayList(Symbol) = .empty,
    symbols_cache: std.HashMapUnmanaged(SymbolKey, u32, SymbolKey.Context, 80) = .empty,
    packages: Node = std.mem.zeroes(Node), // root module is always available!
    next_package_id: PackageIndex = 1,
    files: std.ArrayList(File) = .empty,
    types: TypeArray = .{},

    dependencies: SymbolDependencies = .{}, // prepared in phase 2
    pir_builder: Pir.Builder, // prepared in phases 3 and 4

    // TODO: include spans as well.
    // TODO: add import not used errors

    fn init(allocator: Allocator, io: std.Io, opts: LoadOpts) Loader {
        const allocator_scratch: Allocator = opts.allocator_scratch orelse allocator;
        return .{
            .allocator_output = allocator,
            .allocator_scratch = allocator_scratch,
            .io = io,
            .opts = opts,
            .pir_builder = .init(allocator, allocator_scratch),
        };
    }

    inline fn getFile(self: *Loader, file_index: u32) *File {
        return &self.files.items[file_index];
    }

    const SymbolRegisterResult = struct {
        symbol: *Symbol,
        found_existing: bool,
    };

    fn registerSymbol(
        self: *Loader,
        module: *Node,
        name: []const u8,
        file_index: u32,
        decl: Symbol.Decl,
    ) LoadError!SymbolRegisterResult {
        // TODO: Make sure we return an error on conflict
        // First make sure the symbol is not already registered.
        const result = try self.symbols_cache.getOrPut(
            self.allocator_scratch,
            SymbolKey{ .module_id = module.id, .name = name },
        );
        if (result.found_existing) {
            const existing_symbol_index: usize = @intCast(result.value_ptr.*);
            const existing_symbol: *Symbol = &self.symbols.items[existing_symbol_index];
            const existing_file: *File = self.getFile(existing_symbol.file_index);

            const new_file: *File = self.getFile(file_index);

            const load_error: ModuleError = .{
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
        const symbol_ptr: *Symbol = try self.symbols.addOne(self.allocator_scratch);
        symbol_ptr.name = name;
        symbol_ptr.decl = decl;
        symbol_ptr.file_index = file_index;
        symbol_ptr.module = module;

        const symbol_index: SymbolIndex = @intCast(self.symbols.items.len - 1);
        result.value_ptr.* = symbol_index;
        try module.symbols.append(self.allocator_scratch, symbol_index);
        return .{ .symbol = symbol_ptr, .found_existing = false };
    }

    inline fn createModule(self: *Loader, name: []const u8) Allocator.Error!*Node {
        var new_node: *Node = try self.allocator_scratch.create(Node);
        new_node.* = std.mem.zeroes(Node);
        new_node.name = name;
        new_node.id = self.next_package_id;
        self.next_package_id += 1;
        return new_node;
    }

    fn resolveModule(self: *Loader, module_path: []const u8) ?*Node {
        std.debug.assert(module_path.len != 0);

        var cursor: *Node = &self.packages;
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
        self: *Loader,
        symbol: *Symbol,
        keypath: ast.KeyPath,
        comptime opts: SymbolResolutionOpts,
    ) Allocator.Error!?SymbolIndex {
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
                s: *Loader, file: *const File, details: ModuleError.Details, range: ast.Range
            ) Allocator.Error!?SymbolIndex {
                try s.addError(.{
                    .details = details,
                    .path = file.path,
                    .location = .{ .range = range },
                });
                return null;
            }

            inline fn ensureKind(
                s: *Loader, file: *const File, symbol_index: SymbolIndex, range: ast.Range
            ) Allocator.Error!?SymbolIndex {
                const target: *const Symbol = &s.symbols.items[symbol_index];
                const actual_kind = target.decl.kind();
                if (!opts.accepted_kinds.contains(actual_kind)) {
                    const details: ModuleError.Details = .{
                        .unexpected_symbol = .{ .acceptable = opts.accepted_kinds, .actual = actual_kind },
                    };
                    return err(s, file, details, range);
                }
                return symbol_index;
            }

            inline fn findSymbol(s: *Loader, items: []const SymbolIndex, name: []const u8) ?SymbolIndex {
                for (items) |id| if (std.mem.eql(u8, s.symbols.items[id].name, name)) {
                    return id;
                };
                return null;
            }
        };

        const file: *File = self.getFile(symbol.file_index);
        if (keypath.markers.len == 0) {
            // Local search only
            if (util.findSymbol(self, symbol.module.symbols.items, keypath.content)) |symbol_index| {
                return util.ensureKind(self, file, symbol_index, keypath.range);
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
                if (util.findSymbol(self, symbol.module.symbols.items, first_segment.content)) |symbol_index| {
                    return util.ensureKind(self, file, symbol_index, first_segment.range);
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
                if (util.findSymbol(self, node.symbols.items, segment.content)) |symbol_index| {
                    if (comptime !opts.accept_superfluous_segments) {
                        if (keypath_it.next()) |next_segment| {
                            return util.err(self, file, .unknown_member, next_segment.range);
                        }
                    }
                    return util.ensureKind(self, file, symbol_index, segment.range);
                }
                return util.err(self, file, .unknown_member, segment.range);
            };
        }

        return util.err(self, file, .unexpected_module_as_symbol, keypath.range);
    }

    inline fn addError(self: *Loader, err: ModuleError) Allocator.Error!void {
        try self.errors.append(self.allocator_scratch, err);
    }

    // Create module nodes in the trie for the given source file path.
    fn getOrCreateModule(self: *Loader, filepath: []const u8) Allocator.Error!*Node {
        // TODO: the name of the module has to get sanitized?
        const module_path = filepath[0..std.mem.lastIndexOfScalar(u8, filepath, '/') orelse filepath.len];
        var it = std.Io.Dir.path.componentIterator(module_path);
        var cursor: *Node = &self.packages;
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

    fn registerAllSymbols(self: *Loader) LoadError!void {
        switch (self.opts.source) {
            .root_dir => |root| {
                var dir = std.Io.Dir.cwd().openDir(self.io, root, .{
                    .iterate = true,
                    .access_sub_paths = true,
                    .follow_symlinks = true,
                }) catch |err| {
                    std.log.err("dir read error: {s}", .{ @errorName(err) });
                    return LoadError.DirListError;
                };
                var it = try dir.walk(self.allocator_scratch);
                defer it.deinit();
                while (true) {
                    const entry = it.next(self.io) catch |err| {
                        std.log.err("dir read error: {s}", .{ @errorName(err) });
                        return LoadError.DirListError;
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
                            self.allocator_scratch,
                            .unlimited,
                        ) catch |err| {
                            std.log.err("dir read error({s}): {s}", .{ item.path, @errorName(err) });
                            return LoadError.DirListError;
                        };
                        // TODO: we can use a better approach where we use a writer and write the file into it
                        //       and retain the capacity to avoid dynamic heap allocations.
                        defer self.allocator_scratch.free(content);
                        try self.addFile(item.path, content);
                    } else break;
                }
            },
            .virtual_source => |virtual_it| {
                while (virtual_it.vtable.next(virtual_it.ptr)) |entry| {
                    try self.addFile(entry.path, entry.content);
                } else |err| switch (err) {
                    VirtualSourceLoader.Error.EndOfIteration => return,
                    VirtualSourceLoader.Error.Abort => return LoadError.VirtualSourceError,
                }
            },
        }
    }

    fn resolveImports(self: *Loader) LoadError!void {
        // Store used for duplication checks. Maps the first definition to its range.
        var store: std.StringHashMap(ast.Range) = .init(self.allocator_scratch);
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
                const import = try file.imports.addOne(self.allocator_scratch);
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
        builder: *Loader,
        document: *const ast.Document,
        symbol: *Symbol,
        index_member: SymbolDependencies.MemberIndex,

        fn resolveType(
            self: *TypeInterner, field_type: *const ast.Field.RangedType, strong: bool
        ) Allocator.Error!Type.Ref {
            switch (field_type.value.kind) {
                .name => |x| return self.resolveTypePtr(x, strong and !field_type.value.nullable, field_type.value.nullable),
                .map => |x| {
                    const type_index = try self.builder.types.addType(
                        self.builder.allocator_scratch,
                        .{
                            .map = .{
                                .key = try self.resolveKeyPath(x.key, false),
                                .value = try self.resolveTypePtr(x.value, false, false),
                            }
                        },
                    );
                    return .{ .index = type_index, .nullable = field_type.value.nullable };
                },
                .list => |x| {
                    const type_index = try self.builder.types.addType(
                        self.builder.allocator_scratch,
                        .{ .list = try self.resolveTypePtr(x, false, false) },
                    );
                    return .{ .index = type_index, .nullable = field_type.value.nullable };
                },
                .oneof => @panic("this is not supported because we are going to change it"),
                .invalid => return .{ .index = TypeIndex.unknown, .nullable = false },
            }
        }

        fn resolveTypePtr(
            self: *TypeInterner, field_type_ptr: ast.Field.TypePtr, strong: bool, nullable: bool
        ) Allocator.Error!Type.Ref {
            switch (field_type_ptr) {
                .ref => |keypath| return .{ .index = try self.resolveKeyPath(keypath, strong), .nullable = nullable },
                .ptr => |ptr| return self.resolveType(&self.document.field_types[ptr], strong),
            }
        }

        fn resolveKeyPath(self: *TypeInterner, keypath: ast.KeyPath, strong: bool) Allocator.Error!TypeIndex {
            const resolution_opts: SymbolResolutionOpts = comptime .{
                .accepted_kinds = .initMany(&.{ .@"struct", .@"enum" })
            };

            // Is it a primitive/built-in types?
            // FIX: if we have u1 or i1 we should intern them but not add dependency.
            if (keypath.markers.len == 0 and keypath.content.len > 0) {
                // starts with i? starts with u? starts with f?
                switch (keypath.content[0]) {
                    'i' => if (std.fmt.parseInt(u8, keypath.content[1..], 10)) |value| switch (value) {
                        8 => return TypeIndex.int8,
                        16 => return TypeIndex.int16,
                        32 => return TypeIndex.int32,
                        64 => return TypeIndex.int64,
                        else => return self.builder.types.addType(
                            self.builder.allocator_scratch,
                            .{ .primitive = .{ .integer = .{ .bits = value, .signed = true } } },
                        )
                    } else |_| {},
                    'u' => if (std.fmt.parseInt(u8, keypath.content[1..], 10)) |value| switch (value) {
                        8 => return TypeIndex.uint8,
                        16 => return TypeIndex.uint16,
                        32 => return TypeIndex.uint32,
                        64 => return TypeIndex.uint64,
                        else => return self.builder.types.addType(
                            self.builder.allocator_scratch,
                            .{ .primitive = .{ .integer = .{ .bits = value, .signed = false } } },
                        )
                    } else |_| {},
                    'f' => if (std.fmt.parseInt(u8, keypath.content[1..], 10)) |value| switch (value) {
                        16 => return TypeIndex.float16,
                        32 => return TypeIndex.float32,
                        64 => return TypeIndex.float64,
                        else => {},
                    } else |_| {},
                    's' => if (keypath.content.len == 6 and std.mem.eql(u8, keypath.content, "string")) {
                        return TypeIndex.string;
                    },
                    'b' => {
                        if (keypath.content.len == 4 and std.mem.eql(u8, keypath.content, "bool")) {
                            return TypeIndex.boolean;
                        }
                        if (keypath.content.len == 5 and std.mem.eql(u8, keypath.content, "bytes")) {
                            return TypeIndex.bytes;
                        }
                    },
                    else => {},
                }
            }

            const id = try self.builder.resolveSymbolAtKeyPath(self.symbol, keypath, resolution_opts) orelse
                return TypeIndex.unknown;
            try self.builder.dependencies.targets.append(
                self.builder.allocator_scratch,
                .{ .symbol_index = id, .strong = strong, .source_member_index = self.index_member },
            );
            return self.builder.types.addType(self.builder.allocator_scratch, .{ .named = id });
        }
    };

    fn bindStruct(
        self: *Loader, symbol: *Symbol, x: *const ast.Struct
    ) LoadError!void {
        const document: *const ast.Document = &self.getFile(symbol.file_index).document;

        if (x.members.len >= std.math.maxInt(u16)) {
            // FIX: write an error here and give up!
            return;
        }

        symbol.decl.container.members = try self.allocator_scratch.alloc(Symbol.Member, x.members.len);
        const members = symbol.decl.container.members;

        const resolution_opts: SymbolResolutionOpts = comptime .{ .accepted_kinds = .initOne(.@"struct") };

        for (x.members, 0..) |member, index| switch (member) {
            .embed => |y| if (try self.resolveSymbolAtKeyPath(symbol, y, resolution_opts)) |id| {
                try self.dependencies.targets.append(
                    self.allocator_scratch,
                    .{ .symbol_index = id, .strong = true, .source_member_index = @fromBackingInt(@intCast(index)) }
                );
                members[index] = .{
                    .ref = .{
                        .index = try self.types.addType(self.allocator_scratch, .{ .named = id }),
                        .nullable = false,
                    },
                    .layout = .inlined,
                };
            } else {
                members[index] = .{ .ref = .{ .index = .unknown, .nullable = false }, .layout = .skip };
            },
            .field => |y| {
                var interner: TypeInterner = .{
                    .symbol = symbol,
                    .builder = self,
                    .document = document,
                    .index_member = @fromBackingInt(@intCast(index)),
                };
                members[index] = .{
                    .ref = try interner.resolveType(&y.data_type, true),
                    .layout = .inlined,
                };
            },
        };
    }

    fn bindConstant(
        self: *Loader, symbol: *Symbol, x: *const ast.Constant
    ) LoadError!void {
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
                    .path = self.getFile(symbol.file_index).path,
                    .details = .literal_too_nested,
                    .location = .{ .position = x.value.range.start },
                });
            } orelse break;

            if (try self.resolveSymbolAtKeyPath(symbol, value, resolution_opts)) |id| {
                try self.dependencies.targets.append(
                    self.allocator_scratch,
                    .{ .symbol_index = id, .strong = true, .source_member_index = .none },
                );
            }
        }
    }

    inline fn resolveFuncArg(self: *Loader, symbol: *Symbol, optional_arg: ?ast.FuncArg) !Pir.FuncData.Arg {
        const arg = optional_arg orelse return .{ .type_index = .void, .streaming = false };
        const resolution_opts: SymbolResolutionOpts = comptime .{ .accepted_kinds = .initOne(.@"struct") };

        var type_index: TypeIndex = .unknown;
        if (try self.resolveSymbolAtKeyPath(symbol, arg.name, resolution_opts)) |id| {
            try self.dependencies.targets.append(
                self.allocator_scratch,
                .{ .symbol_index = id, .strong = false, .source_member_index = .none },
            );
            type_index = try self.types.addType(self.allocator_scratch, .{ .named = id });
        }
        return .{
            .streaming = arg.streaming,
            .type_index = type_index,
        };
    }

    fn bindProtocol(
        self: *Loader, symbol: *Symbol, x: *const ast.Protocol
    ) LoadError!void {
        symbol.decl.protocol.funcs = try self.allocator_scratch.alloc(Symbol.Func, x.funcs.len);

        for (x.funcs, 0..) |*y, func_index| {
            const func: *Symbol.Func = &symbol.decl.protocol.funcs[func_index];
            func.input = try self.resolveFuncArg(symbol, y.input);
            func.output = try self.resolveFuncArg(symbol, y.output);
        }
    }

    // FIX: Maybe we need a binder struct as well.
    fn bindSymbols(self: *Loader) LoadError!void {
        // In this phase, we must build the adjacency vector.
        // Let L represent the number of symbols registered.
        // We must prepare an array that holds L+1 which holds the
        // start & end indices into the adjacency data vector.
        // We should also reserve at least L/2 entries for this
        // adjacency data vector to ensure we don't allocate too
        // frequently.
        // TODO: Maybe we should be a bit more eager in case we have minted types?
        try self.dependencies.symbols.resize(self.allocator_scratch, self.symbols.items.len + 1);
        try self.dependencies.targets.ensureTotalCapacity(self.allocator_scratch, self.symbols.items.len / 2);

        // Insert reserved primitives.
        try self.types.map.ensureTotalCapacity(self.allocator_scratch, 128);
        self.types.putAssumeCapacity(.unknown);
        self.types.putAssumeCapacity(.void);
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
                .container => |x| try self.bindStruct(symbol, x.def),
                .enum_def => {},
                .constant_def => |x| try self.bindConstant(symbol, x),
                .protocol => |x| try self.bindProtocol(symbol, x.def),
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
            symbol_index: SymbolIndex,

            // remaining list of dependencies.
            dependencies: []const SymbolDependencies.Dependency,
        };

        dependencies: *const SymbolDependencies,
        states: []State,
        stack: std.ArrayList(SymbolIndex),
        scc_of: []Index, // scc for any given symbol by id.
        next_index: Index = 0,
        frames: std.ArrayList(Frame),
        current_symbol_index: SymbolIndex = 0,
        current_scc_id: Index = 0,
        members: std.ArrayList(SymbolIndex) = .empty,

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

        fn pushFrame(self: *SymbolCycleIterator, allocator: Allocator, symbol_index: SymbolIndex) Allocator.Error!void {
            const next_frame = try self.frames.addOne(allocator);
            next_frame.symbol_index = symbol_index;
            next_frame.dependencies = self.dependencies.getDependencies(symbol_index);

            const state: *State = &self.states[symbol_index];
            state.discovery_index = self.next_index;
            state.low_value = self.next_index;
            state.on_stack = true;
            self.next_index += 1;
            self.stack.appendAssumeCapacity(symbol_index);
        }

        fn handleFrame(self: *SymbolCycleIterator, allocator: Allocator, frame: *Frame) Allocator.Error!bool {
            // process the frame!
            const state: *State = &self.states[frame.symbol_index];
            
            while (frame.dependencies.len != 0) {
                // process
                const symbol_index_dep: SymbolIndex = frame.dependencies[0].symbol_index;

                // Find the next dependency.
                var skip: usize = 1;
                while (skip < frame.dependencies.len and frame.dependencies[skip].symbol_index == symbol_index_dep) {
                    skip += 1;
                }
                frame.dependencies = frame.dependencies[skip..];

                const state_dep: *State = &self.states[symbol_index_dep];
                if (state_dep.discovery_index) |discovery_index| {
                    if (state_dep.on_stack) {
                        state.low_value = @min(state.low_value, discovery_index);
                    }
                } else {
                    try self.pushFrame(allocator, symbol_index_dep);
                    return false;
                }
            }

            const frame_symbol_index: SymbolIndex = frame.symbol_index;
            _ = self.frames.pop();
            if (self.frames.lastPtr()) |parent_frame| {
                const parent_state: *State = &self.states[parent_frame.symbol_index];
                parent_state.low_value = @min(parent_state.low_value, state.low_value);
            }

            // Perhaps check if there is a parent frame and if there is, update its low value!
            if (state.low_value == state.discovery_index) {
                while (true) {
                    const front: SymbolIndex = self.stack.pop() orelse @panic("Popped every element without reaching root");
                    self.states[front].on_stack = false;

                    try self.members.append(allocator, front);
                    self.scc_of[front] = self.current_scc_id;

                    if (front == frame_symbol_index)
                        return true;
                }
            }

            return false;
        }

        /// Returns the next cycle if any is available.
        fn next(self: *SymbolCycleIterator, allocator: Allocator) Allocator.Error!?[]const SymbolIndex {
            self.members.items.len = 0;
            while (true) {
                // First drain the frames!
                while (self.frames.lastPtr()) |frame| {
                    if (try self.handleFrame(allocator, frame)) {
                        self.current_scc_id += 1;
                        return self.members.items;
                    }
                }

                for (self.current_symbol_index..self.dependencies.symbolCount()) |idx| {
                    if (self.states[idx].discovery_index != null)
                        continue;
                    
                    try self.pushFrame(allocator, @intCast(idx));
                    self.current_symbol_index = @intCast(idx + 1);
                    break;
                } else return null;
            }
        }
    };

    // TODO : Use a scratch buffer to avoid memory allocations and use a fixed buffer and THEN copy what is needed.

    fn buildSymbols(self: *Loader) LoadError!void {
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
            builder: *Loader,
            cycle: []const SymbolIndex,
            visited: []u16,
            stack: std.ArrayList(u16),

            fn addCycleError(
                it: *@This(), symbol_index: SymbolIndex, dep: *const SymbolDependencies.Dependency,
            ) Allocator.Error!void {
                const symbol: *const Symbol = &it.builder.symbols.items[symbol_index];
                const file: *const File = it.builder.getFile(symbol.file_index);
                if (dep.source_member_index.unwrap()) |index_member| {
                    const container = it.builder.symbols.items[symbol_index].decl.container;
                    container.members[index_member].layout = .skip;
                } else {
                    // FIX: for the constants, we need to mark the entire symbol as not redemable.
                }
                const errors = try it.builder.allocator_output.alloc(
                    ModuleError.Details.Dependency,
                    it.stack.items.len,
                );
                for (it.stack.items, 0..) |stack_index, error_index| {
                    const id: SymbolIndex = it.cycle[stack_index];
                    const dep_symbol: *const Symbol = &it.builder.symbols.items[id];
                    const dep_file: *const File = it.builder.getFile(dep_symbol.file_index);
                    const range: ast.Range = blk: {
                        if (dep.source_member_index.unwrap()) |member_index| {
                            switch (dep_symbol.decl) {
                                .container => |container| switch (container.def.members[member_index]) {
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

            fn visit(it: *@This(), index: u16, gen: u16) LoadError!void {
                it.stack.appendAssumeCapacity(index);
                defer it.stack.items.len -= 1;

                const symbol_index: SymbolIndex = it.cycle[index];
                const deps = it.builder.dependencies.getDependencies(symbol_index);
                it.visited[index] = gen;
                for (deps) |dep| {
                    const index_next = std.mem.findScalar(SymbolIndex, it.cycle, dep.symbol_index) orelse continue;
                    if (!dep.strong) {
                        if (dep.source_member_index.unwrap()) |index_member| {
                            const container = it.builder.symbols.items[symbol_index].decl.container;
                            container.members[index_member].layout = .indirect;
                        }
                        continue;
                    }
                    const value = it.visited[index_next];
                    if (value == gen) {
                        try it.addCycleError(symbol_index, &dep);
                        continue;
                    } else if (value == 0) {
                        try it.visit(@intCast(index_next), gen);
                    }
                }
                try it.builder.buildSymbol(symbol_index);
            }
        };

        // Prepare the output
        self.pir_builder.symbols = try self.allocator_output.alloc(Pir.Symbol, self.symbols.items.len);

        defer self.pir_builder.deinit();

        // Prepare tarjan iterator
        var tarjan: SymbolCycleIterator = try .init(self.allocator_scratch, &self.dependencies);

        const initial_size: usize = 64;
        var memory: []u16 = try self.allocator_scratch.alloc(u16,initial_size * 2);
        defer self.allocator_scratch.free(memory);

        var visited: []u16 = memory[0..initial_size];
        var stack: []u16 = memory[initial_size..];

        while (try tarjan.next(self.allocator_scratch)) |symbols| {
            if (symbols.len >= std.math.maxInt(u16)) {
                // FIX: Create an error for this and stop the world because we can't really process this.
            }

            if (visited.len < symbols.len) {
                memory = try self.allocator_scratch.realloc(memory, symbols.len * 2);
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

    fn buildSymbol(self: *Loader, symbol_index: SymbolIndex) LoadError!void {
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

        // If we pre-allocate the symbols, we can use the position of the type to refer to it.
        // We can build the symbol content, then prepare package with symbols table where each symbol
        // points to an object that has a name, data_id and annotation_id. Following those keys gives you
        // access to the symbol information. We, then, hand this to the 

        // TODO: [claude](https://claude.ai/chat/1c6c450b-6195-4b82-b75f-34d23f33519b)

        switch (self.symbols.items[symbol_index].decl) {
            .container => try self.buildContainer(symbol_index),
            .protocol => try self.buildProtocol(symbol_index),
            else => {
                std.log.info(
                    "Skipping {s} `{s}` for now",
                    .{
                        @tagName(self.symbols.items[symbol_index].decl.kind()),
                        self.symbols.items[symbol_index].name,
                    }
                );
            }
        }
    }

    fn buildContainer(self: *Loader, symbol_index: SymbolIndex) Allocator.Error!void {
        const util = struct {
            /// Checks whether or not the explicit tag has overlaps with other explicit tags. If it does, fall back
            /// to getting a new tag assigned instead.
            fn handleExplicitTag(
                builder: *Loader, id: SymbolIndex, tag: u32, member_index: u32, range: ast.Range
            ) Allocator.Error!Pir.Tag {
                const symbol: *const Symbol = &builder.symbols.items[id];
                const def: *const ast.Struct = symbol.decl.container.def;

                const result = try builder.pir_builder.field_tag_seen.getOrPut(tag);
                if (!result.found_existing or result.value_ptr.* == member_index) {
                    result.value_ptr.* = member_index;
                    return .{ .value = tag, .style = .explicit };
                }
                const first_assignment_range: ast.Range = switch (def.members[result.value_ptr.*]) {
                    .embed => |z| z.range,
                    .field => |z| z.name.range,
                };
                try builder.addError(.{
                    .path = builder.getFile(symbol.file_index).path,
                    .location = .{ .range = range },
                    .details = .{
                        .field_tag_conflict = .{
                            .tag = tag,
                            .first_assignment_range = first_assignment_range,
                            .symbol_index = id,
                        },
                    },
                });
                return nextTag(builder, member_index);
            }

            fn nextTag(builder: *Loader, member_index: u32) Allocator.Error!Pir.Tag {
                while (true) {
                    const result = try builder.pir_builder.field_tag_seen.getOrPut(builder.pir_builder.next_field_tag);
                    defer builder.pir_builder.next_field_tag += 1;
                    if (!result.found_existing) {
                        result.value_ptr.* = member_index;
                        return .{ .value = builder.pir_builder.next_field_tag, .style = .assigned };
                    }
                }
            }

            // iterates all of the embed fields of an already processed symbol and returns the count of
            // fields that actually called the callback.
            inline fn iterateEmbedFields(
                builder: *Loader,
                ctx: anytype,
                parent_symbol_index: SymbolIndex,
                member_index: u32,
                comptime cb: fn (*Loader, @TypeOf(ctx), *const Pir.FieldData, u32) Allocator.Error!void,
            ) !u32 {
                const parent_symbol: *const Symbol = &builder.symbols.items[parent_symbol_index];
                const parent_container = parent_symbol.decl.container;
                if (parent_container.members[member_index].layout == .skip) {
                    return 0;
                }
                const type_index: TypeIndex = parent_container.members[member_index].ref.index;
                switch (builder.types.getTypeAssumeSafe(type_index)) {
                    .unknown => {},
                    .named => |id| {
                        const embed_symbol: *const Pir.Symbol = &builder.pir_builder.symbols[id];
                        std.debug.assert(builder.pir_builder.symbols[id].kind == .@"struct");
                        var pos: usize = embed_symbol.data.start;
                        for (0..embed_symbol.data.count) |_| {
                            const member_data = Pir.Data.readFromSlice(
                                Pir.FieldData,
                                builder.pir_builder.data.items,
                                pos,
                            );
                            pos = member_data.next;
                            try cb(builder, ctx, member_data.data, member_index);
                        }
                        return embed_symbol.data.count;
                    },
                    else => |kind| std.debug.panic("unexpected type ref for embed: {s}", .{ @tagName(kind) }),
                }
                return 0;
            }
        };
        self.pir_builder.reset();

        const symbol: *const Symbol = &self.symbols.items[symbol_index];
        const decl: *const ast.Struct = symbol.decl.container.def;
        const ref: *Pir.Symbol = &self.pir_builder.symbols[symbol_index];
        ref.name = try self.pir_builder.reserveString(symbol.name);
        ref.annotations = self.pir_builder.reserveAnnotation(decl.annotations);
        ref.kind = .@"struct";
        ref.data.start = self.pir_builder.data.items.len;
        ref.data.count = 0;

        // add all of the tags
        const def: *const ast.Struct = symbol.decl.container.def;
        for (def.members, 0..) |member, index| switch (member) {
            .embed => {
                const cb = struct {
                    fn handle(
                        builder: *Loader, _: void, member_data: *const Pir.FieldData, initial_index: u32,
                    ) Allocator.Error!void {
                        if (member_data.tag.style != .explicit) {
                            return;
                        }
                        const result = try builder.pir_builder.field_tag_seen.getOrPut(member_data.tag.value);
                        if (result.found_existing) {
                            return;
                        }
                        result.value_ptr.* = initial_index;
                    }
                }.handle;

                _ = try util.iterateEmbedFields(self, {}, symbol_index, @intCast(index), cb);
            },
            .field => |f| if (f.tag) |tag| {
                const result = try self.pir_builder.field_tag_seen.getOrPut(tag);
                if (result.found_existing) {
                    continue;
                }
                result.value_ptr.* = @intCast(index);
            },
        };

        for (symbol.decl.container.def.members, 0..) |member, index| switch (member) {
            .embed => |e| {
                const CallbackContext = struct {
                    embed: ast.KeyPath,
                    symbol_index: SymbolIndex,
                };

                const cb = struct {
                    fn handle(
                        builder: *Loader, ctx: CallbackContext, member_data: *const Pir.FieldData, member_index: u32,
                    ) !void {
                        const tag: Pir.Tag = try if (member_data.tag.style == .explicit)
                            util.handleExplicitTag(
                                builder, ctx.symbol_index, member_data.tag.value, member_index, ctx.embed.range,
                            )
                        else
                            util.nextTag(builder, member_index);

                        const field_name: []const u8 = builder.pir_builder.resolveString(member_data.name);
                        const result = try builder.pir_builder.field_name_seen.getOrPut(field_name);

                        if (result.found_existing) {
                            const original_symbol: *const Symbol = &builder.symbols.items[ctx.symbol_index];
                            const original_def = original_symbol.decl.container.def;
                            const first_assignment_range: ast.Range = switch (original_def.members[result.value_ptr.*]) {
                                .embed => |z| z.range,
                                .field => |z| z.name.range,
                            };
                            try builder.addError(.{
                                .path = builder.getFile(original_symbol.file_index).path,
                                .location = .{ .range = ctx.embed.range },
                                .details = .{
                                    .field_name_conflict = .{
                                        .symbol_index = ctx.symbol_index,
                                        .name = field_name,
                                        .first_assignment_range = first_assignment_range,
                                    },
                                }
                            });
                            return;
                        }
                        result.value_ptr.* = member_index;

                        const new_member_data: Pir.FieldData = .{
                            .name = member_data.name,
                            .tag = tag,
                            .data_type = member_data.data_type,
                            .annotations = member_data.annotations,
                            .layout = member_data.layout,
                        };
                        try builder.pir_builder.data.appendSlice(
                            builder.allocator_output,
                            Pir.Data.fromValue(&new_member_data),
                        );
                    }
                }.handle;

                ref.data.count += try util.iterateEmbedFields(
                    self,
                    CallbackContext{ .embed = e, .symbol_index = symbol_index },
                    symbol_index,
                    @intCast(index),
                    cb,
                );
            },
            .field => |f| {
                const layout: Pir.FieldData.Layout = switch (symbol.decl.container.members[index].layout) {
                    .indirect => .indirect,
                    .inlined => .inlined,
                    .skip => continue,
                };
                const tag: Pir.Tag = try if (f.tag) |tag| 
                    util.handleExplicitTag(self, symbol_index, tag, @intCast(index), f.name.range)
                else
                    util.nextTag(self, @intCast(index));

                const name_result = try self.pir_builder.field_name_seen.getOrPut(f.name.value);
                if (name_result.found_existing) {
                    const original_symbol: *const Symbol = &self.symbols.items[symbol_index];
                    const original_def: *const ast.Struct = original_symbol.decl.container.def;
                    const first_assignment_range: ast.Range = switch (original_def.members[name_result.value_ptr.*]) {
                        .embed => |z| z.range,
                        .field => |z| z.name.range,
                    };
                    try self.addError(.{
                        .path = self.getFile(original_symbol.file_index).path,
                        .location = .{ .range = f.name.range },
                        .details = .{
                            .field_name_conflict = .{
                                .symbol_index = symbol_index,
                                .name = f.name.value,
                                .first_assignment_range = first_assignment_range,
                            },
                        }
                    });
                    return;
                }
                name_result.value_ptr.* = @intCast(index);

                const member_data: Pir.FieldData = .{
                    .name = try self.pir_builder.reserveString(f.name.value),
                    .tag = tag,
                    .data_type = symbol.decl.container.members[index].ref,
                    .annotations = self.pir_builder.reserveAnnotation(f.annotations.values),
                    .layout = layout,
                };
                try self.pir_builder.data.appendSlice(
                    self.allocator_output,
                    Pir.Data.fromValue(&member_data),
                );
                ref.data.count += 1;
            }
        };
    }

    fn buildProtocol(self: *Loader, symbol_index: SymbolIndex) Allocator.Error!void {
        self.pir_builder.reset();
        const symbol: *const Symbol = &self.symbols.items[symbol_index];
        const def: *const ast.Protocol = symbol.decl.protocol.def;
        const ref: *Pir.Symbol = &self.pir_builder.symbols[symbol_index];
        ref.name = try self.pir_builder.reserveString(symbol.name);
        ref.annotations = self.pir_builder.reserveAnnotation(def.annotations);
        ref.kind = .protocol;
        ref.data.start = self.pir_builder.data.items.len;
        ref.data.count = 0;

        for (symbol.decl.protocol.def.funcs, 0..) |func, index| {
            const func_member: *Symbol.Func = &symbol.decl.protocol.funcs[index];
            const func_data: Pir.FuncData = .{
                .name = try self.pir_builder.reserveString(func.name.value),
                .input = func_member.input,
                .output = func_member.output,
                .tag = undefined,
                .annotations = self.pir_builder.reserveAnnotation(func.annotations.values),
            };
            try self.pir_builder.data.appendSlice(self.allocator_output, Pir.Data.fromValue(&func_data));
            ref.data.count += 1;
        }
    }

    fn start(self: *Loader) LoadError!void {
        // Phase 1: Load all of the files, insert all symbols into the symbol registry.
        //          Prepare all of the modules and register them in the module trie.
        //          At the end of the phase, we should have a record of all packages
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
    fn addFile(self: *Loader, path: []const u8, content: []const u8) LoadError!void {
        const result = parser.parse(self.allocator_scratch, content, .{}) catch |err| switch (err) {
            error.InvalidUtf8 => {
                try self.addError(.{ .path = path, .location = null, .details = .invalid_utf8 });
                return;
            },
            error.OutOfMemory => |e| return e,
        };

        const file = try self.files.addOne(self.allocator_scratch);
        file.path = try self.allocator_scratch.dupe(u8, path);
        file.document = result.document;
        file.bare_import = null;
        file.imports = .empty;
        const file_index: u32 = @intCast(self.files.items.len - 1);

        if (!result.ok()) {
            // TODO: use a config to limit the number of errors per file and the number of files before giving up.
            for (result.errors) |parse_err| {
                const err_location: ?ModuleError.Location = blk: {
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
            const decl: Symbol.Decl = .{
                .container = .{ .def = struct_def, .members = undefined },
            };
            _ = try self.registerSymbol(module, struct_def.name.value, file_index, decl);
        }
        for (result.document.enums) |*enum_def| {
            _ = try self.registerSymbol(module, enum_def.name.value, file_index, .{ .enum_def = enum_def });
        }
        for (result.document.protocols) |*protocol_def| {
            const decl: Symbol.Decl = .{
                .protocol = .{ .def = protocol_def, .funcs = undefined },
            };
            _ = try self.registerSymbol(module, protocol_def.name.value, file_index, decl);
        }
        for (result.document.constants) |*constant_def| {
            _ = try self.registerSymbol(module, constant_def.name.value, file_index, .{ .constant_def = constant_def });
        }
    }
};

pub fn load(allocator: Allocator, io: std.Io, opts: LoadOpts) LoadError!LoadResult {
    // TODO : Figure out the allocators here, do we use transient? do we use arena? page allocator?
    //        How do we deinit?

    // TODO : find the module file, if you can't find it, return an error.
    //        once you find it, load it. For the time being, you can ignore this.
    var loader: Loader = .init(allocator, io, opts);
    try loader.start();

    return LoadResult{ .errors = loader.errors.items };
}
