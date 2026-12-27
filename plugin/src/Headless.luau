--!nonstrict
--# selene: allow(global_usage)
--[[
	Headless — entry point of the copy of this plugin that the daemon injects into a headless Studio, which loads
	no user plugins (docs/protocol.md "Headless transport"). One node per DataModel, without toolbar, widgets or
	input visuals: nobody is watching. The daemon starts and stops the tests itself, so there is no Launcher.

	  start({ key, role, sessionId?, players?, mode? })   returns "started"; the mailbox is _G[key]
]]

local Config = require(script.Parent.Config)
local LogCapture = require(script.Parent.LogCapture)
local Mailbox = require(script.Parent.Transport.Mailbox)
local Node = require(script.Parent.Node)

local Headless = {}

function Headless.start(opts: { [string]: any }): string
	local previous = _G[opts.key]
	if previous then
		previous:stop()
	end
	Config.INPUT_VISUALS = false
	local box = Mailbox.new()
	local node = Node.new({
		role = opts.role,
		transport = box,
		sessionId = opts.sessionId,
		expectedPlayers = opts.players,
		mode = opts.mode,
		version = Config.VERSION,
		logCapture = LogCapture.new(),
	})
	function box:stop()
		node:stop()
		box:close()
		if _G[opts.key] == box then
			_G[opts.key] = nil
		end
	end
	_G[opts.key] = box
	node:start()
	return "started"
end

return Headless
