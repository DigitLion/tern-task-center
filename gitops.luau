-- Window-side Git operations. Each callback receives the current window
-- context, never the expired context of the initiating command.
local G = {}
local data = tern.plugin.data:gsub("/+$", "")
local branch = "tern-plugin/"
local gitEnv = { GIT_TERMINAL_PROMPT = "0", GIT_OPTIONAL_LOCKS = "0", GIT_NO_REPLACE_OBJECTS = "1" }

local function path(value)
	return type(value) == "string" and value:sub(1, 1) == "/" and not value:find("%c")
end

local function hash(value)
	return type(value) == "string" and (#value == 40 or #value == 64) and value:match("^[0-9a-f]+$")
end

local function valid(id)
	return type(id) == "string" and #id <= 32 and id:match("^[a-z0-9][a-z0-9_-]*$")
end

function G.path(project, id)
	if not path(project) or not valid(id) or not path(data) then
		return nil
	end
	-- A direct child avoids following a pre-existing per-project symlink.
	return data .. "/task-" .. tern.sha256(project):sub(1, 24) .. "-" .. id
end

local function execute(cx, cwd, argv, env, ms, failure, cb)
	local ok = pcall(tern.process.run, argv, { cwd = cwd, env = env, timeout_ms = ms }, function(result, current)
		if result.timed_out then
			cb(nil, failure .. "（超时）", current)
		elseif result.status ~= 0 then
			cb(nil, failure .. "（退出码 " .. tostring(result.status) .. "）", current)
		else
			cb(result.stdout, nil, current)
		end
	end)
	if not ok then
		cb(nil, failure .. "，请检查程序和目录是否可用。", cx)
	end
end

local function git(cx, cwd, args, failure, cb)
	local argv = { "git", "--no-pager", "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false" }
	for _, arg in ipairs(args) do
		table.insert(argv, arg)
	end
	execute(cx, cwd, argv, gitEnv, 60000, failure, cb)
end

function G.discover(cx, cwd, cb)
	if not path(cwd) then
		return cb(nil, "请选择本机 Git 项目中的窗格。", cx)
	end
	for _, key in ipairs({ "GIT_DIR", "GIT_COMMON_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE" }) do
		if tern.getenv(key) then
			return cb(nil, "请清除环境变量 " .. key .. " 后重新启动 Tern。", cx)
		end
	end
	git(cx, cwd, {
		"rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir", "--verify", "HEAD^{commit}",
	}, "无法读取项目，请确认已安装 Git，且当前仓库至少有一次提交", function(out, err, current)
		if not out then return cb(nil, err, current) end
		local root, project, head = out:match("^([^\n]+)\n([^\n]+)\n([^\n]+)\n$")
		if not path(root) or not path(project) or not hash(head) then
			return cb(nil, "无法识别仓库路径或提交。请检查 Git 版本和目录名。", current)
		end
		cb({ root = root, project = project, head = head }, nil, current)
	end)
end

-- Resolve the trusted data root physically (e.g. /var on macOS). Any
-- symlink at the task path itself will differ from this expected path.
local function physical(cx, cb)
	execute(cx, data, { "/bin/pwd", "-P" }, {}, 5000, "无法读取插件数据目录", function(out, err, current)
		if not out then return cb(nil, err, current) end
		local dir = out:gsub("\n$", "")
		if not path(dir) or dir == "/" then return cb(nil, "插件数据目录无效。", current) end
		cb(dir, nil, current)
	end)
end

local function identify(cx, dir, project, id, cb)
	if not path(dir) or not valid(id) then return cb(nil, "任务目录无效。", cx) end
	G.discover(cx, dir, function(repo, err, current)
		if not repo then return cb(nil, err, current) end
		if (project and repo.project ~= project) or dir ~= G.path(repo.project, id) then
			return cb(nil, "任务目录或所属项目已变化。", current)
		end
		physical(current, function(real, why, fresh)
			if not real then return cb(nil, why, fresh) end
			if repo.root ~= real .. dir:sub(#data + 1) then
				return cb(nil, "工作树已移动或指向其他目录。", fresh)
			end
			git(fresh, dir, { "symbolic-ref", "--quiet", "HEAD" }, "工作树未检出任务分支", function(ref, reason, live)
				if not ref then return cb(nil, reason, live) end
				if ref ~= "refs/heads/" .. branch .. id .. "\n" then
					return cb(nil, "任务分支已变化，请检查工作树。", live)
				end
				cb(repo, nil, live)
			end)
		end)
	end)
end

local function inside(candidate, root)
	return candidate == root or root == "/" or candidate:sub(1, #root + 1) == root .. "/"
end

local function destination(cx, root, dir, cb)
	physical(cx, function(real, err, current)
		if not real then return cb(false, err, current) end
		git(current, root, { "worktree", "list", "--porcelain", "-z" }, "无法列出工作树", function(out, why, fresh)
			if not out then return cb(false, why, fresh) end
			if #out > 524288 or not out:match("^worktree ") then
				return cb(false, "无法确认工作树目录范围。", fresh)
			end
			for field in out:gmatch("[^%z]+") do
				local tree = field:match("^worktree (.+)$")
				if tree and inside(real, tree) then
					return cb(false, "插件数据目录位于仓库内，请另选项目。", fresh)
				end
			end
			-- list includes dangling links. Never reuse even an empty folder.
			local ok, entries = pcall(tern.fs.list, data)
			if not ok then return cb(false, "无法检查任务目录。", fresh) end
			if table.find(entries, dir:sub(#data + 2)) then
				return cb(false, "任务目录已存在，请检查原工作树。", fresh)
			end
			cb(true, nil, fresh)
		end)
	end)
end

function G.create(cx, root, project, id, expectedBase, dir, cb)
	if not hash(expectedBase) or not path(dir) or dir ~= G.path(project, id) then
		return cb(false, "任务 ID、提交或目标目录无效。", cx)
	end
	G.discover(cx, root, function(repo, err, current)
		if not repo then return cb(false, err, current) end
		if repo.project ~= project or repo.root ~= root or repo.head ~= expectedBase then
			return cb(false, "当前项目或基准提交已变化，请重新预览。", current)
		end
		destination(current, root, dir, function(ok, why, fresh)
			if not ok then return cb(false, why, fresh) end
			git(fresh, root, {
				"worktree", "add", "--no-track", "-b", branch .. id, "--", dir, expectedBase,
			}, "创建工作树失败，请检查分支、路径和磁盘空间", function(out, reason, live)
				if not out then return cb(false, reason, live) end
				identify(live, dir, project, id, function(created, problem, after)
					if not created then return cb(false, problem, after) end
					if created.head ~= expectedBase then return cb(false, "工作树提交已变化，请手动检查。", after) end
					cb(true, nil, after)
				end)
			end)
		end)
	end)
end

function G.inspect(cx, dir, project, id, base, cb)
	if not hash(base) or not path(dir) or dir ~= G.path(project, id) then
		return cb(nil, "工作树标识无效。", cx)
	end
	identify(cx, dir, project, id, function(repo, err, current)
		if not repo then return cb(nil, err, current) end
		git(current, dir, {
			"status", "--porcelain=v1", "-z", "--ignore-submodules=none", "--untracked-files=normal",
		}, "无法获取工作树状态", function(status, why, fresh)
			if not status then return cb(nil, why, fresh) end
			local dirty = status ~= ""
			git(fresh, dir, {
				"diff", "--no-ext-diff", "--no-textconv", "--no-color", "--stat=80,50,20", base, repo.head, "--",
			}, "无法比较已提交的修改", function(stat, problem, live)
				if not stat then return cb(nil, problem, live) end
				cb({ head = repo.head, dirty = dirty, stat = stat:gsub("\n$", "") }, nil, live)
			end)
		end)
	end)
end

-- Only the argument vector approved in the UI is executed. The worker's
-- output is intentionally not persisted, as it can contain credentials.
function G.run(cx, dir, argv, cb, expectedHead)
	local id = path(dir) and dir:match("/task%-%x+%-([a-z0-9_-]+)$")
	if not valid(id) or type(argv) ~= "table" or type(argv[1]) ~= "string" or not argv[1]:find("%S") then
		return cb(false, "请检查任务目录和验证命令。", cx)
	end
	local args = {}
	for i, arg in ipairs(argv) do
		if type(arg) ~= "string" or arg:find("%z") then return cb(false, "命令参数无效。", cx) end
		args[i] = arg
	end
	identify(cx, dir, nil, id, function(repo, err, current)
		if not repo then return cb(false, err, current) end
		if expectedHead ~= nil and repo.head ~= expectedHead then
			return cb(false, "待验证提交已变化，请重新查看变更。", current)
		end
		execute(current, dir, args, {}, 300000, "验证失败", function(out, reason, fresh)
			cb(out ~= nil, reason, fresh)
		end)
	end)
end

return G
