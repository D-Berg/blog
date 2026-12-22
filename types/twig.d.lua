---@meta twig

---@alias Twig.Method "GET"|"HEAD"|"POST"|"PUT"|"DELETE"|"CONNECT"|"OPTIONS"|"TRACE"|"PATCH"|"QUERY"
---@alias Twig.JsonValue string|number|boolean|Twig.JsonNull|Twig.JsonValue[]|table<string, Twig.JsonValue>
---@alias Twig.Signals table<string, Twig.JsonValue?>

---@class Twig.JsonNull: lightuserdata

---@class Twig.RawHtml

---@class Twig.Request
---@field method Twig.Method The incoming HTTP method, including HEAD when it falls back to a GET handler.
---@field path string The URL path without the query string.
---@field params table<string, string?> Named route captures. Values retain URL encoding.
---@field query table<string, string?> Decoded query fields.
---@field headers table<string, string?> Request headers keyed by lowercase name.
---@field body string Raw request body, or an empty string.
---@field form table<string, string?> Decoded URL-encoded form fields.
---@field signals? Twig.Signals Decoded Datastar signals.

---@class Twig.Response
---@field status? integer Final HTTP status. Defaults to 200.
---@field body? string|number Response body. Defaults to an empty string.
---@field headers? table<string, string|string[]> Response headers. Use an array for repeated values.

---@alias Twig.Patch fun(html: string, delay_ms?: integer)
---@alias Twig.Stream fun(patch: Twig.Patch)
---@alias Twig.Handler fun(request: Twig.Request): string|number|Twig.Response|Twig.Stream
---@alias Twig.ErrorHandler fun(request: Twig.Request): string|number|Twig.Response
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

---@class Twig
---@field json_null Twig.JsonNull Sentinel for a JSON null.
---@field json Twig.JsonModule JSON encoding, decoding, and HTTP responses.
---@field datastar Twig.Datastar Bundled Datastar helpers.
---@field log Twig.Logger Site logger (callable as info, or via .debug, .info, .warn, .error, .err).
---@field db Twig.DbModule Embedded SQLite3 and PostgreSQL database client.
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

---Mark trusted HTML for insertion as an LSX child.
---@param html string
---@return Twig.RawHtml
function twig.raw(html) end

return twig
