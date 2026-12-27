--!nonstrict
--[[
	Framing — Stagehand-level chunking for messages too large for one channel send (docs/protocol.md
	"Native transport"). A logical message is its JSON text; above INLINE_LIMIT it travels as ordered
	`chunk` messages { t = "chunk", x = transferId, i = index (0-based), n = count, h = sha1(text), d = piece }.
	The receiver reassembles in order, verifies the hash and only then treats the message as received.

	Messages are encoded with Json.encode (pure ASCII), so cutting at byte offsets never splits a character.
]]

local Json = require(script.Parent.Parent.Json)
local sha1 = require(script.Parent.Parent.Sha1)

local Framing = {}
Framing.INLINE_LIMIT = 512 * 1024
Framing.CHUNK_BYTES = 128 * 1024
Framing.MAX_TRANSFERS = 16
Framing.MAX_TRANSFER_BYTES = 256 * 1024 * 1024

--- Wire strings for one logical message (already JSON text). A single element when small.
--- Transports with tighter limits pass their own.
function Framing.frame(text: string, transferId: string, inlineLimit: number?, chunkBytes: number?): { string }
	if #text <= (inlineLimit or Framing.INLINE_LIMIT) then
		return { text }
	end
	local chunk = chunkBytes or Framing.CHUNK_BYTES
	local h = sha1(text)
	local count = math.ceil(#text / chunk)
	local out = {}
	for i = 0, count - 1 do
		local piece = string.sub(text, i * chunk + 1, (i + 1) * chunk)
		out[i + 1] = Json.encode(
			Json.ordered(
				{ "t", "x", "i", "n", "h", "d" },
				{ t = "chunk", x = transferId, i = i, n = count, h = h, d = piece }
			)
		)
	end
	return out
end

local Reassembler = {}
Reassembler.__index = Reassembler
Framing.Reassembler = Reassembler

function Reassembler.new()
	return setmetatable({ transfers = {}, count = 0 }, Reassembler)
end

--- Feed one decoded chunk message. Returns the full text when the transfer completed, nil while pending;
--- raises a string error for out-of-order, oversized or corrupted transfers.
function Reassembler:accept(msg: any): string?
	local t = self.transfers[msg.x]
	if not t then
		if msg.i ~= 0 then
			error(`chunk {msg.i} of unknown transfer {msg.x}`, 0)
		end
		if self.count >= Framing.MAX_TRANSFERS then
			error("too many concurrent transfers", 0)
		end
		t = { n = msg.n, h = msg.h, parts = {}, bytes = 0 }
		self.transfers[msg.x] = t
		self.count += 1
	end
	if msg.i ~= #t.parts or msg.n ~= t.n or msg.h ~= t.h then
		self.transfers[msg.x] = nil
		self.count -= 1
		error(`transfer {msg.x}: out-of-order or inconsistent chunk {msg.i}/{msg.n}`, 0)
	end
	table.insert(t.parts, msg.d)
	t.bytes += #msg.d
	if t.bytes > Framing.MAX_TRANSFER_BYTES then
		self.transfers[msg.x] = nil
		self.count -= 1
		error(`transfer {msg.x} is too large`, 0)
	end
	if #t.parts < t.n then
		return nil
	end
	self.transfers[msg.x] = nil
	self.count -= 1
	local full = table.concat(t.parts)
	if sha1(full) ~= t.h then
		error(`transfer {msg.x}: content hash mismatch`, 0)
	end
	return full
end

return Framing
