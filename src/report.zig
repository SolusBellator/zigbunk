//! The report shown alongside an assignment: what every room looks like,
//! which groups were split and how, who has no group member in their room,
//! and which staff rooms went to participants.

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const score_mod = @import("score.zig");

pub const RoomInfo = struct {
    room: model.RoomIndex,
    occupants: u32,
    /// null if the room is empty.
    class: ?model.RoomClass,
    /// A staff room used by participants.
    released: bool,
};

pub const Part = struct { room: model.RoomIndex, count: u32 };

pub const SplitGroup = struct {
    group: model.GroupId,
    class: model.RoomClass,
    /// Largest part first.
    parts: []const Part,
};

pub const Report = struct {
    score: score_mod.Score,
    people: u32,
    beds: u32,
    rooms: []const RoomInfo,
    splits: []const SplitGroup,
    /// People without a member of their group (same sex and role) in their
    /// room, although the group has such members.
    lone: []const model.PersonIndex,
    /// Room wishes considered, and those not fulfilled.
    wishes_total: u32,
    unmet_wishes: []const model.Wish,
};

pub fn build(arena: Allocator, camp: model.Camp, assignment: model.Assignment) Allocator.Error!Report {
    const rooms = try arena.alloc(RoomInfo, camp.rooms.len);
    var beds: u32 = 0;
    for (rooms, camp.rooms, assignment.class_of, 0..) |*info, room, class, r| {
        info.* = .{ .room = @enumFromInt(r), .occupants = 0, .class = class, .released = false };
        beds += room.capacity;
    }
    for (camp.people, assignment.room_of) |p, r| {
        const info = &rooms[@intFromEnum(r)];
        info.occupants += 1;
        if (p.role == .participant and camp.room(r).reserved_for == .staff) info.released = true;
    }

    // Parts per block (group within a class), in room order.
    const Key = struct { group: model.GroupId, sex: model.Sex, role: model.Role };
    var parts: std.AutoArrayHashMapUnmanaged(Key, std.ArrayList(Part)) = .empty;
    for (camp.rooms, 0..) |_, r| {
        for (camp.people, assignment.room_of) |p, room| {
            if (@intFromEnum(room) != r) continue;
            const entry = try parts.getOrPut(arena, .{ .group = p.group, .sex = p.sex, .role = p.role });
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            const list = entry.value_ptr;
            if (list.items.len > 0 and list.items[list.items.len - 1].room == room) {
                list.items[list.items.len - 1].count += 1;
            } else {
                try list.append(arena, .{ .room = room, .count = 1 });
            }
        }
    }

    var splits: std.ArrayList(SplitGroup) = .empty;
    var lone: std.ArrayList(model.PersonIndex) = .empty;
    for (parts.keys(), parts.values()) |key, list| {
        var size: u32 = 0;
        for (list.items) |part| size += part.count;
        if (list.items.len > 1) {
            std.mem.sort(Part, list.items, {}, struct {
                fn larger(_: void, a: Part, b: Part) bool {
                    return a.count > b.count;
                }
            }.larger);
            try splits.append(arena, .{
                .group = key.group,
                .class = .{ .sex = key.sex, .role = key.role },
                .parts = list.items,
            });
        }
        if (size < 2) continue;
        for (list.items) |part| {
            if (part.count != 1) continue;
            for (camp.people, assignment.room_of, 0..) |p, room, i| {
                if (room == part.room and p.group == key.group and p.sex == key.sex and p.role == key.role) {
                    try lone.append(arena, @enumFromInt(i));
                }
            }
        }
    }

    var unmet: std.ArrayList(model.Wish) = .empty;
    for (camp.wishes) |wish| {
        if (assignment.room_of[@intFromEnum(wish.from)] != assignment.room_of[@intFromEnum(wish.to)]) {
            try unmet.append(arena, wish);
        }
    }

    return .{
        .score = try score_mod.measure(arena, camp, assignment.room_of),
        .people = @intCast(camp.people.len),
        .beds = beds,
        .rooms = rooms,
        .splits = splits.items,
        .lone = lone.items,
        .wishes_total = @intCast(camp.wishes.len),
        .unmet_wishes = unmet.items,
    };
}

const testing = std.testing;

test "report lists rooms, split groups, lone members and released staff rooms" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const lions: model.GroupId = @enumFromInt(0);
    const people = [_]model.Person{
        .{ .name = "A", .sex = .male, .role = .participant, .group = lions },
        .{ .name = "B", .sex = .male, .role = .participant, .group = lions },
        .{ .name = "C", .sex = .male, .role = .participant, .group = lions },
        .{ .name = "D", .sex = .male, .role = .participant, .group = lions },
        .{ .name = "E", .sex = .male, .role = .participant, .group = lions },
    };
    const rooms = [_]model.Room{
        .{ .id = "R1", .capacity = 3, .reserved_for = null },
        .{ .id = "S1", .capacity = 4, .reserved_for = .staff },
        .{ .id = "R2", .capacity = 2, .reserved_for = null },
    };
    const camp: model.Camp = .{ .people = &people, .rooms = &rooms, .groups = .empty };
    const room_of = [_]model.RoomIndex{ @enumFromInt(1), @enumFromInt(1), @enumFromInt(1), @enumFromInt(0), @enumFromInt(1) };
    const class: model.RoomClass = .{ .sex = .male, .role = .participant };
    var class_of = [_]?model.RoomClass{ class, class, null };
    var room_of_mut = room_of;

    const r = try build(a, camp, .{ .room_of = &room_of_mut, .class_of = &class_of });
    try testing.expectEqual(@as(u32, 9), r.beds);
    try testing.expectEqual(@as(u32, 4), r.rooms[1].occupants);
    try testing.expect(r.rooms[1].released);
    try testing.expect(!r.rooms[0].released);
    try testing.expectEqual(@as(?model.RoomClass, null), r.rooms[2].class);

    try testing.expectEqual(@as(usize, 1), r.splits.len);
    try testing.expectEqual(@as(u32, 4), r.splits[0].parts[0].count); // largest first
    try testing.expectEqual(@as(u32, 1), r.splits[0].parts[1].count);

    try testing.expectEqual(@as(usize, 1), r.lone.len);
    try testing.expectEqualStrings("D", camp.person(r.lone[0]).name);
}
