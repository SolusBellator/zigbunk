//! Reads the people and room lists (CSV, or Excel via xlsx.zig) and writes
//! the result in the people list's format.
//!
//! CSV files may use `,` or `;`, UTF-8 or Windows-1252, and Excel-style
//! quoting. Headers may be English or German, in any order; other columns
//! are ignored. Problems come back as `error.InvalidCsv` plus a
//! `Diagnostic`, so the caller words the message.

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const xlsx = @import("xlsx.zig");
const Alias = model.Alias;

pub const Error = error{ OutOfMemory, InvalidCsv };

pub const Problem = enum {
    missing_header,
    unterminated_quote,
    text_after_closing_quote,
    line_break_in_quoted_cell,
    too_few_cells,
    too_many_cells,
    missing_column,
    duplicate_column,
    blank_value,
    unknown_sex,
    unknown_role,
    unknown_reservation,
    invalid_capacity,
    duplicate_room,
    too_many_groups,
    /// The old binary Excel format (.xls); line is 0.
    old_xls,
    /// A LibreOffice/OpenDocument spreadsheet (.ods); line is 0.
    ods_file,
    /// Looks like an .xlsx but cannot be read; line is 0.
    xlsx_unreadable,
};

/// What went wrong, filled in before `error.InvalidCsv` is returned.
pub const Diagnostic = struct {
    problem: Problem = undefined,
    /// 1-based line in the file.
    line: u32 = 0,
    /// For `duplicate_room`: line of the first occurrence.
    first_line: u32 = 0,
    /// For `too_few_cells`: cells needed to reach `column` vs. cells in the row.
    expected_cells: u32 = 0,
    found_cells: u32 = 0,
    /// Column header as written in the file. For `missing_column`, the
    /// internal column name (e.g. "sex") instead, since nothing was written.
    column: []const u8 = "",
    /// The offending cell text, if any.
    value: []const u8 = "",
};

fn fail(diag: *Diagnostic, info: Diagnostic) error{InvalidCsv} {
    diag.* = info;
    return error.InvalidCsv;
}

pub const Encoding = enum {
    /// "CSV UTF-8" without the marker (or plain ASCII).
    utf8,
    /// Excel's "CSV UTF-8": UTF-8 starting with a byte order mark.
    utf8_bom,
    /// Plain "CSV" from Excel on German/Western Windows.
    windows1252,
};

const bom = "\xEF\xBB\xBF";

/// Returns the file content as UTF-8 without BOM. Valid UTF-8 is returned
/// as a slice of `bytes`; anything else is read as Windows-1252.
pub fn decode(arena: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    return (try decodeDetect(arena, bytes))[0];
}

/// Like `decode`, but also reports which encoding the bytes were in.
pub fn decodeDetect(arena: Allocator, bytes: []const u8) Allocator.Error!struct { []const u8, Encoding } {
    if (std.mem.startsWith(u8, bytes, bom)) {
        const body = bytes[bom.len..];
        if (std.unicode.utf8ValidateSlice(body)) return .{ body, .utf8_bom };
        return .{ try fromWindows1252(arena, body), .windows1252 };
    }
    if (std.unicode.utf8ValidateSlice(bytes)) return .{ bytes, .utf8 };
    return .{ try fromWindows1252(arena, bytes), .windows1252 };
}

/// Converts UTF-8 text to `encoding`. Characters Windows-1252 cannot
/// represent become '?'.
pub fn encode(arena: Allocator, text: []const u8, encoding: Encoding) Allocator.Error![]const u8 {
    switch (encoding) {
        .utf8 => return text,
        .utf8_bom => return std.mem.concat(arena, u8, &.{ bom, text }),
        .windows1252 => {
            var out: std.ArrayList(u8) = .empty;
            try out.ensureTotalCapacity(arena, text.len);
            var it = std.unicode.Utf8View.initUnchecked(text).iterator();
            while (it.nextCodepoint()) |cp| {
                const byte: u8 = if (cp < 0x80 or (cp >= 0xA0 and cp <= 0xFF))
                    @intCast(cp)
                else if (std.mem.indexOfScalar(u21, &cp1252_80_9f, cp)) |i|
                    @intCast(0x80 + i)
                else
                    '?';
                out.appendAssumeCapacity(byte);
            }
            return out.items;
        },
    }
}

fn fromWindows1252(arena: Allocator, body: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, body.len + body.len / 2);
    for (body) |byte| {
        const codepoint: u21 = if (byte >= 0x80 and byte <= 0x9F) cp1252_80_9f[byte - 0x80] else byte;
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(codepoint, &buf) catch unreachable;
        try out.appendSlice(arena, buf[0..len]);
    }
    return out.toOwnedSlice(arena);
}

/// Windows-1252 bytes 0x80..0x9F (€, „, “, ‚, …). Bytes 0xA0..0xFF equal
/// their Latin-1 code points. Unassigned bytes map to the C1 control point.
const cp1252_80_9f = [32]u21{
    0x20AC, 0x0081, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,
    0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x008D, 0x017D, 0x008F,
    0x0090, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
    0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x009D, 0x017E, 0x0178,
};

pub const Record = struct {
    /// 1-based line the record starts on.
    line: u32,
    cells: []const []const u8,

    /// Cell at `index`, or "" if the row is shorter.
    pub fn cell(self: Record, index: usize) []const u8 {
        return if (index < self.cells.len) self.cells[index] else "";
    }
};

/// `;` if the first line has more semicolons than commas (outside quotes),
/// otherwise `,`.
pub fn detectSeparator(text: []const u8) u8 {
    var commas: usize = 0;
    var semicolons: usize = 0;
    var in_quotes = false;
    for (text) |c| switch (c) {
        '"' => in_quotes = !in_quotes,
        ',' => if (!in_quotes) {
            commas += 1;
        },
        ';' => if (!in_quotes) {
            semicolons += 1;
        },
        '\n', '\r' => if (!in_quotes) break,
        else => {},
    };
    return if (semicolons > commas) ';' else ',';
}

pub const Tokenizer = struct {
    text: []const u8,
    separator: u8,
    pos: usize = 0,
    line: u32 = 1,

    pub fn init(text: []const u8) Tokenizer {
        return .{ .text = text, .separator = detectSeparator(text) };
    }

    /// Next non-blank record, or null at the end of the text.
    pub fn next(self: *Tokenizer, arena: Allocator, diag: *Diagnostic) Error!?Record {
        while (self.pos < self.text.len) {
            const start_line = self.line;
            var cells: std.ArrayList([]const u8) = .empty;
            while (true) {
                try cells.append(arena, try self.readCell(arena, diag));
                if (self.pos >= self.text.len) break;
                if (self.text[self.pos] == self.separator) {
                    self.pos += 1;
                    continue;
                }
                self.skipLineBreak();
                break;
            }
            if (allBlank(cells.items)) continue;
            return .{ .line = start_line, .cells = try cells.toOwnedSlice(arena) };
        }
        return null;
    }

    /// Reads one cell and stops at the separator, a line break or the end.
    fn readCell(self: *Tokenizer, arena: Allocator, diag: *Diagnostic) Error![]const u8 {
        self.skipBlanks();
        if (self.pos >= self.text.len or self.text[self.pos] != '"') {
            const start = self.pos;
            while (self.pos < self.text.len and !self.atCellEnd()) self.pos += 1;
            return std.mem.trim(u8, self.text[start..self.pos], " \t");
        }

        // Quoted cell. Kept exactly as written, without trimming.
        self.pos += 1;
        var value: std.ArrayList(u8) = .empty;
        while (true) {
            if (self.pos >= self.text.len) {
                return fail(diag, .{ .problem = .unterminated_quote, .line = self.line });
            }
            const c = self.text[self.pos];
            if (c == '"') {
                if (self.pos + 1 < self.text.len and self.text[self.pos + 1] == '"') {
                    try value.append(arena, '"');
                    self.pos += 2;
                    continue;
                }
                self.pos += 1;
                break;
            }
            if (c == '\n' or c == '\r') {
                return fail(diag, .{ .problem = .line_break_in_quoted_cell, .line = self.line, .value = value.items });
            }
            try value.append(arena, c);
            self.pos += 1;
        }
        self.skipBlanks();
        if (self.pos < self.text.len and !self.atCellEnd()) {
            return fail(diag, .{ .problem = .text_after_closing_quote, .line = self.line, .value = value.items });
        }
        return value.toOwnedSlice(arena);
    }

    fn atCellEnd(self: Tokenizer) bool {
        const c = self.text[self.pos];
        return c == self.separator or c == '\n' or c == '\r';
    }

    fn skipBlanks(self: *Tokenizer) void {
        while (self.pos < self.text.len and (self.text[self.pos] == ' ' or self.text[self.pos] == '\t')) {
            self.pos += 1;
        }
    }

    /// Consumes "\r\n", "\n" or "\r".
    fn skipLineBreak(self: *Tokenizer) void {
        if (self.text[self.pos] == '\r') self.pos += 1;
        if (self.pos < self.text.len and self.text[self.pos] == '\n') self.pos += 1;
        self.line += 1;
    }
};

fn allBlank(cells: []const []const u8) bool {
    for (cells) |c| if (c.len != 0) return false;
    return true;
}

fn isBlank(cell: []const u8) bool {
    return std.mem.trim(u8, cell, " \t").len == 0;
}

/// A sum row like "Gesamt", "Summe: 42" or "Total beds": its first filled
/// cell starts with such a word. It is neither a person nor a room.
fn isTotalRow(cells: []const []const u8) bool {
    const words = [_][]const u8{ "gesamt", "insgesamt", "summe", "gesamtsumme", "gesamtzahl", "total", "totals", "sum" };
    for (cells) |raw| {
        const cell = std.mem.trim(u8, raw, " \t");
        if (cell.len == 0) continue;
        for (words) |word| {
            if (cell.len < word.len or !std.ascii.eqlIgnoreCase(cell[0..word.len], word)) continue;
            // "Gesamt", "Gesamt: 42", "Summe Betten", but not "Gesamtschule".
            if (cell.len == word.len) return true;
            const next = cell[word.len];
            if (!std.ascii.isAlphabetic(next) and next < 0x80) return true;
        }
        return false;
    }
    return false;
}

pub const PeopleColumn = enum {
    name,
    sex,
    role,
    group,
    /// Optional: names (or line numbers) of people from the same group this
    /// person would like to share a room with, separated by commas.
    wishes,

    pub const aliases = [_]Alias(PeopleColumn){
        .{ "zimmerwunsch", .wishes },
        .{ "zimmerwünsche", .wishes },
        .{ "zimmer mit", .wishes },
        .{ "wunsch", .wishes },
        .{ "wünsche", .wishes },
        .{ "room with", .wishes },
        .{ "together with", .wishes },
        .{ "room wish", .wishes },
        .{ "room wishes", .wishes },
        .{ "name", .name },
        .{ "sex", .sex },
        .{ "gender", .sex },
        .{ "geschlecht", .sex },
        .{ "role", .role },
        .{ "rolle", .role },
        .{ "funktion", .role },
        .{ "group", .group },
        .{ "gruppe", .group },
        .{ "kleingruppe", .group },
    };
    pub const required = [_]PeopleColumn{ .name, .sex, .role, .group };
};

pub const RoomColumn = enum {
    room,
    capacity,
    reserved,

    pub const aliases = [_]Alias(RoomColumn){
        .{ "room", .room },
        .{ "zimmer", .room },
        .{ "raum", .room },
        .{ "capacity", .capacity },
        .{ "beds", .capacity },
        .{ "kapazität", .capacity },
        .{ "betten", .capacity },
        .{ "plätze", .capacity },
        .{ "reserved", .reserved },
        .{ "reserved for", .reserved },
        .{ "reserviert", .reserved },
        .{ "reserviert für", .reserved },
    };
    pub const required = [_]RoomColumn{ .room, .capacity };
};

/// Where each known column sits in the file, plus the header row itself.
fn Header(comptime Column: type) type {
    return struct {
        const Self = @This();

        record: Record,
        positions: std.enums.EnumArray(Column, ?usize),

        fn read(tokens: *Source, arena: Allocator, diag: *Diagnostic) Error!Self {
            const record = try tokens.next(arena, diag) orelse
                return fail(diag, .{ .problem = .missing_header, .line = tokens.line() });

            var positions: std.enums.EnumArray(Column, ?usize) = .initFill(null);
            for (record.cells, 0..) |text, index| {
                const column = model.parseAlias(Column, &Column.aliases, text) orelse continue;
                if (positions.get(column) != null) {
                    return fail(diag, .{ .problem = .duplicate_column, .line = record.line, .column = text });
                }
                positions.set(column, index);
            }
            for (Column.required) |column| {
                if (positions.get(column) == null) {
                    return fail(diag, .{ .problem = .missing_column, .line = record.line, .column = @tagName(column) });
                }
            }
            return .{ .record = record, .positions = positions };
        }

        /// The row's cell for `column`; "" if the column is absent or the
        /// row is short.
        fn get(self: Self, row: Record, column: Column) []const u8 {
            const index = self.positions.get(column) orelse return "";
            return row.cell(index);
        }

        /// The column's header text, for diagnostics.
        fn name(self: Self, column: Column) []const u8 {
            const index = self.positions.get(column) orelse return @tagName(column);
            return self.record.cells[index];
        }

        /// Rejects rows with non-empty cells beyond the header's width.
        /// Short rows are checked per column: see `require`.
        fn checkWidth(self: Self, row: Record, diag: *Diagnostic) error{InvalidCsv}!void {
            if (row.cells.len <= self.record.cells.len) return;
            for (row.cells[self.record.cells.len..]) |extra| {
                if (extra.len != 0) {
                    return fail(diag, .{ .problem = .too_many_cells, .line = row.line, .value = extra });
                }
            }
        }

        /// The cell for `column`, which must be present and not blank.
        /// A row may end early only where the remaining columns are optional
        /// or ignored (age, allergies, ...); those read as "".
        fn require(self: Self, row: Record, column: Column, diag: *Diagnostic) error{InvalidCsv}![]const u8 {
            const index = self.positions.get(column).?; // required columns are always mapped
            if (index >= row.cells.len) return fail(diag, .{
                .problem = .too_few_cells,
                .line = row.line,
                .column = self.name(column),
                .expected_cells = @intCast(index + 1),
                .found_cells = @intCast(row.cells.len),
            });
            const value = row.cells[index];
            if (value.len == 0) {
                return fail(diag, .{ .problem = .blank_value, .line = row.line, .column = self.name(column) });
            }
            return value;
        }
    };
}

pub const LineEnding = enum {
    crlf,
    lf,

    fn detect(text: []const u8) LineEnding {
        const i = std.mem.indexOfScalar(u8, text, '\n') orelse return .crlf; // Windows default
        return if (i > 0 and text[i - 1] == '\r') .crlf else .lf;
    }

    fn bytes(self: LineEnding) []const u8 {
        return switch (self) {
            .crlf => "\r\n",
            .lf => "\n",
        };
    }
};

pub const Language = enum { german, english };

/// Which language a header row is written in, judged by the known column
/// names it uses; null if undecided (e.g. only "Name").
pub fn headerLanguage(cells: []const []const u8) ?Language {
    const german = [_][]const u8{ "geschlecht", "rolle", "funktion", "gruppe", "kleingruppe", "zimmer", "raum", "kapazität", "betten", "plätze", "reserviert", "reserviert für" };
    const english = [_][]const u8{ "sex", "gender", "role", "group", "room", "capacity", "beds", "reserved", "reserved for" };
    var score: i32 = 0;
    for (cells) |cell| {
        for (german) |word| score += @intFromBool(model.eqlIgnoreCase(cell, word));
        for (english) |word| score -= @intFromBool(model.eqlIgnoreCase(cell, word));
    }
    if (score > 0) return .german;
    if (score < 0) return .english;
    return null;
}

pub const FileKind = enum { csv, xlsx };

/// Where the records of a file come from: CSV text or an Excel sheet.
/// Blank rows are skipped either way.
const Source = union(enum) {
    csv: Tokenizer,
    sheet: struct { rows: []const xlsx.Row, index: usize = 0 },

    /// Detects the file type from its content and opens it.
    fn open(arena: Allocator, bytes: []const u8, diag: *Diagnostic) Error!struct { Source, Format } {
        if (xlsx.isOldXls(bytes)) return fail(diag, .{ .problem = .old_xls });
        if (xlsx.isZip(bytes)) {
            if (xlsx.isOds(arena, bytes)) return fail(diag, .{ .problem = .ods_file });
            const rows = xlsx.readFirstSheet(arena, bytes) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Unreadable => return fail(diag, .{ .problem = .xlsx_unreadable }),
            };
            return .{ .{ .sheet = .{ .rows = rows } }, .{ .kind = .xlsx, .header = &.{}, .key_column = "" } };
        }
        const text, const encoding = try decodeDetect(arena, bytes);
        const tokens: Tokenizer = .init(text);
        return .{ .{ .csv = tokens }, .{
            .separator = tokens.separator,
            .encoding = encoding,
            .line_ending = .detect(text),
            .header = &.{},
            .key_column = "",
        } };
    }

    fn next(self: *Source, arena: Allocator, diag: *Diagnostic) Error!?Record {
        switch (self.*) {
            .csv => |*tokens| return tokens.next(arena, diag),
            .sheet => |*sheet| {
                while (sheet.index < sheet.rows.len) {
                    const row = sheet.rows[sheet.index];
                    sheet.index += 1;
                    if (allBlank(row.cells)) continue;
                    return .{ .line = row.line, .cells = row.cells };
                }
                return null;
            },
        }
    }

    /// Line to report when the file has no header at all.
    fn line(self: Source) u32 {
        return switch (self) {
            .csv => |tokens| tokens.line,
            .sheet => 1,
        };
    }
};

/// How a file was written, so output can be written the same way.
pub const Format = struct {
    kind: FileKind = .csv,
    /// CSV only.
    separator: u8 = ',',
    encoding: Encoding = .utf8,
    line_ending: LineEnding = .crlf,
    /// Header cells as written in the file.
    header: []const []const u8,
    /// Header text of the file's main column (people: name, rooms: room).
    key_column: []const u8,
};

/// Something worth checking that does not stop the assignment.
pub const Warning = struct {
    kind: enum {
        /// The row is identical to an earlier one in every cell: probably
        /// the same person entered twice (who would get two beds).
        identical_row,
        /// A room wish names nobody in the list (`value` = what was written).
        wish_unknown,
        /// A room wish names several people (`value`); add the line number.
        wish_ambiguous,
        /// A room wish names someone from another group, or of the other sex
        /// or role (`first_line` = that person); wishes only work within a group.
        wish_other_group,
        /// A sum row ("Gesamt", "Total", ...); it was skipped.
        total_row,
        /// A row without a name (people) or room name (rooms), such as a
        /// sum row without a label; it was skipped.
        unnamed_row,
    },
    /// The file the line is in.
    file: enum { people, rooms } = .people,
    /// Line of the row the notice is about (for wishes: the wisher).
    line: u32,
    /// The other line involved, or 0.
    first_line: u32 = 0,
    value: []const u8 = "",

    pub fn isAboutWishes(self: Warning) bool {
        return switch (self.kind) {
            .wish_unknown, .wish_ambiguous, .wish_other_group => true,
            .identical_row, .total_row, .unnamed_row => false,
        };
    }
};

pub const PeopleFile = struct {
    people: []model.Person,
    format: Format,
    warnings: []const Warning,
    /// Room wishes from the optional wish column (empty without it).
    wishes: []const model.Wish,
};

/// Parses the raw bytes of people.csv (any supported encoding). Group names
/// are interned into `groups`, ignoring case.
pub fn parsePeople(
    arena: Allocator,
    bytes: []const u8,
    groups: *model.NamePool(model.GroupId),
    diag: *Diagnostic,
) Error![]model.Person {
    return (try parsePeopleFile(arena, bytes, groups, diag)).people;
}

/// Like `parsePeople`, but also returns the file's format and warnings.
/// Every person keeps their line number (their identity: names may repeat)
/// and their original row (`Person.row`) for writing the output.
pub fn parsePeopleFile(
    arena: Allocator,
    bytes: []const u8,
    groups: *model.NamePool(model.GroupId),
    diag: *Diagnostic,
) Error!PeopleFile {
    var tokens, var format = try Source.open(arena, bytes, diag);
    const header: Header(PeopleColumn) = try .read(&tokens, arena, diag);
    format.header = header.record.cells;
    format.key_column = header.name(.name);

    var people: std.ArrayList(model.Person) = .empty;
    var warnings: std.ArrayList(Warning) = .empty;
    var seen_rows: std.StringHashMapUnmanaged(u32) = .empty; // row content -> first line
    var wish_texts: std.ArrayList([]const u8) = .empty; // per person

    while (try tokens.next(arena, diag)) |row| {
        if (isTotalRow(row.cells)) {
            try warnings.append(arena, .{ .kind = .total_row, .line = row.line });
            continue;
        }
        if (isBlank(header.get(row, .name))) {
            try warnings.append(arena, .{ .kind = .unnamed_row, .line = row.line });
            continue;
        }
        try header.checkWidth(row, diag);
        const name = try header.require(row, .name, diag);
        const sex_text = try header.require(row, .sex, diag);
        const role_text = try header.require(row, .role, diag);
        const group_name = try header.require(row, .group, diag);

        const sex = model.Sex.parse(sex_text) orelse return fail(diag, .{
            .problem = .unknown_sex,
            .line = row.line,
            .column = header.name(.sex),
            .value = sex_text,
        });
        const role = model.Role.parse(role_text) orelse return fail(diag, .{
            .problem = .unknown_role,
            .line = row.line,
            .column = header.name(.role),
            .value = role_text,
        });

        // Same name is fine (two people can share one); the same row in
        // every cell is most likely a person entered twice.
        const entry = try seen_rows.getOrPut(arena, try rowKey(arena, row.cells));
        if (entry.found_existing) {
            try warnings.append(arena, .{ .kind = .identical_row, .line = row.line, .first_line = entry.value_ptr.* });
        } else {
            entry.value_ptr.* = row.line;
        }

        const group = groups.intern(arena, group_name) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooManyNames => return fail(diag, .{
                .problem = .too_many_groups,
                .line = row.line,
                .column = header.name(.group),
                .value = group_name,
            }),
        };

        try people.append(arena, .{ .name = name, .line = row.line, .sex = sex, .role = role, .group = group, .row = row.cells });
        try wish_texts.append(arena, header.get(row, .wishes));
    }
    const wishes = try resolveWishes(arena, people.items, wish_texts.items, &warnings);
    return .{ .people = try people.toOwnedSlice(arena), .format = format, .warnings = warnings.items, .wishes = wishes };
}

/// Turns the wish column's texts into wishes. Each text lists people,
/// separated by `,` `;` or `/`, by name ("Lea Weber"), by line number
/// ("7"), or both ("Anna Müller (Zeile 7)"). Names containing a comma
/// ("Hoffmann, Lena") are recognised by trying two parts together. Problems
/// become warnings; such wishes are ignored.
fn resolveWishes(
    arena: Allocator,
    people: []const model.Person,
    texts: []const []const u8,
    warnings: *std.ArrayList(Warning),
) Allocator.Error![]const model.Wish {
    var wishes: std.ArrayList(model.Wish) = .empty;
    for (people, texts, 0..) |wisher, text, from_index| {
        if (text.len == 0) continue;
        const from: model.PersonIndex = @enumFromInt(from_index);

        var tokens: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeAny(u8, text, ",;/");
        while (it.next()) |raw| {
            const token = std.mem.trim(u8, raw, " \t");
            if (token.len > 0) try tokens.append(arena, token);
        }

        var i: usize = 0;
        while (i < tokens.items.len) {
            var token = tokens.items[i];
            var used: usize = 1;
            var match = findPerson(people, wisher, token);
            if (match == .none and i + 1 < tokens.items.len) {
                // "Hoffmann, Lena": the comma was part of the name.
                const joined = try std.fmt.allocPrint(arena, "{s}, {s}", .{ token, tokens.items[i + 1] });
                const second = findPerson(people, wisher, joined);
                if (second != .none) {
                    match = second;
                    token = joined;
                    used = 2;
                }
            }
            i += used;

            switch (match) {
                .none => try warnings.append(arena, .{ .kind = .wish_unknown, .line = wisher.line, .value = token }),
                .ambiguous => try warnings.append(arena, .{ .kind = .wish_ambiguous, .line = wisher.line, .value = token }),
                .person => |to| {
                    const other = people[@intFromEnum(to)];
                    if (to == from) continue; // a wish for oneself is always fulfilled
                    if (other.group != wisher.group or !other.class().eql(wisher.class())) {
                        try warnings.append(arena, .{ .kind = .wish_other_group, .line = wisher.line, .first_line = other.line, .value = token });
                        continue;
                    }
                    const wish: model.Wish = .{ .from = from, .to = to };
                    for (wishes.items) |existing| {
                        if (std.meta.eql(existing, wish)) break;
                    } else try wishes.append(arena, wish);
                },
            }
        }
    }
    return wishes.items;
}

const PersonMatch = union(enum) { none, ambiguous, person: model.PersonIndex };

/// The person `token` refers to: "7", "Name (Zeile 7)" / "(line 7)" / "(7)"
/// by line, otherwise by name (ignoring case). Of several people with the
/// same name, one in the wisher's group and class wins if it is the only one.
fn findPerson(people: []const model.Person, wisher: model.Person, token: []const u8) PersonMatch {
    if (lineReference(token)) |line| {
        for (people, 0..) |p, i| {
            if (p.line == line) return .{ .person = @enumFromInt(i) };
        }
        return .none;
    }
    var found: ?usize = null;
    var count: usize = 0;
    var in_group: ?usize = null;
    var in_group_count: usize = 0;
    for (people, 0..) |p, i| {
        if (!model.eqlIgnoreCase(p.name, token)) continue;
        found = i;
        count += 1;
        if (p.group == wisher.group and p.class().eql(wisher.class())) {
            in_group = i;
            in_group_count += 1;
        }
    }
    if (count == 0) return .none;
    if (count == 1) return .{ .person = @enumFromInt(found.?) };
    if (in_group_count == 1) return .{ .person = @enumFromInt(in_group.?) };
    return .ambiguous;
}

/// A line number in a wish: "7", or a trailing "(Zeile 7)", "(line 7)",
/// "(Z. 7)" or "(7)".
fn lineReference(token: []const u8) ?u32 {
    if (std.fmt.parseInt(u32, token, 10)) |n| return n else |_| {}
    if (token.len < 3 or token[token.len - 1] != ')') return null;
    const open = std.mem.lastIndexOfScalar(u8, token, '(') orelse return null;
    var inner = std.mem.trim(u8, token[open + 1 .. token.len - 1], " \t");
    for ([_][]const u8{ "zeile", "line", "z." }) |prefix| {
        if (inner.len > prefix.len and model.eqlIgnoreCase(inner[0..prefix.len], prefix)) {
            inner = std.mem.trim(u8, inner[prefix.len..], " \t");
            break;
        }
    }
    return std.fmt.parseInt(u32, inner, 10) catch null;
}

/// All cells joined, ignoring empty cells at the end (so "A;m" and "A;m;"
/// compare equal).
fn rowKey(arena: Allocator, cells: []const []const u8) Allocator.Error![]const u8 {
    var n = cells.len;
    while (n > 0 and cells[n - 1].len == 0) n -= 1;
    return std.mem.join(arena, "\x00", cells[0..n]);
}

/// Parses the raw bytes of rooms.csv (any supported encoding). The
/// reservation column is optional.
pub fn parseRooms(arena: Allocator, bytes: []const u8, diag: *Diagnostic) Error![]model.Room {
    return (try parseRoomsFile(arena, bytes, diag)).rooms;
}

pub const RoomsFile = struct {
    rooms: []model.Room,
    format: Format,
    warnings: []const Warning,
};

/// Like `parseRooms`, but also returns the file's format and warnings.
pub fn parseRoomsFile(arena: Allocator, bytes: []const u8, diag: *Diagnostic) Error!RoomsFile {
    var tokens, var format = try Source.open(arena, bytes, diag);
    const header: Header(RoomColumn) = try .read(&tokens, arena, diag);
    format.header = header.record.cells;
    format.key_column = header.name(.room);

    var rooms: std.ArrayList(model.Room) = .empty;
    var warnings: std.ArrayList(Warning) = .empty;
    var seen: std.StringHashMapUnmanaged(u32) = .empty; // room id -> first line

    while (try tokens.next(arena, diag)) |row| {
        if (isTotalRow(row.cells)) {
            try warnings.append(arena, .{ .kind = .total_row, .file = .rooms, .line = row.line });
            continue;
        }
        if (isBlank(header.get(row, .room))) {
            try warnings.append(arena, .{ .kind = .unnamed_row, .file = .rooms, .line = row.line });
            continue;
        }
        try header.checkWidth(row, diag);
        const id = try header.require(row, .room, diag);
        const capacity_text = try header.require(row, .capacity, diag);

        const capacity = parseCapacity(capacity_text) orelse return fail(diag, .{
            .problem = .invalid_capacity,
            .line = row.line,
            .column = header.name(.capacity),
            .value = capacity_text,
        });

        // Rooms can only be reserved for staff.
        const reserved_text = header.get(row, .reserved);
        const reserved_for: ?model.Role = if (reserved_text.len == 0)
            null
        else if (model.Role.parse(reserved_text) == .staff)
            .staff
        else
            return fail(diag, .{
                .problem = .unknown_reservation,
                .line = row.line,
                .column = header.name(.reserved),
                .value = reserved_text,
            });

        const entry = try seen.getOrPut(arena, id);
        if (entry.found_existing) return fail(diag, .{
            .problem = .duplicate_room,
            .line = row.line,
            .first_line = entry.value_ptr.*,
            .column = header.name(.room),
            .value = id,
        });
        entry.value_ptr.* = row.line;

        try rooms.append(arena, .{ .id = id, .capacity = capacity, .reserved_for = reserved_for });
    }
    return .{ .rooms = try rooms.toOwnedSlice(arena), .format = format, .warnings = warnings.items };
}

/// The people file with a room column, sorted by room (in rooms.csv order,
/// then input order), written in the people file's format: an Excel file
/// for Excel input; for CSV the same encoding, separator and line endings.
/// Headers and cell texts are kept. The room column is named like the rooms
/// file's room column. If the people file already has a column of that name
/// (e.g. a previous result), it is overwritten instead of added.
pub fn writeAssignments(
    arena: Allocator,
    camp: model.Camp,
    assignment: model.Assignment,
    people_format: Format,
    room_column: []const u8,
) Allocator.Error![]const u8 {
    const table = try assignmentTable(arena, camp, assignment, people_format, room_column);
    if (people_format.kind == .xlsx) {
        const sheet_name = if (headerLanguage(people_format.header) == .german) "Zimmerzuteilung" else "Room assignment";
        return xlsx.write(arena, sheet_name, table.header, table.rows);
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    const newline = people_format.line_ending.bytes();
    writeRow(w, table.header, people_format.separator) catch return error.OutOfMemory;
    w.writeAll(newline) catch return error.OutOfMemory;
    for (table.rows) |row| {
        writeRow(w, row, people_format.separator) catch return error.OutOfMemory;
        w.writeAll(newline) catch return error.OutOfMemory;
    }
    return encode(arena, out.written(), people_format.encoding);
}

/// The output as a table of UTF-8 cells: what `writeAssignments` writes and
/// what the GUI shows.
pub const Table = struct {
    header: []const []const u8,
    rows: []const []const []const u8,
    /// Per row: the person's line in people.csv (for the GUI; not written
    /// to the CSV output).
    lines: []const u32,
};

pub fn assignmentTable(
    arena: Allocator,
    camp: model.Camp,
    assignment: model.Assignment,
    people_format: Format,
    room_column: []const u8,
) Allocator.Error!Table {
    const width = people_format.header.len;
    const existing: ?usize = for (people_format.header, 0..) |name, i| {
        if (model.eqlIgnoreCase(name, room_column)) break i;
    } else null;
    const extra: usize = @intFromBool(existing == null);

    const header = try arena.alloc([]const u8, width + extra);
    if (extra == 1) header[0] = room_column;
    @memcpy(header[extra..], people_format.header);

    const rows = try arena.alloc([]const []const u8, camp.people.len);
    const lines = try arena.alloc(u32, camp.people.len);
    var n: usize = 0;
    for (camp.rooms, 0..) |room, r| {
        for (camp.people, assignment.room_of) |p, room_index| {
            if (@intFromEnum(room_index) != r) continue;
            const cells = try arena.alloc([]const u8, width + extra);
            if (extra == 1) cells[0] = room.id;
            for (0..width) |i| {
                cells[extra + i] = if (existing == i) room.id else if (i < p.row.len) p.row[i] else "";
            }
            rows[n] = cells;
            lines[n] = p.line;
            n += 1;
        }
    }
    return .{ .header = header, .rows = rows[0..n], .lines = lines[0..n] };
}

fn writeRow(w: *std.Io.Writer, cells: []const []const u8, sep: u8) std.Io.Writer.Error!void {
    for (cells, 0..) |text, i| {
        if (i > 0) try w.writeByte(sep);
        try writeCell(w, text, sep);
    }
}

/// Quotes a cell the way Excel does when it contains the separator or a
/// quote (or would lose leading/trailing spaces).
fn writeCell(w: *std.Io.Writer, text: []const u8, sep: u8) std.Io.Writer.Error!void {
    const needs_quotes = std.mem.indexOfAny(u8, text, &.{ sep, '"', '\n', '\r' }) != null or
        (text.len > 0 and (text[0] == ' ' or text[text.len - 1] == ' '));
    if (!needs_quotes) return w.writeAll(text);
    try w.writeByte('"');
    for (text) |c| {
        if (c == '"') try w.writeByte('"');
        try w.writeByte(c);
    }
    try w.writeByte('"');
}

/// A whole number 1..65535: digits, optionally followed by `,` or `.` and
/// only zeros ("6", "6,0", "6.00"), as Excel writes numbers formatted with
/// decimals. No signs, spaces or thousands separators.
fn parseCapacity(text: []const u8) ?u16 {
    const point = std.mem.indexOfAny(u8, text, ",.") orelse text.len;
    const whole = text[0..point];
    if (point < text.len) {
        const fraction = text[point + 1 ..];
        if (fraction.len == 0) return null;
        for (fraction) |c| if (c != '0') return null;
    }

    if (whole.len == 0) return null;
    var value: u32 = 0;
    for (whole) |c| {
        if (c < '0' or c > '9') return null;
        value = value * 10 + (c - '0');
        if (value > std.math.maxInt(u16)) return null;
    }
    if (value == 0) return null;
    return @intCast(value);
}

const testing = std.testing;

fn testArena() std.heap.ArenaAllocator {
    return .init(testing.allocator);
}

test "decode strips the UTF-8 BOM and keeps valid UTF-8 as is" {
    var arena = testArena();
    defer arena.deinit();
    const text = "Jürgen";
    try testing.expectEqualStrings(text, try decode(arena.allocator(), "\xEF\xBB\xBF" ++ text));
    try testing.expectEqual(text.ptr, (try decode(arena.allocator(), text)).ptr);
}

test "decode reads non-UTF-8 input as Windows-1252" {
    var arena = testArena();
    defer arena.deinit();
    // "Jürgen Größe €" as saved by German Excel's plain "CSV".
    const cp1252 = "J\xFCrgen Gr\xF6\xDFe \x80";
    try testing.expectEqualStrings("Jürgen Größe €", try decode(arena.allocator(), cp1252));
}

test "detectSeparator picks the separator from the header line" {
    try testing.expectEqual(@as(u8, ','), detectSeparator("name,sex,role,group\na;b;c;d;e"));
    try testing.expectEqual(@as(u8, ';'), detectSeparator("Name;Geschlecht;Rolle;Gruppe\n"));
    try testing.expectEqual(@as(u8, ';'), detectSeparator("\"a,b,c\";Geschlecht\n"));
    try testing.expectEqual(@as(u8, ','), detectSeparator("name"));
}

fn expectRecord(expected_line: u32, expected: []const []const u8, actual: ?Record) !void {
    const record = actual orelse return error.TestExpectedRecord;
    try testing.expectEqual(expected_line, record.line);
    try testing.expectEqual(expected.len, record.cells.len);
    for (expected, record.cells) |e, a| try testing.expectEqualStrings(e, a);
}

test "Tokenizer handles quotes, CRLF, trimming and blank rows" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    var diag: Diagnostic = .{};

    const text =
        "a;b;c\r\n" ++
        "\r\n" ++
        ";;\r\n" ++
        " x ;\"M\xC3\xBCller; Hans\";\"say \"\"hi\"\"\"\r\n" ++
        "last;;";
    var tokens: Tokenizer = .init(text);
    try expectRecord(1, &.{ "a", "b", "c" }, try tokens.next(a, &diag));
    try expectRecord(4, &.{ "x", "Müller; Hans", "say \"hi\"" }, try tokens.next(a, &diag));
    try expectRecord(5, &.{ "last", "", "" }, try tokens.next(a, &diag));
    try testing.expectEqual(@as(?Record, null), try tokens.next(a, &diag));
}

test "Tokenizer reports broken quoting with line numbers" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    var diag: Diagnostic = .{};

    var unterminated: Tokenizer = .init("a,b\nx,\"open");
    _ = try unterminated.next(a, &diag);
    try testing.expectError(error.InvalidCsv, unterminated.next(a, &diag));
    try testing.expectEqual(Problem.unterminated_quote, diag.problem);
    try testing.expectEqual(@as(u32, 2), diag.line);

    var trailing: Tokenizer = .init("\"a\"b,c");
    try testing.expectError(error.InvalidCsv, trailing.next(a, &diag));
    try testing.expectEqual(Problem.text_after_closing_quote, diag.problem);

    var multiline: Tokenizer = .init("\"a\nb\",c");
    try testing.expectError(error.InvalidCsv, multiline.next(a, &diag));
    try testing.expectEqual(Problem.line_break_in_quoted_cell, diag.problem);
}

test "column aliases are unambiguous" {
    inline for (.{ PeopleColumn, RoomColumn }) |T| {
        for (T.aliases, 0..) |x, i| {
            for (T.aliases[i + 1 ..]) |y| try testing.expect(!model.eqlIgnoreCase(x[0], y[0]));
        }
    }
}

test "parsePeople reads an English comma file" {
    var arena = testArena();
    defer arena.deinit();
    var groups: model.NamePool(model.GroupId) = .empty;
    var diag: Diagnostic = .{};

    const people = try parsePeople(arena.allocator(),
        \\name,sex,role,group
        \\Alice Smith,female,participant,Blue
        \\Bob Jones,male,staff,Blue
        \\"Doe, Jane",f,participant,Red
    , &groups, &diag);

    try testing.expectEqual(@as(usize, 3), people.len);
    try testing.expectEqualStrings("Doe, Jane", people[2].name);
    try testing.expectEqual(model.Sex.male, people[1].sex);
    try testing.expectEqual(model.Role.staff, people[1].role);
    try testing.expectEqual(people[0].group, people[1].group);
    try testing.expectEqualStrings("Red", groups.name(people[2].group));
}

test "parsePeople reads a German semicolon file with reordered and extra columns" {
    var arena = testArena();
    defer arena.deinit();
    var groups: model.NamePool(model.GroupId) = .empty;
    var diag: Diagnostic = .{};

    const people = try parsePeople(arena.allocator(),
        "\xEF\xBB\xBFGruppe;Name;Alter;GESCHLECHT;Rolle\r\n" ++
            "Löwen;Jürgen Müller;12;m;TN\r\n" ++
            "Löwen;Anna Schmidt;34;W;Mitarbeiterin\r\n" ++

            ";;;;\r\n",
        &groups,
        &diag,
    );

    try testing.expectEqual(@as(usize, 2), people.len);
    try testing.expectEqualStrings("Jürgen Müller", people[0].name);
    try testing.expectEqual(model.Sex.female, people[1].sex);
    try testing.expectEqual(model.Role.staff, people[1].role);
    try testing.expectEqualStrings("Löwen", groups.name(people[0].group));
}

fn expectPeopleError(text: []const u8, problem: Problem, line: u32) !Diagnostic {
    var arena = testArena();
    defer arena.deinit();
    var groups: model.NamePool(model.GroupId) = .empty;
    var diag: Diagnostic = .{};
    try testing.expectError(error.InvalidCsv, parsePeople(arena.allocator(), text, &groups, &diag));
    try testing.expectEqual(problem, diag.problem);
    try testing.expectEqual(line, diag.line);
    return diag;
}

test "parsePeople rejects bad input with line numbers" {
    _ = try expectPeopleError("", .missing_header, 1);
    const missing = try expectPeopleError("Name;Geschlecht;Rolle\nA;m;TN", .missing_column, 1);
    try testing.expectEqualStrings("group", missing.column);
    _ = try expectPeopleError("name,sex,name,role,group", .duplicate_column, 1);
    _ = try expectPeopleError("name,sex,role,group\nA,m,TN,", .blank_value, 2);
    _ = try expectPeopleError("name,sex,role,group\nA,m,TN,Blue,extra", .too_many_cells, 2);
    const short = try expectPeopleError("Name;Geschlecht;Rolle;Gruppe;Alter\nA;m;Blau", .too_few_cells, 2);
    try testing.expectEqualStrings("Gruppe", short.column);
    try testing.expectEqual(@as(u32, 4), short.expected_cells);
    try testing.expectEqual(@as(u32, 3), short.found_cells);
    _ = try expectPeopleError("name,sex,role,group\nA,m,Gast,Blue", .unknown_role, 2);
    const sex = try expectPeopleError("Name;Geschlecht;Rolle;Gruppe\n\nA;x;TN;Blau", .unknown_sex, 3);
    try testing.expectEqualStrings("Geschlecht", sex.column);
    try testing.expectEqualStrings("x", sex.value);
}

test "room wishes: names, names with commas, line numbers and problems" {
    var arena = testArena();
    defer arena.deinit();
    var groups: model.NamePool(model.GroupId) = .empty;
    var diag: Diagnostic = .{};

    const file = try parsePeopleFile(arena.allocator(),
        "Name;Geschlecht;Rolle;Gruppe;Zimmerwunsch\n" ++
            "Lea Weber;w;TN;Adler;\"Hoffmann, Lena, marie fischer\"\n" ++ // line 2: two wishes
            "\"Hoffmann, Lena\";w;TN;Adler;Lea Weber\n" ++ // line 3
            "Marie Fischer;w;TN;Adler;6\n" ++ // line 4: by line number
            "Anna Müller;w;TN;Löwen;Lea Weber\n" ++ // line 5: other group
            "Anna Müller;w;TN;Adler;Anna Müller / Niemand\n" ++ // line 6: self (ignored), unknown
            "Ben Koch;m;TN;Adler;Anna Müller\n" ++ // line 7: ambiguous (and other sex)
            "Pia Lang;w;TN;Adler;Anna Müller (Zeile 6), Lea Weber, Lea Weber\n", // line 8
        &groups,
        &diag,
    );
    const pi = struct {
        fn f(n: u32) model.PersonIndex {
            return @enumFromInt(n);
        }
    }.f;
    const expected = [_]model.Wish{
        .{ .from = pi(0), .to = pi(1) }, // Lea -> Hoffmann, Lena
        .{ .from = pi(0), .to = pi(2) }, // Lea -> Marie
        .{ .from = pi(1), .to = pi(0) }, // Lena -> Lea
        .{ .from = pi(2), .to = pi(4) }, // Marie -> line 6 (Anna in Adler)
        .{ .from = pi(6), .to = pi(4) }, // Pia -> Anna (Zeile 6)
        .{ .from = pi(6), .to = pi(0) }, // Pia -> Lea, once
    };
    try testing.expectEqualSlices(model.Wish, &expected, file.wishes);

    try testing.expectEqual(@as(usize, 3), file.warnings.len);
    try testing.expectEqual(Warning{ .kind = .wish_other_group, .line = 5, .first_line = 2, .value = file.warnings[0].value }, file.warnings[0]);
    try testing.expectEqualStrings("Niemand", file.warnings[1].value);
    try testing.expectEqual(@TypeOf(file.warnings[1].kind).wish_unknown, file.warnings[1].kind);
    try testing.expectEqual(@TypeOf(file.warnings[2].kind).wish_ambiguous, file.warnings[2].kind);
    try testing.expectEqual(@as(u32, 7), file.warnings[2].line);
}

test "without a wish column there are no wishes" {
    var arena = testArena();
    defer arena.deinit();
    var groups: model.NamePool(model.GroupId) = .empty;
    var diag: Diagnostic = .{};
    const file = try parsePeopleFile(arena.allocator(), "name,sex,role,group\nA,m,TN,X\nB,m,TN,X\n", &groups, &diag);
    try testing.expectEqual(@as(usize, 0), file.wishes.len);
    try testing.expectEqual(@as(usize, 0), file.warnings.len);
}

test "same names are allowed; identical rows give a warning, not an error" {
    var arena = testArena();
    defer arena.deinit();
    var groups: model.NamePool(model.GroupId) = .empty;
    var diag: Diagnostic = .{};

    const file = try parsePeopleFile(arena.allocator(),
        "Name;Geschlecht;Rolle;Gruppe;Alter\n" ++
            "Anna Müller;w;TN;Adler;12\n" ++ // line 2
            "Anna Müller;w;TN;Löwen;13\n" ++ // line 3: same name, another person
            "Ben;m;TN;Adler;12\n" ++ // line 4
            "Anna Müller;w;TN;Adler;12;\n", // line 5: same as line 2 (trailing empty cell)
        &groups,
        &diag,
    );
    try testing.expectEqual(@as(usize, 4), file.people.len);
    try testing.expectEqual(@as(u32, 2), file.people[0].line);
    try testing.expectEqual(@as(u32, 3), file.people[1].line);
    try testing.expectEqual(@as(usize, 1), file.warnings.len);
    try testing.expectEqual(@as(u32, 5), file.warnings[0].line);
    try testing.expectEqual(@as(u32, 2), file.warnings[0].first_line);
}

test "parseRooms reads files with and without the reservation column" {
    var arena = testArena();
    defer arena.deinit();
    var diag: Diagnostic = .{};

    const plain = try parseRooms(arena.allocator(), "room,capacity\nA1,6\nA2,4\n", &diag);
    try testing.expectEqual(@as(usize, 2), plain.len);
    try testing.expectEqual(@as(u16, 6), plain[0].capacity);
    try testing.expectEqual(@as(?model.Role, null), plain[0].reserved_for);

    const german = try parseRooms(arena.allocator(),
        "Zimmer;Betten;Reserviert für\n" ++
            "A1;6;\n" ++
            "B1;8;MA\n" ++
            "C1;2;Mitarbeiter\n",
        &diag,
    );
    try testing.expectEqual(@as(usize, 3), german.len);
    try testing.expectEqual(@as(?model.Role, null), german[0].reserved_for);
    try testing.expectEqual(@as(?model.Role, .staff), german[1].reserved_for);
    try testing.expectEqual(@as(?model.Role, .staff), german[2].reserved_for);
}

test "total rows are skipped with a warning" {
    var arena = testArena();
    defer arena.deinit();
    var groups: model.NamePool(model.GroupId) = .empty;
    var diag: Diagnostic = .{};

    const rooms = try parseRoomsFile(arena.allocator(),
        "Zimmer;Betten\n" ++
            "A1;6\n" ++
            "A2;4\n" ++
            "Gesamt;10\n", // line 4
        &diag,
    );
    try testing.expectEqual(@as(usize, 2), rooms.rooms.len);
    try testing.expectEqual(@as(usize, 1), rooms.warnings.len);
    try testing.expectEqual(Warning{ .kind = .total_row, .file = .rooms, .line = 4 }, rooms.warnings[0]);

    const people = try parsePeopleFile(arena.allocator(),
        "Nr.;Name;Geschlecht;Rolle;Gruppe\n" ++
            "1;Anna;w;TN;Adler\n" ++
            "2;Ben;m;TN;Adler\n" ++
            ";Summe: 2;;;\n", // line 4: the label is not in the first column
        &groups,
        &diag,
    );
    try testing.expectEqual(@as(usize, 2), people.people.len);
    try testing.expectEqual(@as(usize, 1), people.warnings.len);
    try testing.expectEqual(Warning{ .kind = .total_row, .line = 4 }, people.warnings[0]);
}

test "rows without a name or room name are skipped with a warning" {
    var arena = testArena();
    defer arena.deinit();
    var groups: model.NamePool(model.GroupId) = .empty;
    var diag: Diagnostic = .{};

    const rooms = try parseRoomsFile(arena.allocator(),
        "Zimmer;Betten\n" ++
            "A1;6\n" ++
            "A2;4\n" ++
            ";10\n", // line 4: =SUMME(...) without a label
        &diag,
    );
    try testing.expectEqual(@as(usize, 2), rooms.rooms.len);
    try testing.expectEqual(@as(usize, 1), rooms.warnings.len);
    try testing.expectEqual(Warning{ .kind = .unnamed_row, .file = .rooms, .line = 4 }, rooms.warnings[0]);

    const people = try parsePeopleFile(arena.allocator(),
        "Name;Geschlecht;Rolle;Gruppe\n" ++
            "Anna;w;TN;Adler\n" ++
            " ;w;TN;Adler\n" ++ // line 3: someone without a name
            ";2\n", // line 4: a count, and too short to be a person
        &groups,
        &diag,
    );
    try testing.expectEqual(@as(usize, 1), people.people.len);
    try testing.expectEqual(@as(usize, 2), people.warnings.len);
    try testing.expectEqual(Warning{ .kind = .unnamed_row, .line = 3 }, people.warnings[0]);
    try testing.expectEqual(Warning{ .kind = .unnamed_row, .line = 4 }, people.warnings[1]);
}

test "isTotalRow" {
    const yes = [_][]const u8{ "Gesamt", "gesamt:", "Insgesamt 42", " SUMME Betten", "Gesamtsumme", "Total", "Totals:", "Sum", "Gesamt=42" };
    for (yes) |cell| try testing.expect(isTotalRow(&.{cell}));
    const no = [_][]const u8{ "Gesamtschule", "Summer", "Totalausfall", "Summé", "Anna", "A1" };
    for (no) |cell| try testing.expect(!isTotalRow(&.{cell}));
    // Only the first filled cell counts: a group or room called "Total" is fine.
    try testing.expect(!isTotalRow(&.{ "Anna", "w", "TN", "Total" }));
    try testing.expect(isTotalRow(&.{ "", "  ", "Total" }));
}

test "parseCapacity accepts whole numbers with zero decimals" {
    try testing.expectEqual(@as(?u16, 6), parseCapacity("6"));
    try testing.expectEqual(@as(?u16, 6), parseCapacity("6,0"));
    try testing.expectEqual(@as(?u16, 12), parseCapacity("12.00"));
    try testing.expectEqual(@as(?u16, 65535), parseCapacity("65535"));
    try testing.expectEqual(@as(?u16, null), parseCapacity("6,5"));
    try testing.expectEqual(@as(?u16, null), parseCapacity(",0"));
    try testing.expectEqual(@as(?u16, null), parseCapacity("6,0,0"));
    try testing.expectEqual(@as(?u16, null), parseCapacity("1_0"));
    try testing.expectEqual(@as(?u16, null), parseCapacity("+6"));
}

test "short rows are fine when only optional or ignored columns are missing" {
    var arena = testArena();
    defer arena.deinit();
    var groups: model.NamePool(model.GroupId) = .empty;
    var diag: Diagnostic = .{};

    const people = try parsePeople(arena.allocator(),
        \\Name;Geschlecht;Rolle;Gruppe;Alter;Allergien
        \\A;m;TN;Blau;12;Nüsse
        \\B;w;TN;Blau
    , &groups, &diag);
    try testing.expectEqual(@as(usize, 2), people.len);

    const rooms = try parseRooms(arena.allocator(),
        \\Zimmer;Betten;Stockwerk;reserviert
        \\A1;6;1;MA
        \\A2;4
    , &diag);
    try testing.expectEqual(@as(?model.Role, .staff), rooms[0].reserved_for);
    try testing.expectEqual(@as(?model.Role, null), rooms[1].reserved_for);
}

test "parsePeople treats group names case-insensitively" {
    var arena = testArena();
    defer arena.deinit();
    var groups: model.NamePool(model.GroupId) = .empty;
    var diag: Diagnostic = .{};

    const people = try parsePeople(arena.allocator(),
        \\name;sex;role;group
        \\A;m;TN;Löwen
        \\B;m;TN;LÖWEN
    , &groups, &diag);
    try testing.expectEqual(people[0].group, people[1].group);
    try testing.expectEqualStrings("Löwen", groups.name(people[1].group));
}

fn expectRoomsError(text: []const u8, problem: Problem, line: u32) !void {
    var arena = testArena();
    defer arena.deinit();
    var diag: Diagnostic = .{};
    try testing.expectError(error.InvalidCsv, parseRooms(arena.allocator(), text, &diag));
    try testing.expectEqual(problem, diag.problem);
    try testing.expectEqual(line, diag.line);
}

test "parseRooms rejects bad input with line numbers" {
    try expectRoomsError("room,reserved\nA1,", .missing_column, 1);
    try expectRoomsError("room,capacity\nA1,0", .invalid_capacity, 2);
    try expectRoomsError("room,capacity\nA1,abc", .invalid_capacity, 2);
    try expectRoomsError("room,capacity\nA1,70000", .invalid_capacity, 2);
    try expectRoomsError("Zimmer;Betten\nA1;6,5", .invalid_capacity, 2);
    try expectRoomsError("Zimmer;Betten\nA1;6,", .invalid_capacity, 2);
    try expectRoomsError("Zimmer;Betten\nA1;0,00", .invalid_capacity, 2);
    try expectRoomsError("room,capacity\nA1,-4", .invalid_capacity, 2);
    try expectRoomsError("room,capacity,reserved\nA1,4,guests", .unknown_reservation, 2);
    try expectRoomsError("Zimmer;Betten;reserviert\nA1;4;TN", .unknown_reservation, 2);
    try expectRoomsError("room,capacity\nA1,4\nA1,2", .duplicate_room, 3);
}

fn solveTrivially(arena: Allocator, camp: model.Camp, rooms_for: []const u32) !model.Assignment {
    const room_of = try arena.alloc(model.RoomIndex, camp.people.len);
    for (room_of, rooms_for) |*r, i| r.* = @enumFromInt(i);
    const class_of = try arena.alloc(?model.RoomClass, camp.rooms.len);
    @memset(class_of, null);
    for (camp.people, room_of) |p, r| class_of[@intFromEnum(r)] = p.class();
    return .{ .room_of = room_of, .class_of = class_of };
}

test "output matches a German Excel export: Windows-1252, semicolons, CRLF" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    var diag: Diagnostic = .{};
    var groups: model.NamePool(model.GroupId) = .empty;

    const people_bytes = "Name;Geschlecht;Rolle;Gruppe;Allergien\r\n" ++
        "J\xFCrgen M\xFCller;m;TN;L\xF6wen;N\xFCsse\r\n" ++
        "Anna Schmidt;w;TN;Adler;\r\n" ++
        "Paul Sch\xE4fer;m;MA;L\xF6wen;\r\n";
    const people = try parsePeopleFile(a, people_bytes, &groups, &diag);
    try testing.expectEqual(Encoding.windows1252, people.format.encoding);
    try testing.expectEqual(LineEnding.crlf, people.format.line_ending);

    const rooms = try parseRoomsFile(a, "Zimmer;Betten;reserviert\r\nA1;4;\r\nA2;4;\r\nB1;2;MA\r\n", &diag);
    const camp: model.Camp = .{ .people = people.people, .rooms = rooms.rooms, .groups = groups };
    const assignment = try solveTrivially(a, camp, &.{ 0, 1, 2 });

    const out = try writeAssignments(a, camp, assignment, people.format, rooms.format.key_column);
    try testing.expectEqualStrings(
        "Zimmer;Name;Geschlecht;Rolle;Gruppe;Allergien\r\n" ++
            "A1;J\xFCrgen M\xFCller;m;TN;L\xF6wen;N\xFCsse\r\n" ++
            "A2;Anna Schmidt;w;TN;Adler;\r\n" ++
            "B1;Paul Sch\xE4fer;m;MA;L\xF6wen;\r\n",
        out,
    );
}

test "output matches an English UTF-8 export with BOM, commas, LF, and quotes" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    var diag: Diagnostic = .{};
    var groups: model.NamePool(model.GroupId) = .empty;

    const people_bytes = bom ++ "name,sex,role,group,notes\n" ++
        "\"Doe, Jane\",f,participant,Blue,\"says \"\"hi\"\"\"\n" ++
        "Bob,m,participant,Blue\n";
    const people = try parsePeopleFile(a, people_bytes, &groups, &diag);
    try testing.expectEqual(Encoding.utf8_bom, people.format.encoding);
    try testing.expectEqual(LineEnding.lf, people.format.line_ending);

    const rooms = try parseRoomsFile(a, "room,capacity\nR1,4\nR2,4\n", &diag);
    const camp: model.Camp = .{ .people = people.people, .rooms = rooms.rooms, .groups = groups };
    // Bob goes to R1, Jane to R2: the output is sorted by room.
    const assignment = try solveTrivially(a, camp, &.{ 1, 0 });

    const out = try writeAssignments(a, camp, assignment, people.format, rooms.format.key_column);
    try testing.expectEqualStrings(
        bom ++ "room,name,sex,role,group,notes\n" ++
            "R1,Bob,m,participant,Blue,\n" ++
            "R2,\"Doe, Jane\",f,participant,Blue,\"says \"\"hi\"\"\"\n",
        out,
    );

    // The output reads back as valid input.
    var groups2: model.NamePool(model.GroupId) = .empty;
    const again = try parsePeople(a, out, &groups2, &diag);
    try testing.expectEqualStrings("Doe, Jane", again[1].name);
}

test "running again on a previous result overwrites its room column" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    var diag: Diagnostic = .{};
    var groups: model.NamePool(model.GroupId) = .empty;

    const people = try parsePeopleFile(a, "Zimmer;Name;Geschlecht;Rolle;Gruppe\nA1;Anna;w;TN;Adler\n", &groups, &diag);
    const rooms = try parseRoomsFile(a, "Zimmer;Betten\nA1;4\nA2;4\n", &diag);
    const camp: model.Camp = .{ .people = people.people, .rooms = rooms.rooms, .groups = groups };
    const assignment = try solveTrivially(a, camp, &.{1});

    const out = try writeAssignments(a, camp, assignment, people.format, rooms.format.key_column);
    try testing.expectEqualStrings("Zimmer;Name;Geschlecht;Rolle;Gruppe\nA2;Anna;w;TN;Adler\n", out);
}

test "Excel files work like CSV files, and the output is Excel again" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    var diag: Diagnostic = .{};
    var groups: model.NamePool(model.GroupId) = .empty;

    // An Excel-style workbook (built in code): header in row 1, people in rows 3 and 4.
    const people = try parsePeopleFile(a, try xlsx.excelStyleWorkbookForTests(a), &groups, &diag);
    try testing.expectEqual(FileKind.xlsx, people.format.kind);
    try testing.expectEqual(@as(usize, 2), people.people.len);
    try testing.expectEqualStrings("Jürgen Müller", people.people[0].name);
    try testing.expectEqual(@as(u32, 3), people.people[0].line); // Excel's row number
    try testing.expectEqual(model.Sex.female, people.people[1].sex);
    try testing.expectEqualStrings("Löwen", groups.name(people.people[0].group));

    // Rooms from a CSV file: mixing is fine.
    const rooms = try parseRoomsFile(a, "Zimmer;Betten\nA1;4\nA2;4\n", &diag);
    const camp: model.Camp = .{ .people = people.people, .rooms = rooms.rooms, .groups = groups };
    const assignment = try solveTrivially(a, camp, &.{ 0, 1 });

    const out = try writeAssignments(a, camp, assignment, people.format, rooms.format.key_column);
    try testing.expect(xlsx.isZip(out));
    const back = try xlsx.readFirstSheet(a, out);
    try testing.expectEqualStrings("Zimmer", back[0].cells[0]);
    try testing.expectEqualStrings("Allergien", back[0].cells[6]);
    try testing.expectEqualStrings("A1", back[1].cells[0]);
    try testing.expectEqualStrings("Jürgen Müller", back[1].cells[1]);
    try testing.expectEqualStrings("12", back[1].cells[5]);
    try testing.expectEqualStrings("Laktose", back[2].cells[6]);

    // The written file reads back as input again.
    var groups2: model.NamePool(model.GroupId) = .empty;
    const again = try parsePeopleFile(a, out, &groups2, &diag);
    try testing.expectEqual(@as(usize, 2), again.people.len);
}

test "old Excel files and LibreOffice files get a clear error" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    var diag: Diagnostic = .{};
    var groups: model.NamePool(model.GroupId) = .empty;
    try testing.expectError(error.InvalidCsv, parsePeopleFile(a, "\xD0\xCF\x11\xE0\xA1\xB1\x1A\xE1....", &groups, &diag));
    try testing.expectEqual(Problem.old_xls, diag.problem);
    try testing.expectError(error.InvalidCsv, parseRoomsFile(a, "PK\x03\x04 not really a zip", &diag));
    try testing.expectEqual(Problem.xlsx_unreadable, diag.problem);
}

test "headerLanguage" {
    try testing.expectEqual(@as(?Language, .german), headerLanguage(&.{ "Name", "Geschlecht", "Rolle", "Gruppe", "Alter" }));
    try testing.expectEqual(@as(?Language, .english), headerLanguage(&.{ "name", "sex", "role", "group" }));
    try testing.expectEqual(@as(?Language, .german), headerLanguage(&.{ "ZIMMER", "Plätze" }));
    try testing.expectEqual(@as(?Language, null), headerLanguage(&.{ "Name", "Notes" }));
}

test "encode to Windows-1252 maps the special characters back and replaces the rest" {
    var arena = testArena();
    defer arena.deinit();
    try testing.expectEqualStrings("\x80 \xE4 \x84 ?", try encode(arena.allocator(), "€ ä „ 😀", .windows1252));
}