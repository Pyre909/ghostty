//! What one of the window's controls is drawn on: its layer (Chrome.zig), or
//! a DC with GDI, while there is no device for a layer or none can be made.
//! A control draws the same on either, but that GDI has no round corners:
//! what it draws in a way of its own asks which it is.

const std = @import("std");

const win32 = @import("win32.zig");
const Chrome = @import("Chrome.zig");
const Dib = @import("Dib.zig");

const RECT = win32.RECT;

pub const Canvas = union(enum) {
    gdi: win32.HDC,
    layer: Chrome.Painter,

    /// A font as each draws it, and where in its box text of it goes, which
    /// `format` was made with (`Chrome.Format.init`).
    pub const Face = struct {
        /// Null for the DC's own.
        font: ?win32.HGDIOBJ,
        /// There for a layer.
        format: ?Chrome.Format,
        across: Across,
    };

    pub const Across = enum {
        /// Cut short with an ellipsis where it does not fit.
        left,
        center,
        right,
    };

    pub fn fill(self: Canvas, r: RECT, color: win32.COLORREF) void {
        switch (self) {
            .gdi => |hdc| fillGdi(hdc, r, color),
            .layer => |painter| painter.fill(r, color),
        }
    }

    /// The control with nothing on it in `r`: `ground`, its colour, or what
    /// is behind it.
    pub fn erase(self: Canvas, r: RECT, ground: win32.COLORREF) void {
        switch (self) {
            .gdi => |hdc| fillGdi(hdc, r, ground),
            .layer => |painter| painter.erase(r),
        }
    }

    /// `r`, on a layer with its corners rounded to `radius`.
    pub fn round(self: Canvas, r: RECT, radius: i32, color: win32.COLORREF) void {
        switch (self) {
            .gdi => |hdc| fillGdi(hdc, r, color),
            .layer => |painter| painter.round(r, radius, color),
        }
    }

    /// `part` of `whole`, on a layer with the corners that `whole` rounded
    /// to `radius` has there.
    pub fn roundPart(self: Canvas, part: RECT, whole: RECT, radius: i32, color: win32.COLORREF) void {
        switch (self) {
            .gdi => |hdc| fillGdi(hdc, part, color),
            .layer => |painter| painter.roundPart(part, whole, radius, color),
        }
    }

    /// `picture` drawn as large as `to`, as much of it as is in `part` of
    /// `whole`: on a layer with the corners that `whole` rounded to
    /// `radius` has there.
    pub fn image(self: Canvas, picture: Chrome.Image, to: RECT, part: RECT, whole: RECT, radius: i32) void {
        switch (self) {
            .gdi => |hdc| {
                const saved = win32.SaveDC(hdc);
                if (saved == 0) return;
                defer _ = win32.RestoreDC(hdc, saved);
                _ = win32.IntersectClipRect(hdc, part.left, part.top, part.right, part.bottom);
                const width: i32 = @intCast(picture.width);
                const height: i32 = @intCast(picture.height);
                const wide = to.right - to.left;
                const high = to.bottom - to.top;
                if (wide != width or high != height) {
                    _ = win32.SetStretchBltMode(hdc, win32.HALFTONE);
                    _ = win32.SetBrushOrgEx(hdc, 0, 0, null);
                }
                const header = Dib.headerOf(width, height);
                _ = win32.StretchDIBits(hdc, to.left, to.top, wide, high, 0, 0, width, height, picture.pixels.ptr, &header, win32.DIB_RGB_COLORS, win32.SRCCOPY);
            },
            .layer => |painter| painter.image(picture, to, part, whole, radius),
        }
    }

    /// Lines `width` wide from each of `points`, two at least, to the next.
    pub fn lines(self: Canvas, comptime n: usize, points: [n]win32.POINT, width: i32, color: win32.COLORREF) void {
        comptime std.debug.assert(n >= 2);
        switch (self) {
            .gdi => |hdc| {
                const pen = win32.CreatePen(win32.PS_SOLID, width, color) orelse return;
                defer _ = win32.DeleteObject(pen);
                const old = win32.SelectObject(hdc, pen);
                defer if (old) |o| {
                    _ = win32.SelectObject(hdc, o);
                };
                // GDI leaves out the point the last one ends at.
                var to = points;
                const before = points[n - 2];
                to[n - 1].x += std.math.sign(to[n - 1].x - before.x);
                to[n - 1].y += std.math.sign(to[n - 1].y - before.y);
                _ = win32.Polyline(hdc, &to, n);
            },
            .layer => |painter| for (points[0 .. n - 1], points[1..]) |from, to| {
                painter.line(from, to, width, color);
            },
        }
    }

    /// `str`, a single line (`Chrome.oneLine`), half way down `r`.
    pub fn text(self: Canvas, str: []const u16, r: RECT, face: Face, color: win32.COLORREF) void {
        switch (self) {
            .gdi => |hdc| {
                const old = if (face.font) |f| win32.SelectObject(hdc, f) else null;
                defer if (old) |f| {
                    _ = win32.SelectObject(hdc, f);
                };
                _ = win32.SetBkMode(hdc, win32.TRANSPARENT);
                _ = win32.SetTextColor(hdc, color);
                const across: win32.UINT = switch (face.across) {
                    .left => win32.DT_END_ELLIPSIS,
                    .center => win32.DT_CENTER,
                    .right => win32.DT_RIGHT,
                };
                var box = r;
                _ = win32.DrawTextW(hdc, str.ptr, @intCast(str.len), &box, win32.DT_SINGLELINE | win32.DT_VCENTER | win32.DT_NOPREFIX | across);
            },
            .layer => |painter| painter.text(str, r, face.format.?, color),
        }
    }
};

pub fn fillGdi(hdc: win32.HDC, r: RECT, color: win32.COLORREF) void {
    const brush = win32.CreateSolidBrush(color) orelse return;
    defer _ = win32.DeleteObject(brush);
    _ = win32.FillRect(hdc, &r, brush);
}
