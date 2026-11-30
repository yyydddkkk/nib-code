const std = @import("std");
const windows = std.os.windows;
const image = @import("../../image.zig");
const Result = @import("../clipboard.zig").Result;

const cf_bitmap = 2;
// Bound synchronous GDI+ encoding to roughly an 8K screenshot.
const max_bitmap_pixels = 32 * 1024 * 1024;

const Bitmap = extern struct {
    kind: i32,
    width: i32,
    height: i32,
    stride: i32,
    planes: u16,
    bits_per_pixel: u16,
    bits: ?*anyopaque,
};

const StartupInput = extern struct {
    version: u32 = 1,
    debug_callback: ?*anyopaque = null,
    suppress_background_thread: windows.BOOL = .FALSE,
    suppress_external_codecs: windows.BOOL = .TRUE,
};

const GpImage = opaque {};
const png_encoder: windows.GUID = .parse("{557cf406-1a04-11d3-9a73-0000f81ef32e}");

const Stream = extern struct {
    vtable: *const extern struct {
        query_interface: *const anyopaque,
        add_ref: *const anyopaque,
        release: *const fn (*Stream) callconv(.winapi) u32,
        read: *const fn (*Stream, [*]u8, u32, *u32) callconv(.winapi) i32,
        write: *const anyopaque,
        seek: *const fn (*Stream, i64, u32, ?*u64) callconv(.winapi) i32,
    },
};

extern "user32" fn RegisterClipboardFormatW([*:0]const u16) callconv(.winapi) u32;
extern "user32" fn OpenClipboard(?windows.HWND) callconv(.winapi) windows.BOOL;
extern "user32" fn CloseClipboard() callconv(.winapi) windows.BOOL;
extern "user32" fn GetClipboardData(u32) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn GlobalSize(windows.HANDLE) callconv(.winapi) usize;
extern "kernel32" fn GlobalLock(windows.HANDLE) callconv(.winapi) ?[*]const u8;
extern "kernel32" fn GlobalUnlock(windows.HANDLE) callconv(.winapi) windows.BOOL;
extern "gdi32" fn GetObjectW(windows.HANDLE, i32, *Bitmap) callconv(.winapi) i32;
extern "gdiplus" fn GdiplusStartup(*usize, *const StartupInput, ?*anyopaque) callconv(.winapi) i32;
extern "gdiplus" fn GdiplusShutdown(usize) callconv(.winapi) void;
extern "gdiplus" fn GdipCreateBitmapFromHBITMAP(windows.HANDLE, ?windows.HANDLE, *?*GpImage) callconv(.winapi) i32;
extern "gdiplus" fn GdipDisposeImage(*GpImage) callconv(.winapi) i32;
extern "gdiplus" fn GdipSaveImageToStream(*GpImage, *Stream, *const windows.GUID, ?*const anyopaque) callconv(.winapi) i32;
extern "shlwapi" fn SHCreateMemStream(?[*]const u8, u32) callconv(.winapi) ?*Stream;

pub fn readImage(gpa: std.mem.Allocator) !Result {
    const png_format = RegisterClipboardFormatW(std.unicode.utf8ToUtf16LeStringLiteral("PNG"));
    if (OpenClipboard(null) == .FALSE) return .no_image;
    defer _ = CloseClipboard();

    if (png_format != 0) {
        if (GetClipboardData(png_format)) |handle| {
            const size = GlobalSize(handle);
            if (size > image.max_bytes) return .too_large;
            if (GlobalLock(handle)) |bytes| {
                defer _ = GlobalUnlock(handle);
                if (image.probe(bytes[0..size])) |info| {
                    if (info.format == .png) return .{ .png = try gpa.dupe(u8, bytes[0..size]) };
                }
            }
        }
    }
    // Windows also synthesizes CF_BITMAP from CF_DIB and CF_DIBV5.
    const bitmap = GetClipboardData(cf_bitmap) orelse return .no_image;
    return encodeBitmap(gpa, bitmap);
}

fn encodeBitmap(gpa: std.mem.Allocator, bitmap: windows.HANDLE) !Result {
    var info: Bitmap = undefined;
    if (GetObjectW(bitmap, @sizeOf(Bitmap), &info) != @sizeOf(Bitmap)) return .no_image;
    if (info.width <= 0 or info.height <= 0) return .no_image;
    if (@as(i64, info.width) * info.height > max_bitmap_pixels) return .too_large;

    var token: usize = undefined;
    if (GdiplusStartup(&token, &.{}, null) != 0) return .no_image;
    defer GdiplusShutdown(token);
    var loaded: ?*GpImage = null;
    if (GdipCreateBitmapFromHBITMAP(bitmap, null, &loaded) != 0) return .no_image;
    const pixels = loaded orelse return .no_image;
    defer _ = GdipDisposeImage(pixels);
    const stream = SHCreateMemStream(null, 0) orelse return .no_image;
    defer _ = stream.vtable.release(stream);
    if (GdipSaveImageToStream(pixels, stream, &png_encoder, null) != 0) return .no_image;
    var size: u64 = undefined;
    if (stream.vtable.seek(stream, 0, 2, &size) < 0) return .no_image;
    if (size > image.max_bytes) return .too_large;
    if (stream.vtable.seek(stream, 0, 0, null) < 0) return .no_image;
    const bytes = try gpa.alloc(u8, @intCast(size));
    var read: u32 = undefined;
    if (stream.vtable.read(stream, bytes.ptr, @intCast(size), &read) < 0 or read != size or image.probe(bytes) == null) {
        gpa.free(bytes);
        return .no_image;
    }
    return .{ .png = bytes };
}
