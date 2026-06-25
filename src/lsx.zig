//! Parses .lsx files into .lua files.
//! the lsx html is translated into a lua table
//! the table is then converted into html string
//! All credit of this goes to https://bvisness.me/luax/.
//!

/// Takes a .lsx source and transpiles it to lua.
/// All html is converted to a lua table which is then to be
/// rendered to html by bhp.render
pub fn transpile(lsx_src: []const u8) []const u8 {}
