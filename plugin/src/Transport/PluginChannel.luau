-- Bundle as a ModuleScript inside the installed plugin. Use from Edit only.
local http = game:GetService("HttpService")
local Channel = {}
Channel.__index = Channel

function Channel.open(pluginObject, name)
	assert(type(name) == "string" and #name <= 128 and name:match("^[%w%-]+$"), "Invalid channel name")
	assert(not pluginObject:FindFirstChild("RmlPluginChannelV1"), "Plugin already has an endpoint")
	local folder = Instance.new("Folder")
	folder.Name = "RmlPluginChannelV1"
	folder.Archivable = false
	folder:SetAttribute("ChannelName", name)
	local up, down, changed =
		Instance.new("BindableEvent"), Instance.new("BindableEvent"), Instance.new("BindableEvent")
	up.Name, down.Name = "Request", "Response"
	up.Parent, down.Parent = folder, folder
	local self =
		setmetatable({ folder = folder, up = up, pending = {}, changed = changed, Changed = changed.Event }, Channel)
	down.Event:Connect(function(ticket, response)
		if ticket == "" then
			changed:Fire()
			return
		end
		local finish = self.pending[ticket]
		if finish then
			finish(response)
		end
	end)
	self.unloading = pluginObject.Unloading:Connect(function()
		self:destroy()
	end)
	folder.Parent = pluginObject
	return self
end
function Channel:ready()
	return not self.closed and self.folder:GetAttribute("Ready") == true
end
function Channel:_request(action, body)
	assert(self:ready(), "Plugin channel observer unavailable")
	local json = http:JSONEncode(body)
	local ticket = http:GenerateGUID(false)
	local thread = coroutine.running()
	local timer
	self.pending[ticket] = function(response)
		self.pending[ticket] = nil
		if timer then
			task.cancel(timer)
		end
		task.defer(thread, response)
	end
	timer = task.delay(15, function()
		timer = nil
		self.pending[ticket]('{"error":"Channel request timed out; delivery is unknown"}')
	end)
	self.up:Fire(ticket, action, json)
	local result = http:JSONDecode(coroutine.yield())
	if result.error then
		error(result.error, 2)
	end
	return result
end
function Channel:sessions()
	return self:_request("sessions", {}).sessions
end
function Channel:send(channel, seq, data)
	assert(type(data) == "string" and #data <= 1048576, "Expected up to 1 MiB of UTF-8 text")
	return self:_request("send", { channel = channel, seq = seq, data = data })
end
function Channel:read(channel, cursor)
	return self:_request("read", { channel = channel, cursor = cursor })
end
function Channel:close(channel)
	return self:_request("close", { channel = channel })
end
function Channel:destroy()
	if self.closed then
		return
	end
	self.closed = true
	self.unloading:Disconnect()
	for _, finish in pairs(self.pending) do
		finish('{"error":"Plugin endpoint closed"}')
	end
	self.folder:Destroy()
	self.changed:Destroy()
end
return Channel
