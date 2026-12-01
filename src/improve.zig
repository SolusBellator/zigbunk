//! Local search over valid assignments. Moves (single people, whole or
//! partial groups, swaps) never mix sexes or roles. A move is kept unless
//! it makes the score worse; after a long time without progress a few
//! random moves are forced. The score is updated incrementally from a table
//! of how many members of each block sleep in each room.

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const Score = @import("score.zig").Score;
const RoomClass = model.RoomClass;
const RoomIndex = model.RoomIndex;

/// Limits count steps rather than time, so results are reproducible.
pub const Options = struct {
    /// Steps without improvement before giving up; 0 disables the search.
    patience: u32 = 10_000_000,
    max_steps: u32 = 100_000_000,
    seed: u64 = 0x7a1_6b0c,
    objective: Objective = .compact,
    /// Only for `.compact`: if the best score reaches this, nothing better
    /// exists, so stop.
    lower_bound: ?Score = null,
};

pub const Objective = enum { compact, spread };

/// Weights of the spread cost. They make a group of 6 next to two free
/// 4-bed rooms split 3 + 3, while a group of 4 stays together.
pub const spread_weights = struct {
    pub const unused_room: u32 = 10;
    /// For every room a group occupies beyond its first.
    pub const extra_part: u32 = 4;
    /// Added per part of a split group, by part size.
    pub const part_of_2: u32 = 8;
    pub const part_of_3: u32 = 2;

    fn part(size: u32) u32 {
        return switch (size) {
            0 => 0,
            2 => part_of_2,
            3 => part_of_3,
            1 => part_of_2, // lone members are ruled out before this anyway
            else => 0,
        };
    }
};

/// Everything the objectives look at.
const Terms = struct {
    released_rooms: u32 = 0,
    lone_members: u32 = 0,
    group_splits: u32 = 0,
    rooms_used: u32 = 0,
    /// Rooms with exactly one person.
    solo_rooms: u32 = 0,
    /// Spread cost of split groups (extra parts and small parts).
    split_cost: u32 = 0,
    /// Sum over rooms of occupants squared: smallest when people are spread
    /// evenly.
    imbalance: u32 = 0,
    /// Room wishes whose two people sleep in different rooms.
    unmet_wishes: u32 = 0,

    fn toScore(t: Terms) Score {
        return .{
            .released_rooms = t.released_rooms,
            .lone_members = t.lone_members,
            .group_splits = t.group_splits,
            .rooms_used = t.rooms_used,
            .unmet_wishes = t.unmet_wishes,
        };
    }

    /// Priorities, compared left to right. Wishes rank below groups and
    /// rooms in `.compact`, but above using free rooms in `.spread`.
    fn key(t: Terms, objective: Objective) [6]i64 {
        return switch (objective) {
            .compact => .{ t.released_rooms, t.lone_members, t.group_splits, t.rooms_used, t.unmet_wishes, 0 },
            // Unused rooms cost `unused_room` each; the constant number of
            // rooms drops out of the comparison, so subtract per used room.
            .spread => .{
                t.released_rooms,
                t.lone_members,
                t.solo_rooms,
                t.unmet_wishes,
                @as(i64, t.split_cost) - @as(i64, spread_weights.unused_room) * t.rooms_used,
                t.imbalance,
            },
        };
    }

    fn order(objective: Objective, a: Terms, b: Terms) std.math.Order {
        return std.mem.order(i64, &a.key(objective), &b.key(objective));
    }
};

pub const Result = struct {
    steps: u32 = 0,
    /// The result reached `lower_bound`, so it is the best possible.
    optimal: bool = false,
};

/// Improves `assignment` in place. It must satisfy all hard rules under
/// `staff_rooms`; so does the result.
pub fn improve(
    arena: Allocator,
    camp: model.Camp,
    assignment: model.Assignment,
    staff_rooms: model.StaffRooms,
    options: Options,
) Allocator.Error!Result {
    var search = try Search.init(arena, camp, assignment.room_of, staff_rooms, options.seed, options.objective);
    const result = search.run(options);

    @memcpy(assignment.room_of, search.best_room_of);
    @memset(assignment.class_of, null);
    for (camp.people, assignment.room_of) |p, r| assignment.class_of[@intFromEnum(r)] = p.class();
    return result;
}

const Move = struct { person: u32, from: u32, to: u32 };

/// Number of steps without a new best before shaking things up.
const stall_limit = 2000;
const kick_moves = 4;

const Search = struct {
    camp: model.Camp,
    staff_rooms: model.StaffRooms,
    prng: std.Random.DefaultPrng,

    /// Current arrangement (room per person) and the best one seen.
    room_of: []u32,
    best_room_of: []RoomIndex,

    block_of: []u32, // per person
    block_size: []u32, // per block
    members: [][]u32, // per block: its people
    class_members: [4][]u32, // per class: its people
    count: []u16, // [block * rooms + room]: block members in room
    parts: []u16, // per block: rooms it occupies
    part_cost: []u32, // per block: sum of spread_weights.part(size) over its parts
    occupants: []u16, // per room
    class_of: []?RoomClass, // per room, null when empty
    wishes_of: [][]u32, // per person: indices into camp.wishes they take part in
    wish_mark: []u32, // per wish: last `mark` it was collected in (dedupe)
    mark: u32 = 0,
    wish_buf: []u32, // wishes touched by the move being tried

    score: Terms,
    best: Terms,
    objective: Objective,
    moves: []Move, // buffer for the move being tried
    move_count: usize = 0,

    fn init(arena: Allocator, camp: model.Camp, room_of: []const RoomIndex, staff_rooms: model.StaffRooms, seed: u64, objective: Objective) Allocator.Error!Search {
        const people = camp.people.len;
        const rooms = camp.rooms.len;

        // Blocks: one per (class, group).
        const BlockKey = struct { class: u2, group: model.GroupId };
        var ids: std.AutoHashMapUnmanaged(BlockKey, u32) = .empty;
        const block_of = try arena.alloc(u32, people);
        for (camp.people, block_of) |p, *b| {
            const entry = try ids.getOrPut(arena, .{ .class = classIndex(p.class()), .group = p.group });
            if (!entry.found_existing) entry.value_ptr.* = ids.count() - 1;
            b.* = entry.value_ptr.*;
        }
        const blocks = ids.count();

        const block_size = try arena.alloc(u32, blocks);
        @memset(block_size, 0);
        for (block_of) |b| block_size[b] += 1;
        const members = try arena.alloc([]u32, blocks);
        for (members, block_size) |*m, size| m.* = (try arena.alloc(u32, size))[0..0];
        for (block_of, 0..) |b, p| {
            members[b] = members[b].ptr[0 .. members[b].len + 1];
            members[b][members[b].len - 1] = @intCast(p);
        }

        var class_lists: [4]std.ArrayList(u32) = @splat(.empty);
        for (camp.people, 0..) |p, i| try class_lists[classIndex(p.class())].append(arena, @intCast(i));
        var class_members: [4][]u32 = undefined;
        for (&class_members, class_lists) |*cm, list| cm.* = list.items;

        var max_capacity: usize = 1;
        for (camp.rooms) |r| max_capacity = @max(max_capacity, r.capacity);

        // For each person, the wishes they are part of (as wisher or wished).
        const degree = try arena.alloc(u32, people);
        @memset(degree, 0);
        for (camp.wishes) |w| {
            degree[@intFromEnum(w.from)] += 1;
            degree[@intFromEnum(w.to)] += 1;
        }
        const wishes_of = try arena.alloc([]u32, people);
        for (wishes_of, degree) |*list, d| list.* = (try arena.alloc(u32, d))[0..0];
        for (camp.wishes, 0..) |w, i| {
            for ([_]u32{ @intFromEnum(w.from), @intFromEnum(w.to) }) |p| {
                wishes_of[p] = wishes_of[p].ptr[0 .. wishes_of[p].len + 1];
                wishes_of[p][wishes_of[p].len - 1] = @intCast(i);
            }
        }
        const wish_mark = try arena.alloc(u32, camp.wishes.len);
        @memset(wish_mark, 0);

        var self: Search = .{
            .camp = camp,
            .staff_rooms = staff_rooms,
            .prng = .init(seed),
            .room_of = try arena.alloc(u32, people),
            .best_room_of = try arena.dupe(RoomIndex, room_of),
            .block_of = block_of,
            .block_size = block_size,
            .members = members,
            .class_members = class_members,
            .count = try arena.alloc(u16, blocks * rooms),
            .parts = try arena.alloc(u16, blocks),
            .part_cost = try arena.alloc(u32, blocks),
            .occupants = try arena.alloc(u16, rooms),
            .class_of = try arena.alloc(?RoomClass, rooms),
            .wishes_of = wishes_of,
            .wish_mark = wish_mark,
            .wish_buf = try arena.alloc(u32, camp.wishes.len),
            .score = undefined,
            .best = undefined,
            .objective = objective,
            .moves = try arena.alloc(Move, 2 * max_capacity),
        };
        @memset(self.count, 0);
        @memset(self.parts, 0);
        @memset(self.part_cost, 0);
        @memset(self.occupants, 0);
        @memset(self.class_of, null);
        for (room_of, 0..) |r, p| {
            const room: u32 = @intFromEnum(r);
            self.room_of[p] = room;
            self.changeCount(block_of[p], room, .inc);
            self.occupants[room] += 1;
            self.class_of[room] = camp.people[p].class();
        }
        self.score = self.fullScore();
        self.best = self.score;
        return self;
    }

    fn cell(self: Search, block: u32, room: u32) usize {
        return @as(usize, block) * self.camp.rooms.len + room;
    }

    /// Adds or removes one block member in a room, keeping `parts` and
    /// `part_cost` in sync.
    fn changeCount(self: *Search, block: u32, room: u32, comptime change: enum { inc, dec }) void {
        const c = &self.count[self.cell(block, room)];
        const old: u32 = c.*;
        const new: u32 = switch (change) {
            .inc => old + 1,
            .dec => old - 1,
        };
        c.* = @intCast(new);
        if (old == 0) self.parts[block] += 1;
        if (new == 0) self.parts[block] -= 1;
        self.part_cost[block] = self.part_cost[block] - spread_weights.part(old) + spread_weights.part(new);
    }

    // -- Score ----------------------------------------------------------

    /// Contribution of one (block, room) cell. Group splits are counted as
    /// occupied cells here; the constant "- number of blocks" is applied in
    /// `fullScore` and carried along by the deltas.
    fn cellTerms(self: Search, block: u32, room: u32) Terms {
        const c = self.count[self.cell(block, room)];
        return .{
            .lone_members = @intFromBool(self.block_size[block] >= 2 and c == 1),
            .group_splits = @intFromBool(c > 0),
        };
    }

    fn roomTerms(self: Search, room: u32) Terms {
        if (self.occupants[room] == 0) return .{};
        const released = self.camp.rooms[room].reserved_for == .staff and self.class_of[room].?.role == .participant;
        const n: u32 = self.occupants[room];
        return .{
            .rooms_used = 1,
            .released_rooms = @intFromBool(released),
            .solo_rooms = @intFromBool(n == 1),
            .imbalance = n * n,
        };
    }

    /// Spread cost of a block: nothing if it is in one room.
    fn blockTerms(self: Search, block: u32) Terms {
        const parts = self.parts[block];
        if (parts <= 1) return .{};
        return .{ .split_cost = spread_weights.extra_part * (parts - 1) + self.part_cost[block] };
    }

    fn fullScore(self: Search) Terms {
        var total: Terms = .{};
        for (0..self.block_size.len) |b| {
            for (0..self.camp.rooms.len) |r| total = add(total, self.cellTerms(@intCast(b), @intCast(r)));
            total = add(total, self.blockTerms(@intCast(b)));
        }
        for (0..self.camp.rooms.len) |r| total = add(total, self.roomTerms(@intCast(r)));
        total.group_splits -= @intCast(self.block_size.len);
        for (0..self.camp.wishes.len) |i| total.unmet_wishes += self.wishUnmet(@intCast(i));
        return total;
    }

    fn wishUnmet(self: Search, wish: u32) u32 {
        const w = self.camp.wishes[wish];
        return @intFromBool(self.room_of[@intFromEnum(w.from)] != self.room_of[@intFromEnum(w.to)]);
    }

    /// Collects (once each) the wishes involving the people in `moves` into
    /// `wish_buf`; returns how many.
    fn collectWishes(self: *Search, moves: []const Move) usize {
        if (self.camp.wishes.len == 0) return 0;
        self.mark +%= 1;
        if (self.mark == 0) { // wrapped around: start the marks afresh
            @memset(self.wish_mark, 0);
            self.mark = 1;
        }
        var n: usize = 0;
        for (moves) |m| {
            for (self.wishes_of[m.person]) |wish| {
                if (self.wish_mark[wish] == self.mark) continue;
                self.wish_mark[wish] = self.mark;
                self.wish_buf[n] = wish;
                n += 1;
            }
        }
        return n;
    }

    fn unmetAmong(self: Search, wishes: []const u32) u32 {
        var total: u32 = 0;
        for (wishes) |wish| total += self.wishUnmet(wish);
        return total;
    }

    /// Terms of all cells and rooms a move can change.
    fn localTerms(self: Search, blocks: []const u32, rooms: []const u32) Terms {
        var total: Terms = .{};
        for (blocks) |b| {
            for (rooms) |r| total = add(total, self.cellTerms(b, r));
            total = add(total, self.blockTerms(b));
        }
        for (rooms) |r| total = add(total, self.roomTerms(r));
        return total;
    }

    // -- Applying moves -------------------------------------------------

    fn apply(self: *Search, moves: []const Move, comptime reverse: bool) void {
        for (moves) |m| {
            const from = if (reverse) m.to else m.from;
            const to = if (reverse) m.from else m.to;
            const b = self.block_of[m.person];
            self.changeCount(b, from, .dec);
            self.changeCount(b, to, .inc);
            self.occupants[from] -= 1;
            self.occupants[to] += 1;
            self.room_of[m.person] = to;
            self.class_of[to] = self.camp.people[m.person].class();
        }
        for (moves) |m| {
            if (self.occupants[m.from] == 0) self.class_of[m.from] = null;
            if (self.occupants[m.to] == 0) self.class_of[m.to] = null;
        }
    }

    /// Tries the moves in `self.moves[0..move_count]` (all one class).
    /// Keeps them if valid and not worse (or if `force`); returns whether
    /// they were kept.
    fn attempt(self: *Search, force: bool) bool {
        const moves = self.moves[0..self.move_count];
        if (moves.len == 0) return false;
        const class = self.camp.people[moves[0].person].class();

        var rooms_buf: [4]u32 = undefined;
        var blocks_buf: [2]u32 = undefined;
        var rooms: std.ArrayList(u32) = .initBuffer(&rooms_buf);
        var blocks: std.ArrayList(u32) = .initBuffer(&blocks_buf);
        for (moves) |m| {
            for ([_]u32{ m.from, m.to }) |r| {
                if (std.mem.indexOfScalar(u32, rooms.items, r) == null) rooms.appendAssumeCapacity(r);
            }
            const b = self.block_of[m.person];
            if (std.mem.indexOfScalar(u32, blocks.items, b) == null) blocks.appendAssumeCapacity(b);
        }

        // Validity: capacity and class of every room that gains people.
        for (rooms.items) |r| {
            var in: u32 = 0;
            var out: u32 = 0;
            for (moves) |m| {
                in += @intFromBool(m.to == r);
                out += @intFromBool(m.from == r);
            }
            if (in <= out) continue;
            const room = self.camp.rooms[r];
            if (self.occupants[r] - out + in > room.capacity) return false;
            if (self.class_of[r]) |c| {
                if (!c.eql(class)) return false;
            } else if (!model.mayServe(room, class, self.staff_rooms)) return false;
        }

        const touched = self.wish_buf[0..self.collectWishes(moves)];
        var before = self.localTerms(blocks.items, rooms.items);
        before.unmet_wishes = self.unmetAmong(touched);
        self.apply(moves, false);
        var after = self.localTerms(blocks.items, rooms.items);
        after.unmet_wishes = self.unmetAmong(touched);
        const new_score = sub(add(self.score, after), before);

        if (!force and Terms.order(self.objective, new_score, self.score) == .gt) {
            self.apply(moves, true);
            return false;
        }
        self.score = new_score;
        if (Terms.order(self.objective, new_score, self.best) == .lt) {
            self.best = new_score;
            for (self.best_room_of, self.room_of) |*b, r| b.* = @enumFromInt(r);
        }
        return true;
    }

    // -- Building moves -------------------------------------------------

    fn random(self: *Search) std.Random {
        return self.prng.random();
    }

    /// Random index below `len`. Always draws a u32 (never usize), so the
    /// random sequence - and the result - is the same on 32-bit WebAssembly
    /// and on 64-bit machines.
    fn randomIndex(self: *Search, len: usize) u32 {
        return self.random().uintLessThan(u32, @intCast(len));
    }

    fn randomPerson(self: *Search) u32 {
        return self.random().uintLessThan(u32, @intCast(self.camp.people.len));
    }

    /// Another member of the same class, or null if there is none.
    fn randomClassmate(self: *Search, p: u32) ?u32 {
        const list = self.class_members[classIndex(self.camp.people[p].class())];
        if (list.len < 2) return null;
        return list[self.randomIndex(list.len)];
    }

    /// Mostly a room where the person's block already sleeps (to merge),
    /// otherwise any room.
    fn randomTarget(self: *Search, p: u32) u32 {
        const mates = self.members[self.block_of[p]];
        if (mates.len > 1 and self.random().boolean()) {
            return self.room_of[mates[self.randomIndex(mates.len)]];
        }
        return self.random().uintLessThan(u32, @intCast(self.camp.rooms.len));
    }

    fn push(self: *Search, person: u32, to: u32) void {
        self.moves[self.move_count] = .{ .person = person, .from = self.room_of[person], .to = to };
        self.move_count += 1;
    }

    /// Adds moves for all members of `p`'s block in `p`'s room.
    fn pushPart(self: *Search, p: u32, to: u32) void {
        const from = self.room_of[p];
        for (self.members[self.block_of[p]]) |q| {
            if (self.room_of[q] == from) self.push(q, to);
        }
    }

    /// Someone from `p`'s group who sleeps in the room of a person `p` has a
    /// wish with (either direction), to swap with `p`; null if none.
    fn wishSwapPartner(self: *Search, p: u32) ?u32 {
        const wishes = self.wishes_of[p];
        if (wishes.len == 0) return null;
        const w = self.camp.wishes[wishes[self.randomIndex(wishes.len)]];
        const other: u32 = if (@intFromEnum(w.from) == p) @intFromEnum(w.to) else @intFromEnum(w.from);
        const target = self.room_of[other];
        if (target == self.room_of[p]) return null;
        // Pick a random member of p's group in that room (not the wished
        // person themselves if possible, so they stay put).
        const mates = self.members[self.block_of[p]];
        var count: u32 = 0;
        for (mates) |q| count += @intFromBool(self.room_of[q] == target and q != other);
        if (count == 0) return null;
        var pick = self.random().uintLessThan(u32, count);
        for (mates) |q| {
            if (self.room_of[q] != target or q == other) continue;
            if (pick == 0) return q;
            pick -= 1;
        }
        unreachable;
    }

    /// Builds one random move into `self.moves`.
    fn randomMove(self: *Search) void {
        self.move_count = 0;
        const p = self.randomPerson();
        // Moving only some of a part (case 4) is for spreading out; the
        // compact objective never needs it, so it does not waste steps on it.
        const kinds: u32 = switch (self.objective) {
            .compact => 4,
            .spread => 5,
        };
        switch (self.random().uintLessThan(u32, kinds)) {
            0 => {
                const to = self.randomTarget(p);
                if (to != self.room_of[p]) self.push(p, to);
            },
            1 => {
                // Swapping two members of the same group only matters for
                // room wishes; then half the time aim at a wished person's room.
                const has_wishes = self.camp.wishes.len > 0;
                const q = (if (has_wishes and self.random().boolean()) self.wishSwapPartner(p) else null) orelse
                    self.randomClassmate(p) orelse return;
                if (self.room_of[p] == self.room_of[q]) return;
                if (!has_wishes and self.block_of[p] == self.block_of[q]) return;
                const rp = self.room_of[p];
                self.push(p, self.room_of[q]);
                self.push(q, rp);
            },
            2 => {
                const to = self.randomTarget(p);
                if (to != self.room_of[p]) self.pushPart(p, to);
            },
            3 => {
                const q = self.randomClassmate(p) orelse return;
                if (self.room_of[p] == self.room_of[q] or self.block_of[p] == self.block_of[q]) return;
                const rp = self.room_of[p];
                const rq = self.room_of[q];
                self.pushPart(p, rq);
                self.pushPart(q, rp);
            },
            4 => {
                // Move some of a part: 2+ go, 2+ stay (e.g. 6 -> 3 + 3).
                const from = self.room_of[p];
                const part = self.count[self.cell(self.block_of[p], from)];
                if (part < 4) return;
                const to = self.random().uintLessThan(u32, @intCast(self.camp.rooms.len));
                if (to == from) return;
                var take = self.random().intRangeAtMost(u32, 2, part - 2);
                for (self.members[self.block_of[p]]) |q| {
                    if (take == 0) break;
                    if (self.room_of[q] != from) continue;
                    self.push(q, to);
                    take -= 1;
                }
            },
            else => unreachable,
        }
    }

    fn run(self: *Search, options: Options) Result {
        var result: Result = .{};
        var since_best: u32 = 0; // for giving up
        var since_kick: u32 = 0; // for shaking things up
        var best_seen = self.best;
        while (true) {
            if (options.lower_bound) |bound| {
                if (options.objective == .compact and self.best.toScore().order(bound) != .gt) {
                    result.optimal = true;
                    break;
                }
            }
            if (since_best >= options.patience or result.steps >= options.max_steps) break;
            if (self.camp.people.len < 2) break;

            self.randomMove();
            _ = self.attempt(false);
            result.steps += 1;

            if (Terms.order(self.objective, self.best, best_seen) == .lt) {
                best_seen = self.best;
                since_best = 0;
                since_kick = 0;
            } else {
                since_best += 1;
                since_kick += 1;
            }
            if (since_kick >= stall_limit) {
                var kicked: u32 = 0;
                var tries: u32 = 0;
                while (kicked < kick_moves and tries < 100) : (tries += 1) {
                    self.randomMove();
                    kicked += @intFromBool(self.attempt(true));
                }
                since_kick = 0;
            }
        }
        return result;
    }
};

fn classIndex(c: RoomClass) u2 {
    return @as(u2, @intFromBool(c.role == .participant)) * 2 + @intFromBool(c.sex == .male);
}

fn add(a: Terms, b: Terms) Terms {
    var r = a;
    inline for (comptime std.meta.fieldNames(Terms)) |name| @field(r, name) += @field(b, name);
    return r;
}

fn sub(a: Terms, b: Terms) Terms {
    var r = a;
    inline for (comptime std.meta.fieldNames(Terms)) |name| @field(r, name) -= @field(b, name);
    return r;
}

const testing = std.testing;
const score_mod = @import("score.zig");
const check = @import("check.zig");

fn testPerson(sex: model.Sex, role: model.Role, group: u32) model.Person {
    return .{ .name = "", .sex = sex, .role = role, .group = @enumFromInt(group) };
}

fn testRoom(capacity: u16, reserved_for: ?model.Role) model.Room {
    return .{ .id = "", .capacity = capacity, .reserved_for = reserved_for };
}

fn indices(arena: Allocator, list: []const u32) ![]RoomIndex {
    const result = try arena.alloc(RoomIndex, list.len);
    for (list, result) |i, *r| r.* = @enumFromInt(i);
    return result;
}

fn classesFor(arena: Allocator, camp: model.Camp, room_of: []const RoomIndex) ![]?RoomClass {
    const result = try arena.alloc(?RoomClass, camp.rooms.len);
    @memset(result, null);
    for (camp.people, room_of) |p, r| result[@intFromEnum(r)] = p.class();
    return result;
}

test "search merges a pair into the room of a single person" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Greedy result: the pair in the 2-bed room, the single in the 4-bed room.
    const people = [_]model.Person{
        testPerson(.male, .participant, 0),
        testPerson(.male, .participant, 0),
        testPerson(.male, .participant, 1),
    };
    const camp: model.Camp = .{ .people = &people, .rooms = &.{ testRoom(2, null), testRoom(4, null) }, .groups = .empty };
    const room_of = try indices(a, &.{ 0, 0, 1 });
    const assignment: model.Assignment = .{ .room_of = room_of, .class_of = try classesFor(a, camp, room_of) };

    _ = try improve(a, camp, assignment, .kept, .{ .patience = 1000, .seed = 1 });
    try testing.expectEqual(@as(?check.Violation, null), try check.check(testing.allocator, camp, assignment));
    const s = try score_mod.measure(testing.allocator, camp, assignment.room_of);
    try testing.expectEqual(Score{ .rooms_used = 1 }, s);
}

test "search reunites a split group" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Groups 0 (3 people) and 1 (3 people) are mixed across two 3-bed rooms.
    const people = [_]model.Person{
        testPerson(.female, .participant, 0), testPerson(.female, .participant, 0), testPerson(.female, .participant, 0),
        testPerson(.female, .participant, 1), testPerson(.female, .participant, 1), testPerson(.female, .participant, 1),
    };
    const camp: model.Camp = .{ .people = &people, .rooms = &.{ testRoom(3, null), testRoom(3, null) }, .groups = .empty };
    const room_of = try indices(a, &.{ 0, 0, 1, 1, 1, 0 });
    const assignment: model.Assignment = .{ .room_of = room_of, .class_of = try classesFor(a, camp, room_of) };

    _ = try improve(a, camp, assignment, .kept, .{ .patience = 2000, .seed = 1 });
    try testing.expectEqual(@as(?check.Violation, null), try check.check(testing.allocator, camp, assignment));
    const s = try score_mod.measure(testing.allocator, camp, assignment.room_of);
    try testing.expectEqual(Score{ .rooms_used = 2 }, s);
}

test "search frees a released staff room when participants fit elsewhere" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const people = [_]model.Person{
        testPerson(.male, .participant, 0), testPerson(.male, .participant, 0),
        testPerson(.male, .participant, 1), testPerson(.male, .participant, 1),
    };
    const camp: model.Camp = .{ .people = &people, .rooms = &.{ testRoom(4, null), testRoom(2, .staff) }, .groups = .empty };
    const room_of = try indices(a, &.{ 0, 0, 1, 1 });
    const assignment: model.Assignment = .{ .room_of = room_of, .class_of = try classesFor(a, camp, room_of) };

    _ = try improve(a, camp, assignment, .released, .{ .patience = 1000, .seed = 1 });
    const s = try score_mod.measure(testing.allocator, camp, assignment.room_of);
    try testing.expectEqual(@as(u32, 0), s.released_rooms);
}

test "incremental score matches a full recount" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(42);
    const rand = prng.random();

    var people: std.ArrayList(model.Person) = .empty;
    for (0..30) |_| {
        try people.append(a, testPerson(
            if (rand.boolean()) .male else .female,
            .participant,
            rand.uintLessThan(u32, 5),
        ));
    }
    // Plenty of rooms so every arrangement is easy to start from.
    var rooms: std.ArrayList(model.Room) = .empty;
    for (0..20) |_| try rooms.append(a, testRoom(rand.intRangeAtMost(u16, 2, 6), null));
    // Random room wishes within the same group and sex.
    var wishes: std.ArrayList(model.Wish) = .empty;
    for (0..40) |_| {
        const x = rand.uintLessThan(u32, 30);
        const y = rand.uintLessThan(u32, 30);
        const px = people.items[x];
        const py = people.items[y];
        if (x == y or px.group != py.group or px.sex != py.sex) continue;
        try wishes.append(a, .{ .from = @enumFromInt(x), .to = @enumFromInt(y) });
    }
    try testing.expect(wishes.items.len > 3);
    const camp: model.Camp = .{ .people = people.items, .rooms = rooms.items, .groups = .empty, .wishes = wishes.items };

    // Start: females in rooms 0.., males in rooms 10.., in order.
    const room_of = try a.alloc(RoomIndex, people.items.len);
    var next: [2]u32 = .{ 0, 10 };
    var used: [2]u16 = .{ 0, 0 };
    for (people.items, room_of) |p, *r| {
        const side = @intFromBool(p.sex == .male);
        if (used[side] == rooms.items[next[side]].capacity) {
            next[side] += 1;
            used[side] = 0;
        }
        r.* = @enumFromInt(next[side]);
        used[side] += 1;
    }

    for ([_]Objective{ .compact, .spread }) |objective| {
        var search = try Search.init(a, camp, room_of, .kept, 7, objective);
        for (0..3000) |_| {
            search.randomMove();
            _ = search.attempt(search.random().uintLessThan(u32, 10) == 0);
            const current = try a.alloc(RoomIndex, people.items.len);
            for (current, search.room_of) |*c, r| c.* = @enumFromInt(r);
            try testing.expectEqual(try score_mod.measure(testing.allocator, camp, current), search.score.toScore());
            try testing.expectEqual(search.fullScore(), search.score);
        }
    }
}

test "room wishes decide who goes where when a group must be split" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // One group of 4, two rooms of 2: the split is unavoidable. Wishes:
    // 0 <-> 2 and 1 <-> 3; the start puts 0,1 and 2,3 together.
    const people = [_]model.Person{
        testPerson(.male, .participant, 0), testPerson(.male, .participant, 0),
        testPerson(.male, .participant, 0), testPerson(.male, .participant, 0),
    };
    const pi = struct {
        fn f(n: u32) model.PersonIndex {
            return @enumFromInt(n);
        }
    }.f;
    const wishes = [_]model.Wish{
        .{ .from = pi(0), .to = pi(2) }, .{ .from = pi(2), .to = pi(0) },
        .{ .from = pi(1), .to = pi(3) },
    };
    const camp: model.Camp = .{ .people = &people, .rooms = &.{ testRoom(2, null), testRoom(2, null) }, .groups = .empty, .wishes = &wishes };
    const room_of = try indices(a, &.{ 0, 0, 1, 1 });
    const assignment: model.Assignment = .{ .room_of = room_of, .class_of = try classesFor(a, camp, room_of) };

    _ = try improve(a, camp, assignment, .kept, .{ .patience = 2000, .seed = 1 });
    const s = try score_mod.measure(testing.allocator, camp, room_of);
    try testing.expectEqual(Score{ .group_splits = 1, .rooms_used = 2, .unmet_wishes = 0 }, s);
    try testing.expectEqual(room_of[0], room_of[2]);
    try testing.expectEqual(room_of[1], room_of[3]);
}

test "groups come before wishes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A group of 3 fits whole into the 3-bed room. A wish between two of
    // them can't justify splitting the group; it is fulfilled anyway since
    // they stay together.
    const people = [_]model.Person{
        testPerson(.female, .participant, 0), testPerson(.female, .participant, 0), testPerson(.female, .participant, 0),
    };
    const wishes = [_]model.Wish{.{ .from = @enumFromInt(0), .to = @enumFromInt(1) }};
    const camp: model.Camp = .{ .people = &people, .rooms = &.{ testRoom(3, null), testRoom(2, null) }, .groups = .empty, .wishes = &wishes };
    const room_of = try indices(a, &.{ 0, 0, 0 });
    const assignment: model.Assignment = .{ .room_of = room_of, .class_of = try classesFor(a, camp, room_of) };
    _ = try improve(a, camp, assignment, .kept, .{ .patience = 2000, .objective = .spread });
    try testing.expectEqual(Score{ .rooms_used = 1 }, try score_mod.measure(testing.allocator, camp, room_of));
}

test "spread uses free rooms: rooms with several groups first, then 6 -> 3 + 3" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Two groups of 2 share a 4-bed room; one 4-bed room is free.
    const shared = [_]model.Person{
        testPerson(.male, .participant, 0), testPerson(.male, .participant, 0),
        testPerson(.male, .participant, 1), testPerson(.male, .participant, 1),
    };
    const camp1: model.Camp = .{ .people = &shared, .rooms = &.{ testRoom(4, null), testRoom(4, null) }, .groups = .empty };
    const room_of1 = try indices(a, &.{ 0, 0, 0, 0 });
    const assignment1: model.Assignment = .{ .room_of = room_of1, .class_of = try classesFor(a, camp1, room_of1) };
    _ = try improve(a, camp1, assignment1, .kept, .{ .patience = 2000, .objective = .spread });
    try testing.expectEqual(Score{ .rooms_used = 2 }, try score_mod.measure(testing.allocator, camp1, room_of1));

    // One group of 6 in a 6-bed room; two 4-bed rooms are free: 3 + 3 is
    // preferred over keeping 6 together and over 2 + 2 + 2.
    const six = [_]model.Person{
        testPerson(.female, .participant, 0), testPerson(.female, .participant, 0), testPerson(.female, .participant, 0),
        testPerson(.female, .participant, 0), testPerson(.female, .participant, 0), testPerson(.female, .participant, 0),
    };
    const camp2: model.Camp = .{ .people = &six, .rooms = &.{ testRoom(6, null), testRoom(4, null), testRoom(4, null) }, .groups = .empty };
    const room_of2 = try indices(a, &.{ 0, 0, 0, 0, 0, 0 });
    const assignment2: model.Assignment = .{ .room_of = room_of2, .class_of = try classesFor(a, camp2, room_of2) };
    _ = try improve(a, camp2, assignment2, .kept, .{ .patience = 5000, .objective = .spread });
    try testing.expectEqual(@as(?check.Violation, null), try check.check(testing.allocator, camp2, assignment2));
    const s2 = try score_mod.measure(testing.allocator, camp2, room_of2);
    try testing.expectEqual(Score{ .rooms_used = 2, .group_splits = 1 }, s2); // 3 + 3
    var per_room: [3]u32 = @splat(0);
    for (room_of2) |r| per_room[@intFromEnum(r)] += 1;
    std.mem.sort(u32, &per_room, {}, std.sort.desc(u32));
    try testing.expectEqual([3]u32{ 3, 3, 0 }, per_room);

    // A group of 4 next to a free 4-bed room stays whole (2 + 2 is too small).
    const four = six[0..4];
    const camp3: model.Camp = .{ .people = four, .rooms = &.{ testRoom(4, null), testRoom(4, null) }, .groups = .empty };
    const room_of3 = try indices(a, &.{ 0, 0, 0, 0 });
    const assignment3: model.Assignment = .{ .room_of = room_of3, .class_of = try classesFor(a, camp3, room_of3) };
    _ = try improve(a, camp3, assignment3, .kept, .{ .patience = 2000, .objective = .spread });
    try testing.expectEqual(Score{ .rooms_used = 1 }, try score_mod.measure(testing.allocator, camp3, room_of3));
}

test "spread never leaves a person alone and never opens a staff room for participants" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Group of 3 with two free rooms: 2 + 1 would leave someone alone, so
    // the group stays together; the staff room stays empty.
    const three = [_]model.Person{
        testPerson(.male, .participant, 0), testPerson(.male, .participant, 0), testPerson(.male, .participant, 0),
    };
    const camp: model.Camp = .{ .people = &three, .rooms = &.{ testRoom(3, null), testRoom(2, null), testRoom(2, .staff) }, .groups = .empty };
    const room_of = try indices(a, &.{ 0, 0, 0 });
    const assignment: model.Assignment = .{ .room_of = room_of, .class_of = try classesFor(a, camp, room_of) };
    _ = try improve(a, camp, assignment, .kept, .{ .patience = 2000, .objective = .spread });
    try testing.expectEqual(Score{ .rooms_used = 1 }, try score_mod.measure(testing.allocator, camp, room_of));
}
