local H = require("./harness")
local Setup = require("./setup")
local task = require("@lune/task")
local Env = H.require(H.src.Env)
local Signal = H.require(H.src.Signal)
local LogCapture = H.require(H.src.LogCapture)
local Registry = H.require(H.src.Registry)

local describe, it, eq = H.describe, H.it, H.eq

-- What Studio does, as measured there: a script error raises ScriptContext.Error and then MessageOut with the
-- same text; the log history gets the entry (with the logger's path) after MessageOut.
local function studio(noScriptContext: boolean?)
	Setup.world()
	local messageOut, raised, history = Signal.new(), Signal.new(), {}
	Env.override({
		["service:LogService"] = {
			MessageOut = messageOut,
			GetLogHistory = function()
				return history
			end,
		},
		["service:ScriptContext"] = if noScriptContext then {} else { Error = raised },
	})
	local capture = LogCapture.new()
	capture:start()
	local s = { capture = capture }
	function s.output(message, level, context, loggerFullPath)
		messageOut:Fire(message, level or "MessageError", context or {})
		table.insert(history, { message = message, loggerFullPath = loggerFullPath })
	end
	function s.scriptError(message, trace, path)
		local source = path and {
			GetFullName = function()
				return path
			end,
		}
		raised:Fire(message, trace, source)
	end
	function s.origins()
		task.wait() -- the deferred look into the history
		local out = {}
		for _, e in ipairs(capture:since(1)) do
			table.insert(out, e.message .. "=" .. tostring(e.origin))
		end
		return table.concat(out, "; ")
	end
	return s
end

describe("LogCapture origins", function()
	it("marks a script error, also when its text has no script path", function()
		local s = studio()
		s.scriptError(
			"Center is not a valid member of Model",
			"ServerScriptService.Main, line 2\n",
			"ServerScriptService.Main"
		)
		s.output("Center is not a valid member of Model")
		s.output("Failed to load sound rbxassetid://1: Request asset was not found")
		eq(
			s.origins(),
			"Center is not a valid member of Model=script; "
				.. "Failed to load sound rbxassetid://1: Request asset was not found=engine"
		)
	end)

	it("matches errors raised together with their Output lines", function()
		local s = studio()
		s.scriptError("cloud failed", "cloud_1.Tool.Main, line 1\n", "cloud_1.Tool.Main")
		s.scriptError("game failed", "Workspace.A, line 1\n", "Workspace.A")
		s.output("cloud failed")
		s.output("game failed")
		s.output("game failed")
		eq(s.origins(), "cloud failed=plugin; game failed=script; game failed=engine")
	end)

	it("tells tool code from game code and lua steps when the error names no script", function()
		local s = studio()
		for _, trace in ipairs({
			"AssistantCommand, line 3\n",
			"user_Stagehand.rbxm.Stagehand.Runner, line 3\n",
			"CoreGui.RobloxGui.Modules.Chat, line 3\n",
			"",
			"StagehandLua, line 2\n",
			"stagehand, line 2\n",
			"Workspace.Map.Mod, line 1 - function boom\nAssistantCommand, line 3\n",
		}) do
			s.scriptError("e", trace, nil)
			s.output("e")
		end
		eq(s.origins(), "e=plugin; e=plugin; e=plugin; e=plugin; e=script; e=script; e=script")
	end)

	it("recognises script errors that raise no event", function()
		local s = studio()
		s.output("Workspace.Sliding Doors.Main:2: Expected identifier, got '='")
		s.output("cloud_1.Tool.Main:2: Expected identifier, got '='")
		s.output("TestService: check failed")
		s.output("hp 1", nil, { n = 1 })
		s.output("logger plain", nil, nil, "Combat")
		eq(
			s.origins(),
			"Workspace.Sliding Doors.Main:2: Expected identifier, got '='=script; "
				.. "cloud_1.Tool.Main:2: Expected identifier, got '='=plugin; "
				.. "TestService: check failed=script; hp 1=script; logger plain=script"
		)
	end)

	it("keeps the step and the order of an error that is settled later", function()
		local s = studio()
		s.capture:setStep("steps.1")
		s.output("engine trouble")
		s.capture:clearStep("steps.1")
		s.output("hello", "MessageOutput")
		eq(s.origins(), "hello=nil; engine trouble=engine")
		eq(s.capture:since(1)[2].stepId, "steps.1")
	end)

	it("sends no origin when script errors cannot be observed", function()
		local s = studio(true)
		s.output("Failed to load sound rbxassetid://1")
		eq(s.origins(), "Failed to load sound rbxassetid://1=nil")
	end)

	it("drops its own lines and Roblox's CoreScript loggers", function()
		local s = studio()
		s.output("[Stagehand] trouble")
		s.output("[Roblox][CorePackages] trouble")
		eq(s.origins(), "")
	end)
end)

describe("log.noErrors on a node", function()
	local function check(ctx)
		Setup.dataModel()
		local capture = LogCapture.new()
		capture:push("sound missing", "error", "engine")
		ctx.node = { logCapture = capture }
		local entry = Registry.new("server"):get("log.noErrors")
		return (entry.run(ctx, { scope = "node" }))
	end

	it("counts script errors only, unless failOnError is any", function()
		eq(check({}), true)
		eq(check({ failOnError = "any" }), false)
		eq(check({ failOnError = "any", ignoreErrors = { "^sound" } }), true)
	end)
end)
