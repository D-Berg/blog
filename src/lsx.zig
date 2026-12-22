// Public module surface for the LSX library.

pub const transpile = @import("lsx/transpile.zig");
pub const render = @import("lsx/render.zig");
pub const lua_render = @import("lsx/lua_render.zig");
pub const http = @import("lsx/http.zig");

// Convenience re-exports for callers that do not need the submodule namespace.
pub const Transpiler = transpile.Transpiler;
pub const TranspileError = transpile.TranspileError;
pub const Diagnostics = transpile.Diagnostics;
pub const Options = transpile.Options;
pub const transpileLSX = transpile.transpileLSX;
pub const transpileLSXWithOffset = transpile.transpileLSXWithOffset;
pub const transpileLSXWithOptions = transpile.transpileLSXWithOptions;
pub const safeName = transpile.safeName;

pub const Node = render.Node;
pub const Attribute = render.Attribute;
pub const renderNode = render.renderNode;

pub const detectContentType = http.detectContentType;
pub const resolvePath = http.resolvePath;
pub const resolveFile = http.resolveFile;

// This empty-looking test is intentional. Referencing submodules here ensures
// `zig build test` type-checks every imported file and runs their nested tests.
test {
    _ = transpile;
    _ = render;
    _ = lua_render;
    _ = http;
}
