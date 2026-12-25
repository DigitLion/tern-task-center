-- The local daemon owns every board mutation. This hook never yields between
-- reading a project and replacing its value. Window callbacks may arrive out
-- of order, so an external launch or delivery carries its own reservation.
local TASK_LIMIT, LETTER_LIMIT = 200, 500
local function check(ok, why)
	if not ok then error(why, 0) end
end

local function absolute(path)
	return type(path) == "string" and #path <= 4096 and not path:find("%c")
		and (path:sub(1, 1) == "/" or path:match("^%a:[/\\]"))
end

local function integer(id)
	return type(id) == "number" and id >= 0 and id % 1 == 0 and id <= 9007199254740991
end

local function commit(hash)
	return type(hash) == "string" and (#hash == 40 or #hash == 64) and hash:match("^[a-f0-9]+$")
end

local function clean(text, limit, message)
	check(type(text) == "string" and #text <= limit and text:find("%S"), message)
	check(not text:find("%c") and not text:find("\226\128[\142\143\168-\174]")
		and not text:find("\226\129[\166-\169]") and not text:find("\216\156"),
		"请删除换行、控制字符和文字方向标记。")
	return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function targetOf(t, origin)
	check(type(t) == "table" and type(t.window) == "string" and integer(t.pane)
		and (not origin or t.window == origin)
		and (not t.pid or integer(t.pid)) and (not t.file or type(t.file) == "string")
		and (not t.session or integer(t.session)) and (not t.cwd or absolute(t.cwd)),
		"会话标识无效，请从目标窗口重新绑定。")
	return {window=t.window, pane=t.pane, pid=t.pid, file=t.file, session=t.session, cwd=t.cwd}
end

-- A task's own phase is independent of its prerequisites and questions.
-- For example, answering a question can restore a verified task to review.
local function snapshot(board)
	local ids, waiting, pending = {}, {}, 0
	for _, m in ipairs(board.letters) do
		if m.question and not m.answered then
			waiting[m.from] = waiting[m.from] or {}
			table.insert(waiting[m.from], m.to)
			pending += 1
		end
	end
	for _, t in ipairs(board.tasks) do
		check(not ids[t.id], "任务库含重复 ID，请检查插件数据。")
		t.status = t.phase
		if waiting[t.id] then t.status = "waiting" end
		for _, id in ipairs(t.after) do
			check(ids[id], "前置任务记录损坏，请检查插件数据。")
			if ids[id].status ~= "accepted" then t.status = "blocked" end
		end
		ids[t.id] = t
	end
	return ids, waiting, pending
end

local function reaches(waiting, first, goal)
	local pending, seen = {first}, {}
	while #pending > 0 do
		local id = table.remove(pending)
		if id == goal then return true end
		if not seen[id] then
			seen[id] = true
			for _, nextId in ipairs(waiting[id] or {}) do
				table.insert(pending, nextId)
			end
		end
	end
	return false
end

local function add(board, tasks, q)
	check(#board.tasks < TASK_LIMIT, "这个项目已达到 200 个任务上限。")
	check(type(q.id) == "string" and #q.id <= 32 and q.id:match("^[a-z0-9][a-z0-9_-]*$"),
		"任务 ID 最多 32 位，用小写字母或数字开头，可含短横线和下划线。")
	check(not tasks[q.id], "这个任务 ID 已被使用。")
	local title = clean(q.title, 240, "请填写 240 字节以内的任务标题。")
	local seen, after = {}, {}
	check(type(q.after) == "table", "请选择前置任务。")
	for _, id in ipairs(q.after) do
		check(tasks[id], "前置任务不存在，请重新选择。")
		if not seen[id] then
			seen[id] = true
			table.insert(after, id)
		end
	end
	table.insert(board.tasks, {id=q.id, title=title, after=after, phase="ready"})
end

local DEMO = {
	{id="api", title="定义设备状态接口", after={}},
	{id="dashboard", title="搭建停机看板", after={}},
	{id="join", title="前后端联调", after={"api", "dashboard"}},
}

local function untouchedDemo(board)
	if not board.demo or #board.tasks ~= #DEMO or #board.letters > 0 then return false end
	for i, original in ipairs(DEMO) do
		local t = board.tasks[i]
		if t.id ~= original.id or t.title ~= original.title or t.phase ~= "ready"
			or t.target or t.dir or t.claim or t.base or t.head or #t.after ~= #original.after then
			return false
		end
		for n, id in ipairs(original.after) do
			if t.after[n] ~= id then return false end
		end
	end
	return true
end

local function append(board, from, to, text, question, parent)
	local body = clean(text, 2000, "请填写 2000 字节以内的消息。")
	table.insert(board.letters, {
		id=#board.letters + 1, from=from, to=to, text=body, question=question,
		read=false, answered=false, replyTo=parent,
	})
end

local function freeTarget(board, id)
	for _, m in ipairs(board.letters) do
		check(m.to ~= id or m.delivery ~= "sending", "有消息正在投递，请先核对投递结果。")
	end
end

local function invalidate(board, id)
	-- Insertion order is topological because a task may only depend on
	-- existing tasks. No branch, pane or worktree is ever deleted here.
	local affected = {[id]=true}
	for _, t in ipairs(board.tasks) do
		for _, dep in ipairs(t.after) do
			if affected[dep] then affected[t.id] = true end
		end
		if affected[t.id] then
			check(t.phase ~= "starting", "后续任务正在派工，请等派工结束后再重新打开。")
			if t.dir then t.phase, t.head = "working", nil end
		end
	end
end

local function mutate(board, q, origin, tasks, waiting, pending)
	local op, t = q.op, tasks[q.id]
	-- Only the completion of an already reserved, identified operation
	-- may cross another window's intervening write.
	if op ~= "started" and op ~= "sent" then
		check(q.rev == board.rev, "任务有更新，请刷新后重试。")
	end
	if op == "demo" then
		check(#board.tasks == 0 and #board.letters == 0, "只有空项目才能载入示例。")
		for _, item in ipairs(DEMO) do
			add(board, tasks, item)
			tasks[item.id] = board.tasks[#board.tasks]
		end
		board.demo = true
	elseif op == "clearDemo" then
		check(untouchedDemo(board), "只能清除未派工、未绑定且没有消息的原始示例。")
		board.tasks, board.demo = {}, false
	elseif op == "add" then
		add(board, tasks, q)
	elseif op == "post" then
		local sender = tasks[q.from]
		check(sender and tasks[q.to] and q.from ~= q.to, "请选择两个不同的任务。")
		check(type(q.question) == "boolean", "请选择留言或提问。")
		if q.question then
			check(sender.phase ~= "accepted" and sender.phase ~= "starting", "已验收或派工中的任务暂不能发起等待，请改用留言。")
			check(not reaches(waiting, q.to, q.from), "这会造成循环等待，请改用留言或先回答问题。")
		end
		-- Preserve space for a reply to every outstanding question.
		check(#board.letters + pending + (if q.question then 2 else 1) <= LETTER_LIMIT,
			"项目邮箱已满，剩余空间保留给待答问题。")
		append(board, q.from, q.to, q.text, q.question)
	elseif op == "read" or op == "reply" or op == "sending" or op == "sent" or op == "recover" then
		local m = board.letters[q.n]
		check(t and m and m.id == q.n, "找不到任务或消息。")
		if op == "read" or op == "reply" then
			check(m.to == t.id, "只有接收任务能阅读或回复这条消息。")
			if op == "reply" then
				check(not m.answered, "这条消息已有回复。")
				check(m.question or #board.letters + pending < LETTER_LIMIT, "邮箱剩余空间保留给待答问题。")
				append(board, t.id, m.from, q.text, false, m.id)
				m.answered = true
			end
			m.read = true
			-- Reading consumes the message and hides its delivery controls.
			-- Release an interrupted reservation even when the sender's
			-- window died. A late receipt still has to match the attempt.
			if m.delivery == "sending" then m.delivery = "uncertain" end
		elseif op == "sending" then
			check(m.from == t.id and not m.read and not m.answered and not m.delivery, "请勿重复投递已处理或已投递的消息。")
			local target = tasks[m.to].target
			check(tasks[m.to].phase ~= "starting", "目标正在派工，请稍后核对绑定。")
			check(target and (not origin or target.window == origin), "请在绑定的目标窗口中投递消息。")
			if q.target then
				check(q.target.window == target.window and q.target.pane == target.pane, "绑定已改变，请重新确认。")
			end
			freeTarget(board, m.to)
			m.delivery, m.attempt, m.owner = "sending", board.rev + 1, origin
		else
			local late = op == "sent" and m.read and m.delivery == "uncertain" and m.attempt
			check(m.from == t.id and (m.delivery == "sending" or late), "没有待确认的投递。")
			if op == "recover" then
				m.delivery = "uncertain"
			else
				check(q.attempt == m.attempt and m.owner == origin, "投递记录已变化。")
				local status = q.delivery
				check(status == "accepted" or status == "queued" or status == "uncertain" or status == "refused", "未知的投递状态。")
				m.delivery = if status == "refused" then nil else status
			end
			m.attempt, m.owner = nil, nil
		end
	else
		check(t, "找不到任务。")
		if op == "claim" or op == "attach" then
			check(t.status == "ready" and not t.dir, "任务尚未就绪，或已派工。")
			check(absolute(q.dir) and commit(q.base), "工作树路径或基准提交无效。")
			for _, other in ipairs(board.tasks) do
				check(other.dir ~= q.dir, "该目录已由其他任务使用。")
				check(not q.external or other.external ~= q.external, "该分支已接入其他任务。")
			end
			freeTarget(board, t.id)
			if op == "attach" then
				-- Existing checkouts belong to the user or another plugin. This
				-- operation never launches a process or creates a managed tree.
				local branch = clean(q.external, 1024, "工作树分支名无效。")
				check(branch == q.external and not branch:find("%s"), "工作树分支名无效。")
				local binding = if q.target then targetOf(q.target, origin) else t.target
				check(not binding or binding.cwd == q.dir, "已绑定其他目录，请先解除会话绑定。")
				t.phase, t.dir, t.base, t.external, t.target = "working", q.dir, q.base, branch, binding
			else
				check(not t.target, "已绑定会话，请先解除绑定或接入现有工作树。")
				t.phase, t.dir, t.base, t.claim, t.owner = "starting", q.dir, q.base, board.rev + 1, origin
			end
		elseif op == "detach" then
			check(t.external and t.dir, "只可解除外部工作树的关联。")
			freeTarget(board, t.id)
			invalidate(board, t.id)
			t.phase, t.dir, t.base, t.external, t.target = "ready", nil, nil, nil, nil
		elseif op == "unbind" then
			check(t.target and t.phase ~= "starting", "未绑定会话或正在派工。")
			freeTarget(board, t.id)
			t.target = nil
		elseif op == "started" then
			check(t.phase == "starting" and t.claim == q.claim and t.owner == origin
				and q.dir == t.dir and q.base == t.base, "派工记录已变化，请核对工作树和会话。")
			local binding = if q.target then targetOf(q.target, origin) else nil
			check(not binding or binding.cwd == t.dir, "新会话的工作目录与任务工作树不符。")
			t.target = binding
			t.phase, t.claim, t.owner = "working", nil, nil
		elseif op == "reset" then
			check(t.phase == "starting", "仅能解除未完成的派工预留。")
			t.phase, t.claim, t.owner, t.dir, t.base = "ready", nil, nil, nil, nil
		elseif op == "bind" then
			check(t.phase ~= "starting", "请等待派工完成后再绑定。")
			freeTarget(board, t.id)
			local binding = targetOf(q.target, origin)
			check(not t.dir or binding.cwd == t.dir, "请绑定工作目录为这个任务工作树的会话。")
			t.target = binding
		elseif op == "check" then
			check(t.status == "working" or t.status == "failed" or t.status == "verified", "任务当前不能验证，请检查前置条件和待答问题。")
			check(commit(q.head) and type(q.passed) == "boolean", "验证记录无效。")
			t.phase, t.head = if q.passed then "verified" else "failed", q.head
		elseif op == "accept" then
			check(t.status == "verified" and t.head == q.head, "只能验收已经通过验证的同一提交。")
			t.phase = "accepted"
		elseif op == "reopen" then
			check(t.phase == "verified" or t.phase == "failed" or t.phase == "accepted", "只能重新打开已验证的任务。")
			invalidate(board, t.id)
		else
			error("不支持的任务操作。", 0)
		end
	end
end

local function handle(ev)
	local q = ev.data
	check(type(q) == "table" and absolute(q.project), "请在本地 Git 项目中打开任务中心。")
	local key = "board:" .. q.project
	local ok, board = pcall(tern.kv.get, key)
	check(ok, "读取任务库失败，请检查插件数据目录。")
	if board == nil then
		board = {rev=0, tasks={}, letters={}, demo=false}
	end
	check(integer(board.rev) and type(board.tasks) == "table" and type(board.letters) == "table",
		"任务库格式无效，请检查插件数据。")
	local tasks, waiting, pending = snapshot(board)
	if q.op ~= "load" then
		mutate(board, q, ev.window, tasks, waiting, pending)
		if q.op ~= "demo" then board.demo = false end
		board.rev += 1
		snapshot(board)
		check(pcall(tern.kv.set, key, board), "保存任务失败，请检查磁盘权限和空间。")
	end
	return {ok=true, board=board}
end

tern.on("message", function(ev)
	local ok, result = pcall(handle, ev)
	if ok then return result end
	return {ok=false, error=if type(result) == "string" then result else "无法更新任务，请刷新后重试。"}
end)
