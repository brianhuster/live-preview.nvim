---@brief Server module for live-preview.nvim
---To require this module, do
---```lua
---local server = require('livepreview.server')
---```

local M = {}
local handler = require("livepreview.server.handler")
local get_plugin_path = require("livepreview.utils").get_plugin_path
local websocket = require("livepreview.server.websocket")
local supported_filetype = require("livepreview.utils").supported_filetype
local fswatch = require("livepreview.server.fswatch")
local api = vim.api

---@class FsEvent
---@field change boolean
---@field rename boolean

---@class LivePreviewServer
---To call this class, do
---```lua
---local Server = require('livepreview.server').Server
local Server = {}
Server.__index = Server

local uv = vim.uv
local need_scroll = false
local filepath = ""
M.connecting_clients = {}
M.client_paths = {}
local cursor_line
local operating_system = uv.os_uname().sysname

---@class ServerStartOptions
---@field on_events? table<string, function(client:userdata):void>

--- Send a scroll message to a WebSocket client
--- The message is a table with the following
--- - type: "scroll"
--- - filepath: path to the file
--- - line: top line of the window
local function send_scroll()
	local cursor = api.nvim_win_get_cursor(0)
	if cursor_line == cursor[1] then
		return
	end
	if not need_scroll then
		return
	end
	if not supported_filetype(filepath) or supported_filetype(filepath) == "html" then
		return
	end
	local message = {
		type = "scroll",
		filepath = filepath or "",
		cursor = api.nvim_win_get_cursor(0),
	}
	for _, client in ipairs(M.connecting_clients) do
		websocket.send_json(client, message)
	end
	cursor_line = cursor[1]
	need_scroll = false
end

--- Drop a client from the broadcast list and close its socket
--- @param client uv_tcp_t: client connection
function M.forget_client(client)
	M.client_paths[client] = nil
	for i, c in ipairs(M.connecting_clients) do
		if c == client then
			table.remove(M.connecting_clients, i)
			break
		end
	end
	if not client:is_closing() then
		client:close()
	end
end

--- Constructor
--- @param webroot string|nil: path to the webroot
function Server:new(webroot)
	self = setmetatable({}, Server)
	self.server = uv.new_tcp()
	self.webroot = webroot or uv.cwd()
	api.nvim_create_augroup("LivePreview", {
		clear = true,
	})

	local config = require("livepreview.config").config
	if config.sync_scroll then
		api.nvim_create_autocmd({
			"WinScrolled",
			"CursorMoved",
			"CursorMovedI",
		}, {
			callback = function()
				need_scroll = true
				filepath = api.nvim_buf_get_name(0)
				if #M.connecting_clients then
					send_scroll()
				end
			end,
		})
	end
	return self
end

--- Handle routes
--- @param path string: path from the http request
--- @return string: path to the file
function Server:routes(path)
	if path == "/" then
		path = "/index.html"
	end
	local plugin_req = "/live-preview.nvim/"
	if path:sub(1, #plugin_req) == plugin_req then
		return vim.fs.joinpath(get_plugin_path(), path:sub(#plugin_req + 1))
	else
		return vim.fs.joinpath(self.webroot, path)
	end
end

-- Only send a buffer whose current real path is the client's currently allowed route.
function Server:send_buffer(client, buf, dirty_only)
	local requested = M.client_paths[client]
	if not requested or client:is_closing() or not api.nvim_buf_is_loaded(buf) then
		return false
	end
	local path = self:routes(requested.url)
	local real = path and uv.fs_realpath(path)
	local root = uv.fs_realpath(self.webroot)
	local name = api.nvim_buf_get_name(buf)
	local filetype = supported_filetype(name)
	if
		not real
		or not root
		or not require("livepreview.utils").get_relative_path(real, root)
		or uv.fs_realpath(name) ~= real
		or not filetype
		or filetype == "html"
		or (dirty_only and not vim.bo[buf].modified)
	then
		return false
	end
	websocket.send_json(client, {
		type = "update",
		filepath = requested.url,
		content = table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n"),
	})
	return true
end

--- Watch a directory for changes and trigger an event
function Server:watch_dir()
	local callback = vim.schedule_wrap(
		---@param filename string
		---@param events {change: boolean, rename: boolean}
		function(filename, events)
			api.nvim_exec_autocmds("User", {
				pattern = "LivePreviewDirChanged",
				data = {
					filename = filename,
					events = events,
				},
			})
		end
	)
	local function on_change(err, filename, events)
		if err then
			print("Watch error: " .. err)
			return
		end
		callback(filename, events)
	end
	local function watch(path, recursive)
		local handle = uv.new_fs_event()
		if not handle then
			print("Failed to create fs event")
			return
		end
		handle:start(path, { recursive = recursive }, on_change)
		return handle
	end

	if operating_system == "Windows" or operating_system == "Darwin" then
		watch(self.webroot, true)
	else
		local watcherObj = fswatch.Watcher:new(self.webroot)
		watcherObj:start(function(filename, events)
			callback(filename, events)
		end)
		self._watcher = watcherObj
	end
end

--- Start the server
--- @param ip string: IP address to bind to
--- @param port number: port to bind to
--- @param opts ServerStartOptions: a table with the following fields
--- 	- on_events (table<string, function(client:userdata, data:{filename: string, events: FsEvent}):void>)
function Server:start(ip, port, opts)
	self.server:bind(ip, port)
	local on_events = opts.on_events
	if on_events then
		if on_events.LivePreviewDirChanged then
			self:watch_dir()
		end
		for k, v in pairs(opts.on_events) do
			if k:match("^LivePreview*") then
				api.nvim_create_autocmd("User", {
					group = "LivePreview",
					pattern = k,
					callback = function(param)
						for _, client in ipairs(M.connecting_clients) do
							v(client, param.data)
						end
					end,
				})
			else
				api.nvim_create_autocmd(k, {
					pattern = "*",
					group = "LivePreview",
					callback = function(param)
						for _, client in ipairs(M.connecting_clients) do
							v(client, param.buf)
						end
					end,
				})
			end
		end
	end

	self.server:listen(128, function(err)
		--- Connect to client
		local client = uv.new_tcp()
		self.server:accept(client)
		handler.client(client, function(error, request)
			if error or not request then
				-- The peer dropped the connection mid-request (e.g. ECONNRESET
				-- when a browser cancels it): nothing to report, and vim.notify
				-- would raise E5560 in this fast event context anyway.
				M.forget_client(client)
				return
			else
				local req_info = handler.request(client, request)
				if req_info then
					local path = req_info.path
					local if_none_match = req_info.if_none_match
					local accept = req_info.accept
					local file_path = self:routes(path)
					-- serve_file closes the connection once the response is sent
					handler.serve_file(client, file_path, if_none_match, accept)
				elseif not client:is_closing() then
					-- handler.request returns nil only after a WebSocket
					-- upgrade, and broadcasts must reach nothing else.
					table.insert(M.connecting_clients, client)
					local encoded_path = request:match("GET /%?path=([^%s&]+)")
					if encoded_path then
						local requested = vim.uri_decode(encoded_path)
						local resolved = self:routes(requested)
						if resolved then
							M.client_paths[client] = { path = resolved, url = requested }
							vim.schedule(function()
								for _, buf in ipairs(api.nvim_list_bufs()) do
									if self:send_buffer(client, buf, true) then
										break
									end
								end
							end)
						end
					end
					-- Reads were stopped once the upgrade request was buffered,
					-- so a closed tab would go unnoticed. Clients never send
					-- frames upstream, so any read event means it is over.
					client:read_start(function(read_err, chunk)
						if read_err or not chunk then
							M.forget_client(client)
						end
					end)
				end
			end
		end)
	end)
end

--- Stop the server
--- @param callback? function: callback to run after the server is stopped
function Server:stop(callback)
	-- Closing the listener alone leaves the still-open WebSocket sockets
	-- behind, holding their file descriptors until Neovim exits.
	for i = #M.connecting_clients, 1, -1 do
		M.forget_client(M.connecting_clients[i])
	end
	if self.server then
		self.server:close(function()
			self.server = nil
			if callback then
				callback()
			end
		end)
	end
	if self._watcher then
		self._watcher:close()
	end
	self._watcher = nil
	api.nvim_del_augroup_by_name("LivePreview")
end

M.Server = Server
M.handler = require("livepreview.server.handler")
M.utils = require("livepreview.server.utils")
M.websocket = require("livepreview.server.websocket")
M.fswatch = require("livepreview.server.fswatch")
return M
