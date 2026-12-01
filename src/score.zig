//! Measures the soft goals of an assignment. A block is one group's members
//! of one sex and role; only blocks can stay together.

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("model.zig");

/// Fields are listed in priority order; `order` compares them
/// lexicographically. Lower is better everywhere.
pub const Score = struct {
    /// Staff-reserved rooms used by participants. Only non-zero when
    /// participants could not fit otherwise; then as few as possible.
    released_rooms: u32 = 0,
    /// People who share their room with nobody from their own block,
    /// although their block has 2 or more people. (A block of 1 cannot
    /// avoid this and is not counted.)
    lone_members: u32 = 0,
    /// Sum over blocks of (rooms the block occupies - 1).
    group_splits: u32 = 0,
    /// Rooms with at least one person.
    rooms_used: u32 = 0,
    /// Room wishes (`Camp.wishes`) whose two people sleep in different
    /// rooms. Below groups: wishes only decide between otherwise equally
    /// good arrangements.
    unmet_wishes: u32 = 0,

    pub fn format(self: Score, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d} lone group members, {d} group splits, {d} rooms used", .{
            self.lone_members, self.group_splits, self.rooms_used,
        });
        if (self.released_rooms > 0) try w.print(", {d} staff rooms used by participants", .{self.released_rooms});
        if (self.unmet_wishes > 0) try w.print(", {d} room wishes not fulfilled", .{self.unmet_wishes});
    }

    pub fn order(a: Score, b: Score) std.math.Order {
        inline for (.{ "released_rooms", "lone_members", "group_splits", "rooms_used", "unmet_wishes" }) |field| {
            const o = std.math.order(@field(a, field), @field(b, field));
            if (o != .eq) return o;
        }
        return .eq;
    }
};

const BlockKey = struct { group: model.GroupId, sex: model.Sex, role: model.Role };
const RoomGroupKey = struct { group: model.GroupId, room: model.RoomIndex };

pub fn measure(gpa: Allocator, camp: model.Camp, room_of: []const model.RoomIndex) Allocator.Error!Score {
    var block_size: std.AutoHashMapUnmanaged(BlockKey, u32) = .empty;
    defer block_size.deinit(gpa);
    // Rooms imply a class, so (group, room) identifies one part of one block.
    var part_size: std.AutoHashMapUnmanaged(RoomGroupKey, u32) = .empty;
    defer part_size.deinit(gpa);
    const occupied = try gpa.alloc(bool, camp.rooms.len);
    defer gpa.free(occupied);
    @memset(occupied, false);
    const released = try gpa.alloc(bool, camp.rooms.len);
    defer gpa.free(released);
    @memset(released, false);

    for (camp.people, room_of) |p, room| {
        if (p.role == .participant and camp.room(room).reserved_for == .staff) released[@intFromEnum(room)] = true;
        const block = try block_size.getOrPutValue(gpa, .{ .group = p.group, .sex = p.sex, .role = p.role }, 0);
        block.value_ptr.* += 1;
        const part = try part_size.getOrPutValue(gpa, .{ .group = p.group, .room = room }, 0);
        part.value_ptr.* += 1;
        occupied[@intFromEnum(room)] = true;
    }

    var score: Score = .{};
    for (camp.people, room_of) |p, room| {
        const size = block_size.get(.{ .group = p.group, .sex = p.sex, .role = p.role }).?;
        const with_me = part_size.get(.{ .group = p.group, .room = room }).?;
        if (size >= 2 and with_me == 1) score.lone_members += 1;
    }
    score.group_splits = part_size.count() - block_size.count();
    for (occupied) |o| score.rooms_used += @intFromBool(o);
    for (released) |r| score.released_rooms += @intFromBool(r);
    for (camp.wishes) |wish| {
        score.unmet_wishes += @intFromBool(room_of[@intFromEnum(wish.from)] != room_of[@intFromEnum(wish.to)]);
    }
    return score;
}

test "measure counts unmet room wishes" {
    const g: model.GroupId = @enumFromInt(0);
    const people = [_]model.Person{
        .{ .name = "A", .sex = .male, .role = .participant, .group = g },
        .{ .name = "B", .sex = .male, .role = .participant, .group = g },
        .{ .name = "C", .sex = .male, .role = .participant, .group = g },
        .{ .name = "D", .sex = .male, .role = .participant, .group = g },
    };
    const r = model.Room{ .id = "", .capacity = 2, .reserved_for = null };
    const p = struct {
        fn i(n: u32) model.PersonIndex {
            return @enumFromInt(n);
        }
    }.i;
    // A wants B (met), C wants A (unmet), D wants C (met).
    const wishes = [_]model.Wish{ .{ .from = p(0), .to = p(1) }, .{ .from = p(2), .to = p(0) }, .{ .from = p(3), .to = p(2) } };
    const camp: model.Camp = .{ .people = &people, .rooms = &.{ r, r }, .groups = .empty, .wishes = &wishes };
    const room_of = indices(&.{ 0, 0, 1, 1 });
    try testing.expectEqual(@as(u32, 1), (try measure(testing.allocator, camp, &room_of)).unmet_wishes);
}

const testing = std.testing;

fn indices(comptime list: []const u32) [list.len]model.RoomIndex {
    var result: [list.len]model.RoomIndex = undefined;
    for (list, &result) |i, *r| r.* = @enumFromInt(i);
    return result;
}

test "measure counts splits, lone members and rooms" {
    const lions: model.GroupId = @enumFromInt(0);
    const eagles: model.GroupId = @enumFromInt(1);
    const people = [_]model.Person{
        .{ .name = "A", .sex = .male, .role = .participant, .group = lions },
        .{ .name = "B", .sex = .male, .role = .participant, .group = lions },
        .{ .name = "C", .sex = .male, .role = .participant, .group = lions },
        .{ .name = "D", .sex = .male, .role = .participant, .group = eagles }, // block of 1
        .{ .name = "E", .sex = .female, .role = .participant, .group = lions }, // block of 1
    };
    const r = model.Room{ .id = "", .capacity = 4, .reserved_for = null };
    const camp: model.Camp = .{ .people = &people, .rooms = &.{ r, r, r, r }, .groups = .empty };

    // Lions (male) 2 + 1 across rooms 0 and 1: one split, C is alone.
    const room_of = indices(&.{ 0, 0, 1, 1, 2 });
    const score = try measure(testing.allocator, camp, &room_of);
    try testing.expectEqual(@as(u32, 1), score.lone_members);
    try testing.expectEqual(@as(u32, 1), score.group_splits);
    try testing.expectEqual(@as(u32, 3), score.rooms_used);

    // All male Lions together: nothing to complain about.
    const better = indices(&.{ 0, 0, 0, 0, 2 });
    const best = try measure(testing.allocator, camp, &better);
    try testing.expectEqual(Score{ .released_rooms = 0, .lone_members = 0, .group_splits = 0, .rooms_used = 2 }, best);
    try testing.expectEqual(std.math.Order.lt, best.order(score));
}

test "Score.order is lexicographic in priority order" {
    const a: Score = .{ .lone_members = 0, .group_splits = 5, .rooms_used = 9 };
    const b: Score = .{ .lone_members = 1, .group_splits = 0, .rooms_used = 1 };
    try testing.expectEqual(std.math.Order.lt, a.order(b));
    const c: Score = .{ .lone_members = 0, .group_splits = 5, .rooms_used = 8 };
    try testing.expectEqual(std.math.Order.gt, a.order(c));
    try testing.expectEqual(std.math.Order.eq, a.order(a));
    const released: Score = .{ .released_rooms = 1 };
    try testing.expectEqual(std.math.Order.gt, released.order(b));
}

test "measure counts staff rooms used by participants" {
    const people = [_]model.Person{
        .{ .name = "A", .sex = .male, .role = .participant, .group = @enumFromInt(0) },
        .{ .name = "S", .sex = .male, .role = .staff, .group = @enumFromInt(0) },
    };
    const staff_room = model.Room{ .id = "", .capacity = 2, .reserved_for = .staff };
    const camp: model.Camp = .{ .people = &people, .rooms = &.{ staff_room, staff_room }, .groups = .empty };
    const room_of = indices(&.{ 0, 1 });
    const score = try measure(testing.allocator, camp, &room_of);
    try testing.expectEqual(@as(u32, 1), score.released_rooms);
}
