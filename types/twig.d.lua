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

---@class Twig.Datastar
local datastar = {}

---Return the script tag for Twig's bundled Datastar client.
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

---@class Twig
---@field json_null Twig.JsonNull Sentinel for a JSON null in Datastar signals.
---@field datastar Twig.Datastar Bundled Datastar helpers.
---@field log Twig.Logger Site logger (callable as info, or via .debug, .info, .warn, .error, .err).
local twig = {}

---Register a route for an HTTP method.
---@param path string
---@param method Twig.Method
---@param handler Twig.Handler
function twig.route(path, method, handler) end

---Register a GET route.
---@param path string
---@param handler Twig.Handler
function twig.get(path, handler) end

---Register a POST route.
---@param path string
---@param handler Twig.Handler
function twig.post(path, handler) end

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
