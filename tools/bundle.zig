//! Build tool: puts the WebAssembly module and the version into the HTML
//! page, producing a single self-contained file.
//!
//! Usage: bundle <index.html> <zigbunk.wasm> <version> <output.html>
//! The page must contain "__WASM_BASE64__" exactly once; every
//! "__VERSION__" is replaced by the version.

const std = @import("std");
const Io = std.Io;

const wasm_placeholder = "__WASM_BASE64__";
const version_placeholder = "__VERSION__";

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 5) {
        std.debug.print("usage: bundle <index.html> <zigbunk.wasm> <version> <output.html>\n", .{});
        return error.BadUsage;
    }

    const limit: Io.Limit = .limited(64 * 1024 * 1024);
    const html = try Io.Dir.cwd().readFileAlloc(io, args[1], arena, limit);
    const wasm = try Io.Dir.cwd().readFileAlloc(io, args[2], arena, limit);
    const version = args[3];

    const at = std.mem.indexOf(u8, html, wasm_placeholder) orelse return error.PlaceholderMissing;
    if (std.mem.indexOfPos(u8, html, at + 1, wasm_placeholder) != null) return error.PlaceholderTwice;
    if (std.mem.indexOf(u8, html, version_placeholder) == null) return error.VersionPlaceholderMissing;

    const encoder = std.base64.standard.Encoder;
    const encoded = try arena.alloc(u8, encoder.calcSize(wasm.len));
    _ = encoder.encode(encoded, wasm);

    const with_wasm = try std.mem.concat(arena, u8, &.{ html[0..at], encoded, html[at + wasm_placeholder.len ..] });
    const out = try std.mem.replaceOwned(u8, arena, with_wasm, version_placeholder, version);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = args[4], .data = out });
}
