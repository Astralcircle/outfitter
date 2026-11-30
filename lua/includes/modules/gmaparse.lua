module("gmaparse", package.seeall)

local MAX_VERSION = 3
local MAX_STRCONTENT = 1024
local MAX_ENTRY_SIZE = 1024 * 1024 * 256
local READ_AHEAD = 64 * 1024

local GMA = {}
local META = {
	__index = GMA,
	__tostring = function(self)
		return "GMAD Parser"
	end
}

local entry = {}
GMA.tmp_entry = entry

local function fill(self, need)
	local avail = #self.buf - self.pos + 1

	if avail >= need then
		return true
	end

	local f = self.file
	local parts = { string.sub(self.buf, self.pos) }
	local next_offset = self.buf_offset + #self.buf

	self.buf_offset = self.buf_offset + self.pos - 1
	self.pos = 1

	f:Seek(next_offset)

	while avail < need do
		local data = f:Read(READ_AHEAD)

		if not data or data == "" then
			self.buf = table.concat(parts)

			return false
		end

		table.insert(parts, data)
		avail = avail + #data
	end

	self.buf = table.concat(parts)

	return true
end

local function reposition(self, offset)
	local pos = offset - self.buf_offset + 1

	if pos >= 1 and pos <= #self.buf + 1 then
		self.pos = pos

		return
	end

	self.buf = ""
	self.buf_offset = offset
	self.pos = 1
end

local function read_bytes(self, n)
	if not fill(self, n) then
		return nil
	end

	local pos = self.pos
	self.pos = pos + n

	return string.sub(self.buf, pos, pos + n - 1)
end

local function read_u8(self)
	if not fill(self, 1) then
		return nil
	end

	local pos = self.pos
	self.pos = pos + 1

	return string.byte(self.buf, pos)
end

local function read_u32(self)
	local pos = self.pos

	if pos + 3 > #self.buf then
		if not fill(self, 4) then
			return nil
		end

		pos = self.pos
	end

	local a, b, c, d = string.byte(self.buf, pos, pos + 3)
	self.pos = pos + 4

	return a + b * 256 + c * 65536 + d * 16777216
end

local function read_cstring(self)
	local from = self.pos

	while true do
		local nul = string.find(self.buf, "\0", from, true)

		if nul then
			local str = string.sub(self.buf, self.pos, nul - 1)
			self.pos = nul + 1

			return str
		end

		local scanned = #self.buf - self.pos + 1

		if not fill(self, scanned + 1) then
			return nil
		end

		from = self.pos + scanned
	end
end

function Parser(f)
	if isstring(f) then
		f = file.Open(f, "rb", "GAME")
	end

	if not f then
		return nil, "nofile"
	end

	local origin = f:Tell()

	local self = setmetatable({
		file = f,
		_iOffset = 0,
		buf = f:Read(READ_AHEAD) or "",
		buf_offset = origin,
		pos = 1,
	}, META)

	if read_bytes(self, 4) ~= "GMAD" then
		return nil, "notgma"
	end

	local version = read_u8(self)

	if not version then
		return nil, "notgma"
	end

	if version > MAX_VERSION then
		return nil, "newformat"
	end

	self.version = version

	return self
end

function GMA:IsValid()
	return self.file and self:ParseHeader() and true or false
end

function GMA:GetFile()
	return self.file
end

function GMA:Close()
	local f = self.file
	f:Close()

	self.file = false
	self.buf = ""
end

function GMA:_ParseFail(reason)
	self.parsed_header = false
	self.parse_error = reason or "?"
	self.error = "Parsing failed: " .. tostring(reason)

	return nil, reason
end

function GMA:GetError()
	return self.error
end

function GMA:ParseHeader()
	if self.parsed_header ~= nil then
		return self.parsed_header
	end

	self.parsed_header = false

	local steamid = read_bytes(self, 8)
	local timestamp = read_bytes(self, 8)

	if not (steamid and timestamp) then
		return self:_ParseFail("eof")
	end

	self.steamid = steamid
	self.timestamp = timestamp

	local strcontent = {}

	if self.version > 1 then
		for i = 1, MAX_STRCONTENT do
			local str = read_cstring(self)

			if not str or str == "" then
				break
			end

			table.insert(strcontent, str)
		end
	end

	self.strcontent = strcontent

	local name = read_cstring(self)
	local desc = read_cstring(self)
	local author = read_cstring(self)
	local addonver = read_bytes(self, 4)

	if not (name and desc and author and addonver) then
		return self:_ParseFail("eof")
	end

	self.name = name
	self.desc = desc
	self.author = author
	self.addonver = addonver
	self.file_enum = self.buf_offset + self.pos - 1
	self.parsed_header = true

	return true
end

function GMA:EnumFiles(reset)
	if reset or self.parsed_filelist == nil then
		self.parsed_filelist = false
		self._iOffset = 0

		reposition(self, self.file_enum)
	end

	assert(not self.parsed_filelist)

	local readtype = read_u32(self)

	if not readtype then
		return self:_ParseFail("eof")
	end

	if readtype == 0 then
		self.fileblock = self.buf_offset + self.pos - 1
		self.parsed_filelist = true
		self.file:Seek(self.fileblock)

		return false
	end

	local name = read_cstring(self)
	local size = read_u32(self)
	local size_high = read_u32(self)
	local crc = read_u32(self)

	if not (name and size and size_high and crc) then
		return self:_ParseFail("eof")
	end

	if size_high ~= 0 then
		return self:_ParseFail("4gbfile")
	end

	if size > MAX_ENTRY_SIZE then
		return self:_ParseFail("bigsize")
	end

	entry.readtype = readtype
	entry.Name = name
	entry.Size = size
	entry.CRC = crc
	entry.Offset = self._iOffset

	self._iOffset = self._iOffset + size

	return entry
end

function GMA:SeekToFileOffset(offset)
	assert(self.parsed_filelist)

	if istable(offset) then
		offset = offset.Offset
	end

	local f = self.file
	local off = self.fileblock + offset
	local size = self.size

	if not size then
		size = f:Size()
		self.size = size
	end

	if off > size then
		print("offset too big", off - size)

		return false
	end

	f:Seek(off)

	return f:Tell() == off
end

function GMA:ReadEntry(entry, fast)
	local offset = entry.Offset
	local size = entry.Size

	local seekok = self:SeekToFileOffset(offset)

	if not seekok then
		return nil, "seekfail"
	end

	local data = self.file:Read(size)

	if not data then
		return nil, "nodata"
	end

	if #data ~= size then
		return nil, "eof"
	end

	if not fast and tostring(util.CRC(data)) ~= tostring(entry.CRC) then
		return nil, "crc"
	end

	return data
end
