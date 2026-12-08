local state = {
	cwd = nil,
	issues_repo = nil,
	last_fetched_at = 0,
	refresh_timer = nil,
	refresh_interval_ms = nil,
	prs = nil,
	prs_err = nil,
	prs_loading = false,
	reviews = nil,
	reviews_err = nil,
	reviews_loading = false,
	issues = nil,
	issues_err = nil,
	issues_loading = false,
}

local function truncate(str, max_len)
	if not str then
		return ""
	end
	if #str <= max_len then
		return str
	end
	return str:sub(1, max_len - 1) .. "…"
end

--- Extract `org/repo` from git remote origin, falling back to cwd basename.
---@param cwd string
---@return string
local function get_repo_label(cwd)
	local res = vim.system({ "git", "config", "--get", "remote.origin.url" }, { cwd = cwd, text = true }):wait()
	if res.code == 0 and res.stdout then
		local url = vim.trim(res.stdout):gsub("%.git$", "")
		local slug = url:match("[:/]([^/:]+/[^/:]+)$")
		if slug then
			return slug
		end
	end
	return vim.fn.fnamemodify(cwd, ":t")
end

---@param cwd string
---@return string|nil
local function get_git_branch(cwd)
	local res = vim.system({ "git", "branch", "--show-current" }, { cwd = cwd, text = true }):wait()
	if res.code == 0 and res.stdout then
		local branch = vim.trim(res.stdout)
		if branch ~= "" then
			return branch
		end
	end
	return nil
end

---@param cwd string
---@return number, number
local function get_ahead_behind(cwd)
	local res = vim.system({ "git", "rev-list", "--left-right", "--count", "HEAD...@{upstream}" }, { cwd = cwd, text = true }):wait()
	if res.code ~= 0 or not res.stdout then
		return 0, 0
	end
	local ahead, behind = res.stdout:match("(%d+)%s+(%d+)")
	return tonumber(ahead) or 0, tonumber(behind) or 0
end

---@param cwd string
---@return { status: string, path: string }[]
local function get_dirty_files(cwd)
	local res = vim.system({ "git", "status", "--porcelain" }, { cwd = cwd, text = true }):wait()
	if res.code ~= 0 or not res.stdout or res.stdout == "" then
		return {}
	end
	local files = {}
	for line in res.stdout:gmatch("[^\r\n]+") do
		if #line >= 4 then
			local status = vim.trim(line:sub(1, 2))
			local path = line:sub(4)
			-- Handle renamed entries: "old -> new"
			local renamed = path:match(" %-> (.+)$")
			if renamed then
				path = renamed
			end
			-- Strip surrounding quotes git adds for paths with spaces
			path = path:gsub('^"(.*)"$', "%1")
			table.insert(files, { status = status, path = path })
		end
	end
	return files
end

local function read_env_var_from_file(env_file, key)
	local ok, lines = pcall(vim.fn.readfile, env_file)
	if not (ok and type(lines) == "table") then
		return nil
	end
	local pattern = "^" .. vim.pesc(key) .. "%s*=%s*(.*)$"
	for _, line in ipairs(lines) do
		local trimmed = vim.trim(line)
		if trimmed ~= "" and not vim.startswith(trimmed, "#") then
			trimmed = trimmed:gsub("^export%s+", "")
			local val = trimmed:match(pattern)
			if val then
				val = vim.trim(val)
				local quoted = val:match('^"(.*)"$') or val:match("^'(.*)'$")
				if quoted then
					val = vim.trim(quoted)
				else
					val = vim.trim(val:gsub("%s+#.*$", ""))
				end
				if val ~= "" then
					return val
				end
			end
		end
	end
	return nil
end

--- Read a key from `.neovim/env` in cwd, git toplevel, or main git worktree,
--- falling back to shell env var.
---@param cwd string
---@param key string
---@return string|nil
local function resolve_env_var(cwd, key)
	local candidates = { cwd }

	local top = vim.system({ "git", "rev-parse", "--show-toplevel" }, { cwd = cwd, text = true }):wait()
	if top.code == 0 and top.stdout then
		local root = vim.trim(top.stdout)
		if root ~= "" and root ~= cwd then
			table.insert(candidates, root)
		end
	end

	-- Also check main worktree root when inside a git worktree
	local common = vim.system({ "git", "rev-parse", "--path-format=absolute", "--git-common-dir" }, { cwd = cwd, text = true }):wait()
	if common.code == 0 and common.stdout then
		local git_dir = vim.trim(common.stdout)
		if git_dir ~= "" then
			local main_root = vim.fn.fnamemodify(git_dir, ":h")
			if main_root ~= "" and main_root ~= cwd then
				table.insert(candidates, main_root)
			end
		end
	end

	for _, dir in ipairs(candidates) do
		local val = read_env_var_from_file(dir .. "/.neovim/env", key)
		if val then
			return val
		end
	end

	local env_val = vim.env[key]
	if env_val and vim.trim(env_val) ~= "" then
		return vim.trim(env_val)
	end

	return nil
end

---@param cwd string
---@return string|nil
local function resolve_issues_repo(cwd)
	return resolve_env_var(cwd, "NVIM_ISSUES_REPO")
end

--- Auto-refresh interval in minutes from NVIM_DASHBOARD_REFRESH_MINUTES (default 10; 0 disables).
---@param cwd string
---@return number
local function resolve_refresh_minutes(cwd)
	local raw = resolve_env_var(cwd, "NVIM_DASHBOARD_REFRESH_MINUTES")
	if raw then
		local n = tonumber(raw)
		if n and n >= 0 then
			return n
		end
	end
	return 10
end

local function is_dashboard_visible()
	for _, win in ipairs(vim.api.nvim_list_wins()) do
		local buf = vim.api.nvim_win_get_buf(win)
		if vim.bo[buf].filetype == "snacks_dashboard" then
			return true
		end
	end
	return false
end

local function refresh_dashboard()
	vim.schedule(function()
		if _G.Snacks and _G.Snacks.dashboard then
			_G.Snacks.dashboard.update()
		end
	end)
end

local function is_git_repo()
	return _G.Snacks and _G.Snacks.git and _G.Snacks.git.get_root() ~= nil
end

local function fetch_prs(cwd)
	if state.prs_loading then
		return
	end
	state.prs_loading = true
	state.prs_err = nil

	local fields = "number,title,isDraft,author,reviewDecision,state,headRefName,url"
	local open_prs, merged_prs = nil, nil
	local open_err, merged_err = false, false
	local remaining = 2

	local function finish()
		remaining = remaining - 1
		if remaining > 0 then
			return
		end
		state.prs_loading = false
		if open_err and merged_err then
			state.prs = {}
			state.prs_err = "Could not load PRs"
		else
			local combined = {}
			local seen = {}
			for _, pr in ipairs(open_prs or {}) do
				if not seen[pr.number] then
					seen[pr.number] = true
					table.insert(combined, pr)
				end
			end
			for _, pr in ipairs(merged_prs or {}) do
				if not seen[pr.number] then
					seen[pr.number] = true
					table.insert(combined, pr)
				end
			end
			state.prs = combined
		end
		refresh_dashboard()
	end

	vim.system(
		{ "gh", "pr", "list", "--state", "open", "--limit", "30", "--json", fields },
		{ cwd = cwd, text = true },
		function(res)
			if res.code ~= 0 then
				open_err = true
			else
				local ok, decoded = pcall(vim.json.decode, res.stdout or "[]")
				if ok and type(decoded) == "table" then
					open_prs = decoded
				else
					open_err = true
				end
			end
			finish()
		end
	)

	vim.system(
		{ "gh", "pr", "list", "--state", "merged", "--limit", "5", "--json", fields },
		{ cwd = cwd, text = true },
		function(res)
			if res.code ~= 0 then
				merged_err = true
			else
				local ok, decoded = pcall(vim.json.decode, res.stdout or "[]")
				if ok and type(decoded) == "table" then
					merged_prs = decoded
				else
					merged_err = true
				end
			end
			finish()
		end
	)
end

local REVIEW_QUERY = [[
query {
  search(query: "is:pr is:open review-requested:@me", type: ISSUE, first: 12) {
    nodes {
      ... on PullRequest {
        number
        title
        url
        isDraft
        reviewDecision
        mergeable
        author { login }
        repository { name nameWithOwner }
      }
    }
  }
}
]]

local function review_priority(pr)
	if pr.isDraft then
		return 4
	elseif pr.reviewDecision == "APPROVED" then
		return 3
	elseif pr.reviewDecision == "CHANGES_REQUESTED" then
		return 2
	else
		return 1
	end
end

local function fetch_reviews(cwd)
	if state.reviews_loading then
		return
	end
	state.reviews_loading = true
	state.reviews_err = nil

	vim.system(
		{ "gh", "api", "graphql", "-f", "query=" .. REVIEW_QUERY },
		{ cwd = cwd, text = true },
		function(res)
			state.reviews_loading = false
			if res.code ~= 0 then
				state.reviews = {}
				state.reviews_err = "Could not load review requests"
			else
				local ok, decoded = pcall(vim.json.decode, res.stdout or "{}")
				local nodes = ok and decoded and decoded.data and decoded.data.search and decoded.data.search.nodes
				if type(nodes) == "table" then
					local list = {}
					for _, node in ipairs(nodes) do
						if type(node) == "table" and node.number then
							table.insert(list, node)
						end
					end
					table.sort(list, function(a, b)
						return review_priority(a) < review_priority(b)
					end)
					state.reviews = list
				else
					state.reviews = {}
					state.reviews_err = "Could not parse review requests"
				end
			end
			refresh_dashboard()
		end
	)
end

local function fetch_issues(cwd, issues_repo)
	if state.issues_loading then
		return
	end
	state.issues_loading = true
	state.issues_err = nil

	local cmd = {
		"gh",
		"issue",
		"list",
		"--state",
		"open",
		"--assignee",
		"@me",
		"--limit",
		"12",
		"--json",
		"number,title,labels,url",
	}
	if issues_repo then
		table.insert(cmd, "-R")
		table.insert(cmd, issues_repo)
	end

	vim.system(cmd, { cwd = cwd, text = true }, function(res)
		state.issues_loading = false
		if res.code ~= 0 then
			state.issues = {}
			local err_line = res.stderr and vim.trim(res.stderr:match("^[^\r\n]+") or "") or ""
			state.issues_err = err_line ~= "" and truncate("Issues error: " .. err_line, 68) or "Could not load issues"
		else
			local ok, decoded = pcall(vim.json.decode, res.stdout or "[]")
			if ok and type(decoded) == "table" then
				state.issues = decoded
			else
				state.issues = {}
				state.issues_err = "Could not parse issues"
			end
		end
		refresh_dashboard()
	end)
end

local ensure_fetched

local function ensure_refresh_timer(interval_ms)
	if state.refresh_interval_ms == interval_ms and (interval_ms == 0 or state.refresh_timer ~= nil) then
		return
	end

	if state.refresh_timer then
		state.refresh_timer:stop()
		state.refresh_timer:close()
		state.refresh_timer = nil
	end

	state.refresh_interval_ms = interval_ms
	if interval_ms <= 0 then
		return
	end

	local uv = vim.uv or vim.loop
	local timer = uv.new_timer()
	if not timer then
		return
	end
	state.refresh_timer = timer
	timer:start(
		interval_ms,
		interval_ms,
		vim.schedule_wrap(function()
			if is_dashboard_visible() then
				ensure_fetched(true, true)
			end
		end)
	)
end

ensure_fetched = function(force, silent)
	local cwd = vim.fn.getcwd()
	local issues_repo = resolve_issues_repo(cwd)
	local interval_ms = math.floor(resolve_refresh_minutes(cwd) * 60 * 1000)
	ensure_refresh_timer(interval_ms)

	local now = (vim.uv or vim.loop).now()
	local stale = interval_ms > 0 and state.last_fetched_at > 0 and (now - state.last_fetched_at) >= interval_ms
	local context_changed = state.cwd ~= cwd or state.issues_repo ~= issues_repo

	if context_changed or (force and not silent) then
		state.cwd = cwd
		state.issues_repo = issues_repo
		state.prs = nil
		state.prs_err = nil
		state.reviews = nil
		state.reviews_err = nil
		state.issues = nil
		state.issues_err = nil
	end

	local should_refresh = force or stale or context_changed
	local triggered = false

	if is_git_repo() and (state.prs == nil or should_refresh) and not state.prs_loading then
		fetch_prs(cwd)
		triggered = true
	end

	if (state.reviews == nil or should_refresh) and not state.reviews_loading then
		fetch_reviews(cwd)
		triggered = true
	end

	if (is_git_repo() or issues_repo ~= nil) and (state.issues == nil or should_refresh) and not state.issues_loading then
		fetch_issues(cwd, issues_repo)
		triggered = true
	end

	if triggered then
		state.last_fetched_at = now
	end
end

local BANNER_FONT = {
	A = { "▄▀█", "█▀█", "▀ ▀" },
	B = { "█▀▄", "█▀▄", "▀▀ " },
	C = { "█▀▀", "█  ", "▀▀▀" },
	D = { "█▀▄", "█ █", "▀▀ " },
	E = { "█▀▀", "█▀▀", "▀▀▀" },
	F = { "█▀▀", "█▀▀", "▀  " },
	G = { "█▀▀", "█▄█", "▀▀▀" },
	H = { "█ █", "█▀█", "▀ ▀" },
	I = { "█", "█", "▀" },
	J = { "  █", "  █", "▀▀ " },
	K = { "█ █", "█▀▄", "▀ ▀" },
	L = { "█  ", "█  ", "▀▀▀" },
	M = { "█▄ ▄█", "█ ▀ █", "▀   ▀" },
	N = { "█▄ █", "█ ▀█", "▀  ▀" },
	O = { "█▀█", "█ █", "▀▀▀" },
	P = { "█▀█", "█▀▀", "▀  " },
	Q = { "█▀█", "█▄█", "  ▀" },
	R = { "█▀█", "█▀▄", "▀ ▀" },
	S = { "█▀▀", "▀▀█", "▀▀▀" },
	T = { "▀█▀", " █ ", " ▀ " },
	U = { "█ █", "█ █", "▀▀▀" },
	V = { "█ █", "█ █", " ▀ " },
	W = { "█   █", "█ █ █", " ▀ ▀ " },
	X = { "█ █", " █ ", "▀ ▀" },
	Y = { "█ █", " █ ", " ▀ " },
	Z = { "▀▀█", " █ ", "▀▀▀" },
	["0"] = { "█▀█", "█ █", "▀▀▀" },
	["1"] = { "▄█ ", " █ ", "▀▀▀" },
	["2"] = { "▀▀█", "▄▀▀", "▀▀▀" },
	["3"] = { "▀▀█", " ▀█", "▀▀▀" },
	["4"] = { "█ █", "▀▀█", "  ▀" },
	["5"] = { "█▀▀", "▀▀█", "▀▀▀" },
	["6"] = { "█▀▀", "█▀█", "▀▀▀" },
	["7"] = { "▀▀█", "  █", "  ▀" },
	["8"] = { "█▀█", "█▀█", "▀▀▀" },
	["9"] = { "█▀█", "▀▀█", "▀▀▀" },
	["/"] = { " ▄▀", "▄▀ ", "▀  " },
	["-"] = { "   ", "▀▀▀", "   " },
	["_"] = { "   ", "   ", "▀▀▀" },
	["."] = { " ", " ", "▀" },
	[" "] = { "  ", "  ", "  " },
}

local function render_banner(label)
	local rows = { {}, {}, {} }
	local upper = label:upper()
	for i = 1, #upper do
		local ch = upper:sub(i, i)
		local glyph = BANNER_FONT[ch] or BANNER_FONT[" "]
		for r = 1, 3 do
			table.insert(rows[r], glyph[r])
		end
	end
	local lines = {
		table.concat(rows[1], " "),
		table.concat(rows[2], " "),
		table.concat(rows[3], " "),
	}
	if vim.fn.strdisplaywidth(lines[1]) > 72 then
		local pad = string.rep("─", #label + 4)
		return {
			"╭" .. pad .. "╮",
			"│  " .. label .. "  │",
			"╰" .. pad .. "╯",
		}
	end
	return lines
end

local function pr_style(pr)
	if pr.state == "MERGED" then
		return " ", "Keyword", "Comment", nil
	elseif pr.state == "CLOSED" then
		return " ", "DiagnosticError", "Comment", nil
	elseif pr.isDraft then
		return " ", "Comment", "Comment", nil
	elseif pr.reviewDecision == "APPROVED" then
		return " ", "DiagnosticOk", "SnacksDashboardDesc", " ✓"
	elseif pr.reviewDecision == "CHANGES_REQUESTED" then
		return " ", "DiagnosticError", "SnacksDashboardDesc", " ✗"
	elseif pr.reviewDecision == "REVIEW_REQUIRED" then
		return " ", "DiagnosticWarn", "SnacksDashboardDesc", nil
	else
		return " ", "DiagnosticInfo", "SnacksDashboardDesc", nil
	end
end

local function find_branch_pr(branch)
	if not branch or not state.prs then
		return nil
	end
	local fallback = nil
	for _, pr in ipairs(state.prs) do
		if pr.headRefName == branch then
			if pr.state == "OPEN" then
				return pr
			end
			fallback = fallback or pr
		end
	end
	return fallback
end

local function repo_header()
	local cwd = vim.fn.getcwd()
	local repo = get_repo_label(cwd)
	local branch = get_git_branch(cwd)
	local ahead, behind = get_ahead_behind(cwd)
	local dirty = #get_dirty_files(cwd)
	local branch_pr = find_branch_pr(branch)
	local banner = render_banner(repo)

	local items = {}
	for _, line in ipairs(banner) do
		table.insert(items, {
			align = "center",
			text = { { line, hl = "SnacksDashboardHeader" } },
		})
	end

	local sub = {
		{ " ", hl = "SnacksDashboardIcon" },
		{ repo, hl = "Directory" },
	}
	if branch then
		table.insert(sub, { "    " .. branch, hl = "Comment" })
		if ahead > 0 then
			table.insert(sub, { " ↑" .. ahead, hl = "DiagnosticOk" })
		end
		if behind > 0 then
			table.insert(sub, { " ↓" .. behind, hl = "DiagnosticError" })
		end
	end
	if branch_pr then
		local _, pr_hl = pr_style(branch_pr)
		table.insert(sub, { " #" .. branch_pr.number, hl = pr_hl })
	end
	if dirty > 0 then
		local label = dirty == 1 and "1 dirty file" or (dirty .. " dirty files")
		table.insert(sub, { "   ● " .. label, hl = "DiagnosticWarn" })
	end
	table.insert(items, {
		align = "center",
		padding = 1,
		text = sub,
		action = branch_pr and (":Octo pr edit " .. branch_pr.number) or nil,
		url = branch_pr and branch_pr.url or nil,
	})

	return items
end

local function section_title(icon, label)
	local text = icon .. " " .. label:upper()
	local rule_len = math.max(4, 76 - vim.fn.strdisplaywidth(text) - 1)
	return {
		indent = 0,
		text = {
			{ text .. " ", hl = "Title" },
			{ string.rep("─", rule_len), hl = "Comment" },
		},
	}
end

local function issue_style(issue)
	local labels = issue.labels or {}
	local first_label = labels[1] and labels[1].name or nil

	for _, lbl in ipairs(labels) do
		local name = (lbl.name or ""):lower()
		if
			name:find("bug")
			or name:find("urgent")
			or name:find("critical")
			or name:find("hotfix")
			or name:find("security")
			or name:find("p0")
			or name:find("p1")
		then
			return " ", "DiagnosticError", lbl.name
		elseif name:find("progress") or name:find("wip") or name:find("block") or name:find("review") then
			return " ", "DiagnosticWarn", lbl.name
		elseif name:find("feat") or name:find("enhanc") or name:find("improv") then
			return " ", "DiagnosticOk", lbl.name
		end
	end

	return " ", "DiagnosticInfo", first_label
end

local function pr_items()
	ensure_fetched(false)

	if state.prs_loading and state.prs == nil then
		return { { text = { { "Loading...", hl = "Comment" } } } }
	end

	if state.prs_err then
		return { { text = { { state.prs_err, hl = "Comment" } } } }
	end

	if not state.prs or #state.prs == 0 then
		return { { text = { { "No recent PRs", hl = "Comment" } } } }
	end

	local max_line_width = 74
	local items = {}
	for _, pr in ipairs(state.prs) do
		local icon, state_hl, title_hl, badge = pr_style(pr)
		local num_str = string.format("#%d ", pr.number)
		local author = pr.author and pr.author.login and (" @" .. pr.author.login) or ""
		local fixed = 2 + #num_str + (badge and 2 or 0) + #author
		local title_max = math.max(16, max_line_width - fixed)
		local chunks = {
			{ icon, hl = state_hl },
			{ num_str, hl = state_hl },
			{ truncate(pr.title, title_max), hl = title_hl },
		}
		if badge then
			table.insert(chunks, { badge, hl = state_hl })
		end
		if author ~= "" then
			table.insert(chunks, { author, hl = "Comment" })
		end
		table.insert(items, {
			text = chunks,
			action = ":Octo pr edit " .. pr.number,
			url = pr.url,
		})
	end

	return items
end

local REPO_HLS = {
	"Function",
	"String",
	"Type",
	"Special",
	"Constant",
	"Identifier",
	"Statement",
	"PreProc",
}

local function repo_hl(name)
	local hash = 0
	for i = 1, #name do
		hash = (hash * 31 + name:byte(i)) % 2147483647
	end
	return REPO_HLS[(hash % #REPO_HLS) + 1]
end

local function pad_right(str, width)
	local w = vim.fn.strdisplaywidth(str)
	if w >= width then
		return str
	end
	return str .. string.rep(" ", width - w)
end

local function review_style(pr)
	if pr.isDraft then
		return " ", "Comment", "Comment", nil, nil
	elseif pr.reviewDecision == "APPROVED" then
		local conflict = pr.mergeable == "CONFLICTING"
		local badge = conflict and " ⚠" or " ✓"
		local badge_hl = conflict and "DiagnosticError" or "DiagnosticOk"
		return "✓ ", "DiagnosticOk", "Comment", badge, badge_hl
	elseif pr.reviewDecision == "CHANGES_REQUESTED" then
		return " ", "DiagnosticError", "SnacksDashboardDesc", " ✗", "DiagnosticError"
	else
		return " ", "DiagnosticWarn", "SnacksDashboardDesc", nil, nil
	end
end

local function review_items()
	ensure_fetched(false)

	if state.reviews_loading and state.reviews == nil then
		return { { text = { { "Loading...", hl = "Comment" } } } }
	end

	if state.reviews_err then
		return { { text = { { state.reviews_err, hl = "Comment" } } } }
	end

	if not state.reviews or #state.reviews == 0 then
		return { { text = { { "No PRs waiting for your review", hl = "Comment" } } } }
	end

	local repo_col = 0
	local num_col = 0
	for _, pr in ipairs(state.reviews) do
		local repo_short = pr.repository and pr.repository.name or (pr.repository and pr.repository.nameWithOwner) or ""
		repo_col = math.max(repo_col, math.min(14, #repo_short))
		num_col = math.max(num_col, #("#" .. pr.number))
	end

	local max_line_width = 74
	local items = {}
	for _, pr in ipairs(state.reviews) do
		local repo_full = pr.repository and pr.repository.nameWithOwner or nil
		local repo_short = pr.repository and pr.repository.name or repo_full or ""
		local repo_display = pad_right(truncate(repo_short, repo_col), repo_col)
		local num_display = pad_right("#" .. pr.number, num_col)
		local icon, state_hl, title_hl, badge, badge_hl = review_style(pr)
		local author = pr.author and pr.author.login and (" @" .. pr.author.login) or ""

		-- Budget: icon(2) + repo_col + space(1) + num_col + space(1) + title + badge + author <= 74
		local fixed = 2 + repo_col + 1 + num_col + 1 + (badge and 2 or 0) + #author
		local title_max = math.max(12, max_line_width - fixed)

		local chunks = {
			{ icon, hl = state_hl },
			{ repo_display .. " ", hl = repo_hl(repo_short) },
			{ num_display .. " ", hl = state_hl },
			{ truncate(pr.title, title_max), hl = title_hl },
		}
		if badge then
			table.insert(chunks, { badge, hl = badge_hl or state_hl })
		end
		if author ~= "" then
			table.insert(chunks, { author, hl = "Comment" })
		end

		local cmd = repo_full and string.format(":Octo pr edit %s %d", repo_full, pr.number)
			or string.format(":Octo pr edit %d", pr.number)
		table.insert(items, {
			text = chunks,
			action = cmd,
			url = pr.url,
		})
	end

	return items
end

local function label_hex_hl(hex)
	if not hex or not hex:match("^[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]$") then
		return nil
	end
	local r = tonumber(hex:sub(1, 2), 16)
	local g = tonumber(hex:sub(3, 4), 16)
	local b = tonumber(hex:sub(5, 6), 16)
	-- Keep very dark label colors legible on dark backgrounds
	if r + g + b < 120 then
		r = math.min(255, r + 90)
		g = math.min(255, g + 90)
		b = math.min(255, b + 90)
	end
	local final_hex = string.format("%02x%02x%02x", r, g, b)
	local name = "SnacksDashboardGhLabel_" .. final_hex
	vim.api.nvim_set_hl(0, name, { fg = "#" .. final_hex })
	return name
end

local function issues_items()
	ensure_fetched(false)

	if state.issues_loading and state.issues == nil then
		return { { text = { { "Loading...", hl = "Comment" } } } }
	end

	if state.issues_err then
		return { { text = { { state.issues_err, hl = "Comment" } } } }
	end

	if not state.issues or #state.issues == 0 then
		return { { text = { { "No assigned issues", hl = "Comment" } } } }
	end

	local repo = state.issues_repo
	local max_line_width = 74
	local items = {}
	for _, issue in ipairs(state.issues) do
		local icon, fallback_hl = issue_style(issue)
		local labels = issue.labels or {}
		local primary_hl = (labels[1] and label_hex_hl(labels[1].color)) or fallback_hl
		local cmd = repo and string.format(":Octo issue edit %s %d", repo, issue.number)
			or string.format(":Octo issue edit %d", issue.number)

		-- Show up to 2 labels with their actual GitHub hex colors
		local label_chunks = {}
		local labels_width = 0
		for i = 1, math.min(2, #labels) do
			local lbl = labels[i]
			if lbl and lbl.name then
				local text = " [" .. truncate(lbl.name, 14) .. "]"
				if labels_width + #text <= 28 then
					table.insert(label_chunks, { text, hl = label_hex_hl(lbl.color) or fallback_hl })
					labels_width = labels_width + #text
				end
			end
		end

		local num_str = string.format("#%d ", issue.number)
		local fixed = 2 + #num_str + labels_width
		local title_max = math.max(16, max_line_width - fixed)

		local chunks = {
			{ icon, hl = primary_hl },
			{ num_str, hl = primary_hl },
			{ truncate(issue.title, title_max), hl = "SnacksDashboardDesc" },
		}
		for _, lc in ipairs(label_chunks) do
			table.insert(chunks, lc)
		end

		table.insert(items, {
			text = chunks,
			action = cmd,
			url = issue.url,
		})
	end

	return items
end

local function keys_footer()
	local rows = {
		{
			{ "f", "Find File" },
			{ "g", "Find Text" },
			{ "o", "Open in Web" },
			{ "l", "LazyGit" },
		},
		{
			{ "p", "All PRs" },
			{ "i", "All Issues" },
			{ "R", "Refresh GH" },
			{ "q", "Quit" },
		},
	}

	local col_widths = { 19, 19, 19, 11 }
	local items = {
		{
			align = "center",
			text = { { string.rep("─", 76), hl = "Comment" } },
		},
	}

	for _, row in ipairs(rows) do
		local chunks = {}
		for idx, entry in ipairs(row) do
			local key, label = entry[1], entry[2]
			local cell_len = #key + 3 + #label
			table.insert(chunks, { "[" .. key .. "] ", hl = "SnacksDashboardKey" })
			table.insert(chunks, { label, hl = "Comment" })
			local pad = col_widths[idx] - cell_len
			if pad > 0 then
				table.insert(chunks, { string.rep(" ", pad), hl = "Comment" })
			end
		end
		table.insert(items, {
			align = "center",
			text = chunks,
		})
	end

	return items
end

local function dirty_style(status)
	if status == "??" then
		return "??", "DiagnosticOk"
	elseif status:find("D") then
		return "D ", "DiagnosticError"
	elseif status:find("A") then
		return "A ", "DiagnosticOk"
	elseif status:find("R") then
		return "R ", "DiagnosticInfo"
	else
		return "M ", "DiagnosticWarn"
	end
end

local function dirty_items()
	local cwd = vim.fn.getcwd()
	local files = get_dirty_files(cwd)
	local max_items = 10
	local items = {}

	for idx, file in ipairs(files) do
		if idx > max_items then
			table.insert(items, {
				text = { { string.format("… and %d more", #files - max_items), hl = "Comment" } },
			})
			break
		end
		local badge, hl = dirty_style(file.status)
		local is_deleted = file.status:find("D") ~= nil
		table.insert(items, {
			text = {
				{ badge .. " ", hl = hl },
				{ truncate(file.path, 68), hl = is_deleted and "Comment" or "SnacksDashboardDesc" },
			},
			action = is_deleted and ":LazyGit" or (":edit " .. vim.fn.fnameescape(file.path)),
		})
	end

	return items
end

return {
	"folke/snacks.nvim",
	priority = 1000,
	lazy = false,
	keys = {
		{
			"<leader>d",
			function()
				require("snacks").dashboard.open()
			end,
			desc = "Open Dashboard",
		},
	},
	opts = {
		dashboard = {
			enabled = true,
			width = 76,
			preset = {
				keys = {
					{ hidden = true, key = "f", desc = "Find File", action = ":Telescope find_files" },
					{ hidden = true, key = "g", desc = "Find Text", action = ":Telescope live_grep" },
					{ hidden = true, key = "r", desc = "Recent Files", action = ":Telescope oldfiles" },
					{ hidden = true, key = "l", desc = "LazyGit", action = ":LazyGit" },
					{ hidden = true, key = "p", desc = "All PRs (Octo)", action = ":Octo pr list" },
					{
						hidden = true,
						key = "i",
						desc = "All Issues (Octo)",
						action = function()
							local repo = resolve_issues_repo(vim.fn.getcwd())
							if repo then
								vim.cmd("Octo issue list " .. repo)
							else
								vim.cmd("Octo issue list")
							end
						end,
					},
					{
						hidden = true,
						key = "R",
						desc = "Refresh GitHub",
						action = function()
							ensure_fetched(true)
							refresh_dashboard()
						end,
					},
					{
						hidden = true,
						key = "o",
						desc = "Open in Browser",
						action = function(dashboard)
							local item = dashboard:find(vim.api.nvim_win_get_cursor(dashboard.win))
							if item and item.url then
								vim.ui.open(item.url)
							end
						end,
					},
					{ hidden = true, key = "q", desc = "Quit", action = ":qa" },
				},
			},
			sections = {
				repo_header,
				{ section = "keys" },
				{
					padding = 1,
					enabled = function()
						return is_git_repo()
					end,
					section_title(" ", "Recent PRs"),
					{ indent = 2, pr_items },
				},
				{
					padding = 1,
					section_title(" ", "Waiting for Review"),
					{ indent = 2, review_items },
				},
				function()
					local repo = resolve_issues_repo(vim.fn.getcwd())
					if not (is_git_repo() or repo ~= nil) then
						return {}
					end
					return {
						padding = 1,
						section_title(" ", repo and ("Assigned Issues (" .. repo .. ")") or "Assigned Issues"),
						{ indent = 2, issues_items },
					}
				end,
				function()
					if not is_git_repo() then
						return {}
					end
					local files = get_dirty_files(vim.fn.getcwd())
					if #files == 0 then
						return {}
					end
					return {
						padding = 1,
						section_title(" ", "Dirty Files (" .. #files .. ")"),
						{ indent = 2, dirty_items },
					}
				end,
				keys_footer,
			},
		},
	},
}
