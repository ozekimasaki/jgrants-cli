//! Thin wrapper over PDFium's C text API.
//!
//! PDFium is linked statically (vendor/pdfium/lib/libpdfium.a). Only the six
//! calls needed to pull text out of a memory buffer are declared here:
//! FPDF_InitLibrary, FPDF_LoadMemDocument, FPDF_GetPageCount,
//! FPDFText_LoadPage, FPDFText_CountChars, FPDFText_GetText (plus the matching
//! close/destroy calls). Text comes back as UCS-2/UTF-16LE and is converted to
//! UTF-8 here.

const std = @import("std");

const Document = *anyopaque;
const Page = *anyopaque;
const TextPage = *anyopaque;

extern fn FPDF_InitLibrary() void;
extern fn FPDF_DestroyLibrary() void;
extern fn FPDF_LoadMemDocument(data: [*]const u8, size: c_int, password: ?[*:0]const u8) ?Document;
extern fn FPDF_GetPageCount(document: Document) c_int;
extern fn FPDF_LoadPage(document: Document, page_index: c_int) ?Page;
extern fn FPDF_ClosePage(page: Page) void;
extern fn FPDFText_LoadPage(page: Page) ?TextPage;
extern fn FPDFText_ClosePage(text_page: TextPage) void;
extern fn FPDFText_CountChars(text_page: TextPage) c_int;
extern fn FPDFText_GetText(text_page: TextPage, start_index: c_int, count: c_int, result: [*]u16) c_int;
extern fn FPDF_CloseDocument(document: Document) void;

pub const max_pdf_bytes: usize = 32 * 1024 * 1024;
pub const max_text_bytes: usize = 64 * 1024 * 1024;

pub const Extraction = struct {
    /// UTF-8 text, owned by the caller.
    text: []u8,
    pages_with_text: usize,
    utf16_units: usize,
};

pub const Error = error{
    PdfLoadFailed,
    PdfNoPages,
    TextTooLarge,
};

/// Extract the text layer of `pdf`. Returns null when the document has pages
/// but no extractable text (an image-only/scanned PDF). Loading failures are
/// errors, not null, so callers can distinguish "broken" from "no text layer".
pub fn extract(alloc: std.mem.Allocator, pdf: []const u8) !?Extraction {
    if (pdf.len == 0 or pdf.len > max_pdf_bytes or pdf.len > std.math.maxInt(c_int)) {
        return error.PdfLoadFailed;
    }

    FPDF_InitLibrary();
    defer FPDF_DestroyLibrary();

    const doc = FPDF_LoadMemDocument(pdf.ptr, @intCast(pdf.len), null) orelse
        return error.PdfLoadFailed;
    defer FPDF_CloseDocument(doc);

    const page_count = FPDF_GetPageCount(doc);
    if (page_count <= 0) return error.PdfNoPages;

    var utf8: std.ArrayList(u8) = .empty;
    defer utf8.deinit(alloc);

    var pages_with_text: usize = 0;
    var utf16_units: usize = 0;
    var page_index: c_int = 0;
    while (page_index < page_count) : (page_index += 1) {
        const page = FPDF_LoadPage(doc, page_index) orelse continue;
        defer FPDF_ClosePage(page);

        const text_page = FPDFText_LoadPage(page) orelse continue;
        defer FPDFText_ClosePage(text_page);

        const char_count = FPDFText_CountChars(text_page);
        if (char_count <= 0) continue;

        const units = try alloc.alloc(u16, @as(usize, @intCast(char_count)) + 1);
        defer alloc.free(units);

        const written = FPDFText_GetText(text_page, 0, char_count, units.ptr);
        if (written <= 0) continue;

        // The return value counts the terminating NUL.
        var slice = units[0..@intCast(written)];
        while (slice.len > 0 and slice[slice.len - 1] == 0) slice = slice[0 .. slice.len - 1];
        if (slice.len == 0) continue;

        if (utf8.items.len + utf8PageGrowth(slice.len) > max_text_bytes) return error.TextTooLarge;

        try appendLossyUtf8(alloc, &utf8, slice);
        try utf8.append(alloc, '\n');
        pages_with_text += 1;
        utf16_units += slice.len;
    }

    if (utf8.items.len == 0) return null;

    normalizeNewlines(&utf8);
    const trimmed = std.mem.trimEnd(u8, utf8.items, " \t\r\n");
    utf8.shrinkRetainingCapacity(trimmed.len);
    if (utf8.items.len == 0) return null;

    return Extraction{
        .text = try utf8.toOwnedSlice(alloc),
        .pages_with_text = pages_with_text,
        .utf16_units = utf16_units,
    };
}

/// Conservative upper bound for UTF-8 bytes produced by a UTF-16 slice.
fn utf8PageGrowth(utf16_units_len: usize) usize {
    return utf16_units_len * 3 + 4;
}

/// Convert UTF-16LE units to UTF-8, replacing unpaired surrogates with U+FFFD
/// instead of failing. PDFs in the wild contain lone surrogates.
fn appendLossyUtf8(alloc: std.mem.Allocator, out: *std.ArrayList(u8), units: []const u16) !void {
    var buf: [4]u8 = undefined;
    var i: usize = 0;
    while (i < units.len) {
        const unit = units[i];
        if (unit >= 0xD800 and unit <= 0xDBFF) {
            if (i + 1 < units.len and units[i + 1] >= 0xDC00 and units[i + 1] <= 0xDFFF) {
                const cp: u21 = 0x10000 +
                    ((@as(u21, unit - 0xD800) << 10) | @as(u21, units[i + 1] - 0xDC00));
                const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
                try out.appendSlice(alloc, buf[0..n]);
                i += 2;
                continue;
            }
            try out.appendSlice(alloc, "\u{FFFD}");
            i += 1;
            continue;
        }
        if (unit >= 0xDC00 and unit <= 0xDFFF) {
            try out.appendSlice(alloc, "\u{FFFD}");
            i += 1;
            continue;
        }
        const n = std.unicode.utf8Encode(unit, &buf) catch unreachable;
        try out.appendSlice(alloc, buf[0..n]);
        i += 1;
    }
}

/// CRLF/CR -> LF, in place.
fn normalizeNewlines(out: *std.ArrayList(u8)) void {
    var read: usize = 0;
    var write: usize = 0;
    const items = out.items;
    while (read < items.len) {
        const c = items[read];
        if (c == '\r') {
            items[write] = '\n';
            write += 1;
            read += 1;
            if (read < items.len and items[read] == '\n') read += 1;
        } else {
            items[write] = c;
            write += 1;
            read += 1;
        }
    }
    out.shrinkRetainingCapacity(write);
}

test "lossy UTF-16 conversion keeps valid text and replaces lone surrogates" {
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    // "A", あ, lone high surrogate, "z"
    const units = [_]u16{ 'A', 0x3042, 0xD800, 'z' };
    try appendLossyUtf8(a, &out, &units);
    try std.testing.expectEqualStrings("A\u{3042}\u{FFFD}z", out.items);
}

test "newlines are normalized" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try out.appendSlice(std.testing.allocator, "a\r\nb\rc\n");
    normalizeNewlines(&out);
    try std.testing.expectEqualStrings("a\nb\nc\n", out.items);
}

test "extracts text from a text PDF" {
    const a = std.testing.allocator;
    const result = (try extract(a, @embedFile("testdata/hello.pdf"))) orelse
        return error.TestExpectedText;
    defer a.free(result.text);
    try std.testing.expect(std.mem.indexOf(u8, result.text, "Hello, pdfium.") != null);
    try std.testing.expect(result.utf16_units > 0);
}

test "image-only PDF yields no text" {
    const a = std.testing.allocator;
    try std.testing.expectEqual(@as(?Extraction, null), try extract(a, @embedFile("testdata/blank.pdf")));
}
