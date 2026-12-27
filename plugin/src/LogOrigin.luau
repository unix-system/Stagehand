--!nonstrict
--[[
	LogOrigin — who wrote an error in the Output:
	  "script"  the game's own scripts, or the test's `lua` code
	  "plugin"  another plugin, a Studio tool, a CoreScript
	  "engine"  everything else: asset loading, uploads, physics, services

	LogService.MessageOut does not say. ScriptContext.Error does: it fires for every unhandled script error,
	directly before the Output line and with the same text, and never for an engine error. Three kinds of
	script error do not raise it and are recognised by their text: syntax errors, TestService:Error and
	Logger:Error (LogCapture looks the last one up in the log history).
]]

local Env = require(script.Parent.Env)

local LogOrigin = {}

local PLUGIN_ROOTS = { "^cloud_%d", "^user_", "^builtin_", "^sabuiltin_" }
local INTERNAL_SERVICES = {
	CoreGui = true,
	CorePackages = true,
	PluginDebugService = true,
	PluginGuiService = true,
	RobloxPluginGuiService = true,
}
-- Chunk names of `lua` steps (Actions/Lua.luau).
local LUA_STEPS = { stagehand = true, StagehandLua = true }

--- Origin of the code at a script path ("ServerScriptService.Main"); nil when the path is not a script's.
local function ofPath(path: string): string?
	local root = path:match("^[^%.]+")
	if root == nil then
		return nil
	end
	if INTERNAL_SERVICES[root] then
		return "plugin"
	end
	for _, pattern in ipairs(PLUGIN_ROOTS) do
		if root:match(pattern) then
			return "plugin"
		end
	end
	if LUA_STEPS[path] then
		return "script"
	end
	local game = Env.game()
	local ok, service = pcall(function()
		return game:FindFirstChild(root)
	end)
	return if ok and service ~= nil then "script" else nil
end

--- Origin of a ScriptContext.Error. Code of a plugin or a Studio tool runs without a script, but the
--- function that failed can still be the game's (a plugin that calls into a game module).
function LogOrigin.ofScriptError(trace: any, source: any): string
	if source ~= nil then
		local ok, path = pcall(function()
			return source:GetFullName()
		end)
		return if ok and ofPath(path) == "plugin" then "plugin" else "script"
	end
	local path = type(trace) == "string" and trace:match("^(.-), line %d+")
	return path and ofPath(path) or "plugin"
end

--- Origin of an error line that no ScriptContext.Error announced; nil when the text does not tell.
function LogOrigin.ofMessage(message: string, context: any): string?
	if type(context) == "table" and next(context) ~= nil then
		return "script" -- structured logging: only scripts attach a context
	end
	if message:sub(1, 13) == "TestService: " then
		return "script"
	end
	local path = message:match("^(.-):%d+: ")
	return if path then ofPath(path) else nil
end

return LogOrigin
