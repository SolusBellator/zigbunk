//! Checks the hard rules of an assignment: everyone has an existing room,
//! nobody is in a room marked unused, everyone matches their room's sex and
//! role, no room is over capacity, and a reserved room only goes to the
//! other role if everyone of its own role sleeps in rooms reserved for them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const PersonIndex = model.PersonIndex;
const RoomIndex = model.RoomIndex;

pub const Violation = union(enum) {
    /// `room_of` or `class_of` does not match the number of people / rooms.
    wrong_shape,
    room_out_of_range: struct { person: PersonIndex },
    in_unused_room: struct { person: PersonIndex, room: RoomIndex },
    wrong_class: struct { person: PersonIndex, room: RoomIndex },
    over_capacity: struct { room: RoomIndex, occupants: u32 },
    /// `room` houses the other role, but `outsider` (who has the reserved
    /// role) does not sleep in a room reserved for that role.
    invalid_release: struct { room: RoomIndex, outsider: PersonIndex },
};

/// Returns the first violation found, or null if the assignment is valid.
pub fn check(gpa: Allocator, camp: model.Camp, assignment: model.Assignment) Allocator.Error!?Violation {
    if (assignment.room_of.len != camp.people.len) return .wrong_shape;
    if (assignment.class_of.len != camp.rooms.len) return .wrong_shape;

    const occupants = try gpa.alloc(u32, camp.rooms.len);
    defer gpa.free(occupants);
    @memset(occupants, 0);

    // 1-3: every person points at a used room of their own class.
    for (camp.people, assignment.room_of, 0..) |person, room, i| {
        const p: PersonIndex = @enumFromInt(i);
        const r = @intFromEnum(room);
        if (r >= camp.rooms.len) return .{ .room_out_of_range = .{ .person = p } };
        const class = assignment.class_of[r] orelse
            return .{ .in_unused_room = .{ .person = p, .room = room } };
        if (!class.eql(person.class())) return .{ .wrong_class = .{ .person = p, .room = room } };
        occupants[r] += 1;
    }

    // 4: capacity.
    for (camp.rooms, occupants, 0..) |room, count, r| {
        if (count > room.capacity) return .{ .over_capacity = .{ .room = @enumFromInt(r), .occupants = count } };
    }

    // 5: reservations. Only occupied rooms matter; an unused or empty
    // reserved room is fine.
    for (camp.rooms, assignment.class_of, occupants, 0..) |room, class, count, r| {
        const reserved = room.reserved_for orelse continue;
        if (count == 0) continue;
        if (class.?.role == reserved) continue;
        if (findOutsider(camp, assignment, reserved)) |outsider| {
            return .{ .invalid_release = .{ .room = @enumFromInt(r), .outsider = outsider } };
        }
    }

    return null;
}

/// First person with `role` who does not sleep in a room reserved for `role`.
fn findOutsider(camp: model.Camp, assignment: model.Assignment, role: model.Role) ?PersonIndex {
    for (camp.people, assignment.room_of, 0..) |person, room, i| {
        if (person.role != role) continue;
        if (camp.room(room).reserved_for != role) return @enumFromInt(i);
    }
    return null;
}

/// Human-readable description, for test failures and debugging.
pub fn writeViolation(w: *std.Io.Writer, camp: model.Camp, v: Violation) std.Io.Writer.Error!void {
    switch (v) {
        .wrong_shape => try w.writeAll("assignment size does not match people/rooms"),
        .room_out_of_range => |x| try w.print("{s} is assigned to a room that does not exist", .{camp.person(x.person).name}),
        .in_unused_room => |x| try w.print("{s} is in room {s}, which is marked unused", .{ camp.person(x.person).name, camp.room(x.room).id }),
        .wrong_class => |x| {
            const p = camp.person(x.person);
            try w.print("{s} ({t}, {t}) is in room {s}, which serves another class", .{ p.name, p.sex, p.role, camp.room(x.room).id });
        },
        .over_capacity => |x| {
            const room = camp.room(x.room);
            try w.print("room {s} holds {d} people but has {d} beds", .{ room.id, x.occupants, room.capacity });
        },
        .invalid_release => |x| {
            const room = camp.room(x.room);
            try w.print("room {s} is reserved for {t} but used by others, while {s} is not in a {t} room", .{
                room.id, room.reserved_for.?, camp.person(x.outsider).name, room.reserved_for.?,
            });
        },
    }
}

const testing = std.testing;

const blue: model.GroupId = @enumFromInt(0);

fn testPerson(name: []const u8, sex: model.Sex, role: model.Role) model.Person {
    return .{ .name = name, .sex = sex, .role = role, .group = blue };
}

fn testRoom(id: []const u8, capacity: u16, reserved_for: ?model.Role) model.Room {
    return .{ .id = id, .capacity = capacity, .reserved_for = reserved_for };
}

fn roomIndices(comptime indices: []const u32) [indices.len]RoomIndex {
    var result: [indices.len]RoomIndex = undefined;
    for (indices, &result) |i, *r| r.* = @enumFromInt(i);
    return result;
}

fn testCamp(people: []const model.Person, room_list: []const model.Room) model.Camp {
    return .{ .people = people, .rooms = room_list, .groups = .empty };
}

const female_participant: model.RoomClass = .{ .sex = .female, .role = .participant };
const male_participant: model.RoomClass = .{ .sex = .male, .role = .participant };
const female_staff: model.RoomClass = .{ .sex = .female, .role = .staff };
const male_staff: model.RoomClass = .{ .sex = .male, .role = .staff };

fn expectValid(c: model.Camp, room_of: []RoomIndex, class_of: []?model.RoomClass) !void {
    const result = try check(testing.allocator, c, .{ .room_of = room_of, .class_of = class_of });
    if (result) |v| {
        var buffer: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        try writeViolation(&w, c, v);
        std.debug.print("unexpected violation: {s}\n", .{w.buffered()});
        return error.TestUnexpectedViolation;
    }
}

fn expectViolation(expected: Violation, c: model.Camp, room_of: []RoomIndex, class_of: []?model.RoomClass) !void {
    const result = try check(testing.allocator, c, .{ .room_of = room_of, .class_of = class_of });
    try testing.expectEqual(@as(?Violation, expected), result);
}

const four_people = [_]model.Person{
    testPerson("Anna", .female, .participant),
    testPerson("Ben", .male, .participant),
    testPerson("Clara", .female, .staff),
    testPerson("Max", .male, .participant),
};

test "valid assignment passes" {
    const c = testCamp(&four_people, &.{ testRoom("A", 2, null), testRoom("B", 2, null), testRoom("C", 1, null), testRoom("D", 4, null) });
    var room_of = roomIndices(&.{ 0, 1, 2, 1 });
    var class_of = [_]?model.RoomClass{ female_participant, male_participant, female_staff, null };
    try expectValid(c, &room_of, &class_of);
}

test "wrong shape" {
    const c = testCamp(&four_people, &.{testRoom("A", 9, null)});
    var room_of = roomIndices(&.{ 0, 0 });
    var class_of = [_]?model.RoomClass{female_participant};
    try expectViolation(.wrong_shape, c, &room_of, &class_of);
}

test "room index out of range" {
    const c = testCamp(four_people[0..1], &.{testRoom("A", 2, null)});
    var room_of = roomIndices(&.{5});
    var class_of = [_]?model.RoomClass{female_participant};
    try expectViolation(.{ .room_out_of_range = .{ .person = @enumFromInt(0) } }, c, &room_of, &class_of);
}

test "person in a room marked unused" {
    const c = testCamp(four_people[0..1], &.{testRoom("A", 2, null)});
    var room_of = roomIndices(&.{0});
    var class_of = [_]?model.RoomClass{null};
    try expectViolation(.{ .in_unused_room = .{ .person = @enumFromInt(0), .room = @enumFromInt(0) } }, c, &room_of, &class_of);
}

test "mixed sex is rejected" {
    const c = testCamp(four_people[0..2], &.{testRoom("A", 2, null)});
    var room_of = roomIndices(&.{ 0, 0 });
    var class_of = [_]?model.RoomClass{female_participant};
    try expectViolation(.{ .wrong_class = .{ .person = @enumFromInt(1), .room = @enumFromInt(0) } }, c, &room_of, &class_of);
}

test "mixed role is rejected" {
    const people = [_]model.Person{ testPerson("Anna", .female, .participant), testPerson("Clara", .female, .staff) };
    const c = testCamp(&people, &.{testRoom("A", 2, null)});
    var room_of = roomIndices(&.{ 0, 0 });
    var class_of = [_]?model.RoomClass{female_participant};
    try expectViolation(.{ .wrong_class = .{ .person = @enumFromInt(1), .room = @enumFromInt(0) } }, c, &room_of, &class_of);
}

test "over capacity is rejected" {
    const people = [_]model.Person{ testPerson("Ben", .male, .participant), testPerson("Max", .male, .participant) };
    const c = testCamp(&people, &.{testRoom("A", 1, null)});
    var room_of = roomIndices(&.{ 0, 0 });
    var class_of = [_]?model.RoomClass{male_participant};
    try expectViolation(.{ .over_capacity = .{ .room = @enumFromInt(0), .occupants = 2 } }, c, &room_of, &class_of);
}

test "unused reserved room is fine" {
    const people = [_]model.Person{testPerson("Ben", .male, .participant)};
    const c = testCamp(&people, &.{ testRoom("A", 2, null), testRoom("S", 2, .staff) });
    var room_of = roomIndices(&.{0});
    var class_of = [_]?model.RoomClass{ male_participant, null };
    try expectValid(c, &room_of, &class_of);
}

test "reserved room may be released when all staff are in staff rooms" {
    const people = [_]model.Person{
        testPerson("Clara", .female, .staff),
        testPerson("Ben", .male, .participant),
    };
    const c = testCamp(&people, &.{ testRoom("S1", 2, .staff), testRoom("S2", 2, .staff) });
    var room_of = roomIndices(&.{ 0, 1 });
    var class_of = [_]?model.RoomClass{ female_staff, male_participant };
    try expectValid(c, &room_of, &class_of);
}

test "reserved room may not be released while staff sleep elsewhere" {
    const people = [_]model.Person{
        testPerson("Clara", .female, .staff),
        testPerson("Ben", .male, .participant),
    };
    const c = testCamp(&people, &.{ testRoom("A", 2, null), testRoom("S", 2, .staff) });
    var room_of = roomIndices(&.{ 0, 1 });
    var class_of = [_]?model.RoomClass{ female_staff, male_participant };
    try expectViolation(.{ .invalid_release = .{ .room = @enumFromInt(1), .outsider = @enumFromInt(0) } }, c, &room_of, &class_of);
}

test "writeViolation wording" {
    const people = [_]model.Person{ testPerson("Ben", .male, .participant), testPerson("Max", .male, .participant) };
    const c = testCamp(&people, &.{testRoom("A1", 1, null)});
    var buffer: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try writeViolation(&w, c, .{ .over_capacity = .{ .room = @enumFromInt(0), .occupants = 2 } });
    try testing.expectEqualStrings("room A1 holds 2 people but has 1 beds", w.buffered());
}
