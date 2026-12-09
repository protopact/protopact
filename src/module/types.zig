//! Module holds the models to represent pragma modules.
//! Pragma modules are made up of a root package and child modules.
//! Pragma modules can be loaded via different means, using plug-ins or pragma packs
//! but the typical way to develop pragma projects is using directories that contain
//! .pragma files where each directory represent a pragma package and all pragma files
//! within directories add symbols to the package.

const std = @import("std");

// TODO: Use enum to capture some specific states such as AnnotationId.none, TypeId.string.
pub const SymbolId = u31;
pub const TypeId = u31;
pub const PackageId = u32;
pub const AnnotationId = u32;
pub const StringId = u32;

pub const SymbolKind = enum(u8) {
    @"struct",
    @"enum",
    protocol,
    @"const",

    pub const Mask = std.EnumSet(SymbolKind);
};

pub const Type = union(enum) {
    // TODO: Remove the ids in favor of TypeId enum values.
    pub const ids = struct {
        pub const unknown: TypeId = 0;
        pub const string: TypeId = 1;
        pub const boolean: TypeId = 2;
        pub const bytes: TypeId = 3;
        pub const uint8: TypeId = 4;
        pub const uint16: TypeId = 5;
        pub const uint32: TypeId = 6;
        pub const uint64: TypeId = 7;
        pub const uint128: TypeId = 8;
        pub const int8: TypeId = 9;
        pub const int16: TypeId = 10;
        pub const int32: TypeId = 11;
        pub const int64: TypeId = 12;
        pub const int128: TypeId = 13;
        pub const float16: TypeId = 14;
        pub const float32: TypeId = 15;
        pub const float64: TypeId = 16;
    };

    pub const Ref = packed struct (u32) { id: TypeId, nullable: bool };
    pub const Integer = struct { bits: u8, signed: bool };
    pub const Float = enum { float16, float32, float64 };
    pub const Primitive = union(enum) {
        integer: Integer,
        float: Float,
        string,
        bytes,
        boolean,
    };
    pub const Map = struct { key: TypeId, value: Ref };

    primitive: Primitive,
    named: SymbolId,
    list: Ref,
    map: Map,
    unknown,
};
