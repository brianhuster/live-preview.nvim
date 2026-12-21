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

instance:stop()
vim.fn.delete(temp, "rf")
