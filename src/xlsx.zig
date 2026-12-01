//! Reads the first worksheet of an .xlsx file and writes a simple one. An
//! .xlsx file is a ZIP archive of XML files; all of it happens in memory,
//! so it also works in the browser.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{
    OutOfMemory,
    /// Not a readable .xlsx (broken ZIP, missing parts, unsupported compression).
    Unreadable,
};

pub const Row = struct {
    /// Excel row number (1-based), as shown in Excel.
    line: u32,
    cells: []const []const u8,
};

/// ZIP files start with "PK\x03\x04" (also empty-ish ones "PK\x05\x06").
pub fn isZip(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, "PK\x03\x04") or std.mem.startsWith(u8, bytes, "PK\x05\x06");
}

/// The old binary Excel format (.xls), an OLE compound file.
pub fn isOldXls(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, "\xD0\xCF\x11\xE0\xA1\xB1\x1A\xE1");
}

/// An OpenDocument spreadsheet (.ods, LibreOffice's own format).
pub fn isOds(arena: Allocator, bytes: []const u8) bool {
    const archive = Zip.open(arena, bytes) catch return false;
    const entry = archive.find("mimetype") orelse return false;
    const data = archive.extract(arena, entry) catch return false;
    return std.mem.indexOf(u8, data, "opendocument.spreadsheet") != null;
}

/// Reads the first worksheet. Cells are trimmed of surrounding spaces, like
/// unquoted CSV cells. Missing cells within a row are "".
pub fn readFirstSheet(arena: Allocator, bytes: []const u8) Error![]const Row {
    const archive = try Zip.open(arena, bytes);
    const sheet_path = try firstSheetPath(arena, archive);
    const shared = if (archive.find("xl/sharedStrings.xml")) |entry|
        try readSharedStrings(arena, try archive.extract(arena, entry))
    else
        &.{};
    const sheet = archive.find(sheet_path) orelse return error.Unreadable;
    return readSheet(arena, try archive.extract(arena, sheet), shared);
}

/// The path of the first sheet, from xl/workbook.xml and its relationships.
fn firstSheetPath(arena: Allocator, archive: Zip) Error![]const u8 {
    const fallback = "xl/worksheets/sheet1.xml";
    const workbook = archive.find("xl/workbook.xml") orelse return fallback;
    var xml: Xml = .{ .text = try archive.extract(arena, workbook) };
    const rel_id = while (xml.next()) |tag| {
        if (tag.kind != .close and std.mem.eql(u8, tag.name, "sheet")) break tag.attr("id") orelse return fallback;
    } else return fallback;

    const rels = archive.find("xl/_rels/workbook.xml.rels") orelse return fallback;
    xml = .{ .text = try archive.extract(arena, rels) };
    while (xml.next()) |tag| {
        if (tag.kind == .close or !std.mem.eql(u8, tag.name, "Relationship")) continue;
        const id = tag.attr("Id") orelse continue;
        if (!std.mem.eql(u8, id, rel_id)) continue;
        const target = try decodeEntities(arena, tag.attr("Target") orelse return fallback);
        if (std.mem.startsWith(u8, target, "/")) return target[1..];
        return std.mem.concat(arena, u8, &.{ "xl/", target });
    }
    return fallback;
}

fn readSharedStrings(arena: Allocator, data: []const u8) Error![]const []const u8 {
    var strings: std.ArrayList([]const u8) = .empty;
    var xml: Xml = .{ .text = data };
    var current: ?std.ArrayList(u8) = null;
    var in_phonetic = false; // <rPh> holds pronunciation hints, not text
    while (xml.next()) |tag| {
        if (std.mem.eql(u8, tag.name, "si")) {
            switch (tag.kind) {
                .open => current = .empty,
                .self_closing => try strings.append(arena, ""),
                .close => if (current) |*c| {
                    try strings.append(arena, c.items);
                    current = null;
                },
            }
        } else if (std.mem.eql(u8, tag.name, "rPh")) {
            in_phonetic = tag.kind == .open;
        } else if (std.mem.eql(u8, tag.name, "t") and tag.kind == .open and !in_phonetic) {
            if (current) |*c| try c.appendSlice(arena, try xml.textUntilClose(arena, "t"));
        }
    }
    return strings.items;
}

fn readSheet(arena: Allocator, data: []const u8, shared: []const []const u8) Error![]const Row {
    var rows: std.ArrayList(Row) = .empty;
    var cells: std.ArrayList([]const u8) = .empty;
    var row_number: u32 = 0;
    var next_col: usize = 0;
    var xml: Xml = .{ .text = data };
    var in_sheet_data = false;

    while (xml.next()) |tag| {
        if (std.mem.eql(u8, tag.name, "sheetData")) {
            in_sheet_data = tag.kind == .open;
            continue;
        }
        if (!in_sheet_data) continue;

        if (std.mem.eql(u8, tag.name, "row")) {
            if (tag.kind == .close) {
                try rows.append(arena, .{ .line = row_number, .cells = try cells.toOwnedSlice(arena) });
                continue;
            }
            row_number = if (tag.attr("r")) |r| std.fmt.parseInt(u32, r, 10) catch row_number + 1 else row_number + 1;
            next_col = 0;
            cells = .empty;
            if (tag.kind == .self_closing) try rows.append(arena, .{ .line = row_number, .cells = &.{} });
            continue;
        }

        if (std.mem.eql(u8, tag.name, "c") and tag.kind != .close) {
            const col = if (tag.attr("r")) |ref| columnIndex(ref) orelse next_col else next_col;
            next_col = col + 1;
            const value = if (tag.kind == .self_closing) "" else try readCellValue(arena, &xml, tag.attr("t") orelse "n", shared);
            while (cells.items.len < col) try cells.append(arena, "");
            try cells.append(arena, std.mem.trim(u8, value, " \t\r\n"));
        }
    }
    return rows.items;
}

/// Reads the value of the cell whose start tag was just read, up to </c>.
fn readCellValue(arena: Allocator, xml: *Xml, cell_type: []const u8, shared: []const []const u8) Error![]const u8 {
    var value: []const u8 = "";
    var inline_text: std.ArrayList(u8) = .empty;
    while (xml.next()) |tag| {
        if (std.mem.eql(u8, tag.name, "c") and tag.kind == .close) break;
        if (tag.kind != .open) continue;
        if (std.mem.eql(u8, tag.name, "v")) {
            value = try xml.textUntilClose(arena, "v");
        } else if (std.mem.eql(u8, tag.name, "t")) {
            try inline_text.appendSlice(arena, try xml.textUntilClose(arena, "t"));
        }
    }
    if (std.mem.eql(u8, cell_type, "s")) {
        const index = std.fmt.parseInt(usize, std.mem.trim(u8, value, " "), 10) catch return error.Unreadable;
        if (index >= shared.len) return error.Unreadable;
        return shared[index];
    }
    if (std.mem.eql(u8, cell_type, "inlineStr")) return inline_text.items;
    if (std.mem.eql(u8, cell_type, "n")) return tidyNumber(arena, value);
    return value; // "str" (formula text), "b" (0/1), "e" (#N/A ...)
}

/// Excel stores numbers in full precision ("12.000000000000002"); whole
/// numbers come back as such ("12"), everything else unchanged.
fn tidyNumber(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const x = std.fmt.parseFloat(f64, text) catch return text;
    const rounded = @round(x);
    if (@abs(x - rounded) > 1e-9 or @abs(rounded) > 1e15) return text;
    return std.fmt.allocPrint(arena, "{d}", .{@as(i64, @intFromFloat(rounded))});
}

/// "C12" -> 2 (A = 0); null if there are no letters.
fn columnIndex(ref: []const u8) ?usize {
    var col: usize = 0;
    var letters: usize = 0;
    for (ref) |ch| {
        const upper = std.ascii.toUpper(ch);
        if (upper < 'A' or upper > 'Z') break;
        col = col * 26 + (upper - 'A' + 1);
        letters += 1;
    }
    if (letters == 0) return null;
    return col - 1;
}

/// 0 -> "A", 25 -> "Z", 26 -> "AA".
fn columnName(buf: *[4]u8, index: usize) []const u8 {
    var n = index + 1;
    var i: usize = buf.len;
    while (n > 0) {
        i -= 1;
        buf[i] = @intCast('A' + (n - 1) % 26);
        n = (n - 1) / 26;
    }
    return buf[i..];
}

/// A workbook with one sheet: `header` (bold, frozen) and `rows`.
pub fn write(
    arena: Allocator,
    sheet_name: []const u8,
    header: []const []const u8,
    rows: []const []const []const u8,
) Allocator.Error![]const u8 {
    var sheet: std.Io.Writer.Allocating = .init(arena);
    const w = &sheet.writer;
    writeSheet(w, header, rows) catch return error.OutOfMemory;

    var workbook: std.Io.Writer.Allocating = .init(arena);
    workbook.writer.writeAll(
        \\<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        \\<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="
    ) catch return error.OutOfMemory;
    writeEscaped(&workbook.writer, sheet_name[0..@min(sheet_name.len, 31)]) catch return error.OutOfMemory;
    workbook.writer.writeAll("\" sheetId=\"1\" r:id=\"rId1\"/></sheets></workbook>") catch return error.OutOfMemory;

    const files = [_]Zip.File{
        .{ .name = "[Content_Types].xml", .data = content_types },
        .{ .name = "_rels/.rels", .data = root_rels },
        .{ .name = "xl/workbook.xml", .data = workbook.written() },
        .{ .name = "xl/_rels/workbook.xml.rels", .data = workbook_rels },
        .{ .name = "xl/styles.xml", .data = styles },
        .{ .name = "xl/worksheets/sheet1.xml", .data = sheet.written() },
    };
    return Zip.write(arena, &files);
}

fn writeSheet(w: *std.Io.Writer, header: []const []const u8, rows: []const []const []const u8) std.Io.Writer.Error!void {
    try w.writeAll(
        \\<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        \\<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetViews><sheetView workbookViewId="0"><pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/></sheetView></sheetViews>
    );
    // Column widths from the longest text (in characters), within limits.
    try w.writeAll("<cols>");
    for (header, 0..) |name, col| {
        var longest = std.unicode.utf8CountCodepoints(name) catch name.len;
        for (rows) |row| {
            if (col < row.len) longest = @max(longest, std.unicode.utf8CountCodepoints(row[col]) catch row[col].len);
        }
        const width = @min(@max(longest + 2, 6), 50);
        try w.print("<col min=\"{d}\" max=\"{d}\" width=\"{d}\" customWidth=\"1\"/>", .{ col + 1, col + 1, width });
    }
    try w.writeAll("</cols><sheetData>");
    try writeRow(w, 1, header, true);
    for (rows, 2..) |row, number| try writeRow(w, number, row, false);
    try w.writeAll("</sheetData></worksheet>");
}

fn writeRow(w: *std.Io.Writer, number: usize, cells: []const []const u8, bold: bool) std.Io.Writer.Error!void {
    try w.print("<row r=\"{d}\">", .{number});
    var name_buf: [4]u8 = undefined;
    for (cells, 0..) |text, col| {
        if (text.len == 0) continue;
        const ref = columnName(&name_buf, col);
        const style = if (bold) " s=\"1\"" else "";
        if (!bold and looksNumeric(text)) {
            try w.print("<c r=\"{s}{d}\"{s}><v>{s}</v></c>", .{ ref, number, style, text });
        } else {
            const preserve = text[0] == ' ' or text[text.len - 1] == ' ';
            try w.print("<c r=\"{s}{d}\" t=\"inlineStr\"{s}><is><t{s}>", .{ ref, number, style, if (preserve) " xml:space=\"preserve\"" else "" });
            try writeEscaped(w, text);
            try w.writeAll("</t></is></c>");
        }
    }
    try w.writeAll("</row>");
}

/// Plain numbers ("12", "-3", "6.5") become real numbers; anything with a
/// leading zero ("007", phone numbers) or a comma stays text.
fn looksNumeric(text: []const u8) bool {
    var digits = text;
    if (digits.len > 0 and digits[0] == '-') digits = digits[1..];
    if (digits.len == 0 or digits.len > 15) return false;
    var seen_point = false;
    for (digits, 0..) |c, i| {
        if (c == '.') {
            if (seen_point or i == 0 or i == digits.len - 1) return false;
            seen_point = true;
        } else if (c < '0' or c > '9') return false;
    }
    const int_end = std.mem.indexOfScalar(u8, digits, '.') orelse digits.len;
    return !(int_end > 1 and digits[0] == '0');
}

fn writeEscaped(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    for (text) |c| switch (c) {
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '"' => try w.writeAll("&quot;"),
        '\t', '\n', '\r' => try w.writeByte(c),
        0...8, 11, 12, 14...0x1f => {}, // not allowed in XML
        else => try w.writeByte(c),
    };
}

const content_types =
    \\<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    \\<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/><Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/><Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/></Types>
;

const root_rels =
    \\<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    \\<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>
;

const workbook_rels =
    \\<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    \\<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/></Relationships>
;

/// Style 0: normal; style 1: bold (the header row).
const styles =
    \\<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    \\<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><fonts count="2"><font><sz val="11"/><name val="Calibri"/></font><font><b/><sz val="11"/><name val="Calibri"/></font></fonts><fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills><borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders><cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs><cellXfs count="2"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/><xf numFmtId="0" fontId="1" fillId="0" borderId="0" xfId="0" applyFont="1"/></cellXfs><cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles></styleSheet>
;

const Zip = struct {
    entries: []const Entry,

    const Entry = struct {
        name: []const u8,
        method: u16,
        compressed: []const u8,
        size: u32,
    };

    const File = struct {
        name: []const u8,
        data: []const u8,
        /// `data` already deflate-compressed (raw); stored uncompressed if
        /// null. The program writes stored entries; the tests use this to
        /// build compressed files like Excel's.
        deflated: ?[]const u8 = null,

        fn payload(f: File) []const u8 {
            return f.deflated orelse f.data;
        }

        fn method(f: File) u16 {
            return if (f.deflated == null) 0 else 8;
        }
    };

    fn open(arena: Allocator, bytes: []const u8) Error!Zip {
        // End of central directory: 22 bytes, possibly followed by a comment.
        if (bytes.len < 22) return error.Unreadable;
        var eocd: usize = bytes.len - 22;
        while (read32(bytes, eocd) != 0x06054b50) {
            if (eocd == 0 or bytes.len - eocd > 22 + 0xffff) return error.Unreadable;
            eocd -= 1;
        }
        const count = read16(bytes, eocd + 10);
        var pos: usize = read32(bytes, eocd + 16);

        const entries = try arena.alloc(Entry, count);
        for (entries) |*entry| {
            if (pos + 46 > bytes.len or read32(bytes, pos) != 0x02014b50) return error.Unreadable;
            const method = read16(bytes, pos + 10);
            const compressed_size = read32(bytes, pos + 20);
            const size = read32(bytes, pos + 24);
            const name_len = read16(bytes, pos + 28);
            const extra_len = read16(bytes, pos + 30);
            const comment_len = read16(bytes, pos + 32);
            const local: usize = read32(bytes, pos + 42);
            if (pos + 46 + name_len > bytes.len) return error.Unreadable;
            const name = bytes[pos + 46 ..][0..name_len];

            if (local + 30 > bytes.len or read32(bytes, local) != 0x04034b50) return error.Unreadable;
            const data_start = local + 30 + @as(usize, read16(bytes, local + 26)) + read16(bytes, local + 28);
            if (data_start + compressed_size > bytes.len) return error.Unreadable;

            entry.* = .{ .name = name, .method = method, .compressed = bytes[data_start..][0..compressed_size], .size = size };
            pos += 46 + @as(usize, name_len) + extra_len + comment_len;
        }
        return .{ .entries = entries };
    }

    fn find(self: Zip, name: []const u8) ?Entry {
        for (self.entries) |e| {
            if (std.ascii.eqlIgnoreCase(e.name, name)) return e;
        }
        return null;
    }

    fn extract(self: Zip, arena: Allocator, entry: Entry) Error![]const u8 {
        _ = self;
        switch (entry.method) {
            0 => return entry.compressed,
            8 => {
                var in: std.Io.Reader = .fixed(entry.compressed);
                var decompress: std.compress.flate.Decompress = .init(&in, .raw, &.{});
                var out: std.Io.Writer.Allocating = .init(arena);
                try out.ensureTotalCapacity(entry.size);
                _ = decompress.reader.streamRemaining(&out.writer) catch |err| switch (err) {
                    error.WriteFailed => return error.OutOfMemory,
                    error.ReadFailed => return error.Unreadable,
                };
                return out.written();
            },
            else => return error.Unreadable,
        }
    }

    /// A ZIP with the files stored uncompressed.
    fn write(arena: Allocator, files: []const File) Allocator.Error![]const u8 {
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        const offsets = try arena.alloc(u32, files.len);
        writeAll: {
            for (files, offsets) |f, *offset| {
                offset.* = @intCast(out.written().len);
                const crc = std.hash.Crc32.hash(f.data);
                // local file header
                w.writeInt(u32, 0x04034b50, .little) catch break :writeAll;
                w.writeInt(u16, 20, .little) catch break :writeAll; // version needed
                w.writeInt(u16, 0x0800, .little) catch break :writeAll; // UTF-8 names
                w.writeInt(u16, f.method(), .little) catch break :writeAll;
                w.writeInt(u32, dos_time_2026, .little) catch break :writeAll;
                w.writeInt(u32, crc, .little) catch break :writeAll;
                w.writeInt(u32, @intCast(f.payload().len), .little) catch break :writeAll;
                w.writeInt(u32, @intCast(f.data.len), .little) catch break :writeAll;
                w.writeInt(u16, @intCast(f.name.len), .little) catch break :writeAll;
                w.writeInt(u16, 0, .little) catch break :writeAll;
                w.writeAll(f.name) catch break :writeAll;
                w.writeAll(f.payload()) catch break :writeAll;
            }
            const directory_start: u32 = @intCast(out.written().len);
            for (files, offsets) |f, offset| {
                w.writeInt(u32, 0x02014b50, .little) catch break :writeAll;
                w.writeInt(u16, 20, .little) catch break :writeAll; // version made by
                w.writeInt(u16, 20, .little) catch break :writeAll; // version needed
                w.writeInt(u16, 0x0800, .little) catch break :writeAll;
                w.writeInt(u16, f.method(), .little) catch break :writeAll;
                w.writeInt(u32, dos_time_2026, .little) catch break :writeAll;
                w.writeInt(u32, std.hash.Crc32.hash(f.data), .little) catch break :writeAll;
                w.writeInt(u32, @intCast(f.payload().len), .little) catch break :writeAll;
                w.writeInt(u32, @intCast(f.data.len), .little) catch break :writeAll;
                w.writeInt(u16, @intCast(f.name.len), .little) catch break :writeAll;
                w.writeInt(u16, 0, .little) catch break :writeAll; // extra
                w.writeInt(u16, 0, .little) catch break :writeAll; // comment
                w.writeInt(u16, 0, .little) catch break :writeAll; // disk
                w.writeInt(u16, 0, .little) catch break :writeAll; // internal attributes
                w.writeInt(u32, 0, .little) catch break :writeAll; // external attributes
                w.writeInt(u32, offset, .little) catch break :writeAll;
                w.writeAll(f.name) catch break :writeAll;
            }
            const directory_len: u32 = @as(u32, @intCast(out.written().len)) - directory_start;
            w.writeInt(u32, 0x06054b50, .little) catch break :writeAll;
            w.writeInt(u16, 0, .little) catch break :writeAll;
            w.writeInt(u16, 0, .little) catch break :writeAll;
            w.writeInt(u16, @intCast(files.len), .little) catch break :writeAll;
            w.writeInt(u16, @intCast(files.len), .little) catch break :writeAll;
            w.writeInt(u32, directory_len, .little) catch break :writeAll;
            w.writeInt(u32, directory_start, .little) catch break :writeAll;
            w.writeInt(u16, 0, .little) catch break :writeAll;
            return out.written();
        }
        return error.OutOfMemory;
    }

    /// 1 Jan 2026, 00:00 in MS-DOS format (date in the high half).
    const dos_time_2026: u32 = (((2026 - 1980) << 9) | (1 << 5) | 1) << 16;

    fn read16(b: []const u8, at: usize) u16 {
        if (at + 2 > b.len) return 0;
        return std.mem.readInt(u16, b[at..][0..2], .little);
    }

    fn read32(b: []const u8, at: usize) u32 {
        if (at + 4 > b.len) return 0;
        return std.mem.readInt(u32, b[at..][0..4], .little);
    }
};

const Xml = struct {
    text: []const u8,
    pos: usize = 0,

    const Tag = struct {
        /// Local name, without a namespace prefix ("x:row" -> "row").
        name: []const u8,
        kind: enum { open, close, self_closing },
        attrs: []const u8,

        /// Raw attribute value (entities not decoded), matched on the local
        /// name ("r:id" matches "id").
        fn attr(tag: Tag, name: []const u8) ?[]const u8 {
            var i: usize = 0;
            const a = tag.attrs;
            while (i < a.len) {
                while (i < a.len and std.ascii.isWhitespace(a[i])) i += 1;
                const name_start = i;
                while (i < a.len and a[i] != '=' and !std.ascii.isWhitespace(a[i])) i += 1;
                const full = a[name_start..i];
                while (i < a.len and a[i] != '"' and a[i] != '\'') i += 1;
                if (i >= a.len) return null;
                const quote = a[i];
                const value_start = i + 1;
                const value_end = std.mem.indexOfScalarPos(u8, a, value_start, quote) orelse return null;
                i = value_end + 1;
                if (std.mem.eql(u8, localName(full), name)) return a[value_start..value_end];
            }
            return null;
        }
    };

    /// Next element tag; skips declarations, comments and text.
    fn next(self: *Xml) ?Tag {
        while (true) {
            const lt = std.mem.indexOfScalarPos(u8, self.text, self.pos, '<') orelse return null;
            if (std.mem.startsWith(u8, self.text[lt..], "<!--")) {
                self.pos = if (std.mem.indexOfPos(u8, self.text, lt, "-->")) |e| e + 3 else self.text.len;
                continue;
            }
            if (std.mem.startsWith(u8, self.text[lt..], "<![CDATA[")) {
                self.pos = if (std.mem.indexOfPos(u8, self.text, lt, "]]>")) |e| e + 3 else self.text.len;
                continue;
            }
            const gt = std.mem.indexOfScalarPos(u8, self.text, lt, '>') orelse return null;
            self.pos = gt + 1;
            var inner = self.text[lt + 1 .. gt];
            if (inner.len == 0 or inner[0] == '?' or inner[0] == '!') continue;

            var kind: @FieldType(Tag, "kind") = .open;
            if (inner[0] == '/') {
                kind = .close;
                inner = inner[1..];
            } else if (inner[inner.len - 1] == '/') {
                kind = .self_closing;
                inner = inner[0 .. inner.len - 1];
            }
            const name_end = std.mem.indexOfAny(u8, inner, " \t\r\n") orelse inner.len;
            return .{ .name = localName(inner[0..name_end]), .kind = kind, .attrs = inner[name_end..] };
        }
    }

    /// The text up to the closing tag `name` (entities decoded, CDATA kept),
    /// leaving the position after it.
    fn textUntilClose(self: *Xml, arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        while (self.pos < self.text.len) {
            const lt = std.mem.indexOfScalarPos(u8, self.text, self.pos, '<') orelse {
                try out.appendSlice(arena, try decodeEntities(arena, self.text[self.pos..]));
                self.pos = self.text.len;
                break;
            };
            try out.appendSlice(arena, try decodeEntities(arena, self.text[self.pos..lt]));
            if (std.mem.startsWith(u8, self.text[lt..], "<![CDATA[")) {
                const end = std.mem.indexOfPos(u8, self.text, lt, "]]>") orelse self.text.len;
                try out.appendSlice(arena, self.text[lt + 9 .. end]);
                self.pos = @min(end + 3, self.text.len);
                continue;
            }
            self.pos = lt;
            const tag = self.next() orelse break;
            if (tag.kind == .close and std.mem.eql(u8, tag.name, name)) break;
        }
        return out.items;
    }
};

fn localName(name: []const u8) []const u8 {
    const colon = std.mem.indexOfScalar(u8, name, ':') orelse return name;
    return name[colon + 1 ..];
}

/// Decodes &amp; &lt; &gt; &quot; &apos; and numeric references.
fn decodeEntities(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '&') == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] != '&') {
            try out.append(arena, text[i]);
            i += 1;
            continue;
        }
        const semi = std.mem.indexOfScalarPos(u8, text, i, ';') orelse {
            try out.appendSlice(arena, text[i..]);
            break;
        };
        const entity = text[i + 1 .. semi];
        const named = [_]struct { []const u8, u8 }{ .{ "amp", '&' }, .{ "lt", '<' }, .{ "gt", '>' }, .{ "quot", '"' }, .{ "apos", '\'' } };
        const replacement: ?u8 = for (named) |n| {
            if (std.mem.eql(u8, entity, n[0])) break n[1];
        } else null;
        if (replacement) |c| {
            try out.append(arena, c);
        } else if (entity.len > 1 and entity[0] == '#') {
            const cp = if (entity[1] == 'x' or entity[1] == 'X')
                std.fmt.parseInt(u21, entity[2..], 16) catch null
            else
                std.fmt.parseInt(u21, entity[1..], 10) catch null;
            var buf: [4]u8 = undefined;
            if (cp) |c| {
                const len = std.unicode.utf8Encode(c, &buf) catch 0;
                try out.appendSlice(arena, buf[0..len]);
            }
        } else {
            try out.appendSlice(arena, text[i .. semi + 1]); // unknown: keep as is
        }
        i = semi + 1;
    }
    return out.items;
}

const testing = std.testing;

test "column names and indices" {
    var buf: [4]u8 = undefined;
    try testing.expectEqualStrings("A", columnName(&buf, 0));
    try testing.expectEqualStrings("Z", columnName(&buf, 25));
    try testing.expectEqualStrings("AA", columnName(&buf, 26));
    try testing.expectEqualStrings("AZ", columnName(&buf, 51));
    try testing.expectEqual(@as(?usize, 0), columnIndex("A1"));
    try testing.expectEqual(@as(?usize, 27), columnIndex("AB12"));
    try testing.expectEqual(@as(?usize, null), columnIndex("12"));
}

test "entities are decoded" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("Müller & Söhne <\"x\"> ü€", try decodeEntities(arena.allocator(), "Müller &amp; Söhne &lt;&quot;x&quot;&gt; &#252;&#x20AC;"));
}

test "numbers: whole numbers tidied, others kept; what counts as a number when writing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("12", try tidyNumber(a, "12.000000000000002"));
    try testing.expectEqualStrings("12", try tidyNumber(a, "12"));
    try testing.expectEqualStrings("6.5", try tidyNumber(a, "6.5"));
    try testing.expect(looksNumeric("12"));
    try testing.expect(looksNumeric("-3"));
    try testing.expect(looksNumeric("6.5"));
    try testing.expect(looksNumeric("0"));
    try testing.expect(!looksNumeric("007"));
    try testing.expect(!looksNumeric("6,5"));
    try testing.expect(!looksNumeric("12a"));
    try testing.expect(!looksNumeric(""));
}

test "write and read back: text, numbers, special characters, gaps" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const header = [_][]const u8{ "Zimmer", "Name", "Alter", "Bemerkung" };
    const rows = [_][]const []const u8{
        &.{ "A1", "Jürgen Müller", "12", "Nüsse & <Milch>" },
        &.{ "A1", "Hoffmann, Lena", "", "007" },
    };
    const bytes = try write(a, "Zimmerzuteilung", &header, &rows);
    try testing.expect(isZip(bytes));

    const read = try readFirstSheet(a, bytes);
    try testing.expectEqual(@as(usize, 3), read.len);
    try testing.expectEqual(@as(u32, 1), read[0].line);
    try testing.expectEqualStrings("Zimmer", read[0].cells[0]);
    try testing.expectEqualStrings("Jürgen Müller", read[1].cells[1]);
    try testing.expectEqualStrings("12", read[1].cells[2]);
    try testing.expectEqualStrings("Nüsse & <Milch>", read[1].cells[3]);
    try testing.expectEqual(@as(u32, 3), read[2].line);
    try testing.expectEqualStrings("", read[2].cells[2]); // gap
    try testing.expectEqualStrings("007", read[2].cells[3]); // stays text
}

/// For tests: an .xlsx built like Excel builds them - deflate-compressed,
/// shared strings with rich text and phonetic hints, two sheets (the
/// relationship of the first one listed second), a missing row (2), a
/// missing cell (E4), a number with float noise. Built in code, so tests
/// need no files.
pub fn excelStyleWorkbookForTests(arena: Allocator) ![]const u8 {
    const parts = [_]struct { []const u8, []const u8 }{
        .{ "[Content_Types].xml",
        \\<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        \\<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/><Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/><Override PartName="/xl/sharedStrings.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sharedStrings+xml"/></Types>
        },
        .{ "_rels/.rels",
        \\<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        \\<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>
        },
        .{ "xl/workbook.xml",
        \\<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        \\<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><bookViews><workbookView/></bookViews><sheets><sheet name="Teilnehmer" sheetId="1" r:id="rId3"/><sheet name="Notizen" sheetId="2" r:id="rId4"/></sheets></workbook>
        },
        .{ "xl/_rels/workbook.xml.rels",
        \\<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        \\<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId4" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet2.xml"/><Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>
        },
        .{ "xl/sharedStrings.xml",
        \\<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        \\<sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" count="13" uniqueCount="13"><si><t>Name</t></si><si><t>Geschlecht</t></si><si><t>Rolle</t></si><si><t>Gruppe</t></si><si><t>Alter</t></si><si><t>Allergien</t></si><si><t xml:space="preserve">J&#252;rgen M&#xFC;ller</t></si><si><t>m</t></si><si><t>TN</t></si><si><t>Löwen</t><rPh sb="0" eb="1"><t>ロエン</t></rPh></si><si><r><rPr><b/></rPr><t xml:space="preserve">Anna </t></r><r><t>Schmidt</t></r></si><si><t>Adler</t></si><si><t>Laktose</t></si></sst>
        },
        .{ "xl/worksheets/sheet1.xml",
        \\<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        \\<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><dimension ref="A1:F4"/><sheetData><row r="1" spans="1:6"><c r="A1" t="s"><v>0</v></c><c r="B1" t="s"><v>1</v></c><c r="C1" t="s"><v>2</v></c><c r="D1" t="s"><v>3</v></c><c r="E1" t="s"><v>4</v></c><c r="F1" t="s"><v>5</v></c></row><row r="3" spans="1:6"><c r="A3" t="s"><v>6</v></c><c r="B3" t="s"><v>7</v></c><c r="C3" t="s"><v>8</v></c><c r="D3" t="s"><v>9</v></c><c r="E3" s="2"><v>12.000000000000002</v></c><c r="F3" s="3"/></row><row r="4" spans="1:6"><c r="A4" t="s"><v>10</v></c><c r="B4" t="inlineStr"><is><t>w</t></is></c><c r="C4" t="s"><v>8</v></c><c r="D4" t="s"><v>11</v></c><c r="F4" t="s"><v>12</v></c></row></sheetData><pageMargins left="0.7" right="0.7" top="0.75" bottom="0.75" header="0.3" footer="0.3"/></worksheet>
        },
        .{ "xl/worksheets/sheet2.xml",
        \\<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        \\<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>not this sheet</t></is></c></row></sheetData></worksheet>
        },
    };
    var files: [parts.len]Zip.File = undefined;
    for (parts, &files) |part, *file| {
        file.* = .{ .name = part[0], .data = part[1], .deflated = try deflate(arena, part[1]) };
    }
    return Zip.write(arena, &files);
}

/// Raw deflate, as in ZIP files (tests only).
fn deflate(arena: Allocator, data: []const u8) ![]const u8 {
    const flate = std.compress.flate;
    var out: std.Io.Writer.Allocating = try .initCapacity(arena, 1024);
    const window = try arena.alloc(u8, flate.max_window_len);
    var compress: flate.Compress = try .init(&out.writer, window, .raw, .default);
    try compress.writer.writeAll(data);
    try compress.finish();
    return out.written();
}

test "an Excel-style file: deflate, shared strings, rich text, row numbers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const bytes = try excelStyleWorkbookForTests(arena.allocator());
    // Really compressed (method 8 in the first local header), not stored.
    try testing.expectEqual(@as(u16, 8), std.mem.readInt(u16, bytes[8..10], .little));
    const rows = try readFirstSheet(arena.allocator(), bytes);
    // Row 1: header. Row 2 is empty in the file (skipped by Excel). Row 3:
    // shared strings, a number with float noise, a rich-text cell.
    try testing.expectEqualStrings("Name", rows[0].cells[0]);
    try testing.expectEqualStrings("Gruppe", rows[0].cells[3]);
    try testing.expectEqual(@as(u32, 3), rows[1].line);
    try testing.expectEqualStrings("Jürgen Müller", rows[1].cells[0]);
    try testing.expectEqualStrings("m", rows[1].cells[1]);
    try testing.expectEqualStrings("Löwen", rows[1].cells[3]);
    try testing.expectEqualStrings("12", rows[1].cells[4]);
    try testing.expectEqualStrings("Anna Schmidt", rows[2].cells[0]); // rich text runs joined
    try testing.expectEqualStrings("", rows[2].cells[4]); // missing cell
    try testing.expectEqualStrings("Laktose", rows[2].cells[5]);
}

test "old .xls and broken files are recognised" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expect(isOldXls("\xD0\xCF\x11\xE0\xA1\xB1\x1A\xE1rest"));
    try testing.expect(!isOldXls("Name;Geschlecht"));
    try testing.expectError(error.Unreadable, readFirstSheet(arena.allocator(), "PK\x03\x04broken"));
}
