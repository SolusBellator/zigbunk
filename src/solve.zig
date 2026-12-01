//! Assigns people to rooms. A room gets its class (sex and role) when the
//! first people move in. Staff rooms go to participants only if they cannot
//! fit otherwise.
//!
//! First without, then with released staff rooms:
//! 1. greedy packing; if that gets stuck, an exact check of how the rooms
//!    can be divided between the classes (infeasible only if that fails),
//! 2. local search for the most compact arrangement (improve.zig),
//! 3. room wishes, then spreading into the remaining rooms.

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const PersonIndex = model.PersonIndex;
const RoomIndex = model.RoomIndex;
const RoomClass = model.RoomClass;
const improve = @import("improve.zig");
const score_mod = @import("score.zig");

pub const Error = error{ OutOfMemory, Infeasible };

/// The four room classes, in the order used by `Diagnostic.rooms_do_not_divide`.
pub const classes = [4]RoomClass{
    .{ .sex = .female, .role = .staff },
    .{ .sex = .male, .role = .staff },
    .{ .sex = .female, .role = .participant },
    .{ .sex = .male, .role = .participant },
};

/// Why solving failed; set before `error.Infeasible` is returned.
pub const Diagnostic = union(enum) {
    none,
    /// More people of `role` (null: everyone) than beds they may use.
    not_enough_beds: struct { role: ?model.Role, people: u32, beds: u32 },
    /// Enough beds overall, but no way to divide the rooms among the
    /// classes exists. `people[i]` is the head count of `classes[i]`.
    rooms_do_not_divide: struct { people: [4]u32 },
    /// The exact check would need too much memory (very large camps only).
    too_large: struct { table_entries: u64 },
};

pub const Options = struct {
    /// Spread people into the rooms the compact arrangement leaves empty.
    /// If false, the result uses as few rooms as possible.
    spread: bool = true,
    /// Search settings; `objective` and `lower_bound` are set by `solve`.
    search: improve.Options = .{},
};

pub const Solution = struct {
    assignment: model.Assignment,
    /// The compact search reached its lower bound: no arrangement with fewer splits
    /// or rooms exists. Only meaningful with `spread = false`.
    optimal: bool,
};

/// All memory comes from `arena`.
pub fn solve(arena: Allocator, camp: model.Camp, options: Options, diag: *Diagnostic) Error!Solution {
    try checkBedCounts(camp, diag);
    const blocks = try buildBlocks(arena, camp);

    for ([_]model.StaffRooms{ .kept, .released }) |mode| {
        const start = try greedy(arena, camp, blocks, mode) orelse start: {
            const room_classes = try exactRoomClasses(arena, camp, mode, diag) orelse continue;
            break :start try packInto(arena, camp, blocks, mode, room_classes);
        };
        // Groups and rooms first, without the wishes: with them, the search
        // has fewer equally good moves and gets stuck sooner.
        var without_wishes = camp;
        without_wishes.wishes = &.{};

        // As compact as possible.
        var compact = options.search;
        compact.objective = .compact;
        compact.lower_bound = try lowerBound(arena, camp, blocks, mode);
        const result = try improve.improve(arena, without_wishes, start, mode, compact);

        // Room wishes within the compact arrangement. In the compact order
        // wishes rank below everything about groups and rooms, so this pass
        // only rearranges people where that costs nothing there: the group
        // result stays exactly as good.
        if (camp.wishes.len > 0) {
            var wishes = options.search;
            wishes.objective = .compact;
            wishes.lower_bound = null;
            _ = try improve.improve(arena, camp, start, mode, wishes);
        }

        // Spread into the remaining rooms. In the spread order the
        // wishes rank above spreading out, so free rooms are only used where
        // no fulfilled wish gets separated.
        if (options.spread) {
            var spread = options.search;
            spread.objective = .spread;
            spread.lower_bound = null;
            _ = try improve.improve(arena, camp, start, mode, spread);
        }
        return .{ .assignment = start, .optimal = result.optimal };
    }
    diag.* = .{ .rooms_do_not_divide = .{ .people = headCounts(camp) } };
    return error.Infeasible;
}

/// A score no arrangement can beat. Each part is a separate bound; if a
/// result reaches all of them at once, it is optimal.
fn lowerBound(arena: Allocator, camp: model.Camp, blocks: []const Block, mode: model.StaffRooms) Allocator.Error!score_mod.Score {
    // We only get to `.released` when participants cannot fit otherwise,
    // so at least one staff room goes to participants.
    var bound: score_mod.Score = .{ .released_rooms = @intFromBool(mode == .released) };
    const need = headCounts(camp);
    const capacities = try arena.alloc(u16, camp.rooms.len);

    for (classes, need) |class, people| {
        if (people == 0) continue;
        // Largest rooms this class may use, biggest first.
        var n: usize = 0;
        for (camp.rooms) |room| {
            if (!model.mayServe(room, class, mode)) continue;
            capacities[n] = room.capacity;
            n += 1;
        }
        const caps = capacities[0..n];
        std.mem.sort(u16, caps, {}, std.sort.desc(u16));

        // Fewest rooms that hold everyone of the class.
        var beds: u32 = 0;
        for (caps) |c| {
            if (beds >= people) break;
            beds += c;
            bound.rooms_used += 1;
        }
        // A block larger than the largest room must be split.
        for (blocks) |b| {
            if (!b.class.eql(class)) continue;
            const size: u32 = @intCast(b.members.len);
            bound.group_splits += (size + caps[0] - 1) / caps[0] - 1;
        }
    }
    return bound;
}

fn headCounts(camp: model.Camp) [4]u32 {
    var counts: [4]u32 = @splat(0);
    for (camp.people) |p| {
        for (classes, &counts) |c, *n| n.* += @intFromBool(c.eql(p.class()));
    }
    return counts;
}

/// Greedy packing. Null if it got stuck (which proves nothing).
fn greedy(arena: Allocator, camp: model.Camp, blocks: []const Block, mode: model.StaffRooms) Allocator.Error!?model.Assignment {
    var state: State = try .init(arena, camp, mode);
    if (state.placeAll(blocks) != null) return null;
    return state.finish();
}

/// Packs all blocks into rooms whose classes are already fixed and known to
/// have enough beds per class. Cannot fail: within a class any free bed
/// will do as a last resort.
fn packInto(arena: Allocator, camp: model.Camp, blocks: []const Block, mode: model.StaffRooms, room_classes: []const ?RoomClass) Allocator.Error!model.Assignment {
    var state: State = try .init(arena, camp, mode);
    @memcpy(state.class_of, room_classes);
    state.fixed = true;
    if (state.placeAll(blocks) != null) @panic("zigbunk bug: packing into exactly allocated rooms failed");
    return state.finish();
}

//
// Within a class people are interchangeable for the hard rules, so a valid
// assignment exists iff the rooms can be given to classes such that each
// class gets at least as many beds as it has people. This is decided by
// dynamic programming over the rooms. The state is the beds collected so far
// for three classes (capped at their head count); the table stores the
// largest number of beds reachable for the fourth class, which keeps the
// table small.

/// Upper bound on table entries (i16 each): 32 Mi entries = 64 MiB.
const max_table_entries = 32 * 1024 * 1024;

/// Room classes (null = unused) giving every class enough beds, or null if
/// none exist in `mode`.
fn exactRoomClasses(arena: Allocator, camp: model.Camp, mode: model.StaffRooms, diag: *Diagnostic) Error!?[]?RoomClass {
    const need = headCounts(camp);

    // The class with the most people becomes the stored value.
    var value_class: usize = 0;
    for (need, 0..) |n, i| {
        if (n > need[value_class]) value_class = i;
    }
    var dims: [3]usize = undefined;
    var d: usize = 0;
    for (0..4) |i| {
        if (i == value_class) continue;
        dims[d] = i;
        d += 1;
    }

    var size: [3]usize = undefined;
    var states: usize = 1;
    for (dims, &size) |class_index, *s| {
        s.* = need[class_index] + 1;
        states *= s.*;
    }
    const layers = camp.rooms.len + 1;
    const entries = @as(u64, states) * layers;
    if (entries > max_table_entries or need[value_class] > std.math.maxInt(i16)) {
        diag.* = .{ .too_large = .{ .table_entries = entries } };
        return error.Infeasible;
    }

    const Table = struct {
        cells: []i16,
        states: usize,
        fn layer(t: @This(), i: usize) []i16 {
            return t.cells[i * t.states ..][0..t.states];
        }
    };
    // Fits in usize: `entries` is at most `max_table_entries` here.
    const table: Table = .{ .cells = try arena.alloc(i16, @intCast(entries)), .states = states };
    @memset(table.cells, -1);
    table.layer(0)[0] = 0;

    const encode = struct {
        fn f(s: [3]usize, c: [3]usize) usize {
            return c[0] + s[0] * (c[1] + s[1] * c[2]);
        }
    }.f;
    const decode = struct {
        fn f(s: [3]usize, index: usize) [3]usize {
            return .{ index % s[0], (index / s[0]) % s[1], index / (s[0] * s[1]) };
        }
    }.f;

    // Forward pass.
    for (camp.rooms, 0..) |room, i| {
        const cur = table.layer(i);
        const next = table.layer(i + 1);
        for (cur, 0..) |value, state| {
            if (value < 0) continue;
            next[state] = @max(next[state], value); // room unused
            for (classes, 0..) |class, k| {
                if (!model.mayServe(room, class, mode)) continue;
                if (k == value_class) {
                    const v: i16 = @intCast(@min(need[k], @as(u32, @intCast(value)) + room.capacity));
                    next[state] = @max(next[state], v);
                } else {
                    var c = decode(size, state);
                    const axis = std.mem.indexOfScalar(usize, &dims, k).?;
                    c[axis] = @min(size[axis] - 1, c[axis] + room.capacity);
                    const target = encode(size, c);
                    next[target] = @max(next[target], value);
                }
            }
        }
    }

    const full = encode(size, .{ size[0] - 1, size[1] - 1, size[2] - 1 });
    if (table.layer(camp.rooms.len)[full] < need[value_class]) return null;

    // Backward pass: pick a class per room, in order of preference.
    // A choice is (class for this room, state before it, value still needed before it).
    const Choice = struct { ?RoomClass, usize, u32 };
    const result = try arena.alloc(?RoomClass, camp.rooms.len);
    var state = full;
    var still_needed: u32 = need[value_class];
    var i = camp.rooms.len;
    while (i > 0) : (i -= 1) {
        const room = camp.rooms[i - 1];
        const prev = table.layer(i - 1);
        const choice = for (preferenceOrder(room)) |option| {
            const class_index = option orelse {
                if (prev[state] >= still_needed) break Choice{ null, state, still_needed };
                continue;
            };
            const class = classes[class_index];
            if (!model.mayServe(room, class, mode)) continue;
            if (class_index == value_class) {
                const before = still_needed -| room.capacity;
                if (prev[state] >= before) break Choice{ class, state, before };
                continue;
            }
            // Which earlier bed counts lead to this state with this room?
            const c = decode(size, state);
            const axis = std.mem.indexOfScalar(usize, &dims, class_index).?;
            const top = size[axis] - 1;
            const lowest = if (c[axis] < top)
                std.math.sub(usize, c[axis], room.capacity) catch continue
            else
                top -| room.capacity;
            const highest = if (c[axis] < top) lowest else top;
            const found = for (lowest..highest + 1) |earlier| {
                var pc = c;
                pc[axis] = earlier;
                const ps = encode(size, pc);
                if (prev[ps] >= still_needed) break ps;
            } else null;
            if (found) |ps| break Choice{ class, ps, still_needed };
        } else @panic("zigbunk bug: exact allocation could not be reconstructed");
        result[i - 1], state, still_needed = choice;
    }
    return result;
}

/// Order in which a room's possible uses are tried when reconstructing:
/// staff rooms go to staff, then stay empty, and only then to participants;
/// open rooms go to participants first, then stay empty, then go to staff.
fn preferenceOrder(room: model.Room) [5]?usize {
    return if (room.reserved_for == .staff)
        .{ 0, 1, null, 2, 3 }
    else
        .{ 2, 3, null, 0, 1 };
}

fn checkBedCounts(camp: model.Camp, diag: *Diagnostic) error{Infeasible}!void {
    var staff: u32 = 0;
    for (camp.people) |p| staff += @intFromBool(p.role == .staff);
    const participants: u32 = @intCast(camp.people.len - staff);

    var staff_beds: u32 = 0; // open + staff-reserved
    var all_beds: u32 = 0; // participants may end up in released staff rooms
    for (camp.rooms) |room| {
        all_beds += room.capacity;
        if (room.reserved_for != .participant) staff_beds += room.capacity;
    }

    const checks = [_]struct { role: ?model.Role, people: u32, beds: u32 }{
        .{ .role = .staff, .people = staff, .beds = staff_beds },
        .{ .role = .participant, .people = participants, .beds = all_beds },
        .{ .role = null, .people = staff + participants, .beds = all_beds },
    };
    for (checks) |c| {
        if (c.people > c.beds) {
            diag.* = .{ .not_enough_beds = .{ .role = c.role, .people = c.people, .beds = c.beds } };
            return error.Infeasible;
        }
    }
}

const Block = struct {
    class: RoomClass,
    group: model.GroupId,
    members: []const PersonIndex,
};

/// Blocks in placement order: staff first, then larger first. Ties are
/// broken by group and sex so results are deterministic.
fn buildBlocks(arena: Allocator, camp: model.Camp) Allocator.Error![]Block {
    const order = try arena.alloc(PersonIndex, camp.people.len);
    for (order, 0..) |*p, i| p.* = @enumFromInt(i);
    std.mem.sort(PersonIndex, order, camp, struct {
        fn lessThan(c: model.Camp, a: PersonIndex, b: PersonIndex) bool {
            return std.mem.order(u32, &blockKey(c.person(a)), &blockKey(c.person(b))) == .lt;
        }
    }.lessThan);

    var blocks: std.ArrayList(Block) = .empty;
    var start: usize = 0;
    while (start < order.len) {
        const first = camp.person(order[start]);
        var end = start + 1;
        while (end < order.len and std.mem.eql(u32, &blockKey(camp.person(order[end])), &blockKey(first))) end += 1;
        try blocks.append(arena, .{ .class = first.class(), .group = first.group, .members = order[start..end] });
        start = end;
    }

    std.mem.sort(Block, blocks.items, {}, struct {
        fn lessThan(_: void, a: Block, b: Block) bool {
            const ka = [_]u32{ roleOrder(a.class.role), ~@as(u32, @intCast(a.members.len)), @intFromEnum(a.group), @intFromEnum(a.class.sex) };
            const kb = [_]u32{ roleOrder(b.class.role), ~@as(u32, @intCast(b.members.len)), @intFromEnum(b.group), @intFromEnum(b.class.sex) };
            return std.mem.order(u32, &ka, &kb) == .lt;
        }
    }.lessThan);
    return blocks.items;
}

fn roleOrder(role: model.Role) u32 {
    return switch (role) {
        .staff => 0,
        .participant => 1,
    };
}

fn blockKey(p: model.Person) [3]u32 {
    return .{ roleOrder(p.role), @intFromEnum(p.sex), @intFromEnum(p.group) };
}

const State = struct {
    camp: model.Camp,
    /// Valid only for people placed so far.
    room_of: []RoomIndex,
    class_of: []?RoomClass,
    free: []u16,
    mode: model.StaffRooms,
    /// Room classes were decided beforehand; rooms without a class stay empty.
    fixed: bool = false,

    fn init(arena: Allocator, camp: model.Camp, mode: model.StaffRooms) Allocator.Error!State {
        const class_of = try arena.alloc(?RoomClass, camp.rooms.len);
        @memset(class_of, null);
        const free = try arena.alloc(u16, camp.rooms.len);
        for (free, camp.rooms) |*f, room| f.* = room.capacity;
        return .{
            .camp = camp,
            .room_of = try arena.alloc(RoomIndex, camp.people.len),
            .class_of = class_of,
            .free = free,
            .mode = mode,
        };
    }

    /// How much `class` should prefer room `r`: 0 = staff in a staff room,
    /// 1 = open room, 2 = participants in a released staff room.
    /// null = not allowed.
    fn rank(self: State, r: usize, class: RoomClass) ?u32 {
        if (self.class_of[r]) |c| {
            if (!c.eql(class)) return null;
        } else if (self.fixed) return null;
        const room = self.camp.rooms[r];
        if (!model.mayServe(room, class, self.mode)) return null;
        if (room.reserved_for != .staff) return 1;
        return if (class.role == .staff) 0 else 2;
    }

    fn occupied(self: State, r: usize) bool {
        return self.free[r] < self.camp.rooms[r].capacity;
    }

    fn put(self: *State, r: usize, class: RoomClass, members: []const PersonIndex) void {
        std.debug.assert(members.len <= self.free[r]);
        self.class_of[r] = class;
        self.free[r] -= @intCast(members.len);
        for (members) |p| self.room_of[@intFromEnum(p)] = @enumFromInt(r);
    }

    /// Places blocks in order; returns the first block that did not fit.
    fn placeAll(self: *State, blocks: []const Block) ?Block {
        for (blocks) |b| if (!self.place(b)) return b;
        return null;
    }

    fn place(self: *State, b: Block) bool {
        const n: u32 = @intCast(b.members.len);

        // Whole, into the room it fills best.
        if (self.best(b.class, n, wholeKey)) |r| {
            self.put(r, b.class, b.members);
            return true;
        }

        // A block of 1 joins people of its class (never a room of its own
        // if that can be helped).
        if (n == 1) {
            const r = self.best(b.class, 1, anyBedKey) orelse return false;
            self.put(r, b.class, b.members);
            return true;
        }

        // Split into as few parts as possible, each with 2+ people.
        var rest = b.members;
        while (rest.len > 0) {
            const left: u32 = @intCast(rest.len);
            const take: u32 = if (left >= 2) take: {
                if (self.best(b.class, left, partKey)) |r| {
                    const t = partSize(self.free[r], left);
                    self.put(r, b.class, rest[0..t]);
                    break :take t;
                }
                break :take 0;
            } else 0;
            if (take > 0) {
                rest = rest[take..];
                continue;
            }
            // No room takes 2+ without leaving someone alone: everyone
            // needs a bed, so fill whatever is free.
            const r = self.best(b.class, left, anyBedKey) orelse return false;
            const t = @min(self.free[r], left);
            self.put(r, b.class, rest[0..t]);
            rest = rest[t..];
        }
        return true;
    }

    const Key = [4]i64;
    const KeyFn = fn (self: State, r: usize, rank: u32, n: u32) ?Key;

    /// The usable room with the lowest key, or null.
    fn best(self: State, class: RoomClass, n: u32, comptime keyFn: KeyFn) ?usize {
        var best_room: ?usize = null;
        var best_key: Key = undefined;
        for (0..self.camp.rooms.len) |r| {
            const room_rank = self.rank(r, class) orelse continue;
            const key = keyFn(self, r, room_rank, n) orelse continue;
            if (best_room == null or std.mem.order(i64, &key, &best_key) == .lt) {
                best_room = r;
                best_key = key;
            }
        }
        return best_room;
    }

    /// Fits all `n`; fewest beds left over.
    fn wholeKey(self: State, r: usize, room_rank: u32, n: u32) ?Key {
        if (self.free[r] < n) return null;
        return .{ room_rank, self.free[r] - n, @intCast(r), 0 };
    }

    /// Takes the largest part of `n` (2+, never leaving a single person).
    fn partKey(self: State, r: usize, room_rank: u32, n: u32) ?Key {
        const t = partSize(self.free[r], n);
        if (t < 2) return null;
        return .{ room_rank, -@as(i64, t), self.free[r] - t, @intCast(r) };
    }

    /// Any free bed; rooms with people first, then most space.
    fn anyBedKey(self: State, r: usize, room_rank: u32, n: u32) ?Key {
        _ = n;
        if (self.free[r] == 0) return null;
        return .{ room_rank, @intFromBool(!self.occupied(r)), -@as(i64, self.free[r]), @intCast(r) };
    }

    fn finish(self: State) model.Assignment {
        for (self.class_of, 0..) |*c, r| {
            if (!self.occupied(r)) c.* = null;
        }
        return .{ .room_of = self.room_of, .class_of = self.class_of };
    }
};

/// How many of `n` people go into a room with `free` beds when splitting:
/// as many as fit, but never leave exactly one behind.
fn partSize(free: u32, n: u32) u32 {
    var t = @min(free, n);
    if (n - t == 1) t -= 1;
    return t;
}

const testing = std.testing;
const check = @import("check.zig");
const score = @import("score.zig");

const Spec = struct { sex: model.Sex, role: model.Role, group: u32, count: u32 };

/// Builds a camp from compact specs; people are named "<group>-<n>".
fn makeCamp(arena: Allocator, specs: []const Spec, rooms: []const model.Room) !model.Camp {
    var people: std.ArrayList(model.Person) = .empty;
    for (specs) |s| {
        for (0..s.count) |n| {
            try people.append(arena, .{
                .name = try std.fmt.allocPrint(arena, "{d}-{d}", .{ s.group, n }),
                .sex = s.sex,
                .role = s.role,
                .group = @enumFromInt(s.group),
            });
        }
    }
    return .{ .people = people.items, .rooms = rooms, .groups = .empty };
}

fn testRoom(capacity: u16, reserved_for: ?model.Role) model.Room {
    return .{ .id = "", .capacity = capacity, .reserved_for = reserved_for };
}

/// Without spreading: most tests check how compact the result is.
const compact_only: Options = .{ .spread = false };

/// Solves, asserts the checker passes, and returns the score.
fn solveChecked(arena: Allocator, camp: model.Camp, options: Options) !struct { model.Assignment, score.Score } {
    var diag: Diagnostic = .none;
    const assignment = (try solve(arena, camp, options, &diag)).assignment;
    if (try check.check(testing.allocator, camp, assignment)) |v| {
        var buffer: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        try check.writeViolation(&w, camp, v);
        std.debug.print("checker: {s}\n", .{w.buffered()});
        return error.TestCheckerFailed;
    }
    return .{ assignment, try score.measure(testing.allocator, camp, assignment.room_of) };
}

test "groups stay whole and classes get separate rooms" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const camp = try makeCamp(arena.allocator(), &.{
        .{ .sex = .male, .role = .participant, .group = 0, .count = 4 },
        .{ .sex = .female, .role = .participant, .group = 1, .count = 3 },
    }, &.{ testRoom(4, null), testRoom(4, null) });
    _, const s = try solveChecked(arena.allocator(), camp, compact_only);
    try testing.expectEqual(score.Score{ .lone_members = 0, .group_splits = 0, .rooms_used = 2 }, s);
}

test "small groups share a room" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const camp = try makeCamp(arena.allocator(), &.{
        .{ .sex = .male, .role = .participant, .group = 0, .count = 2 },
        .{ .sex = .male, .role = .participant, .group = 1, .count = 2 },
    }, &.{ testRoom(4, null), testRoom(4, null) });
    _, const s = try solveChecked(arena.allocator(), camp, compact_only);
    try testing.expectEqual(score.Score{ .lone_members = 0, .group_splits = 0, .rooms_used = 1 }, s);
}

test "a group too big for any room is split without leaving anyone alone" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const camp = try makeCamp(arena.allocator(), &.{
        .{ .sex = .male, .role = .participant, .group = 0, .count = 5 },
    }, &.{ testRoom(4, null), testRoom(4, null) });
    _, const s = try solveChecked(arena.allocator(), camp, compact_only);
    try testing.expectEqual(score.Score{ .lone_members = 0, .group_splits = 1, .rooms_used = 2 }, s);
}

test "a block of one joins another group's room" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const camp = try makeCamp(arena.allocator(), &.{
        .{ .sex = .male, .role = .participant, .group = 0, .count = 2 },
        .{ .sex = .male, .role = .participant, .group = 1, .count = 1 },
    }, &.{ testRoom(4, null), testRoom(4, null) });
    _, const s = try solveChecked(arena.allocator(), camp, compact_only);
    try testing.expectEqual(@as(u32, 1), s.rooms_used);
}

test "by default, free rooms are used; without spreading the result is compact" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const camp = try makeCamp(arena.allocator(), &.{
        .{ .sex = .male, .role = .participant, .group = 0, .count = 2 },
        .{ .sex = .male, .role = .participant, .group = 1, .count = 2 },
        .{ .sex = .female, .role = .staff, .group = 0, .count = 2 },
    }, &.{ testRoom(4, null), testRoom(4, null), testRoom(4, .staff), testRoom(2, .staff) });

    // Spread: each group in its own room; staff use the 2-bed staff room
    // (or the 4-bed one), the other staff room stays empty.
    _, const spread = try solveChecked(arena.allocator(), camp, .{});
    try testing.expectEqual(score.Score{ .rooms_used = 3 }, spread);

    _, const compact = try solveChecked(arena.allocator(), camp, compact_only);
    try testing.expectEqual(score.Score{ .rooms_used = 2 }, compact);
}

test "room wishes never cost group quality" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(7);
    const rand = prng.random();
    for (0..15) |_| {
        var specs: std.ArrayList(Spec) = .empty;
        for (0..rand.intRangeAtMost(u32, 2, 6)) |g| {
            try specs.append(a, .{ .sex = if (rand.boolean()) .male else .female, .role = .participant, .group = @intCast(g), .count = rand.intRangeAtMost(u32, 3, 9) });
        }
        var rooms: std.ArrayList(model.Room) = .empty;
        for (0..rand.intRangeAtMost(u32, 5, 12)) |_| try rooms.append(a, testRoom(rand.intRangeAtMost(u16, 2, 6), null));
        var camp = try makeCamp(a, specs.items, rooms.items);
        // Random wishes within each block.
        var wishes: std.ArrayList(model.Wish) = .empty;
        for (camp.people, 0..) |p, i| {
            for (camp.people, 0..) |q, j| {
                if (i != j and p.group == q.group and p.sex == q.sex and rand.uintLessThan(u32, 5) == 0) {
                    try wishes.append(a, .{ .from = @enumFromInt(i), .to = @enumFromInt(j) });
                }
            }
        }
        var diag: Diagnostic = .none;
        // Wishes must not hurt the compact arrangement; when spreading they
        // outrank free rooms, so compare without spreading.
        const opts: Options = .{ .spread = false, .search = .{ .patience = 3000 } };
        const plain = solve(a, camp, opts, &diag) catch continue;
        const plain_score = try score.measure(testing.allocator, camp, plain.assignment.room_of);
        camp.wishes = wishes.items;
        const with = try solve(a, camp, opts, &diag);
        const with_score = try score.measure(testing.allocator, camp, with.assignment.room_of);
        try testing.expectEqual(@as(?check.Violation, null), try check.check(testing.allocator, camp, with.assignment));
        // The group result is never worse than without wishes (it may even
        // be better: the wish pass keeps improving the higher criteria).
        const groups = struct {
            fn key(s: score.Score) [4]u32 {
                return .{ s.released_rooms, s.lone_members, s.group_splits, s.rooms_used };
            }
        }.key;
        try testing.expect(std.mem.order(u32, &groups(with_score), &groups(plain_score)) != .gt);
    }
}

test "spreading out does not separate people who wish to be together" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A group of 6 in a 6-bed room, two 4-bed rooms free. Without wishes,
    // spreading splits it 3 + 3. If all six wish to be together, it stays.
    var camp = try makeCamp(a, &.{
        .{ .sex = .female, .role = .participant, .group = 0, .count = 6 },
    }, &.{ testRoom(6, null), testRoom(4, null), testRoom(4, null) });
    _, const plain = try solveChecked(a, camp, .{});
    try testing.expectEqual(@as(u32, 2), plain.rooms_used);

    var wishes: std.ArrayList(model.Wish) = .empty;
    for (0..6) |i| for (0..6) |j| {
        if (i != j) try wishes.append(a, .{ .from = @enumFromInt(i), .to = @enumFromInt(j) });
    };
    camp.wishes = wishes.items;
    _, const with = try solveChecked(a, camp, .{});
    try testing.expectEqual(score.Score{ .rooms_used = 1 }, with);
}

test "a result that reaches the lower bound is reported as optimal" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostic = .none;

    // Group of 5, largest room 4: one split and two rooms are unavoidable.
    const split = try makeCamp(arena.allocator(), &.{
        .{ .sex = .male, .role = .participant, .group = 0, .count = 5 },
    }, &.{ testRoom(4, null), testRoom(4, null), testRoom(2, null) });
    try testing.expect((try solve(arena.allocator(), split, compact_only, &diag)).optimal);

    // Released staff room: at least one is needed, so one is optimal.
    const released = try makeCamp(arena.allocator(), &.{
        .{ .sex = .male, .role = .participant, .group = 0, .count = 6 },
    }, &.{ testRoom(4, null), testRoom(4, .staff) });
    const solution = try solve(arena.allocator(), released, compact_only, &diag);
    try testing.expect(solution.optimal);
    try testing.expectEqual(score.Score{ .released_rooms = 1, .group_splits = 1, .rooms_used = 2 }, try score.measure(testing.allocator, released, solution.assignment.room_of));
}

test "search fixes what greedy gets wrong: a single person joins the pair" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // Greedy puts the pair into the 2-bed room, leaving the single person
    // alone in the 4-bed room. All three fit into the 4-bed room.
    const camp = try makeCamp(arena.allocator(), &.{
        .{ .sex = .male, .role = .participant, .group = 0, .count = 2 },
        .{ .sex = .male, .role = .participant, .group = 1, .count = 1 },
    }, &.{ testRoom(2, null), testRoom(4, null) });
    _, const s = try solveChecked(arena.allocator(), camp, compact_only);
    try testing.expectEqual(score.Score{ .rooms_used = 1 }, s);
}

test "staff use staff rooms and participants leave them empty if possible" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const camp = try makeCamp(arena.allocator(), &.{
        .{ .sex = .female, .role = .staff, .group = 0, .count = 2 },
        .{ .sex = .male, .role = .participant, .group = 1, .count = 3 },
    }, &.{ testRoom(4, null), testRoom(2, .staff), testRoom(4, .staff) });
    const a, _ = try solveChecked(arena.allocator(), camp, compact_only);
    try testing.expectEqual(@as(?RoomClass, .{ .sex = .female, .role = .staff }), a.class_of[1]);
    try testing.expectEqual(@as(?RoomClass, .{ .sex = .male, .role = .participant }), a.class_of[0]);
    try testing.expectEqual(@as(?RoomClass, null), a.class_of[2]);
}

test "an empty staff room is released when participants do not fit otherwise" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const camp = try makeCamp(arena.allocator(), &.{
        .{ .sex = .female, .role = .staff, .group = 0, .count = 2 },
        .{ .sex = .male, .role = .participant, .group = 1, .count = 6 },
    }, &.{ testRoom(4, null), testRoom(2, .staff), testRoom(4, .staff) });
    const a, const s = try solveChecked(arena.allocator(), camp, compact_only);
    try testing.expectEqual(@as(?RoomClass, .{ .sex = .male, .role = .participant }), a.class_of[2]);
    try testing.expectEqual(@as(u32, 0), s.lone_members);
}

test "infeasible input is reported, not solved badly" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostic = .none;

    const too_few = try makeCamp(arena.allocator(), &.{
        .{ .sex = .male, .role = .staff, .group = 0, .count = 3 },
    }, &.{testRoom(2, null)});
    try testing.expectError(error.Infeasible, solve(arena.allocator(), too_few, .{}, &diag));
    try testing.expectEqual(@as(?model.Role, .staff), diag.not_enough_beds.role);

    // 6 beds for 6 people, but a room cannot hold both sexes.
    const wrong_sizes = try makeCamp(arena.allocator(), &.{
        .{ .sex = .male, .role = .participant, .group = 0, .count = 3 },
        .{ .sex = .female, .role = .participant, .group = 1, .count = 3 },
    }, &.{ testRoom(4, null), testRoom(2, null) });
    try testing.expectError(error.Infeasible, solve(arena.allocator(), wrong_sizes, .{}, &diag));
    try testing.expectEqual([4]u32{ 0, 0, 3, 3 }, diag.rooms_do_not_divide.people);
}

test "when greedy gets stuck, the exact allocation still finds the only solution" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Greedy puts the group of 3 into the open 3-bed room (perfect fit) and
    // then has no room left for the woman. The only solution: all 8 men in
    // the released staff room, the woman in the open room.
    const camp = try makeCamp(a, &.{
        .{ .sex = .male, .role = .participant, .group = 1, .count = 4 },
        .{ .sex = .male, .role = .participant, .group = 2, .count = 3 },
        .{ .sex = .male, .role = .participant, .group = 3, .count = 1 },
        .{ .sex = .female, .role = .participant, .group = 3, .count = 1 },
    }, &.{ testRoom(3, null), testRoom(8, .staff) });

    const blocks = try buildBlocks(a, camp);
    try testing.expect(try greedy(a, camp, blocks, .released) == null);

    const assignment, const s = try solveChecked(a, camp, compact_only);
    try testing.expectEqual(@as(?RoomClass, .{ .sex = .female, .role = .participant }), assignment.class_of[0]);
    try testing.expectEqual(@as(?RoomClass, .{ .sex = .male, .role = .participant }), assignment.class_of[1]);
    try testing.expectEqual(@as(u32, 0), s.group_splits);
}

/// Reference answer: tries every way to give rooms to classes.
fn feasibleByBruteForce(camp: model.Camp) bool {
    var remaining: [4]i64 = undefined;
    for (headCounts(camp), &remaining) |n, *r| r.* = n;
    for ([_]model.StaffRooms{ .kept, .released }) |mode| {
        if (bruteForce(camp.rooms, remaining, mode)) return true;
    }
    return false;
}

fn bruteForce(rooms: []const model.Room, remaining: [4]i64, mode: model.StaffRooms) bool {
    for (remaining) |r| {
        if (r > 0) break;
    } else return true;
    if (rooms.len == 0) return false;
    if (bruteForce(rooms[1..], remaining, mode)) return true;
    for (classes, 0..) |class, k| {
        if (remaining[k] <= 0 or !model.mayServe(rooms[0], class, mode)) continue;
        var next = remaining;
        next[k] -= rooms[0].capacity;
        if (bruteForce(rooms[1..], next, mode)) return true;
    }
    return false;
}

test "random camps: solved exactly when possible, and every solution passes the checker" {
    var prng: std.Random.DefaultPrng = .init(0x2025);
    const rand = prng.random();
    var solved: u32 = 0;
    var rescued: u32 = 0; // greedy got stuck, exact allocation found a way
    var optimal: u32 = 0; // proven optimal via the lower bound

    for (0..2000) |_| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var specs: std.ArrayList(Spec) = .empty;
        for (0..rand.intRangeAtMost(u32, 1, 8)) |_| {
            try specs.append(a, .{
                .sex = if (rand.boolean()) .male else .female,
                .role = if (rand.uintLessThan(u32, 5) == 0) .staff else .participant,
                .group = rand.uintLessThan(u32, 4),
                .count = rand.intRangeAtMost(u32, 1, 7),
            });
        }
        var rooms: std.ArrayList(model.Room) = .empty;
        for (0..rand.intRangeAtMost(u32, 1, 9)) |_| {
            const reserved: ?model.Role = if (rand.uintLessThan(u32, 4) == 0) .staff else null;
            try rooms.append(a, testRoom(rand.intRangeAtMost(u16, 1, 8), reserved));
        }
        const camp = try makeCamp(a, specs.items, rooms.items);
        const possible = feasibleByBruteForce(camp);

        var diag: Diagnostic = .none;
        const solution = solve(a, camp, .{ .search = .{ .patience = 300 } }, &diag) catch |err| switch (err) {
            error.Infeasible => {
                try testing.expect(diag != .none);
                try testing.expect(!possible);
                continue;
            },
            else => return err,
        };
        const assignment = solution.assignment;
        if (solution.optimal) optimal += 1;
        try testing.expect(possible);
        try testing.expectEqual(@as(?check.Violation, null), try check.check(testing.allocator, camp, assignment));
        solved += 1;

        const blocks = try buildBlocks(a, camp);
        if (try greedy(a, camp, blocks, .kept) == null and
            try greedy(a, camp, blocks, .released) == null) rescued += 1;
    }
    // Make sure the test is not vacuous and exercises the exact fallback.
    // (With this seed: 1164 solved, 42 of them only thanks to it.)
    try testing.expect(solved > 300);
    try testing.expect(rescued > 10);
    try testing.expect(optimal > solved / 2);
}
