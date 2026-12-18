-- Loads Path of Building (PoE2) headless inside LuaJIT.
-- Must be dofile'd with the current directory set to PathOfBuilding-PoE2/src.
package.path = "../runtime/lua/?.lua;../runtime/lua/?/init.lua;" .. package.path
package.cpath = "../runtime/?.dll;" .. package.cpath

-- PoB's entry files start with a "#@" line that stock LuaJIT refuses to parse,
-- so turn that line into a comment when loading any file.
function loadfile(name)
	local f = io.open(name, "rb")
	if not f then return nil, "cannot open " .. tostring(name) end
	local src = f:read("*a"); f:close()
	if src:sub(1, 1) == "#" then src = "--" .. src end
	return loadstring(src, "@" .. name)
end
-- Runtime patches for mechanics PoB doesn't model yet (see patches/). Applied just
-- before Launch.lua so they can hook module loading. Disable with GA_NO_PATCHES=1.
local GA_DIR = (debug.getinfo(1, "S").source:match("^@(.*)[/\\]") or ".")
local patchesWanted = os.getenv("GA_NO_PATCHES") ~= "1"
function dofile(name)
	if name == "Launch.lua" and patchesWanted then
		-- every patches/*.lua, in name order; each may register itself in GA_PATCHES
		-- with an optional installCalcHook(calcs) that runs once PoB has started
		GA_PATCHES = GA_PATCHES or { }
		local names = { }
		local p = io.popen('dir /b "' .. GA_DIR:gsub("/", "\\") .. '\\patches\\*.lua" 2>nul')
		if p then for n in p:lines() do names[#names + 1] = n end p:close() end
		table.sort(names)
		for _, n in ipairs(names) do
			local pf, perr = loadfile(GA_DIR .. "/patches/" .. n)
			if not pf then error(perr) end
			pf()
		end
	end
	local fn, err = loadfile(name)
	if not fn then error(err, 2) end
	return fn()
end

-- PoB prints a lot of noise while starting up; silence it unless GA_POB_VERBOSE=1.
local realPrint = print
local verbose = os.getenv("GA_POB_VERBOSE") == "1" or GA_POB_VERBOSE == true
if not verbose then print = function() end end
io.read = function() return "" end -- HeadlessWrapper waits for Enter on startup errors
dofile("HeadlessWrapper.lua")
if not verbose then
	-- keep PoB's runtime chatter (ConPrintf etc.) quiet during the search too
	ConPrintf = function() end
end
print = realPrint
if __mainObject__.promptMsg then
	error("PoB failed to start: " .. tostring(__mainObject__.promptMsg))
end
if AFTERSHOCK_PATCH then GA_PATCHES = GA_PATCHES or { }; GA_PATCHES.aftershock = GA_PATCHES.aftershock or AFTERSHOCK_PATCH end
if GA_PATCHES and next(GA_PATCHES) and build and build.calcsTab then
	local keys = { }
	for k in pairs(GA_PATCHES) do keys[#keys + 1] = k end
	table.sort(keys)
	for _, k in ipairs(keys) do
		if GA_PATCHES[k].installCalcHook then GA_PATCHES[k].installCalcHook(build.calcsTab.calcs) end
	end
	-- recalc so the main output includes the patch
	build.buildFlag = true
	runCallback("OnFrame")
end

-- The headless stubs for Deflate/Inflate return "", which breaks import/export codes.
-- Implement them with the zlib that ships in PoB's runtime folder.
local ffi = require("ffi")
ffi.cdef[[
int compress2(uint8_t *dest, unsigned long *destLen, const uint8_t *source, unsigned long sourceLen, int level);
unsigned long compressBound(unsigned long sourceLen);
int uncompress(uint8_t *dest, unsigned long *destLen, const uint8_t *source, unsigned long sourceLen);
]]
local okZ, zlib = pcall(ffi.load, "../runtime/zlib1.dll")
if not okZ then okZ, zlib = pcall(ffi.load, "z") end
if okZ then
	function Deflate(data)
		local bound = zlib.compressBound(#data)
		local buf = ffi.new("uint8_t[?]", bound)
		local len = ffi.new("unsigned long[1]", bound)
		if zlib.compress2(buf, len, data, #data, 9) ~= 0 then return "" end
		return ffi.string(buf, len[0])
	end
	function Inflate(data)
		local size = math.max(#data * 8, 65536)
		for _ = 1, 8 do
			local buf = ffi.new("uint8_t[?]", size)
			local len = ffi.new("unsigned long[1]", size)
			local rc = zlib.uncompress(buf, len, data, #data)
			if rc == 0 then return ffi.string(buf, len[0]) end
			if rc ~= -5 then return "" end -- -5 = Z_BUF_ERROR, buffer too small
			size = size * 4
		end
		return ""
	end
end
