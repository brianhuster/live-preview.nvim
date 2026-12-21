local server = require("livepreview.server")
local uv = vim.uv
local temp = vim.fn.tempname()
vim.fn.mkdir(temp .. "/root/docs", "p")
vim.fn.writefile({ "safe" }, temp .. "/root/docs/index.html")
vim.fn.writefile({ "secret" }, temp .. "/secret")
assert(uv.fs_symlink(temp .. "/root", temp .. "/linked-root"))
assert(uv.fs_symlink(temp .. "/secret", temp .. "/root/escape"))
assert(uv.fs_symlink(temp .. "/root/docs", temp .. "/root/safe"))

local instance = server.Server:new(temp .. "/linked-root")
assert(instance:routes("/safe/index.html"))
assert(not instance:routes("/escape"))
assert(not instance:routes("/../secret"))

local request = server.handler.request(nil, "GET /docs?raw&x=1 HTTP/1.1\r\n\r\n")
assert(request.path == "/docs" and request.query == "raw&x=1")
local send = server.handler.send_http_response
local location
server.handler.send_http_response = function(_, _, _, _, headers)
	location = headers.Location
end
server.handler.serve_dir(nil, temp .. "/root/docs", "/docs", nil, nil, request.query, function(name)
	return instance:routes("/docs/" .. name)
end)
assert(location == "/docs/?raw&x=1")
server.handler.send_http_response = send
instance:stop()
vim.fn.delete(temp, "rf")
