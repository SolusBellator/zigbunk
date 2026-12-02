//! Command line entry point: arguments, file reading, error messages.

const std = @import("std");
const Io = std.Io;
const zigbunk = @import("zigbunk");
const model = zigbunk.model;
const csv = zigbunk.csv;
const check = zigbunk.check;
const score = zigbunk.score;
const solve = zigbunk.solve;

const usage =
    \\Usage: zigbunk <people> <rooms> [-o <output>] [--fewest-rooms] [--ignore-wishes]
    \\
    \\Reads people and rooms (Excel .xlsx files, or CSV from Excel or
    \\LibreOffice; English or German; comma or semicolon separated) and
    \\assigns everyone a room. The output has the people file's format.
    \\
    \\By default, people are spread over all available rooms (keeping groups
    \\together where possible and never leaving anyone alone).
    \\
    \\  -o <file>        output file; default: zimmerzuteilung.xlsx/.csv for
    \\                   German input, assignments.xlsx/.csv for English input
    \\  --fewest-rooms   use as few rooms as possible instead
    \\  --ignore-wishes  ignore the optional room wish column
    \\  --version        show the version
    \\
;

const first_year = 2026;

/// "ZigBunk 1.2 - (c) 2026 Tom J. Schneider. ..." with the years running up to
/// the current year (read from the clock, so no new build is needed).
fn writeCopyright(w: *Io.Writer, current_year: u32) Io.Writer.Error!void {
    try w.print("\nZigBunk {s} - (c) {d}", .{ zigbunk.version, first_year });
    if (current_year > first_year) try w.print("-{d}", .{current_year});
    try w.writeAll(" Tom J. Schneider. All rights reserved.\n");
}

fn currentYear(io: Io) u32 {
    const seconds = Io.Clock.real.now(io).toSeconds();
    if (seconds < 0) return first_year;
    const day = (std.time.epoch.EpochSeconds{ .secs = @intCast(seconds) }).getEpochDay();
    return day.calculateYearDay().year;
}

const max_file_size = 16 * 1024 * 1024;

/// An error message was already written to stderr; just exit with failure.
const Reported = error{Reported};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &stdout_file.interface;

    var stderr_buffer: [1024]u8 = undefined;
    var stderr_file: Io.File.Writer = .init(.stderr(), io, &stderr_buffer);
    const err = &stderr_file.interface;

    const argv = try init.minimal.args.toSlice(arena);
    const status: u8 = status: switch (parseArgs(argv[1..])) {
        .version => {
            try out.print("ZigBunk {s}\n", .{zigbunk.version});
            break :status 0;
        },
        .help => {
            try out.writeAll(usage);
            try writeCopyright(out, currentYear(io));
            break :status 0;
        },
        .invalid => |message| {
            try err.print("error: {s}\n\n{s}", .{ message, usage });
            break :status 2;
        },
        .run => |args| {
            run(arena, io, args, out, err) catch |e| switch (e) {
                error.Reported => break :status 1,
                else => return e,
            };
            break :status 0;
        },
    };

    try out.flush();
    try err.flush();
    std.process.exit(status);
}

fn writeWarnings(err: *Io.Writer, path: []const u8, warnings: []const csv.Warning, ignore_wishes: bool) Io.Writer.Error!void {
    for (warnings) |warning| {
        if (ignore_wishes and warning.isAboutWishes()) continue;
        try err.print("note: {s}, line {d}: ", .{ path, warning.line });
        switch (warning.kind) {
            .identical_row => try err.print("identical to line {d} - is this the same person twice?", .{warning.first_line}),
            .wish_unknown => try err.print("room wish '{s}' matches nobody in the list; ignored", .{warning.value}),
            .wish_ambiguous => try err.print("room wish '{s}' matches several people; add the line number, e.g. '{s} (line 7)'; ignored", .{ warning.value, warning.value }),
            .wish_other_group => try err.print("room wish '{s}' (line {d}) is not in the same group, or has another sex or role; wishes only work within a group; ignored", .{ warning.value, warning.first_line }),
            .total_row => try err.writeAll("looks like a total row (Gesamt, Total, ...); skipped"),
            .unnamed_row => try err.writeAll("has no name (a total row?); skipped"),
        }
        try err.writeByte('\n');
    }
    try err.flush(); // show notes before the (longer) solving step
}

fn run(arena: std.mem.Allocator, io: Io, args: Args, out: *Io.Writer, err: *Io.Writer) !void {
    var diag: csv.Diagnostic = .{};

    var groups: model.NamePool(model.GroupId) = .empty;
    const people_bytes = try readInput(arena, io, args.people_path, err);
    const people_file = csv.parsePeopleFile(arena, people_bytes, &groups, &diag) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidCsv => {
            try writeDiagnostic(err, args.people_path, diag);
            return error.Reported;
        },
    };
    try writeWarnings(err, args.people_path, people_file.warnings, args.ignore_wishes);

    const rooms_bytes = try readInput(arena, io, args.rooms_path, err);
    const rooms_file = csv.parseRoomsFile(arena, rooms_bytes, &diag) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidCsv => {
            try writeDiagnostic(err, args.rooms_path, diag);
            return error.Reported;
        },
    };
    try writeWarnings(err, args.rooms_path, rooms_file.warnings, args.ignore_wishes);

    // Without -o, name the output in the language of the input headers.
    const output_path = args.output_path orelse defaultOutputName(people_file.format, rooms_file.format);
    for ([_][]const u8{ args.people_path, args.rooms_path }) |input| {
        if (samePath(output_path, input)) {
            try err.print("error: the output file '{s}' is one of the input files; choose another name with -o\n", .{output_path});
            return error.Reported;
        }
    }

    const camp: model.Camp = .{
        .people = people_file.people,
        .rooms = rooms_file.rooms,
        .groups = groups,
        .wishes = if (args.ignore_wishes) &.{} else people_file.wishes,
    };
    try writeCamp(out, camp);

    var solve_diag: solve.Diagnostic = .none;
    const solution = solve.solve(arena, camp, .{ .spread = !args.fewest_rooms }, &solve_diag) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Infeasible => {
            try writeSolveDiagnostic(err, camp, solve_diag);
            return error.Reported;
        },
    };
    const assignment = solution.assignment;
    if (try check.check(arena, camp, assignment)) |violation| {
        try err.writeAll("internal error: the solver produced an invalid assignment: ");
        try check.writeViolation(err, camp, violation);
        try err.writeAll("\nPlease report this together with the input files.\n");
        return error.Reported;
    }
    try writeAssignment(out, camp, assignment);
    try out.print("\n{f} (of {d} rooms){s}\n", .{
        try score.measure(arena, camp, assignment.room_of),
        camp.rooms.len,
        if (args.fewest_rooms and solution.optimal) ", best possible" else "",
    });
    if (camp.wishes.len > 0) {
        const s = try score.measure(arena, camp, assignment.room_of);
        try out.print("Room wishes fulfilled: {d} of {d}\n", .{ camp.wishes.len - s.unmet_wishes, camp.wishes.len });
        for (camp.wishes) |wish| {
            const from = camp.person(wish.from);
            const to = camp.person(wish.to);
            const from_room = assignment.room_of[@intFromEnum(wish.from)];
            const to_room = assignment.room_of[@intFromEnum(wish.to)];
            if (from_room == to_room) continue;
            try out.print("  not fulfilled: {s} (line {d}, room {s}) wanted {s} (line {d}, room {s})\n", .{
                from.name, from.line, camp.room(from_room).id, to.name, to.line, camp.room(to_room).id,
            });
        }
    }

    const csv_bytes = try csv.writeAssignments(arena, camp, assignment, people_file.format, rooms_file.format.key_column);
    Io.Dir.cwd().writeFile(io, .{ .sub_path = output_path, .data = csv_bytes }) catch |e| {
        try err.print("error: cannot write '{s}': {s}\n", .{ output_path, switch (e) {
            error.AccessDenied => "access denied (is the file open in Excel?)",
            error.FileNotFound => "folder not found",
            else => @errorName(e),
        } });
        return error.Reported;
    };
    try out.print("Wrote {s} ({d} people, same format as {s}).\n", .{ output_path, camp.people.len, args.people_path });
}

/// `zimmerzuteilung` for German input, `assignments` otherwise, with the
/// people file's type (.xlsx or .csv). For the language the people file
/// decides; if its headers are undecided, the rooms file.
fn defaultOutputName(people: csv.Format, rooms: csv.Format) []const u8 {
    const language = csv.headerLanguage(people.header) orelse csv.headerLanguage(rooms.header) orelse .english;
    return switch (language) {
        .german => if (people.kind == .xlsx) "zimmerzuteilung.xlsx" else "zimmerzuteilung.csv",
        .english => if (people.kind == .xlsx) "assignments.xlsx" else "assignments.csv",
    };
}

/// Whether two paths name the same file, comparing case-insensitively and
/// treating / and \ alike (Windows). Does not resolve "..", links etc.
fn samePath(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        const nx = if (x == '\\') '/' else std.ascii.toLower(x);
        const ny = if (y == '\\') '/' else std.ascii.toLower(y);
        if (nx != ny) return false;
    }
    return true;
}

fn writeSolveDiagnostic(w: *Io.Writer, camp: model.Camp, d: solve.Diagnostic) Io.Writer.Error!void {
    switch (d) {
        .none => try w.writeAll("error: no valid room assignment found\n"),
        .not_enough_beds => |x| {
            if (x.role) |role| {
                try w.print("error: not enough beds for {t}: {d} people, {d} beds they may use ({d} missing)\n", .{ role, x.people, x.beds, x.people - x.beds });
            } else {
                try w.print("error: not enough beds: {d} people, {d} beds ({d} missing)\n", .{ x.people, x.beds, x.people - x.beds });
            }
        },
        .rooms_do_not_divide => |x| {
            try w.writeAll(
                "error: the rooms cannot be divided so that everyone gets a bed.\n" ++
                    "  Every room holds only one sex and one role (staff or participants),\n" ++
                    "  so the room sizes must add up for each of these separately.\n" ++
                    "  people:",
            );
            for (solve.classes, x.people, 0..) |class, n, i| {
                try w.print("{s} {d} {t} {t}", .{ if (i == 0) "" else ",", n, class.sex, class.role });
            }
            try w.writeAll("\n  rooms:");
            for (camp.rooms, 0..) |room, i| {
                try w.print("{s} {s} ({d}{s})", .{
                    if (i == 0) "" else ",",
                    room.id,
                    room.capacity,
                    if (room.reserved_for == .staff) ", staff" else "",
                });
            }
            try w.writeByte('\n');
        },
        .too_large => |x| try w.print(
            "error: the camp is too large to check all room divisions ({d} table entries); please report this\n",
            .{x.table_entries},
        ),
    }
}

fn writeAssignment(w: *Io.Writer, camp: model.Camp, assignment: model.Assignment) Io.Writer.Error!void {
    try w.writeAll("\nAssignment:\n");
    for (camp.rooms, assignment.class_of, 0..) |room, class, r| {
        try w.print("  {s} ({d} beds", .{ room.id, room.capacity });
        if (room.reserved_for) |role| try w.print(", reserved for {t}", .{role});
        try w.writeAll(")");
        const c = class orelse {
            try w.writeAll(": empty\n");
            continue;
        };
        try w.print(": {t} {t}\n", .{ c.sex, c.role });
        for (camp.people, assignment.room_of) |p, room_index| {
            if (@intFromEnum(room_index) != r) continue;
            try w.print("    {s} ({s}, line {d})\n", .{ p.name, camp.groups.name(p.group), p.line });
        }
    }
}

fn readInput(arena: std.mem.Allocator, io: Io, path: []const u8, err: *Io.Writer) (Reported || Io.Writer.Error)![]const u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_file_size)) catch |e| {
        const reason = switch (e) {
            error.FileNotFound => "file not found",
            error.AccessDenied => "access denied",
            error.IsDir => "this is a folder, not a file",
            error.StreamTooLong => "file is larger than 16 MiB",
            else => @errorName(e),
        };
        try err.print("error: cannot read '{s}': {s}\n", .{ path, reason });
        return error.Reported;
    };
}

const Args = struct {
    people_path: []const u8,
    rooms_path: []const u8,
    /// null: pick a name in the language of the input (see `defaultOutputName`).
    output_path: ?[]const u8 = null,
    /// As few rooms as possible (no spreading).
    fewest_rooms: bool = false,
    /// Ignore the optional room wish column.
    ignore_wishes: bool = false,
};

const ParsedArgs = union(enum) {
    run: Args,
    help,
    version,
    /// Explanation for the user.
    invalid: []const u8,
};

fn parseArgs(args: []const []const u8) ParsedArgs {
    var positional: [2][]const u8 = undefined;
    var positional_count: usize = 0;
    var output_path: ?[]const u8 = null;
    var fewest_rooms = false;
    var ignore_wishes = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) return .help;
        if (std.mem.eql(u8, arg, "--version")) return .version;
        if (std.mem.eql(u8, arg, "--ignore-wishes")) {
            ignore_wishes = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--fewest-rooms")) {
            fewest_rooms = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "-o")) {
            i += 1;
            if (i >= args.len) return .{ .invalid = "-o needs a file name" };
            if (output_path != null) return .{ .invalid = "-o given twice" };
            output_path = args[i];
            continue;
        }
        if (arg.len > 1 and arg[0] == '-') return .{ .invalid = "unknown option" };
        if (positional_count == positional.len) return .{ .invalid = "too many file names" };
        positional[positional_count] = arg;
        positional_count += 1;
    }
    if (positional_count < 2) return .{ .invalid = "expected a people file and a rooms file" };

    var result: Args = .{ .people_path = positional[0], .rooms_path = positional[1], .fewest_rooms = fewest_rooms, .ignore_wishes = ignore_wishes };
    result.output_path = output_path;
    return .{ .run = result };
}

/// One English line (plus an optional hint line) describing a CSV problem.
fn writeDiagnostic(w: *Io.Writer, path: []const u8, d: csv.Diagnostic) Io.Writer.Error!void {
    if (d.line == 0) {
        try w.print("error: {s}: ", .{path}); // about the whole file
    } else {
        try w.print("error: {s}, line {d}: ", .{ path, d.line });
    }
    switch (d.problem) {
        .missing_header => try w.writeAll("the file is empty; expected a header line with column names"),
        .unterminated_quote => try w.writeAll("a quoted value is never closed (missing \")"),
        .text_after_closing_quote => try w.print("unexpected text after the quoted value \"{s}\"", .{d.value}),
        .line_break_in_quoted_cell => try w.writeAll("a quoted value contains a line break, which is not allowed"),
        .too_few_cells => try w.print("'{s}' is missing (the row has {d} cells, needs at least {d})", .{ d.column, d.found_cells, d.expected_cells }),
        .too_many_cells => try w.print("the row has more cells than the header (extra value \"{s}\")", .{d.value}),
        .missing_column => {
            try w.print("required column '{s}' not found in the header\n  accepted names: ", .{d.column});
            try writeColumnAliases(w, d.column);
        },
        .duplicate_column => try w.print("column '{s}' appears twice in the header", .{d.column}),
        .blank_value => try w.print("'{s}' is empty", .{d.column}),
        .unknown_sex => {
            try w.print("'{s}' is not a valid value for '{s}'\n  accepted: ", .{ d.value, d.column });
            try writeAliases(w, model.Sex, &model.Sex.aliases);
        },
        .unknown_role => {
            try w.print("'{s}' is not a valid value for '{s}'\n  accepted: ", .{ d.value, d.column });
            try writeAliases(w, model.Role, &model.Role.aliases);
        },
        .unknown_reservation => {
            try w.print("'{s}' is not a valid value for '{s}'; rooms can only be reserved for staff\n" ++
                "  leave it empty for an open room, or use: ", .{ d.value, d.column });
            var first = true;
            for (model.Role.aliases) |alias| {
                if (alias[1] != .staff) continue;
                if (!first) try w.writeAll(", ");
                try w.writeAll(alias[0]);
                first = false;
            }
        },
        .invalid_capacity => try w.print("'{s}' is not a valid number of beds for '{s}'; use a whole number like 6", .{ d.value, d.column }),
        .duplicate_room => try w.print("room '{s}' appears twice (first on line {d}); every room must be unique", .{ d.value, d.first_line }),
        .too_many_groups => try w.writeAll("too many different groups"),
        .old_xls => try w.writeAll("this is an old Excel file (.xls); please save it as .xlsx (Excel workbook) or CSV"),
        .ods_file => try w.writeAll("this is a LibreOffice/OpenDocument file (.ods); please save it as .xlsx or CSV"),
        .xlsx_unreadable => try w.writeAll("this looks like an Excel file but cannot be read; please save it again as .xlsx or CSV"),
    }
    try w.writeByte('\n');
}

fn writeAliases(w: *Io.Writer, comptime T: type, aliases: []const model.Alias(T)) Io.Writer.Error!void {
    for (aliases, 0..) |alias, i| {
        if (i != 0) try w.writeAll(", ");
        try w.writeAll(alias[0]);
    }
}

/// Lists the accepted header names for an internal column name like "sex".
fn writeColumnAliases(w: *Io.Writer, column: []const u8) Io.Writer.Error!void {
    inline for (.{ csv.PeopleColumn, csv.RoomColumn }) |Column| {
        if (std.meta.stringToEnum(Column, column)) |wanted| {
            var first = true;
            for (Column.aliases) |alias| {
                if (alias[1] != wanted) continue;
                if (!first) try w.writeAll(", ");
                try w.writeAll(alias[0]);
                first = false;
            }
            return;
        }
    }
    try w.writeAll(column);
}

/// Summary of the input, for checking that the files were read correctly.
fn writeCamp(w: *Io.Writer, camp: model.Camp) Io.Writer.Error!void {
    var beds: u32 = 0;
    for (camp.rooms) |room| beds += room.capacity;
    try w.print("{d} people in {d} groups, {d} rooms with {d} beds.\n\n", .{
        camp.people.len, camp.groups.count(), camp.rooms.len, beds,
    });

    try w.writeAll("People per class:\n");
    for ([_]model.Role{ .participant, .staff }) |role| {
        for ([_]model.Sex{ .female, .male }) |sex| {
            var count: usize = 0;
            for (camp.people) |p| {
                if (p.sex == sex and p.role == role) count += 1;
            }
            try w.print("  {t} {t}: {d}\n", .{ sex, role, count });
        }
    }

}

const testing = std.testing;

test "parseArgs" {
    const ok = parseArgs(&.{ "p.csv", "r.csv" }).run;
    try testing.expectEqualStrings("p.csv", ok.people_path);
    try testing.expectEqualStrings("r.csv", ok.rooms_path);
    try testing.expectEqual(@as(?[]const u8, null), ok.output_path);

    const with_output = parseArgs(&.{ "p.csv", "-o", "out.csv", "r.csv" }).run;
    try testing.expectEqualStrings("out.csv", with_output.output_path.?);

    try testing.expect(!ok.fewest_rooms);
    try testing.expect(parseArgs(&.{ "--fewest-rooms", "p.csv", "r.csv" }).run.fewest_rooms);
    try testing.expect(parseArgs(&.{ "p.csv", "r.csv", "--ignore-wishes" }).run.ignore_wishes);
    try testing.expect(!ok.ignore_wishes);

    try testing.expect(parseArgs(&.{"--help"}) == .help);
    try testing.expect(parseArgs(&.{"--version"}) == .version);
    try testing.expect(samePath("Daten\\TN.csv", "daten/tn.CSV"));
}

test "copyright years run up to the current year" {
    var buffer: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try writeCopyright(&w, 2026);
    try testing.expectEqualStrings("\nZigBunk " ++ zigbunk.version ++ " - (c) 2026 Tom J. Schneider. All rights reserved.\n", w.buffered());
    w = .fixed(&buffer);
    try writeCopyright(&w, 2029);
    try testing.expectEqualStrings("\nZigBunk " ++ zigbunk.version ++ " - (c) 2026-2029 Tom J. Schneider. All rights reserved.\n", w.buffered());
    try testing.expect(!samePath("tn.csv", "tn2.csv"));
    try testing.expect(parseArgs(&.{"p.csv"}) == .invalid);
    try testing.expect(parseArgs(&.{ "a", "b", "c" }) == .invalid);
    try testing.expect(parseArgs(&.{ "a", "b", "-o" }) == .invalid);
    try testing.expect(parseArgs(&.{ "a", "b", "-x" }) == .invalid);
}

fn expectMessage(expected: []const u8, d: csv.Diagnostic) !void {
    var buffer: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try writeDiagnostic(&w, "people.csv", d);
    try testing.expectEqualStrings(expected, w.buffered());
}

test "writeDiagnostic wording" {
    try expectMessage(
        "error: people.csv, line 3: 'x' is not a valid value for 'Geschlecht'\n" ++
            "  accepted: male, m, männlich, maennlich, female, f, weiblich, w\n",
        .{ .problem = .unknown_sex, .line = 3, .column = "Geschlecht", .value = "x" },
    );
    try expectMessage(
        "error: people.csv, line 1: required column 'sex' not found in the header\n" ++
            "  accepted names: sex, gender, geschlecht\n",
        .{ .problem = .missing_column, .line = 1, .column = "sex" },
    );
    try expectMessage(
        "error: people.csv, line 9: room 'A1' appears twice (first on line 4); every room must be unique\n",
        .{ .problem = .duplicate_room, .line = 9, .first_line = 4, .value = "A1" },
    );
}
