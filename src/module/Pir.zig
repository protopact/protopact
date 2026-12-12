//! Pragma Intermediate Representation (IR) holds writers and readers for
//! this representation and models a module loaded from a pragma project.

const std = @import("std");
const ast = @import("../ast.zig");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;

pub const Symbol = struct {
    name: types.StringIndex,
    kind: types.SymbolKind,
    annotations: types.AnnotationIndex,
    data: Data.Slice,
};

pub const Tag = struct {
    pub const Style = enum { assigned, explicit };
    pub const Value = u32;

    value: Value,
    style: Style,
};

pub const FieldData = struct {

    /// Layout denotes the data layout of a field/member.
    pub const Layout = enum {
        /// Indicates the data can be embedded into the parent layout. A pointer can be used to represent this
        /// data, it does not direct whether or use pointers or not. This is left for the generators to decide.
        inlined,
        /// Indicates the data can be referred to but cannot be embedded and requires an indirection.
        /// This means a pointer must be used. Note that nullable data type does not necessarily mean
        /// an indirect layout; it is left up to the generators to decide whether to use pointers or
        /// value types but if there is a circular dependency, a pointer is needed otherwise most language
        /// refuse to compile such code.
        indirect,
    };

    name: types.StringIndex,
    tag: Tag,
    data_type: types.Type.Ref,
    layout: Layout,
    annotations: types.AnnotationIndex,
};

pub const FuncData = struct {
    pub const Arg = packed struct (u32) {
        symbol_id: types.SymbolIndex,
        streaming: bool,
    };

    name: types.StringIndex,
    input: ?Arg,
    output: ?Arg,
    tag: Tag,
    annotations: types.AnnotationIndex,
};

pub const Data = struct {
    payload: []const u32 = &.{},

    pub const Slice = struct {
        /// start index into the data section.
        start: usize,
        /// number of items to read (not an end index).
        count: u32,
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
    pub inline fn fromValue(value: anytype) []const u32 {
        return std.mem.bytesAsSlice(u32, std.mem.asBytes(value));
    }

    pub fn readFromSlice(comptime T: type, data: []const u32, index: usize) struct { data: *const T, next: usize } {
        const n = comptime blockCount(T);
        return .{ .data = @ptrCast(data[index..][0..n].ptr), .next = index + n };
    }

    pub fn read(self: *const Data, comptime T: type, index: usize) struct { data: *const T, next: usize } {
        const n = comptime blockCount(T);
        return .{ .data = @ptrCast(self.payload[index..][0..n].ptr), .next = index + n };
    }
};

pub const Builder = struct {
    const MemberIndex = u32;

    // transient state while building the pir
    string_store: std.StringHashMap(types.StringIndex),
    next_annotation_id: types.AnnotationIndex = .registered(1),
    next_field_tag: u32 = 1,
    field_name_seen: std.StringHashMap(MemberIndex), // used by buildSymbol() to detect field name overlap.
    field_tag_seen: std.AutoHashMap(Tag.Value, MemberIndex), // used for tag assignment: tag -> first assignment.

    // permanent memory in the output
    strings: std.ArrayList(u8) = .empty,
    symbols: []Symbol = &.{},
    data: std.ArrayList(u32) = .empty,
    allocator_output: Allocator,
    // annotations: []struct {} = &.{},

    pub fn init(allocator_output: Allocator, allocator_scratch: Allocator) Builder {
        return .{
            .string_store = .init(allocator_scratch),
            .field_name_seen = .init(allocator_scratch),
            .field_tag_seen = .init(allocator_scratch),
            .allocator_output = allocator_output,
        };
    }
    
    pub fn deinit(self: *Builder) void {
        self.field_name_seen.deinit();
        self.field_tag_seen.deinit();
        self.string_store.deinit();
    }

    /// resets the transient states such as field tag sets, field name sets, etc.
    pub fn reset(self: *Builder) void {
        self.field_tag_seen.clearRetainingCapacity();
        self.field_name_seen.clearRetainingCapacity();
        self.next_field_tag = 1;
    }

    /// Appends to the strings section or gets the id if it is already appended.
    pub fn reserveStringId(self: *Builder, value: []const u8) Allocator.Error!types.StringIndex {
        const result = try self.string_store.getOrPut(value);
        if (!result.found_existing) {
            const pos = self.strings.items.len;
            const len: u16 = @intCast(value.len);
            try self.strings.appendSlice(self.allocator_output, std.mem.asBytes(&len));
            try self.strings.appendSlice(self.allocator_output, value);
            result.value_ptr.* = @intCast(pos);
        }
        return result.value_ptr.*;
    }

    pub fn resolveStringId(self: *const Builder, index: types.StringIndex) []const u8 {
        const len_bytes: [2]u8 = .{ self.strings.items[index], self.strings.items[index+1] };
        const size: u16 = std.mem.readInt(u16, &len_bytes, .native);
        return self.strings.items[index+@sizeOf(u16)..][0..size];
    }

    pub inline fn reserveAnnotationId(self: *Builder, annotations: []const ast.AnnotationNode) types.AnnotationIndex {
        if (annotations.len == 0) {
            return .none;
        }

        defer self.next_annotation_id = @fromBackingInt(@backingInt(self.next_annotation_id) + 1);
        return self.next_annotation_id;
    }
};

test "Data Access" {
    const t = std.testing;

    var writer: std.ArrayList(u32) = .empty;
    defer writer.deinit(t.allocator);

    const value: FieldData = .{
        .annotations = 1,
        .data_type = .{ .index = 2, .nullable = true },
        .name = 3,
        .tag = .{ .value = 4, .style = .explicit },
    };
    _ = try writer.appendSlice(t.allocator, Data.fromValue(&value));
    std.log.err("{any}", .{ Data.fromValue(&value) });
    std.log.err("{any}", .{ writer.items });

    const data: Data = .{ .payload = writer.items };
    const result = data.read(FieldData, 0);
    try t.expectEqual(value, result.data.*);
    try t.expectEqual(@sizeOf(FieldData) / 4, result.next);
}
