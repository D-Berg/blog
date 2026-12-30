const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const zlua = @import("zlua");
const lsx = @import("lsx.zig");
const unix = @import("connections.zig").unix;

const EmbeddedTypeFile = struct {
    sub_path: []const u8,
    content: []const u8,
};

const embedded_type_files = [_]EmbeddedTypeFile{
    .{ .sub_path = "twig.d.lua", .content = @embedFile("twig.d.lua") },
    .{ .sub_path = "twig/json.d.lua", .content = @embedFile("twig/json.d.lua") },
    .{ .sub_path = "twig/url.d.lua", .content = @embedFile("twig/url.d.lua") },
    .{ .sub_path = "twig/crypto.d.lua", .content = @embedFile("twig/crypto.d.lua") },
    .{ .sub_path = "twig/time.d.lua", .content = @embedFile("twig/time.d.lua") },
    .{ .sub_path = "twig/fs.d.lua", .content = @embedFile("twig/fs.d.lua") },
};

const CompletionItem = struct {
    label: []const u8,
    kind: u8,
    detail: []const u8,
    doc: []const u8,
};

const twig_root_items = [_]CompletionItem{
    .{ .label = "raw", .kind = 3, .detail = "twig.raw(html: string): Twig.RawHtml", .doc = "Wrap trusted HTML so LSX renders it without escaping." },
    .{ .label = "embed", .kind = 3, .detail = "twig.embed(path: string): Twig.RawHtml", .doc = "Read and cache a site-relative file (CSS, JS, SVG, HTML) as trusted raw content for inlining in LSX." },
    .{ .label = "render", .kind = 3, .detail = "twig.render(path: string, props?: table): string", .doc = "Compile and render a site-relative `.lsx` template to an HTML string." },
    .{ .label = "component", .kind = 3, .detail = "twig.component(path: string): fun(props?, children?): any", .doc = "Load a site-relative `.lsx` file as a reusable custom component (`<MyComp />`)." },
    .{ .label = "datastar", .kind = 9, .detail = "Twig.Datastar", .doc = "Bundled Datastar helpers (`script`, `signals`, `stream`)." },
    .{ .label = "db", .kind = 9, .detail = "Twig.DbModule", .doc = "Embedded SQLite3 and PostgreSQL database client (`open`, `null`)." },
    .{ .label = "log", .kind = 9, .detail = "Twig.Logger", .doc = "Site logger (callable as info, or via `.debug`, `.info`, `.warn`, `.error`, `.err`)." },
    .{ .label = "get", .kind = 3, .detail = "twig.get(path, handler, name?)", .doc = "Register a GET (and fallback HEAD) route handler." },
    .{ .label = "post", .kind = 3, .detail = "twig.post(path, handler, name?)", .doc = "Register a POST route handler." },
    .{ .label = "route", .kind = 3, .detail = "twig.route(path, method, handler, name?)", .doc = "Register a handler for a path pattern and HTTP method." },
    .{ .label = "url_for", .kind = 3, .detail = "twig.url_for(name, params?, query?): string", .doc = "Build a site-relative URL from a named route." },
    .{ .label = "redirect", .kind = 3, .detail = "twig.redirect(location, status?): Twig.Response", .doc = "Build a redirect response with a Location header." },
    .{ .label = "error_handler", .kind = 3, .detail = "twig.error_handler(status, handler)", .doc = "Register a handler for a server-generated 404 or 500 response." },
    .{ .label = "static", .kind = 3, .detail = "twig.static(prefix, directory)", .doc = "Serve static files from a site-relative directory under a URL prefix." },
    .{ .label = "json", .kind = 9, .detail = "Twig.Json", .doc = "JSON encoding/decoding (`twig.json(val, status?)`, `encode`, `decode`, `array`, `null`)." },
    .{ .label = "json_null", .kind = 21, .detail = "Twig.JsonNull", .doc = "Sentinel representing JSON `null` in decoded Datastar signals." },
};

const json_items = [_]CompletionItem{
    .{ .label = "encode", .kind = 3, .detail = "twig.json.encode(value): string", .doc = "Encode a Lua value into a UTF-8 JSON string." },
    .{ .label = "decode", .kind = 3, .detail = "twig.json.decode(text: string): any, string?", .doc = "Decode a JSON string into Lua values, returning `nil, err` on failure." },
    .{ .label = "array", .kind = 3, .detail = "twig.json.array(items?: table): table", .doc = "Mark a Lua table so empty tables encode as `[]` instead of `{}`." },
    .{ .label = "null", .kind = 21, .detail = "Twig.JsonNull", .doc = "Sentinel representing JSON `null`." },
};

const datastar_items = [_]CompletionItem{
    .{ .label = "script", .kind = 3, .detail = "twig.datastar.script(): string", .doc = "Return the `<script type=\"module\">` tag for Twig's bundled Datastar v1.0.5 client." },
    .{ .label = "signals", .kind = 3, .detail = "twig.datastar.signals(request): Twig.Signals?", .doc = "Read decoded signals from a Datastar request, or `nil` for ordinary requests." },
    .{ .label = "stream", .kind = 3, .detail = "twig.datastar.stream(callback): Twig.Stream", .doc = "Create an SSE response stream emitting `datastar-patch-elements` events." },
};

const db_items = [_]CompletionItem{
    .{ .label = "open", .kind = 3, .detail = "twig.db.open(dsn: string): Twig.Db", .doc = "Open a SQLite3 database path/`:memory:` or PostgreSQL `postgres://` URL." },
    .{ .label = "null", .kind = 21, .detail = "Twig.DbNull", .doc = "Sentinel for binding explicit SQL `NULL` inside parameter tables." },
};

const log_items = [_]CompletionItem{
    .{ .label = "debug", .kind = 3, .detail = "twig.log.debug(...)", .doc = "Log a debug message (shown only when running with `--debug`)." },
    .{ .label = "info", .kind = 3, .detail = "twig.log.info(...)", .doc = "Log an informational message (`info(site): ...`)." },
    .{ .label = "warn", .kind = 3, .detail = "twig.log.warn(...)", .doc = "Log a warning message (`warning(site): ...`)." },
    .{ .label = "error", .kind = 3, .detail = "twig.log.error(...)", .doc = "Log an error message (`error(site): ...`)." },
    .{ .label = "err", .kind = 3, .detail = "twig.log.err(...)", .doc = "Alias for `twig.log.error`." },
};

const HtmlTagDoc = struct {
    name: []const u8,
    doc: []const u8,
};

const html_tag_docs = [_]HtmlTagDoc{
    .{ .name = "a", .doc = "Creates a hyperlink to web pages, files, email addresses, locations in the same page, or anything else a URL can address." },
    .{ .name = "abbr", .doc = "Represents an abbreviation or acronym." },
    .{ .name = "address", .doc = "Provides contact information for its nearest `<article>` or `<body>` ancestor." },
    .{ .name = "area", .doc = "Defines an area inside an image map with predefined clickable regions." },
    .{ .name = "article", .doc = "Represents a self-contained composition intended to be independently distributable or reusable." },
    .{ .name = "aside", .doc = "Represents a portion of a document whose content is only indirectly related to the main content." },
    .{ .name = "audio", .doc = "Embeds sound content in documents." },
    .{ .name = "b", .doc = "Brings attention to text for utilitarian purposes without conveying extra importance." },
    .{ .name = "base", .doc = "Specifies the base URL to use for all relative URLs in a document." },
    .{ .name = "blockquote", .doc = "Indicates that the enclosed text is an extended quotation." },
    .{ .name = "body", .doc = "Represents the content of an HTML document. There can be only one `<body>` element per document." },
    .{ .name = "br", .doc = "Produces a line break in text." },
    .{ .name = "button", .doc = "Interactive element activated by a user to perform a programmable action." },
    .{ .name = "canvas", .doc = "Container for graphics drawn via scripting (2D or WebGL)." },
    .{ .name = "caption", .doc = "Specifies the caption (or title) of a `<table>`." },
    .{ .name = "cite", .doc = "Marks up the title of a cited creative work." },
    .{ .name = "code", .doc = "Displays its contents styled to indicate a short fragment of computer code." },
    .{ .name = "col", .doc = "Defines one or more columns in a column group represented by its parent `<colgroup>`." },
    .{ .name = "colgroup", .doc = "Defines a group of columns within a `<table>`." },
    .{ .name = "data", .doc = "Links a given piece of content with a machine-readable translation via its `value` attribute." },
    .{ .name = "datalist", .doc = "Contains a set of `<option>` elements representing recommended choices for other controls." },
    .{ .name = "dd", .doc = "Provides the description, definition, or value for the preceding `<dt>` term in a `<dl>`." },
    .{ .name = "del", .doc = "Represents a range of text that has been deleted from a document." },
    .{ .name = "details", .doc = "Creates a disclosure widget in which information is visible only when toggled open." },
    .{ .name = "dfn", .doc = "Indicates the term being defined within the context of a definition phrase or sentence." },
    .{ .name = "dialog", .doc = "Represents a modal or non-modal dialog box or other interactive component." },
    .{ .name = "div", .doc = "Generic container for flow content with no inherent semantic meaning." },
    .{ .name = "dl", .doc = "Represents a description list enclosing groups of `<dt>` terms and `<dd>` descriptions." },
    .{ .name = "dt", .doc = "Specifies a term in a description or definition list (`<dl>`)." },
    .{ .name = "em", .doc = "Marks text that has stress emphasis." },
    .{ .name = "embed", .doc = "Embeds external content at the specified point in the document." },
    .{ .name = "fieldset", .doc = "Groups several controls and labels within a web `<form>`." },
    .{ .name = "figcaption", .doc = "Represents a caption or legend describing the rest of the contents of its parent `<figure>`." },
    .{ .name = "figure", .doc = "Represents self-contained content, potentially with an optional `<figcaption>`." },
    .{ .name = "footer", .doc = "Represents a footer for its nearest ancestor sectioning content or sectioning root." },
    .{ .name = "form", .doc = "Represents a document section containing interactive controls for submitting information." },
    .{ .name = "h1", .doc = "Represents a level-1 section heading (highest section level)." },
    .{ .name = "h2", .doc = "Represents a level-2 section heading." },
    .{ .name = "h3", .doc = "Represents a level-3 section heading." },
    .{ .name = "h4", .doc = "Represents a level-4 section heading." },
    .{ .name = "h5", .doc = "Represents a level-5 section heading." },
    .{ .name = "h6", .doc = "Represents a level-6 section heading (lowest section level)." },
    .{ .name = "head", .doc = "Contains machine-readable metadata about the document (title, scripts, stylesheets)." },
    .{ .name = "header", .doc = "Represents introductory content, typically a group of introductory or navigational aids." },
    .{ .name = "hgroup", .doc = "Represents a heading grouped with secondary content such as subheadings or taglines." },
    .{ .name = "hr", .doc = "Represents a thematic break between paragraph-level elements." },
    .{ .name = "html", .doc = "Represents the root (top-level element) of an HTML document." },
    .{ .name = "i", .doc = "Represents text set off from normal text (idiomatic terms, technical terms, thoughts)." },
    .{ .name = "iframe", .doc = "Represents a nested browsing context, embedding another HTML page into the current one." },
    .{ .name = "img", .doc = "Embeds an image into the document." },
    .{ .name = "input", .doc = "Creates interactive controls for web-based forms to accept data from the user." },
    .{ .name = "ins", .doc = "Represents a range of text that has been added to a document." },
    .{ .name = "kbd", .doc = "Represents inline text denoting textual user input from a keyboard or other input device." },
    .{ .name = "label", .doc = "Represents a caption for an item in a user interface, associated with a form control." },
    .{ .name = "legend", .doc = "Represents a caption for the content of its parent `<fieldset>`." },
    .{ .name = "li", .doc = "Represents an item in an ordered (`<ol>`), unordered (`<ul>`), or `<menu>` list." },
    .{ .name = "link", .doc = "Specifies relationships between the current document and an external resource (such as stylesheets or icons)." },
    .{ .name = "main", .doc = "Represents the dominant content of the `<body>` of a document." },
    .{ .name = "map", .doc = "Used with `<area>` elements to define an image map." },
    .{ .name = "mark", .doc = "Represents text marked or highlighted for reference or notation purposes." },
    .{ .name = "menu", .doc = "Semantic alternative to `<ul>` representing an unordered list of interactive commands." },
    .{ .name = "meta", .doc = "Represents metadata that cannot be represented by other HTML meta-related elements (charset, viewport, description)." },
    .{ .name = "meter", .doc = "Represents either a scalar value within a known range or a fractional value." },
    .{ .name = "nav", .doc = "Represents a section of a page whose purpose is to provide navigation links." },
    .{ .name = "noscript", .doc = "Defines a section of HTML to be inserted if scripting is unsupported or disabled." },
    .{ .name = "object", .doc = "Represents an external resource treated as an image, nested browsing context, or plugin resource." },
    .{ .name = "ol", .doc = "Represents an ordered list of items, typically rendered as a numbered list." },
    .{ .name = "optgroup", .doc = "Creates a grouping of `<option>` elements within a `<select>`." },
    .{ .name = "option", .doc = "Defines an item contained in a `<select>`, `<optgroup>`, or `<datalist>`." },
    .{ .name = "output", .doc = "Container element into which a site or app can inject the results of a calculation or user action." },
    .{ .name = "p", .doc = "Represents a paragraph." },
    .{ .name = "picture", .doc = "Contains `<source>` elements and one `<img>` element to offer alternative versions of an image." },
    .{ .name = "pre", .doc = "Represents preformatted text presented exactly as written in the HTML file." },
    .{ .name = "progress", .doc = "Displays an indicator showing the completion progress of a task." },
    .{ .name = "q", .doc = "Indicates that the enclosed text is a short inline quotation." },
    .{ .name = "s", .doc = "Renders text with a strikethrough for things that are no longer relevant or accurate." },
    .{ .name = "samp", .doc = "Encloses inline text representing sample (or quoted) output from a computer program." },
    .{ .name = "script", .doc = "Embeds executable code or data (typically JavaScript)." },
    .{ .name = "search", .doc = "Represents a part of the document containing form controls or content related to searching or filtering." },
    .{ .name = "section", .doc = "Represents a generic standalone section of a document that does not have a more specific semantic element." },
    .{ .name = "select", .doc = "Represents a control that provides a menu of `<option>` choices." },
    .{ .name = "slot", .doc = "Placeholder inside a web component that you can fill with your own markup." },
    .{ .name = "small", .doc = "Represents side-comments and small print, like copyright and legal text." },
    .{ .name = "source", .doc = "Specifies one or more media resources for `<picture>`, `<audio>`, or `<video>`." },
    .{ .name = "span", .doc = "Generic inline container for phrasing content with no inherent semantic meaning." },
    .{ .name = "strong", .doc = "Indicates that its contents have strong importance, seriousness, or urgency." },
    .{ .name = "style", .doc = "Contains style information (CSS) for a document or part of a document." },
    .{ .name = "sub", .doc = "Specifies inline text displayed as subscript." },
    .{ .name = "summary", .doc = "Specifies a summary, caption, or legend for a `<details>` disclosure box." },
    .{ .name = "sup", .doc = "Specifies inline text displayed as superscript." },
    .{ .name = "svg", .doc = "Container defining a new coordinate system and viewport for Scalable Vector Graphics." },
    .{ .name = "table", .doc = "Represents tabular data presented in a two-dimensional table of rows and columns." },
    .{ .name = "tbody", .doc = "Encapsulates a set of table rows (`<tr>`) indicating the body of a `<table>`." },
    .{ .name = "td", .doc = "Defines a cell of a `<table>` that contains data." },
    .{ .name = "template", .doc = "Holds HTML that is not rendered immediately when a page loads but can be instantiated via JavaScript." },
    .{ .name = "textarea", .doc = "Represents a multi-line plain-text editing control." },
    .{ .name = "tfoot", .doc = "Encapsulates a set of table rows (`<tr>`) summarizing the columns of a `<table>`." },
    .{ .name = "th", .doc = "Defines a cell as the header of a group of table cells." },
    .{ .name = "thead", .doc = "Encapsulates a set of table rows (`<tr>`) defining the column headers of a `<table>`." },
    .{ .name = "time", .doc = "Represents a specific period in time (optionally with a machine-readable `datetime` attribute)." },
    .{ .name = "title", .doc = "Defines the document's title shown in a browser's title bar or page tab." },
    .{ .name = "tr", .doc = "Defines a row of cells in a `<table>`." },
    .{ .name = "track", .doc = "Specifies timed text tracks (subtitles, captions) for `<audio>` or `<video>`." },
    .{ .name = "u", .doc = "Represents inline text with a non-textual annotation." },
    .{ .name = "ul", .doc = "Represents an unordered list of items, typically rendered as a bulleted list." },
    .{ .name = "var", .doc = "Represents the name of a variable in a mathematical expression or programming context." },
    .{ .name = "video", .doc = "Embeds a media player which supports video playback into the document." },
    .{ .name = "wbr", .doc = "Represents a word break opportunity." },
};

const attr_items = [_]CompletionItem{
    .{ .label = "class", .kind = 10, .detail = "HTML attribute", .doc = "Space-separated class list (also accepts a Lua array of strings in LSX)." },
    .{ .label = "id", .kind = 10, .detail = "HTML attribute", .doc = "Unique element identifier (used by Datastar morphing)." },
    .{ .label = "href", .kind = 10, .detail = "HTML attribute", .doc = "Destination URL for links." },
    .{ .label = "src", .kind = 10, .detail = "HTML attribute", .doc = "Resource URL." },
    .{ .label = "type", .kind = 10, .detail = "HTML attribute", .doc = "Input, button, or script type." },
    .{ .label = "name", .kind = 10, .detail = "HTML attribute", .doc = "Form field or metadata name." },
    .{ .label = "value", .kind = 10, .detail = "HTML attribute", .doc = "Form control value." },
    .{ .label = "placeholder", .kind = 10, .detail = "HTML attribute", .doc = "Placeholder text for inputs." },
    .{ .label = "action", .kind = 10, .detail = "HTML attribute", .doc = "Form submission URL." },
    .{ .label = "method", .kind = 10, .detail = "HTML attribute", .doc = "HTTP method for form submission." },
    .{ .label = "rel", .kind = 10, .detail = "HTML attribute", .doc = "Relationship for `<link>` or `<a>`." },
    .{ .label = "alt", .kind = 10, .detail = "HTML attribute", .doc = "Alternative text for images." },
    .{ .label = "role", .kind = 10, .detail = "ARIA attribute", .doc = "ARIA landmark or widget role." },
    .{ .label = "tabindex", .kind = 10, .detail = "HTML attribute", .doc = "Keyboard focus order." },
    .{ .label = "hidden", .kind = 10, .detail = "Boolean attribute", .doc = "Hides the element." },
    .{ .label = "disabled", .kind = 10, .detail = "Boolean attribute", .doc = "Disables a form control." },
    .{ .label = "required", .kind = 10, .detail = "Boolean attribute", .doc = "Marks a form input as required." },
    .{ .label = "aria-label", .kind = 10, .detail = "ARIA attribute", .doc = "Accessible label string." },
    .{ .label = "aria-current", .kind = 10, .detail = "ARIA attribute", .doc = "Indicates the current item (e.g. `\"page\"`)." },
    .{ .label = "aria-labelledby", .kind = 10, .detail = "ARIA attribute", .doc = "ID of labelling element." },
    .{ .label = "aria-live", .kind = 10, .detail = "ARIA attribute", .doc = "Live region politeness (`polite`, `assertive`)." },
    .{ .label = "data-signals", .kind = 10, .detail = "Datastar attribute", .doc = "Declare reactive Datastar client signals (e.g. `{q: ''}`)." },
    .{ .label = "data-bind", .kind = 10, .detail = "Datastar attribute", .doc = "Two-way bind a form input to a Datastar signal." },
    .{ .label = "data-on:click", .kind = 10, .detail = "Datastar attribute", .doc = "Run a Datastar expression on click (e.g. `@post('/action')`)." },
    .{ .label = "data-on:input", .kind = 10, .detail = "Datastar attribute", .doc = "Run a Datastar expression on input events." },
    .{ .label = "data-on:submit", .kind = 10, .detail = "Datastar attribute", .doc = "Run a Datastar expression on form submit." },
    .{ .label = "data-show", .kind = 10, .detail = "Datastar attribute", .doc = "Conditionally show or hide an element based on a signal expression." },
    .{ .label = "data-text", .kind = 10, .detail = "Datastar attribute", .doc = "Bind element text content to a Datastar expression." },
    .{ .label = "data-class:", .kind = 10, .detail = "Datastar attribute", .doc = "Toggle a CSS class from a Datastar expression (`data-class:active`)." },
    .{ .label = "data-attr:", .kind = 10, .detail = "Datastar attribute", .doc = "Bind an HTML attribute from a Datastar expression (`data-attr:disabled`)." },
    .{ .label = "data-init", .kind = 10, .detail = "Datastar attribute", .doc = "Run a Datastar expression when the element initializes." },
    .{ .label = "data-indicator", .kind = 10, .detail = "Datastar attribute", .doc = "Signal name set to true while a Datastar request is in flight." },
};

const Diagnostic = struct {
    line: usize,
    col: usize,
    message: []const u8,
};

const DocState = struct {
    text: []u8,
    opened_in_luals: bool = false,
    has_lsx_error: bool = false,
    version: i64 = 1,
};

const Shared = struct {
    io: Io,
    gpa: Allocator,
    client_out: *Io.Writer,
    client_out_mutex: Io.Mutex = .init,
    luals_in: ?*Io.Writer = null,
    luals_in_mutex: Io.Mutex = .init,
    docs_mutex: Io.Mutex = .init,
    docs: std.StringHashMapUnmanaged(DocState) = .empty,
    has_luarc: bool = false,
    root_path: ?[]u8 = null,
    fallback_types_dir: ?[]u8 = null,

    fn writeClient(self: *Shared, json_body: []const u8) !void {
        try self.client_out_mutex.lock(self.io);
        defer self.client_out_mutex.unlock(self.io);
        try sendMessage(self.client_out, json_body);
    }

    fn writeLuaLs(self: *Shared, json_body: []const u8) !void {
        const out = self.luals_in orelse return;
        try self.luals_in_mutex.lock(self.io);
        defer self.luals_in_mutex.unlock(self.io);
        try sendMessage(out, json_body);
    }

    fn hasLsxError(self: *Shared, uri: []const u8) bool {
        self.docs_mutex.lock(self.io) catch return false;
        defer self.docs_mutex.unlock(self.io);
        if (self.docs.get(uri)) |doc| return doc.has_lsx_error;
        return false;
    }

    fn deinit(self: *Shared) void {
        {
            self.docs.lockPointers();
            defer self.docs.unlockPointers();
            var it = self.docs.iterator();
            while (it.next()) |entry| {
                self.gpa.free(entry.key_ptr.*);
                self.gpa.free(entry.value_ptr.text);
            }
        }
        self.docs.deinit(self.gpa);
        if (self.root_path) |r| self.gpa.free(r);
        if (self.fallback_types_dir) |d| self.gpa.free(d);
    }
};

pub fn run(io: Io, gpa: Allocator) !void {
    var in_buf: [16384]u8 = undefined;
    var out_buf: [16384]u8 = undefined;
    var stdin_reader = Io.File.stdin().reader(io, &in_buf);
    var stdout_writer = Io.File.stdout().writer(io, &out_buf);
    const in = &stdin_reader.interface;

    var shared: Shared = .{
        .io = io,
        .gpa = gpa,
        .client_out = &stdout_writer.interface,
    };
    defer shared.deinit();

    var luals_child: ?std.process.Child = null;
    var luals_in_buf: [16384]u8 = undefined;
    var luals_in_writer: ?Io.File.Writer = null;
    var luals_reader_task: ?Io.Future(void) = null;
    defer {
        if (luals_child) |*child| {
            if (shared.luals_in != null) {
                shared.writeLuaLs("{\"jsonrpc\":\"2.0\",\"method\":\"exit\",\"params\":null}") catch {};
            }
            if (luals_reader_task) |*task| task.cancel(io);
            child.kill(io);
        }
    }

    var shutdown_requested = false;

    while (true) {
        var arena_impl: std.heap.ArenaAllocator = .init(gpa);
        defer arena_impl.deinit();
        const arena = arena_impl.allocator();

        const raw = readLspMessage(arena, in) catch |err| switch (err) {
            error.EndOfStream => return,
            else => return err,
        };

        const parsed = std.json.parseFromSlice(std.json.Value, arena, raw, .{}) catch continue;
        const root = switch (parsed.value) {
            .object => |obj| obj,
            else => continue,
        };

        const method_val = root.get("method") orelse continue;
        const method = switch (method_val) {
            .string => |s| s,
            else => continue,
        };
        const id_val = root.get("id");
        const params = if (root.get("params")) |p| switch (p) {
            .object => |obj| obj,
            else => null,
        } else null;

        if (std.mem.eql(u8, method, "initialize")) {
            detectWorkspaceConfig(io, gpa, &shared, params);
            if (luals_child == null) {
                if (spawnLuaLs(io)) |child| {
                    luals_child = child;
                    luals_in_writer = luals_child.?.stdin.?.writer(io, &luals_in_buf);
                    shared.luals_in = &luals_in_writer.?.interface;

                    // Forward initialize to lua-language-server using a dedicated internal id (-9001).
                    var init_msg: std.ArrayList(u8) = .empty;
                    try init_msg.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"id\":-9001,\"method\":\"initialize\",\"params\":");
                    if (root.get("params")) |p_val| {
                        try appendJsonValue(arena, &init_msg, p_val, .none);
                    } else {
                        try init_msg.appendSlice(arena, "{}");
                    }
                    try init_msg.append(arena, '}');
                    try shared.writeLuaLs(init_msg.items);

                    luals_reader_task = try io.concurrent(luaLsReaderLoop, .{ &shared, luals_child.?.stdout.? });
                } else |_| {}
            }

            if (id_val) |id| {
                const body =
                    \\{"capabilities":{"textDocumentSync":1,"hoverProvider":true,"definitionProvider":true,"referencesProvider":true,"documentSymbolProvider":true,"renameProvider":true,"signatureHelpProvider":{"triggerCharacters":["(",","]},"completionProvider":{"triggerCharacters":[".",":","<"," "]}},"serverInfo":{"name":"twig","version":"0.1.0"}}
                ;
                try sendClientResult(arena, &shared, id, body);
            }
        } else if (std.mem.eql(u8, method, "initialized")) {
            if (shared.luals_in != null) {
                try shared.writeLuaLs("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
            }
        } else if (std.mem.eql(u8, method, "shutdown")) {
            shutdown_requested = true;
            if (shared.luals_in != null) {
                shared.writeLuaLs("{\"jsonrpc\":\"2.0\",\"id\":-9002,\"method\":\"shutdown\",\"params\":null}") catch {};
            }
            if (id_val) |id| {
                try sendClientResult(arena, &shared, id, "null");
            }
        } else if (std.mem.eql(u8, method, "exit")) {
            if (shared.luals_in != null) {
                shared.writeLuaLs("{\"jsonrpc\":\"2.0\",\"method\":\"exit\",\"params\":null}") catch {};
            }
            if (!shutdown_requested) std.process.exit(1);
            return;
        } else if (std.mem.eql(u8, method, "textDocument/didOpen")) {
            if (params) |p| {
                if (getSubObject(p, "textDocument")) |td| {
                    const uri = getString(td, "uri") orelse continue;
                    const text = getString(td, "text") orelse continue;
                    const ver = getI64(td, "version") orelse 1;
                    try handleDocUpdate(gpa, arena, &shared, uri, text, ver);
                }
            }
        } else if (std.mem.eql(u8, method, "textDocument/didChange")) {
            if (params) |p| {
                const td = getSubObject(p, "textDocument") orelse continue;
                const uri = getString(td, "uri") orelse continue;
                const ver = getI64(td, "version") orelse 1;
                const changes = p.get("contentChanges") orelse continue;
                if (changes == .array and changes.array.items.len > 0) {
                    const last = changes.array.items[changes.array.items.len - 1];
                    if (last == .object) {
                        if (getString(last.object, "text")) |text| {
                            try handleDocUpdate(gpa, arena, &shared, uri, text, ver);
                        }
                    }
                }
            }
        } else if (std.mem.eql(u8, method, "textDocument/didSave")) {
            if (params) |p| {
                const td = getSubObject(p, "textDocument") orelse continue;
                const uri = getString(td, "uri") orelse continue;
                if (shared.luals_in != null) {
                    var msg: std.ArrayList(u8) = .empty;
                    const vuri = try toVirtualLuaUri(arena, uri);
                    try msg.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didSave\",\"params\":{\"textDocument\":{\"uri\":");
                    try appendJsonString(arena, &msg, vuri);
                    try msg.appendSlice(arena, "}}}");
                    shared.writeLuaLs(msg.items) catch {};
                }
            }
        } else if (std.mem.eql(u8, method, "textDocument/didClose")) {
            if (params) |p| {
                const td = getSubObject(p, "textDocument") orelse continue;
                const uri = getString(td, "uri") orelse continue;
                var was_opened = false;
                {
                    try shared.docs_mutex.lock(io);
                    defer shared.docs_mutex.unlock(io);
                    if (shared.docs.fetchRemove(uri)) |kv| {
                        was_opened = kv.value.opened_in_luals;
                        gpa.free(kv.key);
                        gpa.free(kv.value.text);
                    }
                }
                if (was_opened and shared.luals_in != null) {
                    var msg: std.ArrayList(u8) = .empty;
                    const vuri = try toVirtualLuaUri(arena, uri);
                    try msg.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didClose\",\"params\":{\"textDocument\":{\"uri\":");
                    try appendJsonString(arena, &msg, vuri);
                    try msg.appendSlice(arena, "}}}");
                    shared.writeLuaLs(msg.items) catch {};
                }
                try sendClientDiagnostics(arena, &shared, uri, null);
            }
        } else if (std.mem.eql(u8, method, "textDocument/completion")) {
            if (id_val) |id| {
                const ctx = try getDocPosContext(arena, &shared, params);
                if (ctx) |c| {
                    const offset = lineColToOffset(c.text, c.line, c.col);
                    const prefix = c.text[0..offset];
                    if (inOpenTagName(prefix) or inOpenTagAttrs(prefix)) {
                        var result_json: std.ArrayList(u8) = .empty;
                        try buildMarkupCompletions(io, arena, shared.root_path, &result_json, c.text, offset);
                        try sendClientResult(arena, &shared, id, result_json.items);
                        continue;
                    }
                    if (shared.luals_in != null and c.opened_in_luals) {
                        try forwardToLuaLs(arena, &shared, parsed.value);
                        continue;
                    }
                    var fallback_json: std.ArrayList(u8) = .empty;
                    try buildFallbackLuaCompletions(arena, &fallback_json, prefix);
                    try sendClientResult(arena, &shared, id, fallback_json.items);
                    continue;
                }
                try sendClientResult(arena, &shared, id, "[]");
            }
        } else if (std.mem.eql(u8, method, "textDocument/hover")) {
            if (id_val) |id| {
                const ctx = try getDocPosContext(arena, &shared, params);
                if (ctx) |c| {
                    const offset = lineColToOffset(c.text, c.line, c.col);
                    if (try buildComponentHover(io, arena, shared.root_path, c.uri, c.text, offset)) |hover| {
                        try sendClientResult(arena, &shared, id, hover);
                        continue;
                    }
                    if (try buildHtmlTagHover(arena, c.text, offset)) |hover| {
                        try sendClientResult(arena, &shared, id, hover);
                        continue;
                    }
                    if (inOpenTagAttrs(c.text[0..offset])) {
                        const hover = try buildAttrHover(arena, c.text, offset);
                        try sendClientResult(arena, &shared, id, hover orelse "null");
                        continue;
                    }
                    if (shared.luals_in != null and c.opened_in_luals) {
                        try forwardToLuaLs(arena, &shared, parsed.value);
                        continue;
                    }
                    const hover = try buildFallbackHover(arena, c.text, offset);
                    try sendClientResult(arena, &shared, id, hover orelse "null");
                    continue;
                }
                try sendClientResult(arena, &shared, id, "null");
            }
        } else if (isForwardableLuaLsRequest(method)) {
            if (id_val) |id| {
                if (std.mem.eql(u8, method, "textDocument/definition")) {
                    if (try getDocPosContext(arena, &shared, params)) |c| {
                        const offset = lineColToOffset(c.text, c.line, c.col);
                        if (try buildComponentDefinition(io, arena, shared.root_path, c.uri, c.text, offset)) |loc_json| {
                            try sendClientResult(arena, &shared, id, loc_json);
                            continue;
                        }
                    }
                }
                if (shared.luals_in != null) {
                    try forwardToLuaLs(arena, &shared, parsed.value);
                } else {
                    try sendClientResult(arena, &shared, id, "null");
                }
            }
        } else if (id_val) |id| {
            try sendClientResult(arena, &shared, id, "null");
        }
    }
}

fn isForwardableLuaLsRequest(method: []const u8) bool {
    return std.mem.eql(u8, method, "textDocument/definition") or
        std.mem.eql(u8, method, "textDocument/typeDefinition") or
        std.mem.eql(u8, method, "textDocument/signatureHelp") or
        std.mem.eql(u8, method, "textDocument/references") or
        std.mem.eql(u8, method, "textDocument/documentSymbol") or
        std.mem.eql(u8, method, "textDocument/rename");
}

fn spawnLuaLs(io: Io) !std.process.Child {
    return std.process.spawn(io, .{
        .argv = &.{"lua-language-server"},
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
}

fn envDir(name: [*:0]const u8) ?[]const u8 {
    const raw = std.c.getenv(name) orelse return null;
    const slice = std.mem.span(raw);
    return if (slice.len > 0) slice else null;
}

fn createPrivateTempDir(io: Io, gpa: Allocator) ?[]u8 {
    if (!unix) return null;
    var rand_bytes: [8]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const path = std.fmt.allocPrintSentinel(gpa, "/tmp/twig-lsp-types-{s}", .{hex}, 0) catch return null;
    if (std.c.mkdir(path.ptr, 0o700) != 0) {
        gpa.free(path);
        return null;
    }
    // Return non-sentinel slice with matching allocation length? Keep sentinel-free dupe so gpa.free matches.
    defer gpa.free(path);
    return gpa.dupe(u8, path) catch null;
}

fn resolveFallbackTypesDir(io: Io, gpa: Allocator) ?[]u8 {
    if (envDir("XDG_CACHE_HOME")) |cache_home| {
        return std.fs.path.join(gpa, &.{ cache_home, "twig", "lsp-types" }) catch null;
    }
    if (envDir("HOME")) |home| {
        return std.fs.path.join(gpa, &.{ home, ".cache", "twig", "lsp-types" }) catch null;
    }
    if (envDir("XDG_RUNTIME_DIR")) |runtime_dir| {
        return std.fs.path.join(gpa, &.{ runtime_dir, "twig", "lsp-types" }) catch null;
    }
    if (!unix) {
        if (envDir("LOCALAPPDATA")) |local_app_data| {
            return std.fs.path.join(gpa, &.{ local_app_data, "twig", "lsp-types" }) catch null;
        }
    }
    return createPrivateTempDir(io, gpa);
}

fn writeFileNoFollow(io: Io, dir: Io.Dir, name: [:0]const u8, content: []const u8) !void {
    if (!unix) {
        try dir.writeFile(io, .{ .sub_path = name, .data = content });
        return;
    }
    const flags: std.posix.O = .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .TRUNC = true,
        .CLOEXEC = true,
        .NOFOLLOW = true,
    };
    const fd = std.c.openat(dir.handle, name.ptr, flags, @as(std.posix.mode_t, 0o600));
    if (std.posix.errno(fd) != .SUCCESS) return error.WriteFailed;
    const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    defer file.close(io);
    var write_buf: [4096]u8 = undefined;
    var writer = file.writer(io, &write_buf);
    try writer.interface.writeAll(content);
    try writer.interface.flush();
}

fn writeTypesBundle(io: Io, dir: Io.Dir) !void {
    dir.createDirPath(io, "twig") catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    var sub_dir = try dir.openDir(io, "twig", .{ .follow_symlinks = false });
    defer sub_dir.close(io);

    for (embedded_type_files) |spec| {
        if (std.mem.startsWith(u8, spec.sub_path, "twig/")) {
            const name_slice = spec.sub_path["twig/".len..];
            var name_buf: [64]u8 = undefined;
            if (name_slice.len >= name_buf.len) continue;
            @memcpy(name_buf[0..name_slice.len], name_slice);
            name_buf[name_slice.len] = 0;
            try writeFileNoFollow(io, sub_dir, name_buf[0..name_slice.len :0], spec.content);
        } else {
            var name_buf: [64]u8 = undefined;
            if (spec.sub_path.len >= name_buf.len) continue;
            @memcpy(name_buf[0..spec.sub_path.len], spec.sub_path);
            name_buf[spec.sub_path.len] = 0;
            try writeFileNoFollow(io, dir, name_buf[0..spec.sub_path.len :0], spec.content);
        }
    }
}

/// Export embedded Twig LuaLS type definitions into the per-user cache
/// directory (`$XDG_CACHE_HOME/twig/lsp-types` or `~/.cache/twig/lsp-types`).
/// Returns the allocated cache directory path on success.
pub fn syncCachedTypes(io: Io, gpa: Allocator) ?[]u8 {
    const types_dir = resolveFallbackTypesDir(io, gpa) orelse return null;
    Io.Dir.cwd().createDirPath(io, types_dir) catch {
        gpa.free(types_dir);
        return null;
    };
    var dir = Io.Dir.cwd().openDir(io, types_dir, .{ .follow_symlinks = false }) catch {
        gpa.free(types_dir);
        return null;
    };
    defer dir.close(io);
    writeTypesBundle(io, dir) catch {
        gpa.free(types_dir);
        return null;
    };
    return types_dir;
}

fn detectWorkspaceConfig(io: Io, gpa: Allocator, shared: *Shared, params: ?std.json.ObjectMap) void {
    // Always keep the per-user cached type bundle up to date with this binary.
    const types_dir = syncCachedTypes(io, gpa);

    const p = params orelse {
        if (types_dir) |d| gpa.free(d);
        return;
    };
    const root_uri = getString(p, "rootUri") orelse {
        if (types_dir) |d| gpa.free(d);
        return;
    };
    if (!std.mem.startsWith(u8, root_uri, "file://")) {
        if (types_dir) |d| gpa.free(d);
        return;
    }
    const root_path = root_uri["file://".len..];
    if (shared.root_path) |old| gpa.free(old);
    shared.root_path = gpa.dupe(u8, root_path) catch null;

    const luarc = std.fs.path.join(gpa, &.{ root_path, ".luarc.json" }) catch {
        if (types_dir) |d| gpa.free(d);
        return;
    };
    defer gpa.free(luarc);
    const luarc_c = std.fs.path.join(gpa, &.{ root_path, ".luarc.jsonc" }) catch {
        if (types_dir) |d| gpa.free(d);
        return;
    };
    defer gpa.free(luarc_c);

    if (Io.Dir.cwd().statFile(io, luarc, .{}) catch null != null or
        Io.Dir.cwd().statFile(io, luarc_c, .{}) catch null != null)
    {
        shared.has_luarc = true;
        if (types_dir) |d| gpa.free(d);
        return;
    }

    // No .luarc.json in workspace: pass the cached embedded types to LuaLS.
    shared.fallback_types_dir = types_dir;
}

fn luaLsReaderLoop(shared: *Shared, stdout_file: Io.File) void {
    var read_buf: [16384]u8 = undefined;
    var reader = stdout_file.reader(shared.io, &read_buf);
    const in = &reader.interface;

    while (true) {
        var arena_impl: std.heap.ArenaAllocator = .init(shared.gpa);
        defer arena_impl.deinit();
        const arena = arena_impl.allocator();

        const raw = readLspMessage(arena, in) catch return;
        const parsed = std.json.parseFromSlice(std.json.Value, arena, raw, .{}) catch continue;
        const root = switch (parsed.value) {
            .object => |obj| obj,
            else => continue,
        };

        // Internal initialize / shutdown responses from LuaLS
        if (root.get("method") == null) {
            if (root.get("id")) |id| {
                if (id == .integer and (id.integer == -9001 or id.integer == -9002)) {
                    continue;
                }
            }
            // Response to a forwarded client request: rewrite `.lsx.lua` -> `.lsx` and relay to client.
            var out_buf: std.ArrayList(u8) = .empty;
            appendJsonValue(arena, &out_buf, parsed.value, .from_virtual) catch continue;
            shared.writeClient(out_buf.items) catch return;
            continue;
        }

        const method_val = root.get("method").?;
        const method = switch (method_val) {
            .string => |s| s,
            else => continue,
        };

        // Server-to-client requests from LuaLS must receive a response so LuaLS doesn't stall.
        if (root.get("id")) |srv_id| {
            if (std.mem.eql(u8, method, "workspace/configuration")) {
                replyLuaLsConfiguration(arena, shared, srv_id, root.get("params")) catch {};
            } else {
                var resp: std.ArrayList(u8) = .empty;
                resp.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"id\":") catch continue;
                appendJsonValue(arena, &resp, srv_id, .none) catch continue;
                resp.appendSlice(arena, ",\"result\":null}") catch continue;
                shared.writeLuaLs(resp.items) catch {};
            }
            continue;
        }

        // Notifications from LuaLS: forward diagnostics for `.lsx.lua` virtual buffers back as `.lsx`.
        if (std.mem.eql(u8, method, "textDocument/publishDiagnostics")) {
            const p = if (root.get("params")) |pv| switch (pv) {
                .object => |o| o,
                else => continue,
            } else continue;
            const uri = getString(p, "uri") orelse continue;
            if (!std.mem.endsWith(u8, uri, ".lsx.lua")) continue;
            const real_uri = uri[0 .. uri.len - ".lua".len];
            // If Twig's own LSX transpiler already flagged a syntax error, keep that diagnostic.
            if (shared.hasLsxError(real_uri)) continue;

            var out_buf: std.ArrayList(u8) = .empty;
            formatFilteredPublishDiagnostics(arena, &out_buf, p) catch continue;
            shared.writeClient(out_buf.items) catch return;
        }
    }
}

fn isIgnoredVirtualDiagnostic(diag_val: std.json.Value) bool {
    const obj = switch (diag_val) {
        .object => |o| o,
        else => return false,
    };
    const code = getString(obj, "code") orelse return false;
    return std.mem.eql(u8, code, "trailing-space") or
        std.mem.eql(u8, code, "codestyle-check");
}

fn formatFilteredPublishDiagnostics(
    arena: Allocator,
    out: *std.ArrayList(u8),
    params: std.json.ObjectMap,
) !void {
    try out.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{");
    var first_key = true;
    var it = params.iterator();
    while (it.next()) |kv| {
        if (!first_key) try out.append(arena, ',');
        first_key = false;
        try appendJsonString(arena, out, kv.key_ptr.*);
        try out.append(arena, ':');
        if (std.mem.eql(u8, kv.key_ptr.*, "diagnostics") and kv.value_ptr.* == .array) {
            try out.append(arena, '[');
            var first_diag = true;
            for (kv.value_ptr.array.items) |item| {
                if (isIgnoredVirtualDiagnostic(item)) continue;
                if (!first_diag) try out.append(arena, ',');
                first_diag = false;
                try appendJsonValue(arena, out, item, .from_virtual);
            }
            try out.append(arena, ']');
        } else {
            try appendJsonValue(arena, out, kv.value_ptr.*, .from_virtual);
        }
    }
    try out.appendSlice(arena, "}}");
}

fn replyLuaLsConfiguration(arena: Allocator, shared: *Shared, id: std.json.Value, params_opt: ?std.json.Value) !void {
    var count: usize = 1;
    if (params_opt) |pv| {
        if (pv == .object) {
            if (pv.object.get("items")) |items| {
                if (items == .array) count = items.array.items.len;
            }
        }
    }

    var resp: std.ArrayList(u8) = .empty;
    try resp.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"id\":");
    try appendJsonValue(arena, &resp, id, .none);
    try resp.appendSlice(arena, ",\"result\":[");
    for (0..count) |i| {
        if (i > 0) try resp.append(arena, ',');
        if (!shared.has_luarc and shared.fallback_types_dir != null) {
            try resp.appendSlice(arena, "{\"runtime\":{\"version\":\"Lua 5.5\"},\"diagnostics\":{\"disable\":[\"trailing-space\"]},\"workspace\":{\"checkThirdParty\":false,\"library\":[");
            try appendJsonString(arena, &resp, shared.fallback_types_dir.?);
            try resp.appendSlice(arena, "]}}");
        } else {
            try resp.appendSlice(arena, "{\"diagnostics\":{\"disable\":[\"trailing-space\"]}}");
        }
    }
    try resp.appendSlice(arena, "]}");
    try shared.writeLuaLs(resp.items);
}

fn handleDocUpdate(
    gpa: Allocator,
    arena: Allocator,
    shared: *Shared,
    uri: []const u8,
    text: []const u8,
    version: i64,
) !void {
    const lsx_diag: ?Diagnostic = blk: {
        var transpile_diag: lsx.Diagnostics = .{};
        const gen = lsx.transpileLSXWithOptions(arena, text, uri, .{ .diagnostics = &transpile_diag }) catch |err| {
            const msg = switch (err) {
                error.BadSyntax => arena.dupe(u8, if (transpile_diag.message.len != 0) transpile_diag.message else "LSX syntax error") catch "LSX syntax error",
                error.OutOfMemory => "out of memory while parsing LSX",
            };
            break :blk .{
                .line = transpile_diag.getLine() -| 1,
                .col = transpile_diag.getColumn() -| 1,
                .message = msg,
            };
        };
        _ = gen;
        break :blk null;
    };

    const has_lsx_err = lsx_diag != null;
    var opened_in_luals = false;
    {
        try shared.docs_mutex.lock(shared.io);
        defer shared.docs_mutex.unlock(shared.io);
        const duped_text = try gpa.dupe(u8, text);
        errdefer gpa.free(duped_text);

        if (shared.docs.getPtr(uri)) |existing| {
            shared.docs.lockPointers();
            defer shared.docs.unlockPointers();
            gpa.free(existing.text);
            existing.text = duped_text;
            existing.has_lsx_error = has_lsx_err;
            existing.version = version;
            opened_in_luals = existing.opened_in_luals;
        } else {
            const duped_uri = try gpa.dupe(u8, uri);
            errdefer gpa.free(duped_uri);
            try shared.docs.put(gpa, duped_uri, .{
                .text = duped_text,
                .opened_in_luals = false,
                .has_lsx_error = has_lsx_err,
                .version = version,
            });
        }
    }

    if (lsx_diag) |d| {
        try sendClientDiagnostics(arena, shared, uri, d);
        return;
    }

    if (shared.luals_in != null) {
        const projected = try projectLsxToLua(arena, text);
        const vuri = try toVirtualLuaUri(arena, uri);

        var msg: std.ArrayList(u8) = .empty;
        if (!opened_in_luals) {
            try msg.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":");
            try appendJsonString(arena, &msg, vuri);
            try msg.print(arena, ",\"languageId\":\"lua\",\"version\":{d},\"text\":", .{version});
            try appendJsonString(arena, &msg, projected);
            try msg.appendSlice(arena, "}}}");
            try shared.writeLuaLs(msg.items);

            try shared.docs_mutex.lock(shared.io);
            defer shared.docs_mutex.unlock(shared.io);
            if (shared.docs.getPtr(uri)) |doc| doc.opened_in_luals = true;
        } else {
            try msg.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":");
            try appendJsonString(arena, &msg, vuri);
            try msg.print(arena, ",\"version\":{d}}},\"contentChanges\":[{{\"text\":", .{version});
            try appendJsonString(arena, &msg, projected);
            try msg.appendSlice(arena, "}]}}");
            try shared.writeLuaLs(msg.items);
        }
        // Clear any previous LSX transpiler diagnostic while LuaLS computes Lua diagnostics.
        try sendClientDiagnostics(arena, shared, uri, null);
    } else {
        // Fallback when lua-language-server is not installed: run zlua syntax check.
        const diag = checkLsx(gpa, arena, uri, text);
        try sendClientDiagnostics(arena, shared, uri, diag);
    }
}

const DocPosContext = struct {
    uri: []const u8,
    text: []u8,
    line: usize,
    col: usize,
    opened_in_luals: bool,
};

fn getDocPosContext(arena: Allocator, shared: *Shared, params: ?std.json.ObjectMap) !?DocPosContext {
    const p = params orelse return null;
    const td = getSubObject(p, "textDocument") orelse return null;
    const pos = getSubObject(p, "position") orelse return null;
    const uri = getString(td, "uri") orelse return null;
    const line = getUsize(pos, "line") orelse return null;
    const col = getUsize(pos, "character") orelse return null;

    try shared.docs_mutex.lock(shared.io);
    defer shared.docs_mutex.unlock(shared.io);
    const doc = shared.docs.get(uri) orelse return null;
    return .{
        .uri = try arena.dupe(u8, uri),
        .text = try arena.dupe(u8, doc.text),
        .line = line,
        .col = col,
        .opened_in_luals = doc.opened_in_luals,
    };
}

fn forwardToLuaLs(arena: Allocator, shared: *Shared, value: std.json.Value) !void {
    var buf: std.ArrayList(u8) = .empty;
    try appendJsonValue(arena, &buf, value, .to_virtual);
    try shared.writeLuaLs(buf.items);
}

fn toVirtualLuaUri(arena: Allocator, uri: []const u8) ![]const u8 {
    if (std.mem.endsWith(u8, uri, ".lsx")) {
        return std.fmt.allocPrint(arena, "{s}.lua", .{uri});
    }
    return uri;
}

const UriRewrite = enum { none, to_virtual, from_virtual };

fn appendJsonValue(arena: Allocator, out: *std.ArrayList(u8), val: std.json.Value, rewrite: UriRewrite) !void {
    switch (val) {
        .null => try out.appendSlice(arena, "null"),
        .bool => |b| try out.appendSlice(arena, if (b) "true" else "false"),
        .integer => |n| try out.print(arena, "{d}", .{n}),
        .float => |f| try out.print(arena, "{d}", .{f}),
        .number_string => |s| try out.appendSlice(arena, s),
        .string => |s| {
            switch (rewrite) {
                .none => try appendJsonString(arena, out, s),
                .to_virtual => {
                    if (std.mem.startsWith(u8, s, "file://") and std.mem.endsWith(u8, s, ".lsx")) {
                        const v = try std.fmt.allocPrint(arena, "{s}.lua", .{s});
                        try appendJsonString(arena, out, v);
                    } else {
                        try appendJsonString(arena, out, s);
                    }
                },
                .from_virtual => {
                    if (std.mem.startsWith(u8, s, "file://") and std.mem.endsWith(u8, s, ".lsx.lua")) {
                        try appendJsonString(arena, out, s[0 .. s.len - ".lua".len]);
                    } else {
                        try appendJsonString(arena, out, s);
                    }
                },
            }
        },
        .array => |arr| {
            try out.append(arena, '[');
            for (arr.items, 0..) |item, i| {
                if (i > 0) try out.append(arena, ',');
                try appendJsonValue(arena, out, item, rewrite);
            }
            try out.append(arena, ']');
        },
        .object => |obj| {
            try out.append(arena, '{');
            var it = obj.iterator();
            var first = true;
            while (it.next()) |entry| {
                if (!first) try out.append(arena, ',');
                first = false;
                // Rewrite URI keys in WorkspaceEdit.changes as well.
                const key = entry.key_ptr.*;
                if (rewrite == .from_virtual and std.mem.startsWith(u8, key, "file://") and std.mem.endsWith(u8, key, ".lsx.lua")) {
                    try appendJsonString(arena, out, key[0 .. key.len - ".lua".len]);
                } else if (rewrite == .to_virtual and std.mem.startsWith(u8, key, "file://") and std.mem.endsWith(u8, key, ".lsx")) {
                    const v = try std.fmt.allocPrint(arena, "{s}.lua", .{key});
                    try appendJsonString(arena, out, v);
                } else {
                    try appendJsonString(arena, out, key);
                }
                try out.append(arena, ':');
                try appendJsonValue(arena, out, entry.value_ptr.*, rewrite);
            }
            try out.append(arena, '}');
        },
    }
}

/// Projects an LSX document into a valid Lua document with EXACT 1-to-1 byte,
/// line, and column preservation:
/// - All Lua code outside LSX tags stays verbatim at the exact same offsets.
/// - Each outermost LSX element/fragment becomes a Lua table `{ ... }`.
/// - All `{ expr }` child and attribute interpolations keep `expr` verbatim at
///   its exact offset, separated by `,` inside the table.
/// - Capitalized custom component names (`<Notice ...>`) stay verbatim inside
///   the table followed by `,`, so LuaLS resolves their definitions & usage.
/// - Static HTML markup, attributes, comments, and text become spaces while
///   preserving every `\n`.
pub fn projectLsxToLua(arena: Allocator, source: []const u8) ![]u8 {
    const out = try arena.alloc(u8, source.len);
    var p: Projector = .{ .src = source, .out = out };
    p.scanLua(false);
    return out;
}

const Projector = struct {
    src: []const u8,
    out: []u8,
    pos: usize = 0,

    fn copyBytes(self: *Projector, end: usize) void {
        const limit = @min(end, self.src.len);
        @memcpy(self.out[self.pos..limit], self.src[self.pos..limit]);
        self.pos = limit;
    }

    fn blankBytes(self: *Projector, end: usize) void {
        const limit = @min(end, self.src.len);
        while (self.pos < limit) : (self.pos += 1) {
            self.out[self.pos] = if (self.src[self.pos] == '\n') '\n' else ' ';
        }
    }

    fn emitByte(self: *Projector, b: u8) void {
        if (self.pos < self.src.len) {
            self.out[self.pos] = if (self.src[self.pos] == '\n') '\n' else b;
            self.pos += 1;
        }
    }

    fn scanLua(self: *Projector, stop_on_close_brace: bool) void {
        var brace_depth: usize = 0;
        var expr_start = true;

        while (self.pos < self.src.len) {
            const ch = self.src[self.pos];

            if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') {
                self.copyBytes(self.pos + 1);
                continue;
            }

            // Lua comments: --[[...]] or --...
            if (ch == '-' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '-') {
                if (matchLongBracket(self.src, self.pos + 2)) |end| {
                    self.copyBytes(end);
                } else {
                    const nl = std.mem.indexOfScalarPos(u8, self.src, self.pos + 2, '\n') orelse self.src.len;
                    self.copyBytes(nl);
                }
                continue;
            }

            // Long bracket strings: [[...]] / [=[...]=]
            if (ch == '[' and self.pos + 1 < self.src.len and (self.src[self.pos + 1] == '[' or self.src[self.pos + 1] == '=')) {
                if (matchLongBracket(self.src, self.pos)) |end| {
                    self.copyBytes(end);
                    expr_start = false;
                    continue;
                }
            }

            // Quoted strings
            if (ch == '"' or ch == '\'') {
                const end = scanQuotedString(self.src, self.pos);
                self.copyBytes(end);
                expr_start = false;
                continue;
            }

            // LSX expression start
            if (expr_start and ch == '<' and isLsxStart(self.src, self.pos)) {
                self.scanLsxOuter();
                expr_start = false;
                continue;
            }

            if (ch == '{') {
                brace_depth += 1;
                self.copyBytes(self.pos + 1);
                expr_start = true;
                continue;
            }

            if (ch == '}') {
                if (stop_on_close_brace and brace_depth == 0) {
                    return;
                }
                if (brace_depth > 0) brace_depth -= 1;
                self.copyBytes(self.pos + 1);
                expr_start = false;
                continue;
            }

            // Identifiers & keywords
            if (std.ascii.isAlphabetic(ch) or ch == '_') {
                const start = self.pos;
                var end = start + 1;
                while (end < self.src.len and (std.ascii.isAlphanumeric(self.src[end]) or self.src[end] == '_')) end += 1;
                const word = self.src[start..end];
                self.copyBytes(end);
                expr_start = isLuaExprPrefixKeyword(word);
                continue;
            }

            // Numbers
            if (std.ascii.isDigit(ch)) {
                var end = self.pos + 1;
                while (end < self.src.len and (std.ascii.isAlphanumeric(self.src[end]) or self.src[end] == '.')) end += 1;
                self.copyBytes(end);
                expr_start = false;
                continue;
            }

            // Multi-char vararg `...`
            if (ch == '.' and self.pos + 2 < self.src.len and self.src[self.pos + 1] == '.' and self.src[self.pos + 2] == '.') {
                self.copyBytes(self.pos + 3);
                expr_start = false;
                continue;
            }

            // Other punctuation / operators
            self.copyBytes(self.pos + 1);
            expr_start = (ch != ')' and ch != ']');
        }
    }

    fn scanLsxOuter(self: *Projector) void {
        const start_pos = self.pos;
        // Replace the opening `<` with `{` to form a single flattened Lua table.
        self.scanLsxElement(true);
        // Ensure opening byte became `{` and final byte became `}`.
        if (start_pos < self.out.len and self.src[start_pos] == '<') {
            self.out[start_pos] = '{';
        }
        if (self.pos > start_pos and self.src[self.pos - 1] == '>') {
            self.out[self.pos - 1] = '}';
        }
    }

    fn scanLsxElement(self: *Projector, is_outer: bool) void {
        _ = is_outer;
        // Fragment: <> ... </>
        if (self.pos + 1 < self.src.len and self.src[self.pos] == '<' and self.src[self.pos + 1] == '>') {
            self.blankBytes(self.pos + 2);
            self.scanLsxChildren("");
            return;
        }

        // Doctype: <!DOCTYPE ...>
        if (self.pos + 9 <= self.src.len and std.ascii.eqlIgnoreCase(self.src[self.pos .. self.pos + 9], "<!doctype")) {
            const gt = std.mem.indexOfScalarPos(u8, self.src, self.pos + 9, '>') orelse self.src.len - 1;
            self.blankBytes(gt + 1);
            return;
        }

        // Opening tag `<TagName ...>`
        self.blankBytes(self.pos + 1); // `<`
        const name_start = self.pos;
        while (self.pos < self.src.len and (std.ascii.isAlphanumeric(self.src[self.pos]) or self.src[self.pos] == '_' or self.src[self.pos] == '-')) {
            self.pos += 1;
        }
        const tag_name = self.src[name_start..self.pos];
        const is_component = tag_name.len > 0 and tag_name[0] >= 'A' and tag_name[0] <= 'Z';
        var need_comma = false;
        if (is_component) {
            @memcpy(self.out[name_start..self.pos], tag_name);
            need_comma = true;
        } else {
            var k = name_start;
            while (k < self.pos) : (k += 1) self.out[k] = ' ';
        }

        var self_closing = false;
        while (self.pos < self.src.len) {
            const ch = self.src[self.pos];
            if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') {
                if (need_comma and ch != '\n') {
                    self.emitByte(',');
                    need_comma = false;
                } else {
                    self.blankBytes(self.pos + 1);
                }
                continue;
            }
            if (ch == '/' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '>') {
                if (need_comma) {
                    self.emitByte(',');
                    need_comma = false;
                } else {
                    self.blankBytes(self.pos + 1);
                }
                self.blankBytes(self.pos + 1); // `>` (outer caller turns final `>` into `}`)
                self_closing = true;
                break;
            }
            if (ch == '>') {
                if (need_comma) {
                    self.emitByte(',');
                    need_comma = false;
                } else {
                    self.blankBytes(self.pos + 1);
                }
                break;
            }
            // Attribute name
            if (std.ascii.isAlphabetic(ch) or ch == '_' or ch == ':') {
                while (self.pos < self.src.len and (std.ascii.isAlphanumeric(self.src[self.pos]) or self.src[self.pos] == '_' or self.src[self.pos] == '-' or self.src[self.pos] == ':')) {
                    if (need_comma) {
                        self.emitByte(',');
                        need_comma = false;
                    } else {
                        self.blankBytes(self.pos + 1);
                    }
                }
                self.blankWhitespace();
                if (self.pos < self.src.len and self.src[self.pos] == '=') {
                    self.blankBytes(self.pos + 1);
                    self.blankWhitespace();
                    if (self.pos < self.src.len) {
                        const vb = self.src[self.pos];
                        if (vb == '"' or vb == '\'') {
                            const end = scanQuotedString(self.src, self.pos);
                            self.blankBytes(end);
                        } else if (vb == '{') {
                            self.scanLsxInterpolation();
                        }
                    }
                }
                continue;
            }
            self.blankBytes(self.pos + 1);
        }

        if (self_closing or isVoidElement(tag_name)) return;
        self.scanLsxChildren(tag_name);
    }

    fn scanLsxChildren(self: *Projector, closing_tag: []const u8) void {
        while (self.pos < self.src.len) {
            const ch = self.src[self.pos];
            if (ch == '<') {
                // Closing tag `</...>` or `</>`
                if (self.pos + 1 < self.src.len and self.src[self.pos + 1] == '/') {
                    if (closing_tag.len == 0 and self.pos + 2 < self.src.len and self.src[self.pos + 2] == '>') {
                        self.blankBytes(self.pos + 3);
                        return;
                    }
                    const name_start = self.pos + 2;
                    var name_end = name_start;
                    while (name_end < self.src.len and (std.ascii.isAlphanumeric(self.src[name_end]) or self.src[name_end] == '_' or self.src[name_end] == '-')) {
                        name_end += 1;
                    }
                    var gt = name_end;
                    while (gt < self.src.len and (self.src[gt] == ' ' or self.src[gt] == '\t' or self.src[gt] == '\r' or self.src[gt] == '\n')) gt += 1;
                    if (gt < self.src.len and self.src[gt] == '>') {
                        const close_name = self.src[name_start..name_end];
                        self.blankBytes(gt + 1);
                        if (std.mem.eql(u8, close_name, closing_tag)) return;
                        continue;
                    }
                }
                // HTML comment `<!-- ... -->`
                if (self.pos + 4 <= self.src.len and std.mem.eql(u8, self.src[self.pos .. self.pos + 4], "<!--")) {
                    const c_end = std.mem.indexOfPos(u8, self.src, self.pos + 4, "-->");
                    self.blankBytes(if (c_end) |e| e + 3 else self.src.len);
                    continue;
                }
                if (isLsxStart(self.src, self.pos)) {
                    self.scanLsxElement(false);
                    continue;
                }
                self.blankBytes(self.pos + 1);
            } else if (ch == '{') {
                self.scanLsxInterpolation();
            } else {
                self.blankBytes(self.pos + 1);
            }
        }
    }

    fn scanLsxInterpolation(self: *Projector) void {
        // `{` -> space, inner Lua expression verbatim, `}` -> `,`
        self.blankBytes(self.pos + 1);
        self.scanLua(true);
        if (self.pos < self.src.len and self.src[self.pos] == '}') {
            self.emitByte(',');
        }
    }

    fn blankWhitespace(self: *Projector) void {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                self.blankBytes(self.pos + 1);
            } else break;
        }
    }
};

fn matchLongBracket(src: []const u8, pos: usize) ?usize {
    if (pos >= src.len or src[pos] != '[') return null;
    var i = pos + 1;
    while (i < src.len and src[i] == '=') i += 1;
    if (i >= src.len or src[i] != '[') return null;
    const eq_count = i - pos - 1;
    var cur = i + 1;
    while (cur < src.len) : (cur += 1) {
        if (src[cur] == ']') {
            var j = cur + 1;
            var eqs: usize = 0;
            while (j < src.len and src[j] == '=' and eqs < eq_count) : (j += 1) eqs += 1;
            if (eqs == eq_count and j < src.len and src[j] == ']') return j + 1;
        }
    }
    return src.len;
}

fn scanQuotedString(src: []const u8, pos: usize) usize {
    const quote = src[pos];
    var i = pos + 1;
    while (i < src.len) {
        if (src[i] == '\\') {
            i = @min(i + 2, src.len);
        } else if (src[i] == quote) {
            return i + 1;
        } else if (src[i] == '\n') {
            return i;
        } else {
            i += 1;
        }
    }
    return src.len;
}

fn isLsxStart(src: []const u8, pos: usize) bool {
    if (pos + 1 >= src.len or src[pos] != '<') return false;
    const next = src[pos + 1];
    if (next == '>') return true;
    if (pos + 9 <= src.len and std.ascii.eqlIgnoreCase(src[pos .. pos + 9], "<!doctype")) return true;
    return std.ascii.isAlphabetic(next);
}

fn isLuaExprPrefixKeyword(word: []const u8) bool {
    return std.mem.eql(u8, word, "return") or
        std.mem.eql(u8, word, "and") or
        std.mem.eql(u8, word, "or") or
        std.mem.eql(u8, word, "not") or
        std.mem.eql(u8, word, "then") or
        std.mem.eql(u8, word, "else") or
        std.mem.eql(u8, word, "do") or
        std.mem.eql(u8, word, "in") or
        std.mem.eql(u8, word, "elseif") or
        std.mem.eql(u8, word, "while") or
        std.mem.eql(u8, word, "until");
}

fn isVoidElement(name: []const u8) bool {
    const voids = [_][]const u8{
        "area", "base", "br", "col", "embed", "hr", "img",
        "input", "link", "meta", "param", "source", "track", "wbr",
    };
    for (voids) |v| if (std.ascii.eqlIgnoreCase(name, v)) return true;
    return false;
}

fn readLspMessage(arena: Allocator, in: *Io.Reader) ![]u8 {
    var content_length: ?usize = null;
    var line_buf: std.ArrayList(u8) = .empty;

    while (true) {
        line_buf.clearRetainingCapacity();
        while (true) {
            var b: [1]u8 = undefined;
            try in.readSliceAll(&b);
            if (b[0] == '\n') break;
            if (b[0] != '\r') try line_buf.append(arena, b[0]);
        }
        if (line_buf.items.len == 0) break;
        if (std.ascii.startsWithIgnoreCase(line_buf.items, "content-length:")) {
            const val = std.mem.trim(u8, line_buf.items["content-length:".len..], " \t");
            content_length = std.fmt.parseInt(usize, val, 10) catch return error.InvalidHeader;
        }
    }

    const len = content_length orelse return error.MissingContentLength;
    if (len > 16 * 1024 * 1024) return error.MessageTooLarge;
    const body = try arena.alloc(u8, len);
    try in.readSliceAll(body);
    return body;
}

fn sendMessage(out: *Io.Writer, json_body: []const u8) !void {
    try out.print("Content-Length: {d}\r\n\r\n", .{json_body.len});
    try out.writeAll(json_body);
    try out.flush();
}

fn sendClientResult(arena: Allocator, shared: *Shared, id: std.json.Value, result_json: []const u8) !void {
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"id\":");
    try appendJsonValue(arena, &buf, id, .none);
    try buf.appendSlice(arena, ",\"result\":");
    try buf.appendSlice(arena, result_json);
    try buf.append(arena, '}');
    try shared.writeClient(buf.items);
}

fn sendClientDiagnostics(arena: Allocator, shared: *Shared, uri: []const u8, diag: ?Diagnostic) !void {
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":");
    try appendJsonString(arena, &buf, uri);
    try buf.appendSlice(arena, ",\"diagnostics\":[");
    if (diag) |d| {
        try buf.print(arena, "{{\"range\":{{\"start\":{{\"line\":{d},\"character\":{d}}},\"end\":{{\"line\":{d},\"character\":{d}}}}},\"severity\":1,\"source\":\"twig\",\"message\":", .{
            d.line, d.col, d.line, d.col + 1,
        });
        try appendJsonString(arena, &buf, d.message);
        try buf.append(arena, '}');
    }
    try buf.appendSlice(arena, "]}}");
    try shared.writeClient(buf.items);
}

pub fn checkLsx(gpa: Allocator, arena: Allocator, filename: []const u8, source: []const u8) ?Diagnostic {
    var diag: lsx.Diagnostics = .{};
    const generated = lsx.transpileLSXWithOptions(arena, source, filename, .{ .diagnostics = &diag }) catch |err| {
        const msg = switch (err) {
            error.BadSyntax => arena.dupe(u8, if (diag.message.len != 0) diag.message else "LSX syntax error") catch "LSX syntax error",
            error.OutOfMemory => "out of memory while parsing LSX",
        };
        return .{ .line = diag.getLine() -| 1, .col = diag.getColumn() -| 1, .message = msg };
    };

    var lua: zlua.State = .{ .gpa = gpa };
    lua.new(0) catch return null;
    defer lua.close();

    lua.loadBuffer(generated, "@lsx") catch {
        const raw = if (lua.getTop() > 0 and lua.typeOf(-1) == .string) lua.toLString(-1) else "Lua syntax error";
        const msg = arena.dupe(u8, raw) catch "Lua syntax error";
        const line = parseLuaErrorLine(msg) orelse 0;
        return .{ .line = line, .col = 0, .message = msg };
    };
    return null;
}

fn parseLuaErrorLine(msg: []const u8) ?usize {
    const colon1 = std.mem.indexOfScalar(u8, msg, ':') orelse return null;
    const rest = msg[colon1 + 1 ..];
    const colon2 = std.mem.indexOfScalar(u8, rest, ':') orelse return null;
    const num = std.fmt.parseInt(usize, rest[0..colon2], 10) catch return null;
    return if (num > 0) num - 1 else 0;
}

fn offsetToLineCol(source: []const u8, offset: usize) struct { line: usize, col: usize } {
    const limit = @min(offset, source.len);
    var line: usize = 0;
    var col: usize = 0;
    for (source[0..limit]) |ch| {
        if (ch == '\n') {
            line += 1;
            col = 0;
        } else {
            col += 1;
        }
    }
    return .{ .line = line, .col = col };
}

fn lineColToOffset(source: []const u8, target_line: usize, target_col: usize) usize {
    var line: usize = 0;
    var i: usize = 0;
    while (i < source.len and line < target_line) : (i += 1) {
        if (source[i] == '\n') line += 1;
    }
    var col: usize = 0;
    while (i < source.len and source[i] != '\n' and col < target_col) : (i += 1) {
        col += 1;
    }
    return i;
}

fn buildMarkupCompletions(
    io: Io,
    arena: Allocator,
    root_path: ?[]const u8,
    out: *std.ArrayList(u8),
    source: []const u8,
    offset: usize,
) !void {
    const prefix_slice = source[0..offset];
    try out.append(arena, '[');
    var first = true;
    if (inOpenTagName(prefix_slice)) {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        try appendLocalComponents(arena, out, &first, &seen, source);
        if (root_path) |root| {
            try appendWorkspaceComponents(io, arena, root, out, &first, &seen);
        }
        for (html_tag_docs) |tag| {
            try appendCompletionItem(arena, out, &first, .{
                .label = tag.name,
                .kind = 10,
                .detail = if (isVoidElement(tag.name)) "HTML void element" else "HTML element",
                .doc = tag.doc,
            });
        }
    } else if (inOpenTagAttrs(prefix_slice)) {
        for (attr_items) |item| try appendCompletionItem(arena, out, &first, item);
    }
    try out.append(arena, ']');
}

fn buildFallbackLuaCompletions(arena: Allocator, out: *std.ArrayList(u8), prefix_slice: []const u8) !void {
    try out.append(arena, '[');
    var first = true;
    if (endsWithIdentifierChain(prefix_slice, "twig.datastar.")) {
        for (datastar_items) |item| try appendCompletionItem(arena, out, &first, item);
    } else if (endsWithIdentifierChain(prefix_slice, "twig.db.")) {
        for (db_items) |item| try appendCompletionItem(arena, out, &first, item);
    } else if (endsWithIdentifierChain(prefix_slice, "twig.log.")) {
        for (log_items) |item| try appendCompletionItem(arena, out, &first, item);
    } else if (endsWithIdentifierChain(prefix_slice, "twig.json.")) {
        for (json_items) |item| try appendCompletionItem(arena, out, &first, item);
    } else if (endsWithIdentifierChain(prefix_slice, "twig.")) {
        for (twig_root_items) |item| try appendCompletionItem(arena, out, &first, item);
    }
    try out.append(arena, ']');
}

fn appendLocalComponents(
    arena: Allocator,
    out: *std.ArrayList(u8),
    first: *bool,
    seen: *std.StringHashMapUnmanaged(void),
    source: []const u8,
) !void {
    var pos: usize = 0;
    while (pos < source.len) {
        const line_end = std.mem.indexOfScalarPos(u8, source, pos, '\n') orelse source.len;
        const line = std.mem.trim(u8, source[pos..line_end], " \t\r");
        pos = if (line_end < source.len) line_end + 1 else source.len;

        if (std.mem.startsWith(u8, line, "local function ")) {
            const rest = std.mem.trimStart(u8, line["local function ".len..], " \t");
            const end = scanIdentEnd(rest);
            if (end > 0 and rest[0] >= 'A' and rest[0] <= 'Z') {
                const name = rest[0..end];
                if (!seen.contains(name)) {
                    try seen.put(arena, name, {});
                    try appendCompletionItem(arena, out, first, .{
                        .label = name,
                        .kind = 7,
                        .detail = "LSX component",
                        .doc = "Custom component defined in this template.",
                    });
                }
            }
        } else if (std.mem.startsWith(u8, line, "local ")) {
            const rest = std.mem.trimStart(u8, line["local ".len..], " \t");
            const end = scanIdentEnd(rest);
            if (end > 0 and rest[0] >= 'A' and rest[0] <= 'Z') {
                const after_name = std.mem.trimStart(u8, rest[end..], " \t");
                if (std.mem.startsWith(u8, after_name, "=")) {
                    const name = rest[0..end];
                    if (!seen.contains(name)) {
                        try seen.put(arena, name, {});
                        const rhs = std.mem.trimStart(u8, after_name[1..], " \t");
                        const doc = if (extractComponentSpec(rhs)) |spec|
                            try std.fmt.allocPrint(arena, "LSX component loaded from `{s}`.", .{spec})
                        else
                            "Custom component in scope in this template.";
                        try appendCompletionItem(arena, out, first, .{
                            .label = name,
                            .kind = 7,
                            .detail = "LSX component",
                            .doc = doc,
                        });
                    }
                }
            }
        }
    }
}

fn appendWorkspaceComponents(
    io: Io,
    arena: Allocator,
    root_path: []const u8,
    out: *std.ArrayList(u8),
    first: *bool,
    seen: *std.StringHashMapUnmanaged(void),
) !void {
    const tpl_dir_path = try std.fs.path.join(arena, &.{ root_path, "templates" });
    var dir = Io.Dir.cwd().openDir(io, tpl_dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".lsx")) continue;
        const base = entry.name[0 .. entry.name.len - ".lsx".len];
        if (base.len == 0 or base[0] < 'A' or base[0] > 'Z') continue;
        if (scanIdentEnd(base) != base.len) continue;
        if (seen.contains(base)) continue;
        const duped = try arena.dupe(u8, base);
        try seen.put(arena, duped, {});
        const detail = try std.fmt.allocPrint(arena, "templates/{s}", .{entry.name});
        const doc = try std.fmt.allocPrint(arena, "LSX component file (`local {s} = require(\"{s}\")`).", .{ duped, duped });
        try appendCompletionItem(arena, out, first, .{
            .label = duped,
            .kind = 7,
            .detail = detail,
            .doc = doc,
        });
    }
}

fn scanIdentEnd(s: []const u8) usize {
    var i: usize = 0;
    while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '_')) i += 1;
    return i;
}

fn extractComponentSpec(rhs: []const u8) ?[]const u8 {
    const prefixes = [_][]const u8{ "require(", "twig.component(", "twig.render(" };
    for (prefixes) |p| {
        if (std.mem.startsWith(u8, rhs, p)) {
            const inner = std.mem.trimStart(u8, rhs[p.len..], " \t");
            if (inner.len >= 2 and (inner[0] == '"' or inner[0] == '\'')) {
                const q = inner[0];
                if (std.mem.indexOfScalarPos(u8, inner, 1, q)) |end| {
                    return inner[1..end];
                }
            }
        }
    }
    return null;
}

const ResolvedTarget = union(enum) {
    file: struct { abs_path: []const u8, rel_path: []const u8, name: ?[]const u8 },
    local_def: struct { uri: []const u8, line: usize, col: usize, name: []const u8 },
};

fn resolveLsxFileSpec(io: Io, arena: Allocator, root_path: []const u8, spec: []const u8) ?struct { abs: []const u8, rel: []const u8 } {
    if (spec.len == 0) return null;
    // Direct site-relative file (e.g. `twig.embed("static/styles/fonts.css")`).
    if (std.mem.indexOfScalar(u8, spec, '/') != null) {
        const direct_abs = std.fs.path.join(arena, &.{ root_path, spec }) catch null;
        if (direct_abs) |abs| {
            if (Io.Dir.cwd().statFile(io, abs, .{}) catch null != null) {
                const owned_rel = arena.dupe(u8, spec) catch return null;
                return .{ .abs = abs, .rel = owned_rel };
            }
        }
    }
    const base = if (std.mem.endsWith(u8, spec, ".lsx")) spec[0 .. spec.len - ".lsx".len] else spec;
    if (base.len == 0) return null;

    var rel_buf: [512]u8 = undefined;
    if (base.len + ".lsx".len >= rel_buf.len) return null;
    for (base, 0..) |b, i| rel_buf[i] = if (b == '.') '/' else b;
    @memcpy(rel_buf[base.len .. base.len + ".lsx".len], ".lsx");
    const rel_slice = rel_buf[0 .. base.len + ".lsx".len];

    const candidates = [_][]const u8{
        rel_slice,
        if (!std.mem.startsWith(u8, rel_slice, "templates/"))
            std.fmt.allocPrint(arena, "templates/{s}", .{rel_slice}) catch ""
        else
            "",
    };
    for (candidates) |cand| {
        if (cand.len == 0) continue;
        const abs = std.fs.path.join(arena, &.{ root_path, cand }) catch continue;
        if (Io.Dir.cwd().statFile(io, abs, .{}) catch null != null) {
            const owned_rel = arena.dupe(u8, cand) catch continue;
            return .{ .abs = abs, .rel = owned_rel };
        }
    }
    return null;
}

fn htmlTagAtOffset(source: []const u8, offset: usize) ?[]const u8 {
    if (source.len == 0) return null;
    const clamped = @min(offset, source.len - 1);
    var start = clamped;
    while (start > 0 and (std.ascii.isAlphanumeric(source[start - 1]) or source[start - 1] == '-')) start -= 1;
    var end = clamped;
    while (end < source.len and (std.ascii.isAlphanumeric(source[end]) or source[end] == '-')) end += 1;
    if (end <= start) return null;
    if (source[start] < 'a' or source[start] > 'z') return null;

    if (start >= 1 and source[start - 1] == '<') return source[start..end];
    if (start >= 2 and source[start - 1] == '/' and source[start - 2] == '<') return source[start..end];
    return null;
}

fn buildHtmlTagHover(arena: Allocator, source: []const u8, offset: usize) !?[]const u8 {
    const tag = htmlTagAtOffset(source, offset) orelse return null;
    for (html_tag_docs) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.name, tag)) {
            const sig = if (isVoidElement(entry.name))
                try std.fmt.allocPrint(arena, "<{s}>", .{entry.name})
            else
                try std.fmt.allocPrint(arena, "<{s}></{s}>", .{ entry.name, entry.name });
            const void_note = if (isVoidElement(entry.name)) " *(void element)*" else "";
            const md = try std.fmt.allocPrint(
                arena,
                "```html\n{s}\n```\n\n{s}{s}\n\n[MDN Reference](https://developer.mozilla.org/en-US/docs/Web/HTML/Element/{s})",
                .{ sig, entry.doc, void_note, entry.name },
            );
            var buf: std.ArrayList(u8) = .empty;
            try buf.appendSlice(arena, "{\"contents\":{\"kind\":\"markdown\",\"value\":");
            try appendJsonString(arena, &buf, md);
            try buf.appendSlice(arena, "}}");
            return buf.items;
        }
    }
    if (std.mem.indexOfScalar(u8, tag, '-') != null) {
        const md = try std.fmt.allocPrint(arena, "```html\n<{s}></{s}>\n```\n\nCustom HTML element.", .{ tag, tag });
        var buf: std.ArrayList(u8) = .empty;
        try buf.appendSlice(arena, "{\"contents\":{\"kind\":\"markdown\",\"value\":");
        try appendJsonString(arena, &buf, md);
        try buf.appendSlice(arena, "}}");
        return buf.items;
    }
    return null;
}

fn componentTagAtOffset(source: []const u8, offset: usize) ?[]const u8 {
    if (source.len == 0) return null;
    const clamped = @min(offset, source.len - 1);
    var start = clamped;
    while (start > 0 and (std.ascii.isAlphanumeric(source[start - 1]) or source[start - 1] == '_')) start -= 1;
    var end = clamped;
    while (end < source.len and (std.ascii.isAlphanumeric(source[end]) or source[end] == '_')) end += 1;
    if (end <= start) return null;
    if (source[start] < 'A' or source[start] > 'Z') return null;

    if (start >= 1 and source[start - 1] == '<') return source[start..end];
    if (start >= 2 and source[start - 1] == '/' and source[start - 2] == '<') return source[start..end];
    return null;
}

fn stringCallSpecAtOffset(source: []const u8, offset: usize) ?[]const u8 {
    if (offset >= source.len) return null;
    // Find enclosing single or double quoted string on the current line.
    var line_start = offset;
    while (line_start > 0 and source[line_start - 1] != '\n') line_start -= 1;
    var line_end = offset;
    while (line_end < source.len and source[line_end] != '\n') line_end += 1;

    var i = line_start;
    while (i < line_end) : (i += 1) {
        if (source[i] == '"' or source[i] == '\'') {
            const q = source[i];
            const str_start = i + 1;
            const str_end = std.mem.indexOfScalarPos(u8, source[0..line_end], str_start, q) orelse break;
            if (offset >= i and offset <= str_end) {
                const before = std.mem.trimEnd(u8, source[line_start..i], " \t");
                if (std.mem.endsWith(u8, before, "require(") or
                    std.mem.endsWith(u8, before, "twig.component(") or
                    std.mem.endsWith(u8, before, "twig.render(") or
                    std.mem.endsWith(u8, before, "twig.embed("))
                {
                    return source[str_start..str_end];
                }
                return null;
            }
            i = str_end;
        }
    }
    return null;
}

fn resolveComponentTarget(
    io: Io,
    arena: Allocator,
    root_path: ?[]const u8,
    doc_uri: []const u8,
    source: []const u8,
    offset: usize,
) ?ResolvedTarget {
    if (root_path) |root| {
        if (stringCallSpecAtOffset(source, offset)) |spec| {
            // Try relative to the current document's directory first (for `twig.embed("fonts.css")` etc.).
            if (std.mem.startsWith(u8, doc_uri, "file://")) {
                const doc_path = doc_uri["file://".len..];
                if (std.mem.lastIndexOfScalar(u8, doc_path, '/')) |slash| {
                    const doc_dir = doc_path[0..slash];
                    const rel_abs = std.fs.path.join(arena, &.{ doc_dir, spec }) catch null;
                    if (rel_abs) |abs| {
                        if (Io.Dir.cwd().statFile(io, abs, .{}) catch null != null) {
                            return .{ .file = .{ .abs_path = abs, .rel_path = spec, .name = null } };
                        }
                    }
                }
            }
            if (resolveLsxFileSpec(io, arena, root, spec)) |found| {
                return .{ .file = .{ .abs_path = found.abs, .rel_path = found.rel, .name = null } };
            }
        }
    }

    const tag = componentTagAtOffset(source, offset) orelse return null;

    // Look for `local <Tag> = require(...)` / `twig.component(...)` or `local function <Tag>` in this file.
    var pos: usize = 0;
    var line_num: usize = 0;
    while (pos < source.len) : (line_num += 1) {
        const line_end = std.mem.indexOfScalarPos(u8, source, pos, '\n') orelse source.len;
        const raw_line = source[pos..line_end];
        const trimmed = std.mem.trimStart(u8, raw_line, " \t");
        const indent = raw_line.len - trimmed.len;
        const line = std.mem.trimEnd(u8, trimmed, " \t\r");
        pos = if (line_end < source.len) line_end + 1 else source.len;

        if (std.mem.startsWith(u8, line, "local function ")) {
            const rest = std.mem.trimStart(u8, line["local function ".len..], " \t");
            const end = scanIdentEnd(rest);
            if (std.mem.eql(u8, rest[0..end], tag)) {
                return .{ .local_def = .{ .uri = doc_uri, .line = line_num, .col = indent, .name = tag } };
            }
        } else if (std.mem.startsWith(u8, line, "local ")) {
            const rest = std.mem.trimStart(u8, line["local ".len..], " \t");
            const end = scanIdentEnd(rest);
            if (std.mem.eql(u8, rest[0..end], tag)) {
                const after_name = std.mem.trimStart(u8, rest[end..], " \t");
                if (std.mem.startsWith(u8, after_name, "=")) {
                    const rhs = std.mem.trimStart(u8, after_name[1..], " \t");
                    if (root_path) |root| {
                        if (extractComponentSpec(rhs)) |spec| {
                            if (resolveLsxFileSpec(io, arena, root, spec)) |found| {
                                return .{ .file = .{ .abs_path = found.abs, .rel_path = found.rel, .name = tag } };
                            }
                        }
                    }
                    return .{ .local_def = .{ .uri = doc_uri, .line = line_num, .col = indent, .name = tag } };
                }
            }
        }
    }

    if (root_path) |root| {
        if (resolveLsxFileSpec(io, arena, root, tag)) |found| {
            return .{ .file = .{ .abs_path = found.abs, .rel_path = found.rel, .name = tag } };
        }
    }
    return null;
}

fn buildComponentDefinition(
    io: Io,
    arena: Allocator,
    root_path: ?[]const u8,
    doc_uri: []const u8,
    source: []const u8,
    offset: usize,
) !?[]const u8 {
    const target = resolveComponentTarget(io, arena, root_path, doc_uri, source, offset) orelse return null;
    var buf: std.ArrayList(u8) = .empty;
    switch (target) {
        .file => |f| {
            const uri = try std.fmt.allocPrint(arena, "file://{s}", .{f.abs_path});
            try buf.appendSlice(arena, "{\"uri\":");
            try appendJsonString(arena, &buf, uri);
            try buf.appendSlice(arena, ",\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":0}}}");
        },
        .local_def => |d| {
            try buf.appendSlice(arena, "{\"uri\":");
            try appendJsonString(arena, &buf, d.uri);
            try buf.print(arena, ",\"range\":{{\"start\":{{\"line\":{d},\"character\":{d}}},\"end\":{{\"line\":{d},\"character\":{d}}}}}}}", .{
                d.line, d.col, d.line, d.col + d.name.len,
            });
        },
    }
    return buf.items;
}

fn buildComponentHover(
    io: Io,
    arena: Allocator,
    root_path: ?[]const u8,
    doc_uri: []const u8,
    source: []const u8,
    offset: usize,
) !?[]const u8 {
    const tag = componentTagAtOffset(source, offset) orelse return null;
    const target = resolveComponentTarget(io, arena, root_path, doc_uri, source, offset) orelse return null;
    return switch (target) {
        .file => |f| try formatHover(arena, .{
            .label = tag,
            .kind = 7,
            .detail = try std.fmt.allocPrint(arena, "<{s} />  -- {s}", .{ tag, f.rel_path }),
            .doc = try std.fmt.allocPrint(arena, "LSX component loaded from `{s}`.", .{f.rel_path}),
        }),
        .local_def => |d| try formatHover(arena, .{
            .label = tag,
            .kind = 7,
            .detail = try std.fmt.allocPrint(arena, "<{s} />  -- local component (line {d})", .{ tag, d.line + 1 }),
            .doc = "Custom LSX component defined in this template.",
        }),
    };
}

fn endsWithIdentifierChain(prefix: []const u8, chain: []const u8) bool {
    var i = prefix.len;
    while (i > 0 and (std.ascii.isAlphanumeric(prefix[i - 1]) or prefix[i - 1] == '_')) i -= 1;
    const head = prefix[0..i];
    if (!std.mem.endsWith(u8, head, chain)) return false;
    if (head.len == chain.len) return true;
    const prev = head[head.len - chain.len - 1];
    return !std.ascii.isAlphanumeric(prev) and prev != '_';
}

fn inOpenTagName(prefix: []const u8) bool {
    var i = prefix.len;
    while (i > 0 and (std.ascii.isAlphanumeric(prefix[i - 1]) or prefix[i - 1] == '_' or prefix[i - 1] == '-')) i -= 1;
    if (i > 0 and prefix[i - 1] == '<') return true;
    if (i > 1 and prefix[i - 1] == '/' and prefix[i - 2] == '<') return true;
    return false;
}

fn inOpenTagAttrs(prefix: []const u8) bool {
    var i = prefix.len;
    var brace_depth: usize = 0;
    while (i > 0) {
        i -= 1;
        switch (prefix[i]) {
            '}' => brace_depth += 1,
            '{' => if (brace_depth > 0) {
                brace_depth -= 1;
            } else return false,
            '>' => if (brace_depth == 0) return false,
            '<' => if (brace_depth == 0) {
                if (i + 1 >= prefix.len or prefix[i + 1] == '/' or prefix[i + 1] == '!') return false;
                return std.mem.indexOfAny(u8, prefix[i + 1 ..], " \t\r\n") != null;
            },
            else => {},
        }
    }
    return false;
}

fn buildAttrHover(arena: Allocator, source: []const u8, offset: usize) !?[]const u8 {
    if (offset >= source.len) return null;
    var start = offset;
    while (start > 0 and isAttrHoverChar(source[start - 1])) start -= 1;
    var end = offset;
    while (end < source.len and isAttrHoverChar(source[end])) end += 1;
    const word = source[start..end];
    if (word.len == 0) return null;

    for (attr_items) |it| {
        if (std.mem.eql(u8, it.label, word) or (std.mem.endsWith(u8, it.label, ":") and std.mem.startsWith(u8, word, it.label))) {
            return try formatHover(arena, it);
        }
    }
    return null;
}

fn buildFallbackHover(arena: Allocator, source: []const u8, offset: usize) !?[]const u8 {
    if (offset >= source.len) return null;
    var start = offset;
    while (start > 0 and isHoverChar(source[start - 1])) start -= 1;
    var end = offset;
    while (end < source.len and isHoverChar(source[end])) end += 1;
    const word = source[start..end];
    if (word.len == 0) return null;

    const item: ?CompletionItem = findHoverItem(word);
    const found = item orelse return null;
    return try formatHover(arena, found);
}

fn formatHover(arena: Allocator, item: CompletionItem) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(arena, "{\"contents\":{\"kind\":\"markdown\",\"value\":");
    const md = try std.fmt.allocPrint(arena, "```lua\n{s}\n```\n\n{s}", .{ item.detail, item.doc });
    try appendJsonString(arena, &buf, md);
    try buf.appendSlice(arena, "}}");
    return buf.items;
}

fn isAttrHoverChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-' or ch == ':';
}

fn isHoverChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '.' or ch == '-' or ch == ':';
}

fn findHoverItem(word: []const u8) ?CompletionItem {
    if (std.mem.startsWith(u8, word, "twig.datastar.")) {
        const sub = word["twig.datastar.".len..];
        for (datastar_items) |it| if (std.mem.eql(u8, it.label, sub)) return it;
    } else if (std.mem.startsWith(u8, word, "twig.db.")) {
        const sub = word["twig.db.".len..];
        for (db_items) |it| if (std.mem.eql(u8, it.label, sub)) return it;
    } else if (std.mem.startsWith(u8, word, "twig.log.")) {
        const sub = word["twig.log.".len..];
        for (log_items) |it| if (std.mem.eql(u8, it.label, sub)) return it;
    } else if (std.mem.startsWith(u8, word, "twig.json.")) {
        const sub = word["twig.json.".len..];
        for (json_items) |it| if (std.mem.eql(u8, it.label, sub)) return it;
    } else if (std.mem.startsWith(u8, word, "twig.")) {
        const sub = word["twig.".len..];
        for (twig_root_items) |it| if (std.mem.eql(u8, it.label, sub)) return it;
    }
    return null;
}

fn appendCompletionItem(arena: Allocator, out: *std.ArrayList(u8), first: *bool, item: CompletionItem) !void {
    if (!first.*) try out.append(arena, ',');
    first.* = false;
    try out.appendSlice(arena, "{\"label\":");
    try appendJsonString(arena, out, item.label);
    try out.print(arena, ",\"kind\":{d},\"detail\":", .{item.kind});
    try appendJsonString(arena, out, item.detail);
    if (item.doc.len > 0) {
        try out.appendSlice(arena, ",\"documentation\":{\"kind\":\"markdown\",\"value\":");
        try appendJsonString(arena, out, item.doc);
        try out.append(arena, '}');
    }
    try out.append(arena, '}');
}

fn appendJsonString(arena: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(arena, '"');
    for (s) |ch| {
        switch (ch) {
            '"' => try out.appendSlice(arena, "\\\""),
            '\\' => try out.appendSlice(arena, "\\\\"),
            '\n' => try out.appendSlice(arena, "\\n"),
            '\r' => try out.appendSlice(arena, "\\r"),
            '\t' => try out.appendSlice(arena, "\\t"),
            else => if (ch < 0x20) {
                try out.print(arena, "\\u{x:0>4}", .{ch});
            } else {
                try out.append(arena, ch);
            },
        }
    }
    try out.append(arena, '"');
}

fn getSubObject(obj: std.json.ObjectMap, key: []const u8) ?std.json.ObjectMap {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .object => |o| o,
        else => null,
    };
}

fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .string => |s| s,
        else => null,
    };
}

fn getUsize(obj: std.json.ObjectMap, key: []const u8) ?usize {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .integer => |n| if (n >= 0) @intCast(n) else null,
        else => null,
    };
}

fn getI64(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .integer => |n| n,
        else => null,
    };
}

test "projectLsxToLua produces valid 1-to-1 Lua preserving every line and column" {
    const gpa = std.testing.allocator;
    var arena_impl: std.heap.ArenaAllocator = .init(gpa);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const sample =
        \\local twig = require("twig")
        \\local props = ...
        \\local function Notice(attrs, children)
        \\    local heading = attrs.title and <strong>{ attrs.title }</strong>
        \\    return <aside class="notice">{ heading }<div>{ children }</div></aside>
        \\end
        \\return <><!DOCTYPE html>
        \\<html lang="en">
        \\<body>
        \\    <Notice title="Warn"><p>{ twig.raw(twig.datastar.script()) }</p></Notice>
        \\</body>
        \\</html>
        \\</>
    ;

    const projected = try projectLsxToLua(arena, sample);
    try std.testing.expectEqual(sample.len, projected.len);

    // Every newline and every Lua identifier stays at the exact same offset.
    for (sample, projected) |a, b| {
        try std.testing.expectEqual(a == '\n', b == '\n');
    }
    const notice_pos = std.mem.indexOf(u8, sample, "<Notice").? + 1;
    try std.testing.expectEqualStrings("Notice", projected[notice_pos .. notice_pos + 6]);
    const script_pos = std.mem.indexOf(u8, sample, "twig.datastar.script()").?;
    try std.testing.expectEqualStrings("twig.datastar.script()", projected[script_pos .. script_pos + "twig.datastar.script()".len]);

    // Projected Lua must compile cleanly in Lua 5.5.
    var lua: zlua.State = .{ .gpa = gpa };
    try lua.new(0);
    defer lua.close();
    lua.loadBuffer(projected, "@projected.lua") catch |err| {
        std.debug.print("Lua compile error: {s}\nProjected:\n{s}\n", .{ lua.toLString(-1), projected });
        return err;
    };
}

test "projectLsxToLua compiles cleanly on all repository .lsx templates" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const files = [_][]const u8{
        "docs/templates/layout.lsx",
        "docs/templates/page.lsx",
        "docs/templates/search.lsx",
        "examples/common-kiln/templates/studio.lsx",
        "examples/drive/templates/page.lsx",
        "examples/drive/templates/storage.lsx",
        "examples/drive/templates/workspace.lsx",
        "examples/field-journal/templates/journal.lsx",
        "examples/flask_templates/templates/hello.lsx",
        "examples/interline/templates/interline.lsx",
        "examples/simple/templates/article.lsx",
        "examples/simple/templates/index.lsx",
        "examples/simple/templates/not_found.lsx",
    };

    var lua: zlua.State = .{ .gpa = gpa };
    try lua.new(0);
    defer lua.close();

    for (files) |path| {
        var arena_impl: std.heap.ArenaAllocator = .init(gpa);
        defer arena_impl.deinit();
        const arena = arena_impl.allocator();

        const src = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1024 * 1024));
        const projected = try projectLsxToLua(arena, src);
        try std.testing.expectEqual(src.len, projected.len);
        lua.loadBuffer(projected, "@projected.lua") catch |err| {
            std.debug.print("Failed projecting {s}: {s}\n", .{ path, lua.toLString(-1) });
            return err;
        };
        lua.pop(1);
    }
}

test "LSP checkLsx accepts valid LSX and diagnoses invalid LSX" {
    var arena_impl: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const ok = checkLsx(std.testing.allocator, arena, "ok.lsx", "local x = 1\nreturn <p>{ x }</p>\n");
    try std.testing.expect(ok == null);

    const bad = checkLsx(std.testing.allocator, arena, "bad.lsx", "local x = 1\nreturn <p>bad</div>\n");
    try std.testing.expect(bad != null);
    try std.testing.expectEqual(@as(usize, 1), bad.?.line);

    const bad_lua = checkLsx(std.testing.allocator, arena, "bad_lua.lsx", "local x =\nreturn <p>ok</p>\n");
    try std.testing.expect(bad_lua != null);
}

test "LSP markup and fallback completions" {
    var arena_impl: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    var out: std.ArrayList(u8) = .empty;
    try buildFallbackLuaCompletions(arena, &out, "local x = twig.datastar.");
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\"script\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\"stream\"") != null);

    out.clearRetainingCapacity();
    try buildMarkupCompletions(std.testing.io, arena, null, &out, "local function Card() end\nreturn <Ca", 36);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\"Card\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\"div\"") != null);

    out.clearRetainingCapacity();
    try buildMarkupCompletions(std.testing.io, arena, null, &out, "return <button data-", 20);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\"data-on:click\"") != null);
}

test "LSP detects imported and workspace LSX components for completion, hover, and definition" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];

    try tmp.dir.createDirPath(io, "templates");
    try tmp.dir.writeFile(io, .{ .sub_path = "templates/Skeleton.lsx", .data = "return <html />" });
    try tmp.dir.writeFile(io, .{ .sub_path = "templates/Fonts.lsx", .data = "return <link />" });

    var arena_impl: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const src =
        \\local twig = require("twig")
        \\local Skeleton = require("Skeleton")
        \\return <Skeleton><main /></Skeleton>
    ;

    // Completions detect both imported `local Skeleton = require(...)` and workspace `templates/Fonts.lsx`.
    var out: std.ArrayList(u8) = .empty;
    const open_tag_end = std.mem.indexOf(u8, src, "<Skeleton>").? + 3;
    try buildMarkupCompletions(io, arena, root, &out, src, open_tag_end);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\"Skeleton\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\"Fonts\"") != null);

    // Closing tag completion `</Sk` also triggers component completions.
    out.clearRetainingCapacity();
    const close_tag_pos = std.mem.indexOf(u8, src, "</Skeleton>").? + 4;
    try buildMarkupCompletions(io, arena, root, &out, src, close_tag_pos);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\"Skeleton\"") != null);

    // Hover and go-to-definition on `<Skeleton>` resolve to `templates/Skeleton.lsx`.
    const hover = (try buildComponentHover(io, arena, root, "file:///site/templates/index.lsx", src, open_tag_end)).?;
    try std.testing.expect(std.mem.indexOf(u8, hover, "templates/Skeleton.lsx") != null);

    const def_tag = (try buildComponentDefinition(io, arena, root, "file:///site/templates/index.lsx", src, open_tag_end)).?;
    try std.testing.expect(std.mem.indexOf(u8, def_tag, "/templates/Skeleton.lsx") != null);

    // Go-to-definition on `require("Skeleton")` also jumps to `templates/Skeleton.lsx`.
    const req_pos = std.mem.indexOf(u8, src, "\"Skeleton\"").? + 2;
    const def_req = (try buildComponentDefinition(io, arena, root, "file:///site/templates/index.lsx", src, req_pos)).?;
    try std.testing.expect(std.mem.indexOf(u8, def_req, "/templates/Skeleton.lsx") != null);

    // Hover on HTML opening, closing, and void tags returns MDN-style HTML docs.
    const html_src = "return <head><meta charset=\"utf-8\"><main>hi</main></head>";
    const meta_pos = std.mem.indexOf(u8, html_src, "<meta").? + 2;
    const meta_hover = (try buildHtmlTagHover(arena, html_src, meta_pos)).?;
    try std.testing.expect(std.mem.indexOf(u8, meta_hover, "void element") != null);
    try std.testing.expect(std.mem.indexOf(u8, meta_hover, "Element/meta") != null);

    const main_close_pos = std.mem.indexOf(u8, html_src, "</main>").? + 3;
    const main_hover = (try buildHtmlTagHover(arena, html_src, main_close_pos)).?;
    try std.testing.expect(std.mem.indexOf(u8, main_hover, "<main></main>") != null);
    try std.testing.expect(std.mem.indexOf(u8, main_hover, "Element/main") != null);
}

test "LSP filters trailing-space diagnostics from projected LSX virtual buffers" {
    var arena_impl: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const raw =
        \\{"uri":"file:///site/templates/index.lsx.lua","diagnostics":[
        \\  {"code":"trailing-space","message":"Line with spaces only.","severity":4},
        \\  {"code":"undefined-global","message":"Undefined global `foo`.","severity":2},
        \\  {"code":"codestyle-check","message":"Formatting.","severity":4}
        \\]}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, raw, .{});
    var out: std.ArrayList(u8) = .empty;
    try formatFilteredPublishDiagnostics(arena, &out, parsed.value.object);

    try std.testing.expect(std.mem.indexOf(u8, out.items, "file:///site/templates/index.lsx\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "trailing-space") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "codestyle-check") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "undefined-global") != null);
}
