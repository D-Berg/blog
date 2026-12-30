---@meta twig

---@alias Twig.Method "GET"|"HEAD"|"POST"|"PUT"|"DELETE"|"CONNECT"|"OPTIONS"|"TRACE"|"PATCH"|"QUERY"
---@alias Twig.JsonValue string|number|boolean|Twig.JsonNull|Twig.JsonValue[]|table<string, Twig.JsonValue>
---@alias Twig.Signals table<string, Twig.JsonValue?>

---@class Twig.JsonNull: lightuserdata

---@class Twig.RawHtml

---@class Twig.MultipartFile
---@field name string Form field name.
---@field filename string Uploaded filename.
---@field content_type string Part Content-Type (defaults to application/octet-stream).
---@field data string Raw file bytes.

---@class Twig.Multipart
---@field fields table<string, string?> Non-file form fields.
---@field files Twig.MultipartFile[] Uploaded files.

---@class Twig.CookieOptions
---@field path? string|false Cookie path (defaults to "/"; pass false to omit).
---@field domain? string Cookie domain attribute.
---@field max_age? integer Lifetime in seconds.
---@field http_only? boolean Set HttpOnly flag.
---@field secure? boolean Set Secure flag.
---@field same_site? "Lax"|"Strict"|"None" Set SameSite policy.

---@class Twig.DirEntry
---@field name string Entry filename.
---@field kind string File kind ("file", "directory", "sym_link", etc.).

---@class Twig.Request
---@field method Twig.Method The incoming HTTP method, including HEAD when it falls back to a GET handler.
---@field path string The URL path without the query string.
---@field params table<string, string?> Named route captures. Values retain URL encoding.
---@field query table<string, string?> Decoded query fields.
---@field headers table<string, string?> Request headers keyed by lowercase name.
---@field cookies table<string, string?> Parsed Cookie header values.
---@field body string Raw request body, or an empty string.
---@field form table<string, string?> Decoded URL-encoded form fields.
---@field json? Twig.JsonValue Decoded JSON request body when Content-Type is application/json.
---@field multipart? Twig.Multipart Decoded multipart/form-data fields and uploaded files.
---@field signals? Twig.Signals Decoded Datastar signals.

---@class Twig.Response
---@field status? integer Final HTTP status. Defaults to 200.
---@field body? string|number Response body. Defaults to an empty string.
---@field headers? table<string, string|string[]> Response headers. Use an array for repeated values.

---@alias Twig.Patch fun(html: string, delay_ms?: integer)
---@alias Twig.Stream fun(patch: Twig.Patch)
---@alias Twig.Handler fun(request: Twig.Request): string|number|Twig.Response|Twig.Stream
---@alias Twig.ErrorHandler fun(request: Twig.Request): string|number|Twig.Response
---@alias Twig.BeforeHook fun(request: Twig.Request): (string|number|Twig.Response|Twig.Stream)?
---@alias Twig.AfterHook fun(request: Twig.Request, response: Twig.Response): (string|number|Twig.Response)?
---@alias Twig.UrlFields table<string, string|number|boolean>

---@class Twig.TestOptions
---@field headers? table<string, string> Request headers.
---@field body? string Raw request body.
---@field form? Twig.UrlFields URL-encoded fields, used in place of body.
---@field follow_redirects? boolean Follow redirects within the test site.

---@class Twig.TestResponse
---@field status integer HTTP status code.
---@field body string Response body.
---@field headers table<string, string|string[]|nil> Headers keyed by lowercase name.

---Passed to the site's test.lua as its first argument under twig test.
---@class Twig.TestClient
local test_client = {}

---@param method Twig.Method
---@param target string
---@param options? Twig.TestOptions
---@return Twig.TestResponse
function test_client:request(method, target, options) end

---@param target string
---@param options? Twig.TestOptions
---@return Twig.TestResponse
function test_client:get(target, options) end

---@param target string
---@param options? Twig.TestOptions
---@return Twig.TestResponse
function test_client:post(target, options) end

---@class Twig.JsonModule
---@overload fun(value: Twig.JsonValue|nil, status?: integer): Twig.Response
---@field null Twig.JsonNull JSON null sentinel, equal to twig.json_null.
local json = {}

---Encode a Lua value as JSON. Invalid values raise a Lua error.
---@param value Twig.JsonValue|nil
---@return string
function json.encode(value) end

---Decode a JSON document. Invalid input returns nil and an error message.
---@param source string
---@return Twig.JsonValue? value
---@return string? message
function json.decode(source) end

---Mark a table as an array, or create an empty JSON array when omitted.
---@param values? Twig.JsonValue[]
---@return Twig.JsonValue[]
function json.array(values) end

---@class Twig.Datastar
local datastar = {}

---Return the script markup for Twig's bundled Datastar client and, in `--debug` mode, the built-in Datastar Inspector.
---@return string html
function datastar.script() end

---Read decoded signals from a Datastar request. Ordinary requests return nil.
---@param request Twig.Request
---@return Twig.Signals? signals
function datastar.signals(request) end

---Create a response stream. Each patch sends an HTML fragment, after an optional delay in milliseconds.
---@param callback Twig.Stream
---@return Twig.Stream
function datastar.stream(callback) end

---@class Twig.Logger
---@overload fun(...: any)
local logger = {}

---Log a debug message (emitted only when running with --debug).
---@param ... any
function logger.debug(...) end

---Log an informational message.
---@param ... any
function logger.info(...) end

---Log a warning message.
---@param ... any
function logger.warn(...) end

---Log an error message.
---@param ... any
function logger.error(...) end

---Alias for twig.log.error.
---@param ... any
function logger.err(...) end

---@class Twig.DbNull: lightuserdata

---@alias Twig.DbDriver "sqlite"|"postgres"
---@alias Twig.DbValue string|number|boolean|Twig.DbNull|Twig.JsonNull|nil
---@alias Twig.DbRow table<string, string|number|boolean|nil>

---@class Twig.DbExecResult
---@field changes integer Number of rows modified by the statement.
---@field last_insert_id? integer Last inserted row ID (SQLite).

---@class Twig.Db
local db_conn = {}

---Run a query and return all rows as an array of column-keyed tables.
---Accepts either variadic parameter values or a single array table of parameters.
---@overload fun(self: Twig.Db, sql: string, params: Twig.DbValue[]): Twig.DbRow[]
---@param sql string
---@param ... Twig.DbValue
---@return Twig.DbRow[] rows
function db_conn:query(sql, ...) end

---Run a query and return the first row, or nil if no rows matched.
---Accepts either variadic parameter values or a single array table of parameters.
---@overload fun(self: Twig.Db, sql: string, params: Twig.DbValue[]): Twig.DbRow?
---@param sql string
---@param ... Twig.DbValue
---@return Twig.DbRow? row
function db_conn:one(sql, ...) end

---Execute a statement (DDL, INSERT, UPDATE, DELETE).
---Accepts either variadic parameter values or a single array table of parameters.
---@overload fun(self: Twig.Db, sql: string, params: Twig.DbValue[]): Twig.DbExecResult
---@param sql string
---@param ... Twig.DbValue
---@return Twig.DbExecResult result
function db_conn:exec(sql, ...) end

---Run a callback inside a BEGIN/COMMIT transaction, rolling back on Lua errors.
---@generic T
---@param callback fun(db: Twig.Db): T
---@return T
function db_conn:transaction(callback) end

---Return the active driver name ("sqlite" or "postgres").
---@return Twig.DbDriver
function db_conn:driver() end

---Close the database connection. Also called automatically on garbage collection or <close>.
function db_conn:close() end

---@class Twig.DbModule
---@field null Twig.DbNull Sentinel for passing explicit SQL NULL inside a parameter table.
local db_module = {}

---Open a SQLite3 database (path, "sqlite:path", or ":memory:") or connect to PostgreSQL ("postgres://...").
---Relative SQLite paths are resolved from the site directory.
---@param dsn string
---@return Twig.Db
function db_module.open(dsn) end

---@class Twig.CryptoModule
local crypto_module = {}

---Compute the lowercase hex SHA-256 digest of a string.
---@param str string
---@return string hex
function crypto_module.sha256(str) end

---Compute the lowercase hex HMAC-SHA256 of msg using key.
---@param key string
---@param msg string
---@return string hex
function crypto_module.hmac_sha256(key, msg) end

---Generate n cryptographically secure random bytes (0..65536).
---@param n integer
---@return string bytes
function crypto_module.random_bytes(n) end

---Generate n cryptographically secure random bytes as a lowercase hex string (0..32768).
---@param n integer
---@return string hex
function crypto_module.random_hex(n) end

---Generate a random RFC 4122 UUID v4 string.
---@return string uuid_v4
function crypto_module.uuid() end

---Constant-time equality check for secrets, tokens, and HMACs.
---@param a string
---@param b string
---@return boolean
function crypto_module.constant_time_eq(a, b) end

---Sign a cookie value with HMAC-SHA256 ("payload.signature").
---@param value string
---@param secret string
---@return string signed
function crypto_module.sign_cookie(value, secret) end

---Verify a cookie value created by twig.crypto.sign_cookie. Returns the original value or nil.
---@param signed string?
---@param secret string
---@return string? value
function crypto_module.verify_cookie(signed, secret) end

---@class Twig.UrlModule
local url_module = {}

---Percent-encode a string (RFC 3986 unreserved characters are preserved).
---@param str string
---@return string
function url_module.encode(str) end

---Percent-decode a URL path/component string.
---@param str string
---@return string
function url_module.decode(str) end

---Encode a flat Lua table into an application/x-www-form-urlencoded query string.
---@param params Twig.UrlFields
---@return string
function url_module.query_encode(params) end

---Decode a query string (with or without leading '?') into a Lua table.
---@param str string
---@return table<string, string>
function url_module.query_decode(str) end

---Convert a title or phrase into a lowercase URL slug ("Hello World!" -> "hello-world").
---@param str string
---@return string
function url_module.slugify(str) end

---Encode bytes/string to standard Base64.
---@param str string
---@return string
function url_module.base64_encode(str) end

---Decode standard Base64 to bytes/string.
---@param str string
---@return string
function url_module.base64_decode(str) end

---Encode bytes/string to URL-safe Base64 without padding.
---@param str string
---@return string
function url_module.base64url_encode(str) end

---Decode URL-safe Base64 without padding.
---@param str string
---@return string
function url_module.base64url_decode(str) end

---Encode bytes/string to lowercase hexadecimal.
---@param str string
---@return string
function url_module.hex_encode(str) end

---Decode hexadecimal string to raw bytes.
---@param str string
---@return string
function url_module.hex_decode(str) end

---@class Twig.TimeModule
local time_module = {}

---Return the current Unix timestamp in milliseconds.
---@return integer unix_ms
function time_module.now_ms() end

---Format a Unix timestamp (seconds, defaults to now) as ISO-8601 UTC ("2026-12-01T08:00:00Z").
---@param unix_sec? integer
---@return string
function time_module.iso_date(unix_sec) end

---Format a Unix timestamp (seconds, defaults to now) as an HTTP IMF-fixdate ("Tue, 01 Dec 2026 08:00:00 GMT").
---@param unix_sec? integer
---@return string
function time_module.http_date(unix_sec) end

---@class Twig.FsModule
local fs_module = {}

---Safely read a site-relative file (rejects path traversal and symlinks). Returns content, or nil and an error name.
---@param relative_path string
---@return string? content
---@return string? err
function fs_module.read_file(relative_path) end

---Safely list entries in a site-relative directory, sorted by name. Returns entries, or nil and an error name.
---@param relative_path? string
---@return Twig.DirEntry[]? entries
---@return string? err
function fs_module.list_dir(relative_path) end

---@class Twig
---@field json_null Twig.JsonNull Sentinel for a JSON null.
---@field json Twig.JsonModule JSON encoding, decoding, and HTTP responses.
---@field datastar Twig.Datastar Bundled Datastar helpers.
---@field log Twig.Logger Site logger (callable as info, or via .debug, .info, .warn, .error, .err).
---@field db Twig.DbModule Embedded SQLite3 and PostgreSQL database client.
---@field crypto Twig.CryptoModule Hashing, HMAC, CSPRNG, UUID v4, and signed cookies.
---@field url Twig.UrlModule URL/query encoding, slugify, Base64, and hex helpers.
---@field time Twig.TimeModule Unix millisecond timestamps and ISO-8601 / HTTP dates.
---@field fs Twig.FsModule Safe site-relative file reading and directory listing.
local twig = {}

---Register a route for an HTTP method.
---@param path string
---@param method Twig.Method
---@param handler Twig.Handler
---@param name? string Unique route name for twig.url_for.
function twig.route(path, method, handler, name) end

---Register a GET route.
---@param path string
---@param handler Twig.Handler
---@param name? string Unique route name for twig.url_for.
function twig.get(path, handler, name) end

---Register a POST route.
---@param path string
---@param handler Twig.Handler
---@param name? string Unique route name for twig.url_for.
function twig.post(path, handler, name) end

---Register a PUT route.
---@param path string
---@param handler Twig.Handler
---@param name? string Unique route name for twig.url_for.
function twig.put(path, handler, name) end

---Register a PATCH route.
---@param path string
---@param handler Twig.Handler
---@param name? string Unique route name for twig.url_for.
function twig.patch(path, handler, name) end

---Register a DELETE route.
---@param path string
---@param handler Twig.Handler
---@param name? string Unique route name for twig.url_for.
function twig.delete(path, handler, name) end

---Register a HEAD route.
---@param path string
---@param handler Twig.Handler
---@param name? string Unique route name for twig.url_for.
function twig.head(path, handler, name) end

---Register an OPTIONS route.
---@param path string
---@param handler Twig.Handler
---@param name? string Unique route name for twig.url_for.
function twig.options(path, handler, name) end

---Register a hook to run before matched route handlers. Returning a non-nil value short-circuits the handler.
---@param hook Twig.BeforeHook
function twig.before(hook) end

---Register a hook to run after route handlers (excluding SSE streams). Mutate response or return a replacement.
---@param hook Twig.AfterHook
function twig.after(hook) end

---Build a text/html response table. Defaults to status 200.
---@param body string
---@param status? integer
---@param headers? table<string, string|string[]>
---@return Twig.Response
function twig.html(body, status, headers) end

---Build a text/plain response table. Defaults to status 200.
---@param body string
---@param status? integer
---@param headers? table<string, string|string[]>
---@return Twig.Response
function twig.text(body, status, headers) end

---Format a Set-Cookie header value string.
---@param name string
---@param value string
---@param opts? Twig.CookieOptions
---@return string
function twig.cookie(name, value, opts) end

---Build a site-relative URL for a named route using unencoded values.
---@param name string
---@param params? table<string, string|number>
---@param query? Twig.UrlFields
---@return string
function twig.url_for(name, params, query) end

---Build a redirect response with a Location header. Defaults to status 302.
---@param location string
---@param status? 301|302|303|307|308
---@return Twig.Response
function twig.redirect(location, status) end

---Register a handler for a server-generated 404 or 500 response.
---@param status 404|500
---@param handler Twig.ErrorHandler
function twig.error_handler(status, handler) end

---Serve a site-relative directory at a URL prefix.
---@param prefix string
---@param directory string
function twig.static(prefix, directory) end

---Render a site-relative LSX template to HTML.
---@param path string
---@param props? table
---@return string html
function twig.render(path, props) end

---Load a site-relative LSX file as a reusable custom component function (`<MyComp />`).
---@param path string
---@return fun(props?: table, children?: any): any component
function twig.component(path) end

---Read and cache a file (CSS, JS, SVG, HTML) resolved relative to the calling file (or site root) as trusted raw content for inlining in LSX.
---@param path string
---@return Twig.RawHtml
function twig.embed(path) end

---Mark trusted HTML for insertion as an LSX child.
---@param html string
---@return Twig.RawHtml
function twig.raw(html) end

---Escape HTML special characters (&, <, >, ", ').
---@param str string
---@return string
function twig.escape(str) end

return twig
