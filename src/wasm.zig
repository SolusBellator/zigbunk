//! WebAssembly entry point for ui/index.html. `run` takes both input files
//! and leaves a JSON result (`jsonPtr`/`jsonLen`) and the output file
//! (`csvPtr`/`csvLen`, empty on error). Errors are data, so the page can
//! word them in either language.

const std = @import("std");
const model = @import("model.zig");
const csv = @import("csv.zig");
const solve = @import("solve.zig");
const check = @import("check.zig");
const report = @import("report.zig");

/// The WebAssembly allocator only exists on WebAssembly; the native tests
/// use the page allocator instead.
const gpa = if (@import("builtin").cpu.arch.isWasm()) std.heap.wasm_allocator else std.heap.page_allocator;
var arena_state: std.heap.ArenaAllocator = .init(gpa);
var json: []const u8 = "";
var csv_out: []const u8 = "";

export fn alloc(len: usize) ?[*]u8 {
    const slice = gpa.alloc(u8, len) catch return null;
    return slice.ptr;
}

export fn free(ptr: [*]u8, len: usize) void {
    gpa.free(ptr[0..len]);
}

export fn jsonPtr() [*]const u8 {
    return json.ptr;
}
export fn jsonLen() usize {
    return json.len;
}
export fn csvPtr() [*]const u8 {
    return csv_out.ptr;
}
export fn csvLen() usize {
    return csv_out.len;
}

pub const Flags = struct {
    pub const fewest_rooms: u32 = 1;
    pub const ignore_wishes: u32 = 2;
};

/// Returns 1 if an assignment was found, 0 otherwise (details in the JSON).
/// `flags` combines `Flags` values.
export fn run(people_ptr: [*]const u8, people_len: usize, rooms_ptr: [*]const u8, rooms_len: usize, flags: u32) u32 {
    _ = arena_state.reset(.free_all);
    csv_out = "";
    const options: RunOptions = .{
        .fewest_rooms = flags & Flags.fewest_rooms != 0,
        .ignore_wishes = flags & Flags.ignore_wishes != 0,
    };
    const ok = runJson(arena_state.allocator(), people_ptr[0..people_len], rooms_ptr[0..rooms_len], options) catch {
        json = "{\"ok\":false,\"error\":{\"stage\":\"internal\",\"problem\":\"out_of_memory\"}}";
        return 0;
    };
    return @intFromBool(ok);
}

const RunOptions = struct { fewest_rooms: bool = false, ignore_wishes: bool = false };

/// Both files' notices; without the wishes, notices about them are beside
/// the point.
fn relevantWarnings(arena: std.mem.Allocator, people: []const csv.Warning, rooms: []const csv.Warning, ignore_wishes: bool) ![]const csv.Warning {
    var kept: std.ArrayList(csv.Warning) = .empty;
    for ([_][]const csv.Warning{ people, rooms }) |list| {
        for (list) |warning| {
            if (ignore_wishes and warning.isAboutWishes()) continue;
            try kept.append(arena, warning);
        }
    }
    return kept.items;
}

fn runJson(arena: std.mem.Allocator, people_bytes: []const u8, rooms_bytes: []const u8, options: RunOptions) !bool {
    const fewest_rooms = options.fewest_rooms;
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    defer json = out.written();

    var diag: csv.Diagnostic = .{};
    var groups: model.NamePool(model.GroupId) = .empty;
    const people_file = csv.parsePeopleFile(arena, people_bytes, &groups, &diag) catch |e| switch (e) {
        error.OutOfMemory => return e,
        error.InvalidCsv => {
            try writeCsvError(w, "people", diag);
            return false;
        },
    };
    const rooms_file = csv.parseRoomsFile(arena, rooms_bytes, &diag) catch |e| switch (e) {
        error.OutOfMemory => return e,
        error.InvalidCsv => {
            try writeCsvError(w, "rooms", diag);
            return false;
        },
    };
    const camp: model.Camp = .{
        .people = people_file.people,
        .rooms = rooms_file.rooms,
        .groups = groups,
        .wishes = if (options.ignore_wishes) &.{} else people_file.wishes,
    };
    const language = csv.headerLanguage(people_file.format.header) orelse csv.headerLanguage(rooms_file.format.header);
    const warnings = try relevantWarnings(arena, people_file.warnings, rooms_file.warnings, options.ignore_wishes);

    var solve_diag: solve.Diagnostic = .none;
    const solution = solve.solve(arena, camp, .{ .spread = !fewest_rooms }, &solve_diag) catch |e| switch (e) {
        error.OutOfMemory => return e,
        error.Infeasible => {
            try writeSolveError(w, camp, solve_diag, language, people_file.format.kind, warnings);
            return false;
        },
    };
    if (try check.check(arena, camp, solution.assignment)) |violation| {
        try w.writeAll("{\"ok\":false,\"error\":{\"stage\":\"internal\",\"problem\":\"invalid_result\",\"value\":");
        var text: std.Io.Writer.Allocating = .init(arena);
        try check.writeViolation(&text.writer, camp, violation);
        try writeString(w, text.written());
        try w.writeAll("}}");
        return false;
    }

    csv_out = try csv.writeAssignments(arena, camp, solution.assignment, people_file.format, rooms_file.format.key_column);
    const table = try csv.assignmentTable(arena, camp, solution.assignment, people_file.format, rooms_file.format.key_column);
    const rep = try report.build(arena, camp, solution.assignment);
    try writeSuccess(w, camp, solution.assignment, table, rep, language, people_file.format.kind, fewest_rooms and solution.optimal, warnings);
    return true;
}

const Writer = std.Io.Writer;

fn writeString(w: *Writer, s: []const u8) Writer.Error!void {
    try w.writeByte('"');
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        0...8, 11, 12, 14...0x1f => try w.print("\\u{x:0>4}", .{c}),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}

fn writeStrings(w: *Writer, items: []const []const u8) Writer.Error!void {
    try w.writeByte('[');
    for (items, 0..) |s, i| {
        if (i > 0) try w.writeByte(',');
        try writeString(w, s);
    }
    try w.writeByte(']');
}

/// Language of the input and the default name of the output file, which
/// has the people file's type (.xlsx or .csv).
fn writeLanguage(w: *Writer, language: ?csv.Language, kind: csv.FileKind) Writer.Error!void {
    try w.writeAll(",\"language\":");
    if (language) |l| try writeString(w, @tagName(l)) else try w.writeAll("null");
    try w.writeAll(",\"file_name\":");
    const base = if (language == .german) "zimmerzuteilung" else "assignments";
    try w.print("\"{s}.{t}\"", .{ base, kind });
}

fn writeClass(w: *Writer, class: ?model.RoomClass) Writer.Error!void {
    if (class) |c| {
        try w.print("{{\"sex\":\"{t}\",\"role\":\"{t}\"}}", .{ c.sex, c.role });
    } else try w.writeAll("null");
}

/// Accepted spellings, for error messages ("accepted: m, männlich, ...").
fn writeAccepted(w: *Writer) Writer.Error!void {
    try w.writeAll(",\"accepted\":{\"sex\":[");
    for (model.Sex.aliases, 0..) |a, i| {
        if (i > 0) try w.writeByte(',');
        try writeString(w, a[0]);
    }
    try w.writeAll("],\"role\":[");
    for (model.Role.aliases, 0..) |a, i| {
        if (i > 0) try w.writeByte(',');
        try writeString(w, a[0]);
    }
    try w.writeAll("],\"staff\":[");
    var first = true;
    for (model.Role.aliases) |a| {
        if (a[1] != .staff) continue;
        if (!first) try w.writeByte(',');
        try writeString(w, a[0]);
        first = false;
    }
    try w.writeAll("],\"columns\":{");
    first = true;
    inline for (.{ csv.PeopleColumn, csv.RoomColumn }) |Column| {
        inline for (comptime std.meta.fieldNames(Column)) |name| {
            if (!first) try w.writeByte(',');
            first = false;
            try writeString(w, name);
            try w.writeAll(":[");
            var n: usize = 0;
            for (Column.aliases) |a| {
                if (a[1] != @field(Column, name)) continue;
                if (n > 0) try w.writeByte(',');
                try writeString(w, a[0]);
                n += 1;
            }
            try w.writeByte(']');
        }
    }
    try w.writeAll("}}");
}

fn writeCsvError(w: *Writer, file: []const u8, d: csv.Diagnostic) Writer.Error!void {
    try w.writeAll("{\"ok\":false,\"error\":{\"stage\":");
    try writeString(w, file);
    try w.print(",\"problem\":\"{t}\",\"line\":{d},\"first_line\":{d},\"expected_cells\":{d},\"found_cells\":{d},\"column\":", .{
        d.problem, d.line, d.first_line, d.expected_cells, d.found_cells,
    });
    try writeString(w, d.column);
    try w.writeAll(",\"value\":");
    try writeString(w, d.value);
    try w.writeByte('}');
    try writeAccepted(w);
    try w.writeByte('}');
}

fn writeSolveError(w: *Writer, camp: model.Camp, d: solve.Diagnostic, language: ?csv.Language, kind: csv.FileKind, warnings: []const csv.Warning) Writer.Error!void {
    try w.writeAll("{\"ok\":false,\"error\":{\"stage\":\"solve\",\"problem\":");
    switch (d) {
        .none => try w.writeAll("\"none\""),
        .not_enough_beds => |x| {
            try w.writeAll("\"not_enough_beds\",\"role\":");
            if (x.role) |role| try w.print("\"{t}\"", .{role}) else try w.writeAll("null");
            try w.print(",\"people\":{d},\"beds\":{d}", .{ x.people, x.beds });
        },
        .rooms_do_not_divide => |x| {
            try w.writeAll("\"rooms_do_not_divide\",\"classes\":[");
            for (solve.classes, x.people, 0..) |class, n, i| {
                if (i > 0) try w.writeByte(',');
                try w.print("{{\"sex\":\"{t}\",\"role\":\"{t}\",\"people\":{d}}}", .{ class.sex, class.role, n });
            }
            try w.writeAll("],\"rooms\":[");
            for (camp.rooms, 0..) |room, i| {
                if (i > 0) try w.writeByte(',');
                try w.writeAll("{\"id\":");
                try writeString(w, room.id);
                try w.print(",\"capacity\":{d},\"staff_room\":{}}}", .{ room.capacity, room.reserved_for == .staff });
            }
            try w.writeByte(']');
        },
        .too_large => |x| try w.print("\"too_large\",\"table_entries\":{d}", .{x.table_entries}),
    }
    try w.writeByte('}');
    try writeLanguage(w, language, kind);
    try writeWarnings(w, warnings);
    try w.writeByte('}');
}

/// Notices about the input files that do not stop the assignment.
fn writeWarnings(w: *Writer, warnings: []const csv.Warning) Writer.Error!void {
    try w.writeAll(",\"warnings\":[");
    for (warnings, 0..) |warning, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("{{\"kind\":\"{t}\",\"file\":\"{t}\",\"line\":{d},\"first_line\":{d},\"value\":", .{ warning.kind, warning.file, warning.line, warning.first_line });
        try writeString(w, warning.value);
        try w.writeByte('}');
    }
    try w.writeByte(']');
}

fn writeSuccess(w: *Writer, camp: model.Camp, assignment: model.Assignment, table: csv.Table, rep: report.Report, language: ?csv.Language, kind: csv.FileKind, optimal: bool, warnings: []const csv.Warning) Writer.Error!void {
    try w.writeAll("{\"ok\":true");
    try writeLanguage(w, language, kind);
    try writeWarnings(w, warnings);

    try w.print(",\"summary\":{{\"people\":{d},\"groups\":{d},\"beds\":{d},\"rooms\":{d},\"rooms_used\":{d},\"group_splits\":{d},\"lone_members\":{d},\"released_rooms\":{d},\"wishes\":{d},\"wishes_met\":{d},\"optimal\":{}}}", .{
        rep.people,                 camp.groups.count(),       rep.beds,
        camp.rooms.len,             rep.score.rooms_used,      rep.score.group_splits,
        rep.score.lone_members,     rep.score.released_rooms,  rep.wishes_total,
        rep.wishes_total - @as(u32, @intCast(rep.unmet_wishes.len)), optimal,
    });

    try w.writeAll(",\"table\":{\"header\":");
    try writeStrings(w, table.header);
    try w.writeAll(",\"rows\":[");
    for (table.rows, 0..) |row, i| {
        if (i > 0) try w.writeByte(',');
        try writeStrings(w, row);
    }
    try w.writeAll("],\"lines\":[");
    for (table.lines, 0..) |line, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("{d}", .{line});
    }
    try w.writeAll("]}");

    try w.writeAll(",\"rooms\":[");
    for (rep.rooms, 0..) |info, i| {
        const room = camp.room(info.room);
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"id\":");
        try writeString(w, room.id);
        try w.print(",\"capacity\":{d},\"occupants\":{d},\"staff_room\":{},\"released\":{},\"class\":", .{
            room.capacity, info.occupants, room.reserved_for == .staff, info.released,
        });
        try writeClass(w, info.class);
        // Who sleeps here, in list order (for the printable room lists).
        try w.writeAll(",\"people\":[");
        var first = true;
        for (camp.people, assignment.room_of) |p, r| {
            if (r != info.room) continue;
            if (!first) try w.writeByte(',');
            first = false;
            try w.writeAll("{\"name\":");
            try writeString(w, p.name);
            try w.writeAll(",\"group\":");
            try writeString(w, camp.groups.name(p.group));
            try w.print(",\"line\":{d}}}", .{p.line});
        }
        try w.writeAll("]}");
    }

    try w.writeAll("],\"splits\":[");
    for (rep.splits, 0..) |split, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"group\":");
        try writeString(w, camp.groups.name(split.group));
        try w.writeAll(",\"class\":");
        try writeClass(w, split.class);
        try w.writeAll(",\"parts\":[");
        for (split.parts, 0..) |part, k| {
            if (k > 0) try w.writeByte(',');
            try w.writeAll("{\"room\":");
            try writeString(w, camp.room(part.room).id);
            try w.print(",\"count\":{d}}}", .{part.count});
        }
        try w.writeAll("]}");
    }

    try w.writeAll("],\"lone\":[");
    for (rep.lone, 0..) |p, i| {
        const person = camp.person(p);
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try writeString(w, person.name);
        try w.writeAll(",\"group\":");
        try writeString(w, camp.groups.name(person.group));
        try w.writeAll(",\"room\":");
        try writeString(w, camp.room(assignment.room_of[@intFromEnum(p)]).id);
        try w.print(",\"line\":{d}}}", .{person.line});
    }

    try w.writeAll("],\"unmet_wishes\":[");
    for (rep.unmet_wishes, 0..) |wish, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"from\":");
        try writePersonRef(w, camp, assignment, wish.from);
        try w.writeAll(",\"to\":");
        try writePersonRef(w, camp, assignment, wish.to);
        try w.writeByte('}');
    }
    try w.writeAll("]}");
}

fn writePersonRef(w: *Writer, camp: model.Camp, assignment: model.Assignment, p: model.PersonIndex) Writer.Error!void {
    const person = camp.person(p);
    try w.writeAll("{\"name\":");
    try writeString(w, person.name);
    try w.print(",\"line\":{d},\"room\":", .{person.line});
    try writeString(w, camp.room(assignment.room_of[@intFromEnum(p)]).id);
    try w.writeByte('}');
}

const testing = std.testing;

fn parseResult(arena: std.mem.Allocator, people: []const u8, rooms: []const u8, fewest: bool) !struct { bool, std.json.Value } {
    return parseResultWith(arena, people, rooms, .{ .fewest_rooms = fewest });
}

fn parseResultWith(arena: std.mem.Allocator, people: []const u8, rooms: []const u8, options: RunOptions) !struct { bool, std.json.Value } {
    const ok = try runJson(arena, people, rooms, options);
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, json, .{});
    return .{ ok, parsed.value };
}

test "success JSON carries table, summary and report" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ok, const v = try parseResult(a,
        "Name;Geschlecht;Rolle;Gruppe\nAnna \"Ann\";w;TN;Adler\nBea;w;TN;Adler\nCarl;m;TN;Löwen\nDan;m;TN;Löwen\n",
        "Zimmer;Betten;reserviert\nA1;2;\nA2;2;\nS1;2;MA\n",
        false,
    );
    try testing.expect(ok);
    const o = v.object;
    try testing.expect(o.get("ok").?.bool);
    try testing.expectEqualStrings("german", o.get("language").?.string);
    try testing.expectEqualStrings("zimmerzuteilung.csv", o.get("file_name").?.string);
    try testing.expectEqual(@as(i64, 4), o.get("summary").?.object.get("people").?.integer);
    const table = o.get("table").?.object;
    try testing.expectEqualStrings("Zimmer", table.get("header").?.array.items[0].string);
    try testing.expectEqual(@as(usize, 4), table.get("rows").?.array.items.len);
    try testing.expectEqualStrings("Anna \"Ann\"", table.get("rows").?.array.items[0].array.items[1].string);
    try testing.expectEqual(@as(usize, 3), o.get("rooms").?.array.items.len);
    // Every person appears in exactly one room's list.
    var listed: usize = 0;
    for (o.get("rooms").?.array.items) |room| {
        const people = room.object.get("people").?.array.items;
        try testing.expectEqual(room.object.get("occupants").?.integer, @as(i64, @intCast(people.len)));
        listed += people.len;
    }
    try testing.expectEqual(@as(usize, 4), listed);
    try testing.expect(csv_out.len > 0);
}

test "same names work; identical rows come back as warnings with line numbers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const ok, const v = try parseResult(arena.allocator(),
        "Name;Geschlecht;Rolle;Gruppe\nAnna;w;TN;Adler\nAnna;w;TN;Löwen\nBea;w;TN;Adler\nAnna;w;TN;Adler\n",
        "Zimmer;Betten\nA1;4\nA2;4\n",
        false,
    );
    try testing.expect(ok);
    const warnings = v.object.get("warnings").?.array.items;
    try testing.expectEqual(@as(usize, 1), warnings.len);
    try testing.expectEqualStrings("identical_row", warnings[0].object.get("kind").?.string);
    try testing.expectEqual(@as(i64, 5), warnings[0].object.get("line").?.integer);
    try testing.expectEqual(@as(i64, 2), warnings[0].object.get("first_line").?.integer);
    const table = v.object.get("table").?.object;
    try testing.expectEqual(table.get("rows").?.array.items.len, table.get("lines").?.array.items.len);
}

test "total rows in either file are skipped and reported with their file" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const ok, const v = try parseResultWith(arena.allocator(),
        "Name;Geschlecht;Rolle;Gruppe\nAnna;w;TN;Adler\nBea;w;TN;Adler\nGesamt: 2;;;\n",
        "Zimmer;Betten\nA1;2\nSumme;2\n",
        .{ .ignore_wishes = true },
    );
    try testing.expect(ok);
    try testing.expectEqual(@as(i64, 2), v.object.get("summary").?.object.get("people").?.integer);
    try testing.expectEqual(@as(usize, 1), v.object.get("rooms").?.array.items.len);
    const warnings = v.object.get("warnings").?.array.items;
    try testing.expectEqual(@as(usize, 2), warnings.len);
    try testing.expectEqualStrings("total_row", warnings[0].object.get("kind").?.string);
    try testing.expectEqualStrings("people", warnings[0].object.get("file").?.string);
    try testing.expectEqual(@as(i64, 4), warnings[0].object.get("line").?.integer);
    try testing.expectEqualStrings("rooms", warnings[1].object.get("file").?.string);
    try testing.expectEqual(@as(i64, 3), warnings[1].object.get("line").?.integer);
}

test "room wishes: counted in the summary, unmet ones listed, switchable" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Group of 4 in two 2-bed rooms; wishes A<->C and B<->D can all be met.
    // E wishes for someone from another group: a notice.
    const people =
        "Name;Geschlecht;Rolle;Gruppe;Zimmerwunsch\n" ++
        "A;w;TN;Adler;C\nB;w;TN;Adler;D\nC;w;TN;Adler;A\nD;w;TN;Adler;B\n" ++
        "E;m;TN;Löwen;A\nF;m;TN;Löwen;\n";
    const rooms = "Zimmer;Betten\nR1;2\nR2;2\nR3;2\n";

    const ok, const v = try parseResultWith(a, people, rooms, .{});
    try testing.expect(ok);
    const summary = v.object.get("summary").?.object;
    try testing.expectEqual(@as(i64, 4), summary.get("wishes").?.integer);
    try testing.expectEqual(@as(i64, 4), summary.get("wishes_met").?.integer);
    try testing.expectEqual(@as(usize, 0), v.object.get("unmet_wishes").?.array.items.len);
    const warnings = v.object.get("warnings").?.array.items;
    try testing.expectEqual(@as(usize, 1), warnings.len);
    try testing.expectEqualStrings("wish_other_group", warnings[0].object.get("kind").?.string);
    try testing.expectEqualStrings("A", warnings[0].object.get("value").?.string);

    // Switched off: no wishes, and no notices about them.
    const ok2, const v2 = try parseResultWith(a, people, rooms, .{ .ignore_wishes = true });
    try testing.expect(ok2);
    try testing.expectEqual(@as(i64, 0), v2.object.get("summary").?.object.get("wishes").?.integer);
    try testing.expectEqual(@as(usize, 0), v2.object.get("warnings").?.array.items.len);
}

test "CSV errors are structured for translation" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const ok, const v = try parseResult(arena.allocator(), "Name;Geschlecht;Rolle;Gruppe\nAnna;x;TN;Adler\n", "Zimmer;Betten\nA1;2\n", false);
    try testing.expect(!ok);
    const err = v.object.get("error").?.object;
    try testing.expectEqualStrings("people", err.get("stage").?.string);
    try testing.expectEqualStrings("unknown_sex", err.get("problem").?.string);
    try testing.expectEqual(@as(i64, 2), err.get("line").?.integer);
    try testing.expectEqualStrings("Geschlecht", err.get("column").?.string);
    try testing.expect(v.object.get("accepted").?.object.get("sex").?.array.items.len > 4);
}

test "solver errors are structured for translation" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const ok, const v = try parseResult(arena.allocator(), "name,sex,role,group\nA,m,staff,X\nB,f,participant,Y\n", "room,capacity\nR1,2\n", false);
    try testing.expect(!ok);
    const err = v.object.get("error").?.object;
    try testing.expectEqualStrings("solve", err.get("stage").?.string);
    try testing.expectEqualStrings("rooms_do_not_divide", err.get("problem").?.string);
    try testing.expectEqualStrings("assignments.csv", v.object.get("file_name").?.string);
}