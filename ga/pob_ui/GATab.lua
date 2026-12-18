-- GA tab for Path of Building (PoE2): start the genetic-algorithm optimizer (true_ga.lua) as a
-- background process, watch its progress, see the population fight it out in an arena, and load
-- the champion into PoB.
--
-- Loaded by a small hook in src/Modules/Build.lua:  LoadModule(<ga>/pob_ui/GATab.lua, build, gaDir)
-- The GA never runs inside the GUI process. It runs as a hidden luajit process that writes a small Lua
-- status table every generation (true_ga.lua --status FILE), which this tab polls twice a second.
--
local build, gaDirRel = ...
-- Headless PoB (HeadlessWrapper, the GA's own workers, tests) has no GUI: stay out of the way.
if not GetScriptPath or GetScriptPath() == "" then return nil end

local pairs, ipairs = pairs, ipairs
local t_insert, t_remove = table.insert, table.remove
local m_min, m_max, m_floor, m_abs = math.min, math.max, math.floor, math.abs
local m_sin, m_cos, m_pi, m_sqrt, m_random = math.sin, math.cos, math.pi, math.sqrt, math.random
local s_format = string.format
local ffi = require("ffi")

---------------------------------------------------------------------------
-- State that must survive build reloads (loading the champion re-runs Build:Init, which
-- re-creates every tab). Lives on the main object for the lifetime of the Lua state.
---------------------------------------------------------------------------
main.gaOptimizer = main.gaOptimizer or { }
local S = main.gaOptimizer
S.form = S.form or { }
S.fighters = S.fighters or { }
S.particles = S.particles or { }
S.ticker = S.ticker or { }

---------------------------------------------------------------------------
-- Paths
---------------------------------------------------------------------------
local function normPath(p)
	p = p:gsub("\\", "/")
	local drive, rest = p:match("^(%a:)(.*)$")
	local parts = { }
	for seg in (rest or p):gmatch("[^/]+") do
		if seg == ".." and #parts > 0 and parts[#parts] ~= ".." then parts[#parts] = nil
		elseif seg ~= "." then parts[#parts + 1] = seg end
	end
	return (drive or "") .. "/" .. table.concat(parts, "/")
end
local scriptPath = GetScriptPath and GetScriptPath() or ""
if scriptPath == "" then scriptPath = GetWorkDir and GetWorkDir() or "." end
local SRC_DIR = normPath(scriptPath)
local GA_DIR = gaDirRel:match("^%a:") and normPath(gaDirRel) or normPath(SRC_DIR .. "/" .. gaDirRel)
local GA_SCRIPT = GA_DIR .. "/true_ga.lua"
local GUI_OUT = GA_DIR .. "/out/gui"
local LAST_RUN = GUI_OUT .. "/last_run.lua"
local function winPath(p) return (p:gsub("/", "\\")) end

---------------------------------------------------------------------------
-- Win32 process helpers (LuaJIT FFI). CreateProcess with CREATE_NO_WINDOW, so starting a
-- run neither blocks the GUI nor flashes a console window.
---------------------------------------------------------------------------
local function cdef(s) pcall(ffi.cdef, s) end
cdef [[typedef struct {
	unsigned long cb; char *lpReserved; char *lpDesktop; char *lpTitle;
	unsigned long dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
	unsigned short wShowWindow, cbReserved2; void *lpReserved2; void *hStdInput, *hStdOutput, *hStdError;
} GA_STARTUPINFOA;]]
cdef [[typedef struct { void *hProcess, *hThread; unsigned long dwProcessId, dwThreadId; } GA_PROCESS_INFORMATION;]]
cdef [[int CreateProcessA(const char *app, char *cmd, void *pa, void *ta, int inherit, unsigned long flags,
	void *env, const char *cwd, GA_STARTUPINFOA *si, GA_PROCESS_INFORMATION *pi);]]
cdef [[int GetExitCodeProcess(void *h, unsigned long *code);]]
cdef [[int CloseHandle(void *h);]]
cdef [[unsigned long GetCurrentProcessId(void);]]
cdef [[unsigned long GetLastError(void);]]
local function hasC(name) return (pcall(function() return ffi.C[name] end)) end
local WIN = ffi.os == "Windows" and hasC("CreateProcessA") and hasC("GetExitCodeProcess")

local function spawnHidden(cmdline, cwd)
	if not WIN then return nil, "starting processes is only implemented on Windows" end
	local si = ffi.new("GA_STARTUPINFOA")
	si.cb = ffi.sizeof(si)
	si.dwFlags = 1 -- STARTF_USESHOWWINDOW
	si.wShowWindow = 0 -- SW_HIDE
	local pi = ffi.new("GA_PROCESS_INFORMATION")
	local buf = ffi.new("char[?]", #cmdline + 1, cmdline)
	if ffi.C.CreateProcessA(nil, buf, nil, nil, 0, 0x08000000, nil, cwd, si, pi) == 0 then
		return nil, "CreateProcess failed (error " .. tostring(ffi.C.GetLastError()) .. ")"
	end
	ffi.C.CloseHandle(pi.hThread)
	return pi.hProcess, tonumber(pi.dwProcessId)
end
-- returns nil while running, else the exit code
local function exitCode(h)
	local code = ffi.new("unsigned long[1]")
	if ffi.C.GetExitCodeProcess(h, code) == 0 then return -1 end
	if code[0] == 259 then return nil end -- STILL_ACTIVE
	return tonumber(code[0])
end

---------------------------------------------------------------------------
-- Small helpers
---------------------------------------------------------------------------
local function readFile(p)
	local f = io.open(p, "rb")
	if not f then return nil end
	local t = f:read("*a"); f:close()
	return t
end
local function writeFile(p, t)
	local f = io.open(p, "wb")
	if not f then return false end
	f:write(t); f:close()
	return true
end
local function fileExists(p) local f = io.open(p, "rb"); if f then f:close() return true end return false end
-- the status file is a plain Lua table literal; evaluate it with an empty environment
local function readLuaTable(p)
	local text = readFile(p)
	if not text or text == "" then return nil end
	local fn = loadstring(text, "=ga status")
	if not fn then return nil end
	setfenv(fn, { })
	local ok, t = pcall(fn)
	if ok and type(t) == "table" then return t end
end
local function fmt(v)
	v = tonumber(v) or 0
	if v >= 1e9 then return s_format("%.2fB", v / 1e9) elseif v >= 1e6 then return s_format("%.2fM", v / 1e6)
	elseif v >= 1e4 then return s_format("%.1fk", v / 1e3) end
	return s_format("%.0f", v)
end
local function fmtTime(s)
	s = m_max(0, m_floor(s or 0))
	if s >= 3600 then return s_format("%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60) end
	return s_format("%d:%02d", s / 60, s % 60)
end
local function clean(s) return (tostring(s or ""):gsub("%^", "")) end
local function truncate(text, maxW, h, font)
	font = font or "VAR"
	if DrawStringWidth(h, font, text) <= maxW then return text end
	while #text > 1 and DrawStringWidth(h, font, text .. "...") > maxW do text = text:sub(1, -2) end
	return text .. "..."
end
local function score(e) -- size/ordering scale: log of fitness (valid builds are >= 1, invalid in (0,1))
	return math.log10(m_max(tonumber(e.fit) or 0, 1e-9))
end
local function hsv(h, s, v)
	local i = m_floor(h * 6) % 6
	local f = h * 6 - m_floor(h * 6)
	local p, q, t = v * (1 - s), v * (1 - f * s), v * (1 - (1 - f) * s)
	if i == 0 then return v, t, p elseif i == 1 then return q, v, p elseif i == 2 then return p, v, t
	elseif i == 3 then return p, q, v elseif i == 4 then return t, p, v end
	return v, p, q
end
local function now() return GetTime() end

-- Shapes from DrawImageQuad (a quad with two equal corners is a triangle)
local SEG = 20
local COS, SIN = { }, { }
for i = 0, SEG do COS[i] = m_cos(2 * m_pi * i / SEG); SIN[i] = m_sin(2 * m_pi * i / SEG) end
local function ellipse(cx, cy, rx, ry)
	for i = 0, SEG - 1 do
		DrawImageQuad(nil, cx, cy, cx + rx * COS[i], cy + ry * SIN[i], cx + rx * COS[i + 1], cy + ry * SIN[i + 1], cx, cy)
	end
end
local function circle(cx, cy, r) ellipse(cx, cy, r, r) end
local function ring(cx, cy, rx, ry, w)
	for i = 0, SEG - 1 do
		DrawImageQuad(nil, cx + rx * COS[i], cy + ry * SIN[i], cx + rx * COS[i + 1], cy + ry * SIN[i + 1],
			cx + (rx - w) * COS[i + 1], cy + (ry - w) * SIN[i + 1], cx + (rx - w) * COS[i], cy + (ry - w) * SIN[i])
	end
end
local function line(x1, y1, x2, y2, w)
	local dx, dy = x2 - x1, y2 - y1
	local l = m_sqrt(dx * dx + dy * dy)
	if l < 0.001 then return end
	local nx, ny = -dy / l * w / 2, dx / l * w / 2
	DrawImageQuad(nil, x1 + nx, y1 + ny, x2 + nx, y2 + ny, x2 - nx, y2 - ny, x1 - nx, y1 - ny)
end
local function crown(cx, by, w)
	local h = w * 0.7
	SetDrawColor(1, 0.82, 0.2)
	DrawImage(nil, cx - w / 2, by - h * 0.45, w, h * 0.45)
	for k = 0, 2 do
		local x = cx - w / 2 + k * w / 2
		DrawImageQuad(nil, x - w * 0.18, by - h * 0.44, x, by - h, x + w * 0.18, by - h * 0.44, x - w * 0.18, by - h * 0.44)
	end
	SetDrawColor(0.85, 0.1, 0.2)
	circle(cx, by - h * 0.25, w * 0.09)
	SetDrawColor(0.2, 0.5, 1)
	circle(cx - w * 0.3, by - h * 0.25, w * 0.07)
	circle(cx + w * 0.3, by - h * 0.25, w * 0.07)
end

---------------------------------------------------------------------------
-- Announcer
---------------------------------------------------------------------------
local function announce(text, col)
	t_insert(S.ticker, { t = now(), text = text, col = col or "^7" })
	while #S.ticker > 7 do t_remove(S.ticker, 1) end
end
local CLASH_WORDS = { "POW!", "BAM!", "CRIT!", "SLAM!", "BONK!", "WHAM!", "PARRY!", "BLOCK!", "EVADE!", "STUN!", "+DPS", "OOF!" }
local ENTER_LINES = { "%s storms into the top %d!", "%s fights its way into the top %d!", "Make way: %s joins the top %d!" }
local KO_LINES = { "%s has been knocked out!", "%s is carried off the sand.", "%s was out-scaled. Brutal.", "%s rage-quits the arena." }
local function pick(t) return t[m_random(#t)] end
-- Every distinct build gets a stable gladiator name from its id (pure flavour, no game data).
local NAME_A = { "Sir", "Lady", "Big", "Old", "Mad", "Iron", "Grim", "Lucky", "Tiny", "Baron", "Mother", "Uncle", "Captain", "Saint", "Brother", "Count" }
local NAME_B = { "Bonk", "Crit", "Smash", "Thud", "Rumble", "Clank", "Anvil", "Cinder", "Gravel", "Hammer", "Ember", "Boulder", "Splinter", "Quake", "Mallet", "Slag",
	"Rivet", "Tremor", "Bellows", "Scorch" }
local NAME_C = { "the Unyielding", "the Overcapped", "the Glass Cannon", "the Resolute", "of the Forge", "the Unkillable", "the Bold", "the Lucky", "the Tanky",
	"the Respecced", "the Min-Maxer", "the Patient", "the Furious", "the Lowlife", "the Theorycrafter", "the Unbroken", "the Mighty", "of Many Supports" }
local function nick(e)
	local id = tonumber(e and e.id) or 0
	local h = (id * 2654435761) % 4294967296
	return NAME_A[h % #NAME_A + 1] .. " " .. NAME_B[m_floor(h / 16) % #NAME_B + 1] .. " " .. NAME_C[m_floor(h / 512) % #NAME_C + 1]
end

---------------------------------------------------------------------------
-- Run control
---------------------------------------------------------------------------
local function runActive()
	if S.hProc then return true end
	local st = S.status
	if not st or not S.statusPath then return false end
	if st.state == "done" or st.state == "error" then return false end
	-- re-attached run (no process handle): consider it alive while the status file is fresh
	return S.reattached and (os.time() - (st.wall or 0)) < 180
end

local function resetArena()
	S.fighters, S.particles = { }, { }
	S.ticker, S.banner, S.champId, S.lastGen = { }, nil, nil, nil
	S.status, S.loadedXmlSeq, S.autoPaused, S.procMsg, S.logTail = nil, nil, nil, nil, nil
	S.firstValid, S.stopRequestedAt, S.reattached = nil, nil, nil
end

local GATabClass = newClass("GATab", "ControlHost", "Control")

function GATabClass:StartRun()
	local f = S.form
	local errMsg = nil
	local skillName = (f.skill or ""):gsub('"', ""):match("^%s*(.-)%s*$")
	local err, gemData = build.skillsTab:FindSkillGem(skillName)
	if err or not gemData then errMsg = err or ("Unknown skill " .. skillName) end
	if not f.asc then errMsg = "Choose an ascendancy" end
	local pop, workers, minutes = tonumber(f.pop), tonumber(f.workers), tonumber(f.minutes)
	if not pop or pop < 4 then errMsg = "Population must be at least 4" end
	if not workers or workers < 1 then errMsg = "Workers must be at least 1" end
	if not fileExists(GA_SCRIPT) then errMsg = "GA script not found: " .. GA_SCRIPT end
	if errMsg then main:OpenMessagePopup("GA", errMsg) return end

	MakeDir(GA_DIR .. "/out"); MakeDir(GUI_OUT)
	local dir = GUI_OUT .. "/" .. os.date("%Y%m%d_%H%M%S")
	MakeDir(dir)
	if not writeFile(dir .. "/.probe", "") then main:OpenMessagePopup("GA", "Cannot create output folder " .. dir) return end
	os.remove(dir .. "/.probe")

	local args = {
		'--ascendancy "' .. f.asc:gsub('"', "") .. '"',
		'--skill "' .. gemData.name .. '"',
		"--pop " .. m_floor(pop), "--workers " .. m_floor(workers),
		'--out "' .. dir .. '/champion.xml"', '--log "' .. dir .. '/progress.csv"',
		'--status "' .. dir .. '/status.lua"',
	}
	if minutes and minutes > 0 then
		-- the time limit is what the user picked; allow as many generations as fit in it
		t_insert(args, "--time " .. m_floor(minutes * 60)); t_insert(args, "--gens 1000000")
	end
	if WIN then t_insert(args, "--watch-pid " .. tonumber(ffi.C.GetCurrentProcessId())) end
	local luajit = os.getenv("GA_LUAJIT") or "luajit"
	local logPath = dir .. "/ga.log"
	-- cmd /s /c "<line>": cmd strips the outer quotes and handles the output redirection
	local cmd = s_format('cmd.exe /s /c ""%s" "%s" %s > "%s" 2>&1"', luajit, winPath(GA_SCRIPT), table.concat(args, " "), winPath(logPath))
	local h, pidOrErr = spawnHidden(cmd, winPath(SRC_DIR))
	if not h then main:OpenMessagePopup("GA", "Could not start the GA: " .. tostring(pidOrErr)) return end

	resetArena()
	S.hProc, S.cmdPid, S.runDir, S.statusPath, S.logPath = h, pidOrErr, dir, dir .. "/status.lua", logPath
	S.startedAt = now()
	S.runLabel = s_format("%s / %s", f.asc, gemData.name)
	writeFile(LAST_RUN, s_format("return { status = %q, log = %q, dir = %q, label = %q }\n", S.statusPath, logPath, dir, S.runLabel))
	announce(s_format("The arena opens! %d %s builds wielding %s are summoned...", pop, f.asc, gemData.name), "^xFFD700")
end

function GATabClass:StopRun(force)
	if not S.statusPath then return end
	if not force then
		writeFile(S.statusPath .. ".stop", "stop")
		S.stopRequestedAt = now()
		announce("The referee calls time. Finishing this round and saving the champion...", "^xFFAA44")
		return
	end
	-- force: tell the workers to quit, then kill the master process
	local st = S.status or { }
	if st.jobdir and st.jobdir ~= "" then writeFile(st.jobdir .. "/stop", "1") end
	if st.pid then
		local h = spawnHidden("taskkill /F /T /PID " .. m_floor(st.pid), nil)
		if h then ffi.C.CloseHandle(h) end
	end
	announce("The arena was cleared by force.", "^xFF5555")
end

-- Load the champion's XML into PoB as a new, unsaved build. The user's build file is never written.
function GATabClass:LoadBest(auto)
	local st = S.status
	if not st or not st.bestXml or st.bestXml == "" then return end
	local xml = readFile(st.bestXml)
	if not xml or not xml:find("</PathOfBuilding2>", 1, true) then return end -- not (fully) written yet
	local seq = st.bestXmlSeq
	local label = clean(st.best and st.best.label or "champion")
	local function doLoad()
		local viewMode = build.viewMode
		S.loadedXmlSeq, S.lastLoadAt, S.autoPaused = seq, now(), nil
		build:Init(false, "GA champion (gen " .. tostring(st.gen or "?") .. ")", xml)
		build.viewMode = viewMode
		build:ResetModFlags()
		S.resetFlagsFrames = 2 -- some tabs set their modFlag on the first frame after loading
		announce(s_format("%s was carried into PoB%s.", label, auto and " (auto-load)" or ""), "^x88CCFF")
	end
	if build.unsaved then
		if auto then S.autoPaused = true return end
		main:OpenConfirmPopup("Load GA champion", "^7The current build has unsaved changes.\n"
			.. "Loading the GA champion replaces it in this window. Your build file on disk is not changed,\n"
			.. "but the unsaved changes will be lost.", "Discard and load", doLoad)
	else
		doLoad()
	end
end

---------------------------------------------------------------------------
-- Status updates -> arena events
---------------------------------------------------------------------------
function GATabClass:OnStatus(st)
	local prev = S.status
	S.status, S.statusAt = st, now()
	if st.state == "done" and (not prev or prev.state ~= "done") and S.lastGen then
		S.stopRequestedAt = nil
		local b = st.best or { }
		announce(st.stopped and "Stopped. The champion keeps the crown." or s_format("Time! %s (%s) reigns supreme.", nick(b), clean(b.label)), "^xFFD700")
		S.banner = { t = now(), title = st.stopped and "MATCH STOPPED" or "VICTORY!", sub = nick(b) .. " wins with " .. clean(b.label) .. ". Press Load champion in PoB." }
		self:Confetti()
	end
	if st.state == "error" and (not prev or prev.state ~= "error") then
		S.procMsg = "GA error: " .. tostring(st.error)
		announce("The GA hit an error. See the message below.", "^xFF5555")
	end
	if not st.top then return end
	local fresh = not S.lastGen
	if st.gen == S.lastGen then return end
	S.lastGen = st.gen
	local seen = { }
	local newcomer, newRank
	for rank, e in ipairs(st.top) do
		seen[e.id] = true
		local f = S.fighters[e.id]
		if not f or f.dying then
			f = { id = e.id, spawnAt = now(), hue = (e.id * 0.61803398875) % 1 }
			f.x, f.y = nil, nil -- placed at the arena edge on first draw
			S.fighters[e.id] = f
			if not fresh and (not newRank or rank < newRank) then newcomer, newRank = f, rank end
		end
		f.e, f.rank = e, rank
	end
	local ko
	for id, f in pairs(S.fighters) do
		if not seen[id] and not f.dying then
			f.dying = now()
			if not ko or (f.rank or 99) < (ko.rank or 99) then ko = f end
		end
	end
	if newcomer and newRank <= 10 and newRank > 1 then
		announce(s_format(pick(ENTER_LINES), nick(newcomer.e), newRank <= 3 and 3 or 10), "^x77DD77")
	end
	if ko and (ko.rank or 99) <= 12 then announce(s_format(pick(KO_LINES), nick(ko.e)), "^xBBBBBB") end

	-- champion changes hands
	local best = st.best or { }
	if best.id and best.id ~= 0 and best.id ~= S.champId then
		local old = S.champId and S.fighters[S.champId]
		local oldLabel = old and old.e and nick(old.e)
		if S.champId then
			local gain = ""
			if prev and prev.best and prev.best.fit and prev.best.fit > 0 and best.fit then
				local ratio = best.fit / prev.best.fit
				if ratio >= 2 then gain = s_format("  (score x%.3g)", ratio)
				elseif ratio > 1 then gain = s_format("  (score +%.2g%%)", (ratio - 1) * 100) end
			end
			local who = nick(best)
			local sub
			if oldLabel and oldLabel == who then sub = "A stronger " .. who .. " dethrones its predecessor"
			elseif oldLabel then sub = who .. " dethrones " .. oldLabel
			else sub = who .. " takes the throne" end
			S.banner = { t = now(), title = "NEW CHAMPION!", sub = sub .. gain }
			S.shakeAt = now()
			if old then old.knockAt = now() end
			self:Confetti()
			announce(s_format("%s claims the throne with %s!%s", nick(best), clean(best.label), best.ks ~= "" and (" (" .. clean(best.ks) .. ")") or ""), "^xFFD700")
		elseif not fresh or st.gen == 0 then
			announce(s_format("%s seizes the first crown (%s).", nick(best), clean(best.label)), "^xFFD700")
		end
		S.champId = best.id
	end
	if best.valid and not S.firstValid then
		S.firstValid = true
		if (st.gen or 0) > 0 then
			S.banner = S.banner and (now() - S.banner.t < 1500) and S.banner or { t = now(), title = "FIRST VALID BUILD!", sub = "Resistances capped, attributes met, tree legal" }
			announce("A fully VALID build appears. The real fight begins.", "^x33FF77")
		end
	end
	if st.top[1] and st.pop and st.top[1].n >= st.pop * 0.25 and (st.gen - (S.cloneNagGen or -999)) >= 40 then
		S.cloneNagGen = st.gen
		announce(s_format("The champion has %d identical clones. Diversity weeps.", st.top[1].n), "^xCC99FF")
	end
end

function GATabClass:Confetti()
	local a = self.arena
	if not a then return end
	for _ = 1, 90 do
		local r, g, b = hsv(m_random(), 0.8, 1)
		t_insert(S.particles, { x = a.cx + (m_random() - 0.5) * a.rx * 1.6, y = a.y + 10, vx = (m_random() - 0.5) * 120,
			vy = m_random() * 60, g = 140, life = 2.5 + m_random(), t = 0, size = 3 + m_random() * 3, r = r, gg = g, b = b, spin = m_random() * 6 })
	end
end

-- Called every frame from Build:OnFrame (even when another tab is shown), so the run is tracked
-- and the auto-load works while the user looks at the tree. Cheap: file reads are throttled to 2/s.
function GATabClass:Poll()
	local t = now()
	if S.resetFlagsFrames and S.resetFlagsFrames > 0 then
		build:ResetModFlags()
		S.resetFlagsFrames = S.resetFlagsFrames - 1
	end
	if S.hProc and t - (S.aliveCheckAt or 0) > 500 then
		S.aliveCheckAt = t
		local code = exitCode(S.hProc)
		if code then
			ffi.C.CloseHandle(S.hProc)
			S.hProc = nil
			S.exitCode = code
			S.forcePoll = true
		end
	end
	if S.statusPath and (S.forcePoll or t - (S.pollAt or 0) >= 500) then
		local wasForced = S.forcePoll
		S.pollAt, S.forcePoll = t, nil
		local st = readLuaTable(S.statusPath)
		if st and (not S.status or st.seq ~= S.status.seq or st.state ~= S.status.state) then self:OnStatus(st) end
		if wasForced and (not S.status or S.status.state ~= "done") then
			-- the process ended without a final status: show the end of its log
			local log = S.logPath and readFile(S.logPath) or ""
			local lines = { }
			for l in log:gmatch("[^\r\n]+") do lines[#lines + 1] = l end
			S.logTail = { }
			for i = m_max(1, #lines - 4), #lines do S.logTail[#S.logTail + 1] = lines[i] end
			S.procMsg = "The GA process exited (code " .. tostring(S.exitCode) .. ") before finishing. Log: " .. tostring(S.logPath)
			announce("The GA process collapsed in the arena. See the log below.", "^xFF5555")
		end
	end
	-- auto-load the champion when it changes (never over unsaved work: that pauses instead)
	local st = S.status
	if S.autoLoad and st and st.bestXml and st.bestXml ~= "" and (st.bestXmlSeq or 0) ~= (S.loadedXmlSeq or 0)
		and t - (S.lastLoadAt or -1e9) > 15000 and not main.popups[1] then
		self:LoadBest(true)
	end
end

---------------------------------------------------------------------------
-- Construction
---------------------------------------------------------------------------
function GATabClass:GATab()
	self:ControlHost()
	self:Control()

	local f = S.form
	-- ascendancy list from the current tree
	local tree = build.latestTree or main.tree[latestTreeVersion]
	local ascList = { }
	for key, a in pairs(tree.ascendNameMap) do
		if a.ascendClassId ~= 0 and a.class and a.class.name then
			ascList[#ascList + 1] = { label = s_format("%s ^8(%s)", a.ascendClass.name, a.class.name), key = key, name = a.ascendClass.name }
		end
	end
	table.sort(ascList, function(a, b) return a.name < b.name end)
	if not f.asc then
		local cur = build.spec and build.spec.curAscendClassName
		f.asc = (cur and cur ~= "None" and tree.ascendNameMap[cur] and cur) or "Smith of Kitava"
	end
	if not tree.ascendNameMap[f.asc] and ascList[1] then f.asc = ascList[1].key end
	if not f.skill then
		local sg = build.skillsTab and build.skillsTab.socketGroupList[build.mainSocketGroup]
		local g = sg and sg.gemList and sg.gemList[1]
		f.skill = (g and g.gemData and not g.gemData.grantedEffect.support and g.gemData.name) or "Sunder"
	end
	local cpus = tonumber(os.getenv("NUMBER_OF_PROCESSORS")) or 4
	f.pop = f.pop or "200"
	f.workers = f.workers or tostring(m_max(1, m_min(16, cpus - 2)))
	f.minutes = f.minutes or "10"

	-- re-attach to a run started before a PoB restart (F5)
	if not S.statusPath then
		local last = readLuaTable(LAST_RUN)
		if last and last.status then
			local st = readLuaTable(last.status)
			if st and st.state ~= "done" and st.state ~= "error" and os.time() - (st.wall or 0) < 180 then
				S.statusPath, S.logPath, S.runDir, S.runLabel, S.reattached = last.status, last.log, last.dir, last.label, true
				announce("Re-joined a GA run that was already in progress.", "^x88CCFF")
			end
		end
	end

	local c = self.controls
	c.title = new("LabelControl"):LabelControl({ "TOPLEFT", self, "TOPLEFT" }, { 10, 8, 0, 22 }, function()
		local blink = runActive() and (m_floor(now() / 500) % 2 == 0) and "^xFF4444*" or " "
		return "^xFFD700GENETIC ALGORITHM ARENA " .. blink
	end)
	c.subtitle = new("LabelControl"):LabelControl({ "LEFT", c.title, "RIGHT" }, { 14, 3, 0, 14 }, function()
		return "^8Builds evolve, fight for the throne, and the strongest one goes into PoB."
	end)
	c.asc = new("DropDownControl"):DropDownControl({ "TOPLEFT", self, "TOPLEFT" }, { 10, 38, 230, 20 }, ascList, function(index, value) f.asc = value.key end)
	c.asc:SelByValue(f.asc, "key")
	c.asc.enabled = function() return not runActive() end
	c.asc.tooltipText = "Ascendancy to optimise (the GA picks tree, ascendancy points, gear and supports)"
	c.skill = new("EditControl"):EditControl({ "LEFT", c.asc, "RIGHT" }, { 8, 0, 190, 20 }, f.skill, "Skill", nil, 60, function(buf) f.skill = buf end)
	c.skill.enabled = function() return not runActive() end
	c.skill.tooltipText = "Main skill gem, e.g. Sunder"
	c.pop = new("EditControl"):EditControl({ "LEFT", c.skill, "RIGHT" }, { 8, 0, 120, 20 }, f.pop, "Pop", "%D", 5, function(buf) f.pop = buf end)
	c.pop.enabled = c.skill.enabled
	c.pop.tooltipText = "Population size (builds per generation)"
	c.workers = new("EditControl"):EditControl({ "LEFT", c.pop, "RIGHT" }, { 8, 0, 140, 20 }, f.workers, "Workers", "%D", 3, function(buf) f.workers = buf end)
	c.workers.enabled = c.skill.enabled
	c.workers.tooltipText = "Parallel PoB evaluator processes (each uses one CPU thread)"
	c.minutes = new("EditControl"):EditControl({ "LEFT", c.workers, "RIGHT" }, { 8, 0, 140, 20 }, f.minutes, "Minutes", "%D", 4, function(buf) f.minutes = buf end)
	c.minutes.enabled = c.skill.enabled
	c.minutes.tooltipText = "Time limit. Empty or 0 = 400 generations."

	c.start = new("ButtonControl"):ButtonControl({ "TOPLEFT", self, "TOPLEFT" }, { 10, 64, 100, 20 }, "^x33FF77Start GA", function() self:StartRun() end)
	c.start.enabled = function() return WIN and not runActive() end
	c.start.tooltipText = WIN and "Start the GA in the background (hidden luajit processes)" or "Only supported on Windows"
	c.stop = new("ButtonControl"):ButtonControl({ "LEFT", c.start, "RIGHT" }, { 8, 0, 100, 20 }, function()
		if S.stopRequestedAt and now() - S.stopRequestedAt > 20000 then return "^xFF5555Force kill" end
		return S.stopRequestedAt and "Stopping..." or "Stop"
	end, function()
		if S.stopRequestedAt and now() - S.stopRequestedAt > 20000 then self:StopRun(true) else self:StopRun(false) end
	end)
	c.stop.enabled = function() return runActive() and (not S.stopRequestedAt or now() - S.stopRequestedAt > 20000) end
	c.stop.tooltipText = "Finish the current generation, save the champion and exit (workers exit too).\nIf it does not stop within 20 s this becomes Force kill."
	c.load = new("ButtonControl"):ButtonControl({ "LEFT", c.stop, "RIGHT" }, { 8, 0, 150, 20 }, "Load champion in PoB", function() self:LoadBest(false) end)
	c.load.enabled = function() return S.status and S.status.bestXml and S.status.bestXml ~= "" end
	c.load.tooltipText = "Load the current best build into PoB as a new, unsaved build (tree, items, skills, calcs).\n"
		.. "Your build file on disk is never changed.\n"
		.. "For average-hit skills (e.g. Sunder) the GA scores sustained DPS; PoB's sidebar shows the average hit."
	c.auto = new("CheckBoxControl"):CheckBoxControl({ "LEFT", c.load, "RIGHT" }, { 8, 0, 20 }, "Auto-load new champions", function(state) S.autoLoad = state; S.autoPaused = nil end,
		"Load each new champion into PoB automatically (at most every 15 s).\nPauses instead if the current build has unsaved changes.", S.autoLoad)
	c.auto.labelRight = true
	c.openDir = new("ButtonControl"):ButtonControl({ "LEFT", c.auto, "RIGHT" }, { 190, 0, 110, 20 }, "Open run folder", function()
		if S.runDir then OpenURL(winPath(S.runDir)) end
	end)
	c.openDir.enabled = function() return S.runDir ~= nil end
	return self
end

---------------------------------------------------------------------------
-- Drawing
---------------------------------------------------------------------------
function GATabClass:DrawProgress(x, y, w, h)
	local st = S.status or { }
	local t = now()
	local elapsed = st.elapsed or 0
	if (st.state == "running" or st.state == "evaluating") and S.statusAt and runActive() then elapsed = elapsed + (t - S.statusAt) / 1000 end
	local frac, text = 0, ""
	if not S.statusPath then
		text = "^8Pick an ascendancy and skill, then press Start."
	elseif not st.state or st.state == "booting" then
		frac = (t / 1500) % 1
		text = "Summoning fighters... (starting PoB and " .. (S.form.workers or "?") .. " workers)"
	elseif st.state == "evaluating" then
		frac = (t / 1500) % 1
		text = s_format("The first %d challengers are being judged...", st.pop or 0)
	else
		local ft = (st.time or 0) > 0 and elapsed / st.time or 0
		local fg = (st.gens or 0) > 0 and (st.gen or 0) / st.gens or 0
		frac = st.state == "done" and 1 or m_min(1, m_max(ft, fg))
		local rate = (st.elapsed or 0) > 0 and (st.evals or 0) / st.elapsed or 0
		text = s_format("Gen %d%s   %s evals (%.0f/s)   %s%s   valid %d%%", st.gen or 0, (st.time or 0) > 0 and "" or ("/" .. (st.gens or 0)),
			fmt(st.evals), rate, fmtTime(elapsed), (st.time or 0) > 0 and (" / " .. fmtTime(st.time)) or "",
			m_floor(100 * (st.validFrac or 0)))
		if st.state == "done" then text = (st.stopped and "^xFFAA44STOPPED   ^7" or "^x33FF77FINISHED   ^7") .. text end
	end
	SetDrawColor(0.3, 0.3, 0.3)
	DrawImage(nil, x, y, w, h)
	SetDrawColor(0.05, 0.05, 0.05)
	DrawImage(nil, x + 1, y + 1, w - 2, h - 2)
	local booting = S.statusPath and (not st.state or st.state == "booting" or st.state == "evaluating")
	if booting then
		local bw = w * 0.2
		SetDrawColor(0.6, 0.45, 0.1)
		DrawImage(nil, x + 1 + (w - 2 - bw) * (0.5 + 0.5 * m_sin(t / 400)), y + 1, bw, h - 2)
	elseif frac > 0 then
		local fw = (w - 2) * frac
		SetDrawColor(0.55, 0.35, 0.05)
		DrawImage(nil, x + 1, y + 1, fw, h - 2)
		-- moving sheen
		local sx = (t / 6) % m_max(fw, 1)
		SetDrawColor(1, 0.8, 0.3, 0.35)
		DrawImage(nil, x + 1 + sx, y + 1, m_min(30, fw - sx), h - 2)
	end
	SetDrawColor(1, 1, 1)
	DrawString(x + w / 2, y + 2, "CENTER_X", h - 4, "VAR", "^7" .. text)
end

function GATabClass:DrawArena(ax, ay, aw, ah, viewPort)
	local t = now()
	local dt = m_min(0.1, (t - (S.lastDrawAt or t)) / 1000)
	S.lastDrawAt = t
	local st = S.status or { }

	-- screen shake on a dethroning
	local shx, shy = 0, 0
	if S.shakeAt and t - S.shakeAt < 600 then
		local k = (1 - (t - S.shakeAt) / 600) * 7
		shx, shy = (m_random() - 0.5) * k, (m_random() - 0.5) * k
	end
	local cx, cy = ax + aw / 2 + shx, ay + ah * 0.52 + shy
	local rx = m_max(60, m_min(aw / 2 - 30, (ah / 2 - 50) / 0.55))
	local ry = rx * 0.55
	self.arena = { cx = cx, cy = cy, rx = rx, ry = ry, x = ax, y = ay, w = aw, h = ah }

	-- backdrop: dark stands, sand floor, rings, throne
	SetDrawColor(0.07, 0.05, 0.04)
	DrawImage(nil, ax, ay, aw, ah)
	for i = 0, 5 do
		SetDrawColor(0.10 + i * 0.012, 0.075 + i * 0.008, 0.05)
		ellipse(cx, cy + 6, rx + 44 - i * 6, ry + 30 - i * 4)
	end
	SetDrawColor(0.36, 0.28, 0.17)
	ellipse(cx, cy, rx + 12, ry + 8)
	SetDrawColor(0.48, 0.38, 0.24)
	ellipse(cx, cy, rx, ry)
	SetDrawColor(0.42, 0.33, 0.2)
	ring(cx, cy, rx * 0.78, ry * 0.78, 2)
	ring(cx, cy, rx * 0.48, ry * 0.48, 2)
	-- throne dais
	SetDrawColor(0.25, 0.2, 0.12)
	ellipse(cx, cy + 4, rx * 0.17, ry * 0.17)
	SetDrawColor(0.6, 0.48, 0.2)
	ellipse(cx, cy, rx * 0.15, ry * 0.15)
	SetDrawColor(0.75, 0.6, 0.25)
	ring(cx, cy, rx * 0.15, ry * 0.15, 2)
	-- torches on the rim
	for k = 0, 5 do
		local a = k / 6 * 2 * m_pi + m_pi / 6
		local tx, ty = cx + (rx + 26) * m_cos(a), cy + (ry + 18) * m_sin(a)
		SetDrawColor(0.2, 0.15, 0.1)
		DrawImage(nil, tx - 2, ty - 14, 4, 14)
		local fl = 0.8 + 0.2 * m_sin(t / 90 + k * 1.7)
		SetDrawColor(1, 0.45 * fl, 0.05, 0.9)
		circle(tx, ty - 17, 5 * fl)
		SetDrawColor(1, 0.85, 0.3, 0.9)
		circle(tx, ty - 17, 2.5 * fl)
	end

	-- target positions: champion on the dais, then rings by rank, slowly circling
	local alive = { }
	local lo, hi
	for _, f in pairs(S.fighters) do
		if not f.dying and f.e then
			alive[#alive + 1] = f
			local s = score(f.e)
			lo = lo and m_min(lo, s) or s
			hi = hi and m_max(hi, s) or s
		end
	end
	table.sort(alive, function(a, b) return a.rank < b.rank end)
	local ringsDef = { { from = 2, to = 7, r = 0.33 }, { from = 8, to = 17, r = 0.63 }, { from = 18, to = 1000, r = 0.9 } }
	local rmin, rmax = 6, m_max(12, rx * 0.075)
	for _, f in ipairs(alive) do
		local rank = f.rank
		local tx, ty
		if rank == 1 then
			tx, ty = cx, cy - 6
		else
			for k, rd in ipairs(ringsDef) do
				if rank >= rd.from and rank <= rd.to then
					local count = m_min(rd.to, #alive) - rd.from + 1
					local a = (rank - rd.from) / m_max(count, 1) * 2 * m_pi + t / 1000 * 0.06 * (k % 2 == 0 and 1 or -1) + k
					tx, ty = cx + rx * rd.r * m_cos(a), cy + ry * rd.r * m_sin(a)
					break
				end
			end
		end
		local norm = (hi and hi > lo) and (score(f.e) - lo) / (hi - lo) or 1
		local tr = rmin + (rmax - rmin) * norm
		if rank == 1 then tr = tr * 1.3 end
		f.tr = tr
		if not f.x then
			-- enter from the gates at the bottom of the arena
			f.x, f.y, f.r = cx + (m_random() - 0.5) * rx * 1.4, cy + ry + 40, 1
		end
		local k = m_min(1, dt * 3)
		f.x, f.y = f.x + (tx - f.x) * k, f.y + (ty - f.y) * k
		f.r = (f.r or tr) + (tr - (f.r or tr)) * m_min(1, dt * 4)
		f.bob = m_sin(t / 180 + f.id) * 1.5
	end

	-- start clashes: a fighter challenges the one ranked just above it
	if #alive > 1 and t - (S.lastClashAt or 0) > 280 then
		S.lastClashAt = t
		local a = alive[m_random(2, #alive)]
		local b = alive[m_max(1, a.rank - m_random(1, 2))] or alive[1]
		if a ~= b and not a.clash and not b.clash then
			a.clash = { t = t, other = b }
			b.clash = { t = t, other = a }
		end
	end

	-- draw fighters (and the dying), back to front
	local drawList = { }
	for id, f in pairs(S.fighters) do
		if f.dying then
			local p = (t - f.dying) / 900
			if p >= 1 then S.fighters[id] = nil else f.y = (f.y or cy) + dt * 40; drawList[#drawList + 1] = f end
		elseif f.e then
			drawList[#drawList + 1] = f
		end
	end
	table.sort(drawList, function(a, b) return (a.y or 0) < (b.y or 0) end)
	local mx, my = GetCursorPos()
	local hover
	for _, f in ipairs(drawList) do
		local x, y, r = f.x or cx, (f.y or cy) + (f.bob or 0), f.r or 6
		local alpha = 1
		local lookX, lookY = 0, 0.2
		if f.dying then
			local p = (t - f.dying) / 900
			alpha, r = 1 - p, r * (1 - 0.5 * p)
		end
		-- clash lunge
		if f.clash then
			local p = (t - f.clash.t) / 420
			local o = f.clash.other
			if p >= 1 or not o or o.dying or not o.x then
				f.clash = nil
			else
				local dx, dy = o.x - f.x, o.y - f.y
				local l = m_max(1, m_sqrt(dx * dx + dy * dy))
				local amt = m_sin(m_pi * p) * m_min(14, l * 0.35)
				x, y = x + dx / l * amt, y + dy / l * amt
				lookX, lookY = dx / l, dy / l
				if p > 0.45 and not f.clash.hit and f.rank > (o.rank or 0) then
					f.clash.hit = true
					local hx, hy = (f.x + o.x) / 2, (f.y + o.y) / 2
					for _ = 1, 7 do
						t_insert(S.particles, { x = hx, y = hy, vx = (m_random() - 0.5) * 160, vy = (m_random() - 0.8) * 140, g = 200,
							life = 0.45, t = 0, size = 2 + m_random() * 2, r = 1, gg = 0.85, b = 0.3 })
					end
					if m_random() < 0.3 then
						t_insert(S.particles, { x = hx, y = hy - 10, vx = 0, vy = -30, g = 0, life = 0.8, t = 0, text = pick(CLASH_WORDS) })
					end
					-- the weaker fighter (higher rank number) gets knocked back
					f.knockAt = t
				end
			end
		end
		if f.knockAt and t - f.knockAt < 350 and f.clash == nil then
			local p = (t - f.knockAt) / 350
			y = y - m_sin(m_pi * p) * 6
		end
		local e = f.e or { }
		local valid = e.valid
		local cr, cg, cb
		if f.rank == 1 and not f.dying then cr, cg, cb = 1, 0.8, 0.25
		elseif valid then cr, cg, cb = hsv(f.hue, 0.65, 0.95)
		else cr, cg, cb = 0.45, 0.42, 0.42 end
		-- spawn flash
		local flash = f.spawnAt and m_max(0, 1 - (t - f.spawnAt) / 600) or 0
		-- shadow
		SetDrawColor(0, 0, 0, 0.35 * alpha)
		ellipse(f.x or x, (f.y or y) + r * 0.85, r * 0.9, r * 0.35)
		-- outline (red for invalid builds) and body
		if not valid then SetDrawColor(0.75, 0.15, 0.15, alpha) else SetDrawColor(0.08, 0.06, 0.04, alpha) end
		circle(x, y, r + 1.5)
		SetDrawColor(cr + (1 - cr) * flash, cg + (1 - cg) * flash, cb + (1 - cb) * flash, alpha)
		circle(x, y, r)
		SetDrawColor(1, 1, 1, 0.25 * alpha)
		circle(x - r * 0.3, y - r * 0.35, r * 0.3)
		-- face
		if r >= 6 then
			local ex, ey, er = r * 0.36, y - r * 0.12, m_max(1.5, r * 0.24)
			if f.dying then
				SetDrawColor(0.1, 0.1, 0.1, alpha)
				for s = -1, 1, 2 do
					line(x + s * ex - er, ey - er, x + s * ex + er, ey + er, 1.5)
					line(x + s * ex - er, ey + er, x + s * ex + er, ey - er, 1.5)
				end
			else
				SetDrawColor(1, 1, 1, alpha)
				circle(x - ex, ey, er); circle(x + ex, ey, er)
				SetDrawColor(0.05, 0.05, 0.05, alpha)
				circle(x - ex + lookX * er * 0.45, ey + lookY * er * 0.45, er * 0.5)
				circle(x + ex + lookX * er * 0.45, ey + lookY * er * 0.45, er * 0.5)
				if f.clash then -- angry brows
					line(x - ex - er, ey - er * 1.5, x - ex + er, ey - er * 0.9, m_max(1.5, r * 0.12))
					line(x + ex + er, ey - er * 1.5, x + ex - er, ey - er * 0.9, m_max(1.5, r * 0.12))
				end
			end
		end
		if f.rank == 1 and not f.dying then
			local cw = r * 1.1
			crown(x, y - r + 1 - 2 * m_abs(m_sin(t / 300)), cw)
		end
		-- clone count badge
		if not f.dying and (e.n or 1) > 1 and r >= 7 then
			SetDrawColor(1, 1, 1, alpha)
			DrawString(x + r * 0.7, y + r * 0.2, "LEFT", 11, "VAR", "^xDDDDDDx" .. e.n)
		end
		-- name tags for the top fighters
		if not f.dying and f.rank <= 3 then
			local tag = truncate(nick(e), 170, 12)
			SetDrawColor(1, 1, 1, alpha)
			DrawString(x, y + r + 3, "CENTER_X", 12, "VAR", (f.rank == 1 and "^xFFD700" or "^xDDDDDD") .. tag)
		end
		if flash > 0 and not f.dying and f.rank <= 10 then
			DrawString(x, y - r - 14, "CENTER_X", 11, "VAR BOLD", "^x77FF77NEW!")
		end
		if not f.dying and (mx - x) ^ 2 + (my - y) ^ 2 <= (r + 2) ^ 2 then hover = f end
		if not f.dying and self.hoverRowId == f.id then
			SetDrawColor(1, 1, 1, 0.9)
			ring(x, y, r + 5, r + 5, 2)
		end
	end

	-- particles (sparks, confetti, words)
	for i = #S.particles, 1, -1 do
		local p = S.particles[i]
		p.t = p.t + dt
		if p.t >= p.life then
			t_remove(S.particles, i)
		else
			p.vy = p.vy + (p.g or 0) * dt
			p.x, p.y = p.x + p.vx * dt, p.y + p.vy * dt
			local a = 1 - p.t / p.life
			if p.text then
				SetDrawColor(1, 1, 1, a)
				DrawString(p.x, p.y, "CENTER_X", 14 + 6 * (1 - a), "VAR BOLD", "^xFFEE66" .. p.text)
			else
				SetDrawColor(p.r, p.gg, p.b, a)
				if p.spin then
					local s, w = p.size, m_abs(m_cos(p.t * p.spin)) * p.size
					DrawImage(nil, p.x - w / 2, p.y - s / 2, w, s)
				else
					DrawImage(nil, p.x - p.size / 2, p.y - p.size / 2, p.size, p.size)
				end
			end
		end
	end

	-- idle / boot messages
	if not S.statusPath then
		SetDrawColor(1, 1, 1)
		DrawString(cx, cy - 20, "CENTER_X", 24, "VAR BOLD", "^xFFD700The arena awaits.")
		DrawString(cx, cy + 10, "CENTER_X", 14, "VAR", "^xCCCCCCPress Start GA to summon a population of builds.")
	elseif #alive == 0 and S.status and S.status.state ~= "done" then
		local dots = string.rep(".", m_floor(t / 400) % 4)
		DrawString(cx, cy - 12, "CENTER_X", 20, "VAR BOLD", "^xFFD700Summoning fighters" .. dots)
	end

	-- champion banner
	if S.banner then
		local p = (t - S.banner.t) / 4500
		if p >= 1 then S.banner = nil else
			local pop = p < 0.08 and (p / 0.08) or 1
			local a = p > 0.8 and (1 - p) / 0.2 or 1
			local h = 34 * (0.6 + 0.4 * pop) + 4 * m_sin(t / 120) * (1 - p)
			SetDrawColor(0, 0, 0, 0.6 * a)
			DrawImage(nil, ax + 20, ay + 14, aw - 40, h + 30)
			SetDrawColor(1, 1, 1, a)
			DrawString(cx, ay + 18, "CENTER_X", h, "VAR BOLD", "^xFFD700" .. S.banner.title)
			DrawString(cx, ay + 22 + h, "CENTER_X", 16, "VAR", "^xFFFFFF" .. truncate(S.banner.sub or "", aw - 60, 16))
		end
	end

	-- announcer ticker (bottom-left of the arena)
	local ty = ay + ah - 8
	for i = #S.ticker, 1, -1 do
		local l = S.ticker[i]
		ty = ty - 15
		if ty < ay + ah * 0.55 then break end
		local age = (t - l.t) / 1000
		local a = m_max(0.35, 1 - age / 60)
		SetDrawColor(1, 1, 1, a)
		DrawString(ax + 8, ty, "LEFT", 13, "VAR", l.col .. truncate(l.text, aw - 20, 13))
	end

	-- hover tooltip
	if hover then
		self:FighterTooltip(hover.e, hover.rank, mx, my, viewPort)
	end
end

function GATabClass:FighterTooltip(e, rank, x, y, viewPort)
	local st = S.status or { }
	local tt = self.tooltip or new("Tooltip"):Tooltip()
	self.tooltip = tt
	tt:Clear()
	tt:AddLine(18, (rank == 1 and "^xFFD700" or "^7") .. "#" .. rank .. "  " .. nick(e))
	tt:AddLine(14, "^8Weapon: ^7" .. clean(e.label))
	if e.ks and e.ks ~= "" then tt:AddLine(14, "^8Keystone: ^7" .. clean(e.ks)) end
	tt:AddLine(14, s_format("^7DPS ^xFFFFFF%s^7   %s ^xFFFFFF%s^7   Life ^xFFFFFF%s", fmt(e.dps), st.defMetric or "Def", fmt(e.def), fmt(e.life)))
	tt:AddLine(14, e.valid and "^x33FF77Valid build" or "^xFF5555Invalid (resists, attributes or tree not met)")
	tt:AddLine(14, s_format("^8Score %.4g   uniques %d   born gen %d   copies alive %d", e.fit or 0, e.uniq or 0, e.born or 0, e.n or 1))
	SetDrawLayer(nil, 100)
	tt:Draw(x + 12, y + 12, 0, 0, viewPort)
	SetDrawLayer(nil, 0)
end

function GATabClass:DrawPanel(px, py, pw, ph, viewPort)
	local t = now()
	local st = S.status or { }
	SetDrawColor(0.06, 0.06, 0.07)
	DrawImage(nil, px, py, pw, ph)
	local y = py + 6
	local function text(s, h, font) DrawString(px + 8, y, "LEFT", h or 14, font or "VAR", s); y = y + (h or 14) + 3 end
	SetDrawColor(1, 1, 1)
	local best = st.best
	text("^xFFD700REIGNING CHAMPION", 16, "VAR BOLD")
	if best and best.id and best.id ~= 0 then
		text("^7" .. truncate(nick(best), pw - 16, 16), 16)
		text("^8Weapon: ^7" .. truncate(clean(best.label), pw - 80, 14))
		if best.ks ~= "" then text("^8Keystone: ^7" .. truncate(clean(best.ks), pw - 90, 14)) end
		text(s_format("^7DPS ^xFFFFFF%s   ^7%s ^xFFFFFF%s   ^7Life ^xFFFFFF%s", fmt(best.dps), st.defMetric or "Def", fmt(best.def), fmt(best.life)))
		local res = best.res or { }
		text(s_format("^7Res ^xB97123%d^7/^x3F6DB3%d^7/^xADAA47%d^7/^xD02090%d", res[1] or 0, res[2] or 0, res[3] or 0, res[4] or 0)
			.. (best.valid and "   ^x33FF77VALID" or "   ^xFF5555INVALID"))
		if not best.valid and best.unmet ~= "" then text("^xFF8888" .. truncate(best.unmet, pw - 16, 12), 12) end
		local reign = (st.elapsed or 0) - (st.champSince or 0)
		text(s_format("^8Reigning for %s (since gen %d)", fmtTime(reign), st.champGen or 0), 12)
	else
		text("^8(none yet)")
	end
	if S.autoPaused then text("^xFFAA44Auto-load paused: the current build has unsaved changes.", 12) end
	if S.loadedXmlSeq and st.bestXmlSeq and S.loadedXmlSeq == st.bestXmlSeq then text("^x88CCFFThis champion is loaded in PoB.", 12) end
	y = y + 4

	-- sparkline of best score (log scale)
	local hist = st.history or { }
	if #hist > 1 then
		local sh, sw = 36, pw - 16
		SetDrawColor(0.12, 0.12, 0.14)
		DrawImage(nil, px + 8, y, sw, sh)
		local lo, hi
		for _, v in ipairs(hist) do local s = math.log10(m_max(v, 1e-9)); lo = lo and m_min(lo, s) or s; hi = hi and m_max(hi, s) or s end
		local n = #hist
		local bw = sw / n
		for i, v in ipairs(hist) do
			local s = math.log10(m_max(v, 1e-9))
			local f = hi > lo and (s - lo) / (hi - lo) or 1
			if v >= 1 then SetDrawColor(0.85, 0.65, 0.2) else SetDrawColor(0.5, 0.3, 0.3) end
			DrawImage(nil, px + 8 + (i - 1) * bw, y + sh - 2 - f * (sh - 4), m_max(1, bw), 2 + f * (sh - 4))
		end
		SetDrawColor(1, 1, 1)
		DrawString(px + 10, y + 1, "LEFT", 10, "VAR", "^8best score (log)")
		y = y + sh + 6
	end

	-- leaderboard
	SetDrawColor(1, 1, 1)
	text("^xFFD700LEADERBOARD", 16, "VAR BOLD")
	local rowH = 17
	local top = st.top or { }
	local mx, my = GetCursorPos()
	self.hoverRowId = nil
	local fameH = (st.fame and #st.fame > 0) and m_min(#st.fame, 6) * 15 + 26 or 0
	local maxRows = m_floor((py + ph - y - fameH - 6) / rowH)
	for i = 1, m_min(#top, maxRows) do
		local e = top[i]
		local ry = y
		local hov = mx >= px and mx < px + pw and my >= ry and my < ry + rowH
		if hov then
			self.hoverRowId = e.id
			SetDrawColor(0.2, 0.2, 0.25)
			DrawImage(nil, px + 4, ry, pw - 8, rowH)
		elseif i % 2 == 0 then
			SetDrawColor(0.09, 0.09, 0.1)
			DrawImage(nil, px + 4, ry, pw - 8, rowH)
		end
		local f = S.fighters[e.id]
		local cr, cg, cb = 0.45, 0.42, 0.42
		if i == 1 then cr, cg, cb = 1, 0.8, 0.25 elseif e.valid and f then cr, cg, cb = hsv(f.hue, 0.65, 0.95) end
		SetDrawColor(cr, cg, cb)
		circle(px + 34, ry + rowH / 2, 5)
		SetDrawColor(1, 1, 1)
		DrawString(px + 24, ry + 2, "RIGHT_X", 13, "VAR", (i == 1 and "^xFFD700" or "^8") .. i)
		local isNew = (e.born or 0) == (st.gen or -1) and (st.gen or 0) > 0
		local right = s_format("^7%s ^8/ ^7%s%s", fmt(e.dps), fmt(e.def), (e.n or 1) > 1 and (" ^8x" .. e.n) or "")
		local rw = DrawStringWidth(13, "VAR", right)
		DrawString(px + pw - 8, ry + 2, "RIGHT_X", 13, "VAR", right)
		local name = (e.valid and "^7" or "^xAA7777") .. truncate(nick(e), pw - 60 - rw - (isNew and 30 or 0), 13)
		DrawString(px + 44, ry + 2, "LEFT", 13, "VAR", name .. (isNew and " ^x77FF77NEW" or ""))
		if hov then self:FighterTooltip(e, i, mx, my, viewPort) end
		y = y + rowH
	end
	if #top == 0 then text("^8Nobody has entered the arena yet.") end

	-- hall of fame: champions so far
	if fameH > 0 then
		y = py + ph - fameH
		SetDrawColor(1, 1, 1)
		text("^xFFD700HALL OF FAME", 14, "VAR BOLD")
		for i = #st.fame, m_max(1, #st.fame - 5), -1 do
			local h = st.fame[i]
			DrawString(px + 8, y, "LEFT", 12, "VAR", s_format("^8gen %-4d ^7%s", h.gen or 0, truncate(nick(h), pw - 150, 12)))
			DrawString(px + pw - 8, y, "RIGHT_X", 12, "VAR", s_format("^7%s ^8/ ^7%s", fmt(h.dps), fmt(h.def)))
			y = y + 15
		end
	end
end

function GATabClass:Draw(viewPort, inputEvents)
	self.x, self.y, self.width, self.height = viewPort.x, viewPort.y, viewPort.width, viewPort.height
	self:ProcessControlsInput(inputEvents, viewPort)
	main:DrawBackground(viewPort)

	local x, y, w, h = viewPort.x, viewPort.y, viewPort.width, viewPort.height
	self:DrawProgress(x + 10, y + 92, w - 20, 20)
	local bodyY = y + 120
	local bodyH = h - 128
	local panelW = m_min(380, m_max(260, w * 0.32))
	local msgH = (S.procMsg and 18 + 14 * #(S.logTail or { }) or 0)
	if S.selfTestLog and not S.loggedLayout then
		S.loggedLayout = true
		S.selfTestLog(s_format("layout vp %d,%d %dx%d screen %dx%d panelW %d", x, y, w, h, main.screenW, main.screenH, panelW))
	end
	self:DrawArena(x + 10, bodyY, w - panelW - 26, bodyH - msgH, viewPort)
	self:DrawPanel(x + w - panelW - 10, bodyY, panelW, bodyH, viewPort)
	if S.procMsg then
		local my = bodyY + bodyH - msgH
		SetDrawColor(0.15, 0.03, 0.03)
		DrawImage(nil, x + 10, my, w - panelW - 26, msgH)
		SetDrawColor(1, 1, 1)
		DrawString(x + 14, my + 2, "LEFT", 13, "VAR", "^xFF5555" .. S.procMsg)
		for i, l in ipairs(S.logTail or { }) do
			DrawString(x + 14, my + 2 + 14 * i, "LEFT", 12, "FIXED", "^8" .. truncate(l, w - panelW - 40, 12, "FIXED"))
		end
	end
	self:DrawControls(viewPort)
end

---------------------------------------------------------------------------
-- Sidebar button (next to Compare) and the tab instance
---------------------------------------------------------------------------
local tab = new("GATab"):GATab()

-- Developer self-test (GA_TAB_SELFTEST=<file>): opens the tab, starts a short run with the form's
-- values (GA_TAB_SELFTEST_ARGS="pop,workers,minutes"), and appends progress lines to <file>.
if os.getenv("GA_TAB_OPEN") == "1" and not S.openedOnce then S.openedOnce = true; build.viewMode = "GA" end
local selfTest = os.getenv("GA_TAB_SELFTEST")
if selfTest and selfTest ~= "" and not S.selfTestStarted then
	S.selfTestStarted = true
	local p, w, m = (os.getenv("GA_TAB_SELFTEST_ARGS") or "40,2,1"):match("(%d+),(%d+),(%d+)")
	S.form.pop, S.form.workers, S.form.minutes = p, w, m
	build.viewMode = "GA"
	local function log(s) local f = io.open(selfTest, "a"); if f then f:write(os.date("%H:%M:%S ") .. s .. "\n"); f:close() end end
	S.selfTestLog = log
	log("GA tab loaded; GA dir " .. GA_DIR .. "; starting run")
	tab:StartRun()
	log("started: pid " .. tostring(S.cmdPid) .. " dir " .. tostring(S.runDir))
	local origPoll = tab.Poll
	local lastSeq, frames = nil, 0
	tab.Poll = function(self)
		frames = frames + 1
		origPoll(self)
		local st = S.status
		if st and st.state == "done" and os.getenv("GA_TAB_SELFTEST_LOAD") == "1" and not S.selfTestLoaded then
			S.selfTestLoaded = true
			build:ResetModFlags(); build.unsaved = false -- self-test only: the build in memory is not saved anyway
			self:LoadBest(false)
			local b = main.modes.BUILD
			log(s_format("loaded champion: buildName %s asc %s dbFileName %s viewMode %s", tostring(b.buildName),
				tostring(b.spec and b.spec.curAscendClassName), tostring(b.dbFileName), tostring(b.viewMode)))
		end
		if st and st.seq ~= lastSeq then
			lastSeq = st.seq
			local n = 0 for _ in pairs(S.fighters) do n = n + 1 end
			log(s_format("status seq %s state %s gen %s fighters %d frames %d champ %s xmlSeq %s viewMode %s", tostring(st.seq), tostring(st.state),
				tostring(st.gen), n, frames, clean(st.best and st.best.label or "-"), tostring(st.bestXmlSeq), tostring(build.viewMode)))
		end
	end
end
if build.controls.modeCompare then
	build.controls.modeGA = new("ButtonControl"):ButtonControl({ "LEFT", build.controls.modeCompare, "RIGHT" }, { 4, 0, 72, 20 }, function()
		if runActive() then return (m_floor(now() / 600) % 2 == 0) and "^xFFD700GA *" or "^xFFAA44GA *" end
		return "GA"
	end, function()
		build.viewMode = "GA"
	end)
	build.controls.modeGA.locked = function() return build.viewMode == "GA" end
	build.controls.modeGA.tooltipText = "Genetic-algorithm build optimizer: run it and watch the builds fight"
end
return tab
