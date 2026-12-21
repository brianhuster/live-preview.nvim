local server = require("livepreview.server")
local uv = vim.uv
local temp = vim.fn.tempname()
vim.fn.mkdir(temp .. "/root", "p")
vim.fn.writefile({ "secret" }, temp .. "/secret")
assert(uv.fs_symlink(temp .. "/root", temp .. "/linked-root"))

local instance = server.Server:new(temp .. "/linked-root")
vim.fn.writefile({ "original" }, temp .. "/root/note.md")
assert(uv.fs_symlink(temp .. "/root/note.md", temp .. "/root/alias.md"))
local buf = vim.fn.bufadd(temp .. "/root/note.md")
vim.fn.bufload(buf)
vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "unsaved" })
local client = {
	is_closing = function()
		return false
	end,
}
server.client_paths[client] = { url = "/alias.md", path = temp .. "/root/alias.md" }
local send_json = server.websocket.send_json
local message
server.websocket.send_json = function(_, value)
	message = value
end
assert(instance:send_buffer(client, buf, true))
assert(message.filepath == "/alias.md" and message.content == "unsaved")
assert(uv.fs_unlink(temp .. "/root/alias.md"))
assert(uv.fs_symlink(temp .. "/secret", temp .. "/root/alias.md"))
assert(not instance:send_buffer(client, buf, true))
server.websocket.send_json = send_json
server.client_paths[client] = nil
vim.api.nvim_buf_delete(buf, { force = true })

instance:stop()
vim.fn.delete(temp, "rf")
