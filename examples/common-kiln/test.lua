---@type Twig.TestClient
local client = ...

local booking = "/class/pinch-and-coil/book"
local invalid = client:post(booking, { form = { name = "", email = "invalid" } })
assert(invalid.status == 422)
assert(invalid.body:find("Enter a valid email address.", 1, true))

local options = { form = { name = "Ada Lovelace", email = "ada@example.com" } }
local redirect = client:post(booking, options)
assert(redirect.status == 303)
assert(redirect.headers.location == "/class/pinch-and-coil?booked=1#booking")

options.follow_redirects = true
local confirmation = client:post(booking, options)
assert(confirmation.status == 200)
assert(confirmation.body:find("Your request for Pinch &amp; coil has been received.", 1, true))
