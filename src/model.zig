//! People, rooms, room classes and assignments. Strings point into the
//! loaded files and are never copied.

const std = @import("std");
const Allocator = std.mem.Allocator;

//
// Distinct non-exhaustive enums instead of bare integers, so a room index can
// never be passed where a person index is expected.

/// Interned group name.
pub const GroupId = enum(u32) { _ };

/// Index into `Camp.people`.
pub const PersonIndex = enum(u32) { _ };

/// Index into `Camp.rooms`.
pub const RoomIndex = enum(u32) { _ };

// Input values accept English and German spellings, ignoring case (including
// umlauts). Aliases must be written in lowercase; the help page lists them.

pub const Role = enum {
    participant,
    staff,

    pub const aliases = [_]Alias(Role){
        .{ "participant", .participant },
        .{ "teilnehmer", .participant },
        .{ "teilnehmerin", .participant },
        .{ "tn", .participant },
        .{ "staff", .staff },
        .{ "mitarbeiter", .staff },
        .{ "mitarbeiterin", .staff },
        .{ "ma", .staff },
        .{ "betreuer", .staff },
        .{ "betreuerin", .staff },
        .{ "leiter", .staff },
        .{ "leiterin", .staff },
        .{ "team", .staff },
    };

    pub fn parse(text: []const u8) ?Role {
        return parseAlias(Role, &aliases, text);
    }
};

pub const Sex = enum {
    male,
    female,

    pub const aliases = [_]Alias(Sex){
        .{ "male", .male },
        .{ "m", .male },
        .{ "männlich", .male },
        .{ "maennlich", .male },
        .{ "female", .female },
        .{ "f", .female },
        .{ "weiblich", .female },
        .{ "w", .female },
    };

    pub fn parse(text: []const u8) ?Sex {
        return parseAlias(Sex, &aliases, text);
    }
};

pub fn Alias(comptime T: type) type {
    return struct { []const u8, T };
}

pub fn parseAlias(comptime T: type, aliases: []const Alias(T), text: []const u8) ?T {
    for (aliases) |alias| {
        if (eqlIgnoreCase(text, alias[0])) return alias[1];
    }
    return null;
}

/// Case-insensitive UTF-8 comparison for ASCII letters and the Latin-1
/// letters (Ä, Ö, Ü, É, ...). Enough for the German and English words we
/// accept; it is not general Unicode case folding.
pub fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var prev_a: u8 = 0;
    var prev_b: u8 = 0;
    for (a, b) |ca, cb| {
        if (foldByte(prev_a, ca) != foldByte(prev_b, cb)) return false;
        prev_a = ca;
        prev_b = cb;
    }
    return true;
}

/// Hash that agrees with `eqlIgnoreCase`.
pub fn hashIgnoreCase(text: []const u8) u32 {
    var hasher: std.hash.Wyhash = .init(0);
    var prev: u8 = 0;
    for (text) |c| {
        hasher.update(&.{foldByte(prev, c)});
        prev = c;
    }
    return @truncate(hasher.final());
}

/// Lowercases one byte of UTF-8. ASCII letters directly; for Latin-1
/// letters (encoded C3 xx), the second byte: U+00C0..U+00DE except ×
/// are uppercase, and +0x20 gives the lowercase letter.
fn foldByte(prev: u8, c: u8) u8 {
    if (prev == 0xC3 and c >= 0x80 and c <= 0x9E and c != 0x97) return c + 0x20;
    return std.ascii.toLower(c);
}

const IgnoreCaseContext = struct {
    pub fn hash(_: IgnoreCaseContext, key: []const u8) u32 {
        return hashIgnoreCase(key);
    }
    pub fn eql(_: IgnoreCaseContext, a: []const u8, b: []const u8, _: usize) bool {
        return eqlIgnoreCase(a, b);
    }
};

pub const Person = struct {
    /// Not necessarily unique: two people may share a name. `line`
    /// tells them apart.
    name: []const u8,
    /// Line in people.csv (1 = header), the person's identity for users:
    /// it matches the row number in Excel when the list starts in row 1.
    line: u32 = 0,
    sex: Sex,
    role: Role,
    group: GroupId,
    /// All cells of the person's line in people.csv, as read, so the output
    /// can repeat every column (age, allergies, ...).
    row: []const []const u8 = &.{},

    pub fn class(self: Person) RoomClass {
        return .{ .sex = self.sex, .role = self.role };
    }
};

pub const Room = struct {
    /// Unique room id as written in rooms.csv.
    id: []const u8,
    /// Always > 0 (validated when parsing).
    capacity: u16,
    /// null = open to any role. The CSV only allows `.staff` here; the
    /// checker still handles both roles generically.
    reserved_for: ?Role,
};

/// Every used room serves exactly one class: everyone inside shares sex and
/// role. These are the two hard separation rules.
pub const RoomClass = struct {
    sex: Sex,
    role: Role,

    pub fn eql(a: RoomClass, b: RoomClass) bool {
        return a.sex == b.sex and a.role == b.role;
    }
};

/// Whether `room` may serve `class` by its reservation alone. Releasing
/// staff rooms to participants is handled by `mayServe`.
pub fn isEligible(room: Room, class: RoomClass) bool {
    if (room.reserved_for) |role| {
        if (role != class.role) return false;
    }
    return true;
}

/// Whether participants may use staff-reserved rooms in a solution.
pub const StaffRooms = enum {
    /// Staff rooms are for staff only; staff may also use open rooms.
    kept,
    /// Participants may use staff rooms; then staff sleep in staff rooms only.
    released,
};

/// Whether `room` may serve `class` under the given staff room policy.
/// With `.released`, staff may not use open rooms (all staff must sleep in
/// staff rooms before any staff room goes to participants).
pub fn mayServe(room: Room, class: RoomClass, staff_rooms: StaffRooms) bool {
    return switch (staff_rooms) {
        .kept => isEligible(room, class),
        .released => if (class.role == .staff) room.reserved_for == .staff else true,
    };
}

/// Maps strings to dense ids (0, 1, 2, ... in first-seen order) and back.
/// Ignores case ("Löwen" == "LÖWEN"); `name` returns the first-seen spelling.
/// Does not copy the strings; they must outlive the pool.
pub fn NamePool(comptime Id: type) type {
    return struct {
        const Self = @This();
        // u64, so it also fits when usize is 32 bits (WebAssembly).
        const max_count = @as(u64, std.math.maxInt(std.meta.Tag(Id))) + 1;

        map: std.array_hash_map.Custom([]const u8, void, IgnoreCaseContext, true),

        pub const empty: Self = .{ .map = .empty };

        pub fn deinit(self: *Self, gpa: Allocator) void {
            self.map.deinit(gpa);
            self.* = undefined;
        }

        /// Returns the id of `text`, adding it if it is new.
        pub fn intern(self: *Self, gpa: Allocator, text: []const u8) error{ OutOfMemory, TooManyNames }!Id {
            if (self.lookup(text)) |id| return id;
            if (self.map.count() >= max_count) return error.TooManyNames;
            const gop = try self.map.getOrPut(gpa, text);
            return @enumFromInt(gop.index);
        }

        /// Returns the id of `text` if it was interned before.
        pub fn lookup(self: Self, text: []const u8) ?Id {
            const index = self.map.getIndex(text) orelse return null;
            return @enumFromInt(index);
        }

        pub fn name(self: Self, id: Id) []const u8 {
            return self.map.keys()[@intFromEnum(id)];
        }

        pub fn count(self: Self) usize {
            return self.map.count();
        }
    };
}

/// All validated input for one run.
/// "`from` would like to share a room with `to`". Only between members of
/// the same group (and so the same sex and role); one-sided wishes count.
pub const Wish = struct {
    from: PersonIndex,
    to: PersonIndex,
};

pub const Camp = struct {
    people: []const Person,
    rooms: []const Room,
    groups: NamePool(GroupId),
    /// Room wishes to consider; empty if there are none or they are
    /// switched off. A soft goal below keeping groups together.
    wishes: []const Wish = &.{},

    pub fn person(self: Camp, index: PersonIndex) Person {
        return self.people[@intFromEnum(index)];
    }

    pub fn room(self: Camp, index: RoomIndex) Room {
        return self.rooms[@intFromEnum(index)];
    }
};

/// The result: one room per person, and the class each room serves.
pub const Assignment = struct {
    /// Indexed by `PersonIndex`.
    room_of: []RoomIndex,
    /// Indexed by `RoomIndex`; null if the room is unused.
    class_of: []?RoomClass,
};

const testing = std.testing;

test "Role.parse accepts English and German, any case" {
    try testing.expectEqual(Role.staff, Role.parse("staff").?);
    try testing.expectEqual(Role.staff, Role.parse("Staff").?);
    try testing.expectEqual(Role.staff, Role.parse("Mitarbeiterin").?);
    try testing.expectEqual(Role.staff, Role.parse("MA").?);
    try testing.expectEqual(Role.participant, Role.parse("participant").?);
    try testing.expectEqual(Role.participant, Role.parse("Teilnehmer").?);
    try testing.expectEqual(Role.participant, Role.parse("TN").?);
    try testing.expectEqual(@as(?Role, null), Role.parse("gast"));
    try testing.expectEqual(@as(?Role, null), Role.parse(""));
}

test "Sex.parse accepts English and German, any case" {
    try testing.expectEqual(Sex.male, Sex.parse("male").?);
    try testing.expectEqual(Sex.male, Sex.parse("M").?);
    try testing.expectEqual(Sex.male, Sex.parse("männlich").?);
    try testing.expectEqual(Sex.male, Sex.parse("MÄNNLICH").?);
    try testing.expectEqual(Sex.male, Sex.parse("Maennlich").?);
    try testing.expectEqual(Sex.female, Sex.parse("Female").?);
    try testing.expectEqual(Sex.female, Sex.parse("f").?);
    try testing.expectEqual(Sex.female, Sex.parse("Weiblich").?);
    try testing.expectEqual(Sex.female, Sex.parse("W").?);
    try testing.expectEqual(@as(?Sex, null), Sex.parse("x"));
    try testing.expectEqual(@as(?Sex, null), Sex.parse(""));
}

test "no alias maps to two different values" {
    inline for (.{ Role, Sex }) |T| {
        for (T.aliases, 0..) |a, i| {
            for (T.aliases[i + 1 ..]) |b| {
                try testing.expect(!eqlIgnoreCase(a[0], b[0]));
            }
        }
    }
}

test "eqlIgnoreCase folds umlauts but not other bytes" {
    try testing.expect(eqlIgnoreCase("ÄÖÜ", "äöü"));
    try testing.expect(eqlIgnoreCase("Straße", "STRAßE"));
    try testing.expect(!eqlIgnoreCase("a", "ä"));
    try testing.expect(!eqlIgnoreCase("×", "÷")); // U+00D7 vs U+00F7, not a case pair
}

test "NamePool interns to dense ids in first-seen order" {
    var pool: NamePool(GroupId) = .empty;
    defer pool.deinit(testing.allocator);

    const blue = try pool.intern(testing.allocator, "Blue");
    const red = try pool.intern(testing.allocator, "Red");
    const blue_again = try pool.intern(testing.allocator, "Blue");

    try testing.expectEqual(@as(u32, 0), @intFromEnum(blue));
    try testing.expectEqual(@as(u32, 1), @intFromEnum(red));
    try testing.expectEqual(blue, blue_again);
    try testing.expectEqual(@as(usize, 2), pool.count());
    try testing.expectEqualStrings("Red", pool.name(red));
    try testing.expectEqual(@as(?GroupId, null), pool.lookup("Green"));
}

test "NamePool ignores case and keeps the first spelling" {
    var pool: NamePool(GroupId) = .empty;
    defer pool.deinit(testing.allocator);

    const lions = try pool.intern(testing.allocator, "Löwen");
    try testing.expectEqual(lions, try pool.intern(testing.allocator, "LÖWEN"));
    try testing.expectEqual(lions, try pool.intern(testing.allocator, "löwen"));
    try testing.expectEqual(@as(usize, 1), pool.count());
    try testing.expectEqualStrings("Löwen", pool.name(lions));
}

test "hashIgnoreCase agrees with eqlIgnoreCase" {
    try testing.expectEqual(hashIgnoreCase("Löwen"), hashIgnoreCase("LÖWEN"));
    try testing.expectEqual(hashIgnoreCase("Blue"), hashIgnoreCase("bLUE"));
    try testing.expect(hashIgnoreCase("Blue") != hashIgnoreCase("Red"));
}

test "NamePool reports when ids run out" {
    const Tiny = enum(u1) { _ };
    var pool: NamePool(Tiny) = .empty;
    defer pool.deinit(testing.allocator);

    _ = try pool.intern(testing.allocator, "a");
    _ = try pool.intern(testing.allocator, "b");
    _ = try pool.intern(testing.allocator, "a"); // existing names still work
    try testing.expectError(error.TooManyNames, pool.intern(testing.allocator, "c"));
}

test "isEligible respects reservations" {
    const staff_class: RoomClass = .{ .sex = .female, .role = .staff };
    const participant_class: RoomClass = .{ .sex = .female, .role = .participant };

    const open: Room = .{ .id = "A1", .capacity = 4, .reserved_for = null };
    const staff_only: Room = .{ .id = "B1", .capacity = 8, .reserved_for = .staff };

    try testing.expect(isEligible(open, staff_class));
    try testing.expect(isEligible(open, participant_class));
    try testing.expect(isEligible(staff_only, staff_class));
    try testing.expect(!isEligible(staff_only, participant_class));
}

test "RoomClass equality compares sex and role" {
    try testing.expect(RoomClass.eql(.{ .sex = .male, .role = .staff }, .{ .sex = .male, .role = .staff }));
    try testing.expect(!RoomClass.eql(.{ .sex = .male, .role = .staff }, .{ .sex = .female, .role = .staff }));
    try testing.expect(!RoomClass.eql(.{ .sex = .male, .role = .staff }, .{ .sex = .male, .role = .participant }));
}
