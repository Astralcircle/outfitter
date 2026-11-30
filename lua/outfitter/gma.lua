module("outfitter.gma", package.seeall)

local MAX_FILES = 2 ^ 14
local MAX_REQUIRED_CONTENT = 2 ^ 14
local MAX_FILE_SIZE = 2 ^ 30
local MAX_GMA_VERSION = 3
local COPY_CHUNK = 1024 * 1024
local READ_AHEAD = 64 * 1024
local MIN_CACHED_SIZE = 10

local MOUNT_PREFIX = "data/"
local CACHE_DIR = "cache/workshop"
local CACHE_PATTERN = CACHE_DIR .. "/*.nolua.gma.dat"
local CACHE_FILE_FORMAT = "%s/%s.nolua.gma.dat"
local DATE_FORMAT = "%y-%m-%d_%H_%M_%S"
local DEFAULT_DESCRIPTION = "{\"type\":\"model\",\"tags\":[\"fun\"],\"description\":\"description\"}"
local STRIP_SUFFIXES = {
	".lua",
	".dx80.vtx",
	".sw.vtx",
	".xbox.vtx",
}

local STRIP_BY_TAIL = {}

for _, suffix in ipairs(STRIP_SUFFIXES) do
	local tail = string.sub(suffix, -4)

	STRIP_BY_TAIL[tail] = STRIP_BY_TAIL[tail] or {}
	table.insert(STRIP_BY_TAIL[tail], suffix)
end

local uid = 0

local function new_reader(fd)
	return {
		fd = fd,
		buf = "",
		pos = 1,
		offset = fd:Tell(),
	}
end

local function fill(reader, need)
	local avail = #reader.buf - reader.pos + 1

	if avail >= need then
		return true
	end

	local parts = { string.sub(reader.buf, reader.pos) }

	reader.offset = reader.offset + reader.pos - 1
	reader.pos = 1

	while avail < need do
		local data = reader.fd:Read(READ_AHEAD)

		if not data or data == "" then
			reader.buf = table.concat(parts)

			return false
		end

		table.insert(parts, data)
		avail = avail + #data
	end

	reader.buf = table.concat(parts)

	return true
end

local function read_bytes(reader, n)
	if not fill(reader, n) then
		return nil
	end

	local pos = reader.pos
	reader.pos = pos + n

	return string.sub(reader.buf, pos, pos + n - 1)
end

local function read_u8(reader)
	if not fill(reader, 1) then
		return nil
	end

	local pos = reader.pos
	reader.pos = pos + 1

	return string.byte(reader.buf, pos)
end

local function read_u32(reader)
	local pos = reader.pos

	if pos + 3 > #reader.buf then
		if not fill(reader, 4) then
			return nil
		end

		pos = reader.pos
	end

	local a, b, c, d = string.byte(reader.buf, pos, pos + 3)
	reader.pos = pos + 4

	return a + b * 256 + c * 65536 + d * 16777216
end

local function read_cstring(reader)
	local from = reader.pos

	while true do
		local nul = string.find(reader.buf, "\0", from, true)

		if nul then
			local str = string.sub(reader.buf, reader.pos, nul - 1)
			reader.pos = nul + 1

			return str
		end

		local scanned = #reader.buf - reader.pos + 1

		if not fill(reader, scanned + 1) then
			return nil
		end

		from = reader.pos + scanned
	end
end

local function parse(gma)
	local reader = new_reader(gma)

	if read_bytes(reader, 4) ~= "GMAD" then
		return nil, "invalid header"
	end

	local meta = {
		files = {},
		fd = gma
	}

	meta.gma_version = read_u8(reader)

	if (meta.gma_version or math.huge) > MAX_GMA_VERSION then
		return nil, "Unsupported gma version: " .. (meta.gma_version or -1)
	end

	local steamid_1 = read_u32(reader)
	local steamid_2 = read_u32(reader)
	local timestamp_1 = read_u32(reader)
	local timestamp_2 = read_u32(reader)

	if not (steamid_1 and steamid_2 and timestamp_1 and timestamp_2) then
		return nil, "corrupted file"
	end

	meta.steamid = { steamid_1, steamid_2 }
	meta.timestamp = { timestamp_1, timestamp_2 }

	if meta.gma_version > 1 then
		local required = {}
		meta.required_content = required

		for i = 1, MAX_REQUIRED_CONTENT + 1 do
			if i > MAX_REQUIRED_CONTENT then
				return nil, "corrupted file"
			end

			local str = read_cstring(reader)

			if not str then
				return nil, "corrupted file"
			end

			if str == "" then
				break
			end

			table.insert(required, str)
		end
	end

	local name = read_cstring(reader)
	local description = read_cstring(reader)
	local author = read_cstring(reader)
	local addon_version = read_u32(reader)

	if not (name and description and author and addon_version) then
		return nil, "corrupted file"
	end

	meta.name = name
	meta.description = util.JSONToTable(description)
	meta.author = author
	meta.addon_version = addon_version

	local files = meta.files
	local data_size = 0
	local filenum = read_u32(reader)

	if not filenum then
		return nil, "corrupted file"
	end

	for n = 1, MAX_FILES + 1 do
		if filenum == 0 then
			break
		end

		if n > MAX_FILES then
			return nil, "too many files"
		end

		if filenum ~= n then
			return nil, "corrupted filenum"
		end

		local filename = read_cstring(reader)
		local size = read_u32(reader)
		local size_high = read_u32(reader)
		local crc = read_u32(reader)
		local next_filenum = read_u32(reader)

		if not (filename and size and size_high and crc and next_filenum) then
			return nil, "corrupted file"
		end

		if size_high ~= 0 then
			return nil, "file too large"
		end

		if size <= 0 or size >= MAX_FILE_SIZE - 1 then
			return nil, "invalid filesize"
		end

		files[n] = {
			filename = filename,
			size = size,
			crc = crc,
			offset = data_size,
		}

		data_size = data_size + size
		filenum = next_filenum
	end

	local base = reader.offset + reader.pos - 1

	for i = 1, #files do
		local file_meta = files[i]
		file_meta.offset = file_meta.offset + base
	end

	return meta
end

local function u32(n)
	return string.char(
		bit.band(n, 0xFF),
		bit.band(bit.rshift(n, 8), 0xFF),
		bit.band(bit.rshift(n, 16), 0xFF),
		bit.rshift(n, 24)
	)
end

local function has_crc(file_meta)
	return file_meta.crc and file_meta.crc ~= 0
end

local function read_file(fd, file_meta)
	fd:Seek(file_meta.offset)

	local data = fd:Read(file_meta.size)

	if not data or #data ~= file_meta.size then
		return nil, "read failed"
	end

	if has_crc(file_meta) and tostring(util.CRC(data)) ~= tostring(file_meta.crc) then
		return false
	end

	return data
end

local function verify_files(meta, collect)
	if collect then
		collect(true)
	end

	for _, file_meta in ipairs(meta.files) do
		local data, err = read_file(file_meta.fd or meta.fd, file_meta)

		if data == nil then
			return nil, err
		end

		if data == false then
			return false, file_meta
		end

		if collect then
			collect(file_meta.size)
		end
	end

	return meta
end

local function pack_header(meta)
	local description = meta.description and util.TableToJSON(meta.description) or DEFAULT_DESCRIPTION

	local parts = {
		"GMAD",
		string.char(meta.gma_version),
		u32(meta.steamid[1]),
		u32(meta.steamid[2]),
		u32(meta.timestamp[1]),
		u32(meta.timestamp[2]),
	}

	if meta.gma_version > 1 then
		-- TODO: dummy
		table.insert(parts, "\0") -- Required content
	end

	table.insert(parts, (meta.name or "") .. "\0")
	table.insert(parts, description .. "\0")
	table.insert(parts, (meta.author or "") .. "\0")
	table.insert(parts, u32(meta.addon_version))

	for idx, file_meta in ipairs(meta.files) do
		assert(file_meta.size < MAX_FILE_SIZE)

		table.insert(parts, u32(idx) .. file_meta.filename .. "\0" .. u32(file_meta.size) .. "\0\0\0\0" .. u32(file_meta.crc or 0))
	end

	table.insert(parts, "\0\0\0\0") -- file number 0 (ends listing)

	return table.concat(parts)
end

-- Files that sit right after each other in the source are copied as a single run
local function group_runs(meta, out_pos)
	local runs = {}
	local run

	for _, file_meta in ipairs(meta.files) do
		local fd = file_meta.fd or meta.fd
		local offset = file_meta.offset
		local size = file_meta.size

		if run and run.fd == fd and run.offset + run.size == offset then
			run.size = run.size + size
		else
			run = { fd = fd, offset = offset, size = size }
			table.insert(runs, run)
		end

		file_meta.offset = out_pos
		out_pos = out_pos + size
	end

	return runs, out_pos
end

local function copy_run(src, dst, offset, size, collect)
	src:Seek(offset)

	while size > 0 do
		local n = size < COPY_CHUNK and size or COPY_CHUNK
		local data = src:Read(n)

		if not data or #data ~= n then
			return false
		end

		dst:Write(data)
		size = size - n

		if collect then
			collect(n)
		end
	end

	return true
end

local function copy_verified(meta, dst, out_pos, collect)
	for _, file_meta in ipairs(meta.files) do
		local data, err = read_file(file_meta.fd or meta.fd, file_meta)

		if data == nil then
			return nil, err
		end

		if data == false then
			return nil, "file corrupted"
		end

		file_meta.offset = out_pos
		out_pos = out_pos + file_meta.size

		dst:Write(data)

		if collect then
			collect(file_meta.size)
		end
	end

	return out_pos
end

local function build(meta, gma, collect, verify_crc)
	if collect then
		collect(true)
	end

	local header = pack_header(meta)
	local out_pos = gma:Tell() + #header

	gma:Write(header)

	if verify_crc then
		local size, err = copy_verified(meta, gma, out_pos, collect)

		if not size then
			return nil, err
		end

		out_pos = size
	else
		local runs, size = group_runs(meta, out_pos)

		for _, run in ipairs(runs) do
			if not copy_run(run.fd, gma, run.offset, run.size, collect) then
				return nil, "read failed"
			end
		end

		out_pos = size
	end

	if collect then
		collect(false)
	end

	return out_pos
end

local function should_strip(filename)
	local suffixes = STRIP_BY_TAIL[string.lower(string.sub(filename, -4))]

	if not suffixes then
		return false
	end

	local name = string.lower(filename)

	for i = 1, #suffixes do
		local suffix = suffixes[i]

		if string.find(name, suffix, -#suffix, true) then
			return true
		end
	end

	return false
end

local function strip_files(meta)
	local files = meta.files
	local count = #files
	local kept = 0

	for i = 1, count do
		local file_meta = files[i]

		if not should_strip(file_meta.filename) then
			kept = kept + 1
			files[kept] = file_meta
		end
	end

	for i = count, kept + 1, -1 do
		files[i] = nil
	end

	meta.stripped_count = count - kept

	return meta
end

-- Writes in_fd|parsed_gma_metadata to out_fd while applying a list of transforming processors to it
--  - processors: { function(gma_metadata) gma_metadata.name="name changed" return gma_metadata end, ... }
--  - collect (optional): garbage collection callback (cannot be async if using DownloadUGC)
local function process(in_fd, out_fd, processors, collect, verify_crc)
	local meta, err, err2

	if istable(in_fd) then
		meta = in_fd
	else
		meta, err, err2 = parse(in_fd)

		if not meta then
			return nil, err
		end
	end

	for _, processor in ipairs(processors) do
		local meta_new
		meta_new, err, err2 = processor(meta)

		if not meta_new then
			return nil, err, err2
		end

		if meta_new == true then
			break
		end

		meta = meta_new
	end

	if meta.error then
		return nil, meta.error, meta
	end

	if meta.ret then
		return meta
	end

	local size
	size, err = build(meta, out_fd, collect, verify_crc)

	if not size then
		return nil, err
	end

	meta.write_size = size

	return meta
end

file.CreateDir("cache")
file.CreateDir(CACHE_DIR)

local function rebuild_nolua_cache_purge(cb)
	local files = file.Find(CACHE_PATTERN, "DATA")

	for _, name in ipairs(files or {}) do
		local path = CACHE_DIR .. "/" .. name

		if not cb or cb(path) ~= true then
			file.Delete(path)
		end
	end
end

-- always_overwrite: overwrite if existing, used for high security
-- return:
--  - mount_path (string), new_file (boolean): path for MountGMA and whether or not file is just written or likely already mounted
local function rebuild_nolua(in_fd, id, always_overwrite, collect, verify_crc)
	if not id then
		uid = uid + 1
		id = os.date(DATE_FORMAT) .. "-" .. uid
	end

	local write_path = string.format(CACHE_FILE_FORMAT, CACHE_DIR, id)
	local mount_path = MOUNT_PREFIX .. write_path

	local out_fd = file.Open(write_path, "wb", "DATA")

	if not out_fd then
		if always_overwrite then
			return nil, "not writable"
		end

		if file.Size(write_path, "DATA") > MIN_CACHED_SIZE then
			-- likely already mounted!
			return mount_path, false
		end

		return nil, "not writable"
	end

	local ok, meta, err = xpcall(process, debug.traceback, in_fd, out_fd, { strip_files }, collect, verify_crc)

	if not ok then
		err = meta
		meta = nil
	end

	out_fd:Close()

	if not meta then
		file.Delete(write_path)
		return nil, err
	end

	return mount_path, true
end

_M.build = build
_M.parse = parse
_M.verify_files = verify_files
_M.process = process
_M.strip_files = strip_files
_M.rebuild_nolua = rebuild_nolua
_M.rebuild_nolua_cache_purge = rebuild_nolua_cache_purge
