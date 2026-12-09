const std = @import("std");

const ast = @import("../ast.zig");

const Self = @This();

const Frame = struct {
    value: *const ast.LiteralValue,
    index: u16,

    fn init(value: *const ast.LiteralValue) Frame {
        return .{ .value = value, .index = 0 };
    }
};

pub const MaxDepth = 32;

frames: [MaxDepth]Frame = undefined,
len: usize,

pub fn init(value: *const ast.LiteralValue) Self {
    var it: Self = .{ .len = 1, };
    it.frames[0] = .init(value);
    return it;
}

inline fn popAssumeSafe(self: *Self) void {
    self.len -= 1;
}

inline fn push(self: *Self, frame: Frame) error{TooNested}!void {
    if (self.len == MaxDepth) {
        return error.TooNested;
    }
    self.frames[self.len] = frame;
    self.len += 1;
}

pub fn next(self: *Self) error{TooNested}!?ast.KeyPath {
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

test "Constant Ref Iterator" {
    const t = std.testing;

    const value_int: ast.LiteralValue = .{ .number = 21 };
    const value_string: ast.LiteralValue = .{ .string = "pragma is pancake" };
    const value_ref: ast.LiteralValue = .{ .ref = .init("keypath", .zero) };

    {
        var it: Self = .init(&value_int);
        try t.expectEqual(null, it.next());
    }

    {
        const value_array: ast.LiteralValue = .{
            .array = &.{
                .{ .literal = value_int, .range = .zero },
                .{ .literal = value_string, .range = .zero },
            },
        };
        var it: Self = .init(&value_array);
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
        var it: Self = .init(&value_array);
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
        var it: Self = .init(&value_object);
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
        var it: Self = .init(&value_object2);
        try t.expectEqual(value_ref.ref, it.next());
        try t.expectEqual(key_ref_arr.ref, it.next());
        try t.expectEqual(key_ref2.ref, it.next());
        try t.expectEqual(value_ref.ref, it.next());
        try t.expectEqual(key_ref4.ref, it.next());
        try t.expectEqual(value_ref.ref, it.next());
        try t.expectEqual(null, it.next());
    }
}
