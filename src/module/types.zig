//! Module holds the models to represent pragma modules.
//! Pragma modules are made up of a root package and child modules.
//! Pragma modules can be loaded via different means, using plug-ins or pragma packs
//! but the typical way to develop pragma projects is using directories that contain
//! .pragma files where each directory represent a pragma package and all pragma files
//! within directories add symbols to the package.

const std = @import("std");

pub const SymbolIndex = u31;
pub const TypeIndex = enum (u31) {
    unknown = 0,
    void = 1,
    string = 2,
    boolean = 3,
    bytes = 4,
    uint8 = 5,
    uint16 = 6,
    uint32 = 7,
    uint64 = 8,
    uint128 = 9,
    int8 = 10,
    int16 = 11,
    int32 = 12,
    int64 = 13,
    int128 = 14,
    float16 = 15,
    float32 = 16,
    float64 = 17,
    _,

    pub fn registered(value: u31) TypeIndex {
        return @fromBackingInt(value);
    }
};
pub const PackageIndex = u32;
pub const AnnotationIndex = enum (u32) {
    none = 0,
    _,

    pub fn registered(value: u32) AnnotationIndex {
        return @fromBackingInt(value);
    }
};
pub const StringIndex = u32;

pub const SymbolKind = enum(u8) {
    @"struct",
    @"enum",
    protocol,
    @"const",

    pub const Mask = std.EnumSet(SymbolKind);
};

pub const Type = union(enum) {
    pub const Ref = packed struct (u32) { index: TypeIndex, nullable: bool };
    pub const Integer = struct { bits: u8, signed: bool };
    pub const Float = enum { float16, float32, float64 };
    pub const Primitive = union(enum) {
        integer: Integer,
        float: Float,
        string,
        bytes,
        boolean,
    };
    pub const Map = struct { key: TypeIndex, value: Ref };

    primitive: Primitive,
    named: SymbolIndex,
    list: Ref,
    map: Map,
    unknown,
    void,
};
