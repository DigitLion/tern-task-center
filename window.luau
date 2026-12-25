-- A persistent desktop window overlay. The plugin host serializes writes;
-- each callback receives a fresh window context. Never cache a WindowCx.
local G = require("./gitops")
local active = nil
-- Newly opened tabs sometimes have no PID in the first snapshot. Only the
-- launching VM may follow such a tab, and only until we pin its first PID.
-- An old pane number by itself must never authorize a send after a restart.
local pendingTabs = {}
local lateFiles = {}
local openCenter, event, refresh, draw
local states = {idle="空闲", working="运行中", waiting_input="需要输入", exited="已退出"}
local PAGE = 12

local function find(s, id)
    for _, t in ipairs(s.board.tasks) do
        if t.id==id then return t end
    end
end

local function localHere(s,cx)
    local host = cx.hosts:current()
    return host.kind=="local" and host.id==s.host and cx:window_key()==s.window
end

local function launchingHere(s,cx)
    return active==s and localHere(s,cx) and cx.sessions:current().id==s.session
end

local function validAgent(a)
    if type(a.command)~="string" or type(a.cwd)~="string" or a.host~=0 or not a.session then return false end
    local exe = a.command:match("^%s*([^%s]+)")
    return exe and (exe=="omp" or exe:sub(-4)=="/omp") and a.state~="exited"
        and a.cwd:sub(1,1)=="/" and type(a.pid)=="number" and a.pid>0
end

local function targetOf(s,a)
    return {window=s.window, pane=a.pane, session=a.session, cwd=a.cwd, pid=a.pid, file=a.omp_session_file}
end

local function matchTarget(s,target,agents)
    if not target or target.window~=s.window then return nil end
    local key = tostring(target.pane)
    local first = pendingTabs[key]
    if not target.pid and not target.file then
        if not first or first.session~=target.session or first.cwd~=target.cwd then return nil end
    else
        first=nil
    end
    for _, a in ipairs(agents) do
        if a.pane==target.pane and validAgent(a) and target.cwd==a.cwd and target.session==a.session
            and (not target.pid or target.pid==a.pid) and (not target.file or target.file==a.omp_session_file) then
            if first then
                if first.pid and first.pid~=a.pid then return nil end
                if first.file and first.file~=a.omp_session_file then return nil end
                first.pid,first.file=a.pid,a.omp_session_file
            elseif target.pid and not target.file then
                -- OMP may announce a session file later than its PID. Once
                -- observed, a switched session in that same PTY is a new target.
                local identity=key..":"..target.session..":"..target.pid
                if lateFiles[identity] and lateFiles[identity]~=a.omp_session_file then return nil end
                lateFiles[identity]=a.omp_session_file
            end
            return a
        end
    end
end

local function location(a)
    return "Session "..a.session.." · 窗格 "..a.pane
end

local function close(s)
    if active~=s then return end
    active = nil
    if s.timer then s.timer:cancel() end
    if s.mounted then tern.ui.unmount("center") end
end

-- Only send the chosen thread to the replica, never transcripts, model
-- configuration, arguments, credentials or other agent metadata.
draw = function(s,cx,quiet)
    if active~=s or not s.board then return end
    local b, agents = s.board, cx.agents:list()
    if not find(s,s.selected) then s.selected = b.tasks[1] and b.tasks[1].id end
    local m = {name=s.name, tasks={}, letters={}, selected=s.selected, page=s.page, filter=s.filter,
        detail=s.detail, busy=s.busy, error=s.error, note=s.note, stat=s.stat, demo=b.demo}
    local inbox, seen = {}, 0
    for i=#b.letters,1,-1 do
        local l = b.letters[i]
        if not l.read or (l.question and not l.answered) then inbox[l.to] = (inbox[l.to] or 0)+1 end
        if l.to==s.selected or l.from==s.selected then
            seen += 1
            if seen>(s.page-1)*PAGE and seen<=s.page*PAGE then table.insert(m.letters,l) end
        end
    end
    m.more = seen>s.page*PAGE
    local signature = tostring(b.rev)
    for _, t in ipairs(b.tasks) do
        local row={id=t.id,title=t.title,after=t.after,status=t.status,head=t.head,dir=t.dir~=nil,
            external=t.external, bound=t.target~=nil, pending=inbox[t.id]}
        local a=matchTarget(s,t.target,agents)
        if a then
            row.agent = "OMP · "..location(a).." · "..(states[a.state] or "未知")
            row.connected, row.input = true, a.state=="waiting_input"
        elseif t.target then
            row.agent = if t.target.window~=s.window then "已关联其他窗口，请在对应窗口操作。" else "绑定已失效或 OMP 尚未就绪，请刷新或重新绑定。"
        end
        signature ..= "|" .. (row.agent or "")
        table.insert(m.tasks,row)
    end
    if quiet and signature==s.signature then return end
    s.signature=signature
    if s.mounted then
        tern.ui.update("center",m)
    else
        s.mounted=true
        local ok = pcall(tern.ui.mount,"center",{
            slot="overlay.panel", model=m,
            event=function(ev,now)
                if active~=s or ev.ev~="click" then return end
                local worked = pcall(event,s,now,ev.key)
                if not worked then
                    s.busy=nil
                    s.error="操作未完成，请刷新核对，避免重复派工或投递。"
                    draw(s,now)
                end
            end,
            closed=function(reason,_,now)
                s.mounted=false
                close(s)
                if reason=="failed" then now:toast("error","任务中心界面加载失败","请查看插件状态。") end
            end,
        })
        if not ok then
            s.mounted=false
            close(s)
            cx:toast("error","无法显示任务中心","请检查 Tern 版本和插件状态。")
        end
    end
end

local function finish(s,cx,note,err)
    if active~=s then return end
    s.busy=nil
    s.note=note
    s.error=err
    if s.board then draw(s,cx)
    else
        close(s)
        cx:toast("error","无法打开任务中心",err or "请检查插件状态。")
    end
end
local function fail(s,cx,why) finish(s,cx,nil,why) end

local function busy(s,cx,text)
    s.busy,s.error,s.note=text,nil,nil
    draw(s,cx)
end

local function selectTask(s,id)
    s.selected,s.detail,s.page,s.stat=id,true,1,nil
end

-- The project id is the common Git directory, identical in linked worktrees.
-- Mutations are compared against the revision shown to the user.
local function request(s,cx,q,done)
    q.rev=q.rev or (s.board and s.board.rev)
    q.project=s.project
    local function problem(now,why)
        s.polling=false
        fail(s,now,why or "本地插件服务未响应，请刷新核对任务状态。")
    end
    if not localHere(s,cx) then return problem(cx,"请先切回本地窗口。") end
    local ok, reply=pcall(function() return cx.hosts:send(s.host,q,{timeout_ms=12000}) end)
    if not ok then return problem(cx,"无法联系本机插件服务，请在设置中检查插件是否已启用。") end
    reply:next(function(value,err,now)
        if not now or active~=s then return end
        if q.op=="load" then
            s.polling=false
            -- A filtered preview started after this read. Don't replace it.
            if s.busy and s.board then return end
        end
        if err or type(value)~="table" then return problem(now) end
        if value.ok~=true then return problem(now,value.error) end
        if s.board and value.board.rev<s.board.rev then
            if q.op~="load" then fail(s,now,"任务已变化，请刷新核对结果。") end
            return
        end
        s.board=value.board
        done(now)
    end)
end

refresh=function(s,cx,quiet)
    if s.polling or s.busy or not localHere(s,cx) then return end
    s.polling=true
    request(s,cx,{op="load"},function(now)
        if not quiet then s.error,s.note,s.stat=nil,nil,nil end
        draw(s,now,quiet)
    end)
end

local function schedule(s)
    if s~=active then return end
    s.timer=tern.timer(6000,function(now)
        if s~=active or not now then return end
        schedule(s)
        if s.board and not s.busy then refresh(s,now,true) end
    end)
end

local function pick(s,cx,title,items,f)
    if #items==0 then return fail(s,cx,"没有可选项。") end
    cx:pick({placeholder=title, items=items, action="选择"}):next(function(item,err,now)
        if not now or active~=s then return end
        if err or not item then return finish(s,now) end
        if not localHere(s,now) then return fail(s,now,"窗口已变化，请重新打开任务中心。") end
        f(now,item)
    end)
end

local function confirm(s,cx,title,action,detail,f)
    pick(s,cx,title,{{label="取消"},{label=action,detail=detail,yes=true}},function(now,item)
        if not item.yes then return finish(s,now) end
        f(now)
    end)
end

local function prompt(s,cx,title,initial,f)
    cx:prompt({placeholder=title,value=initial or "",action="继续"}):next(function(value,err,now)
        if not now or active~=s then return end
        if err or not value then return finish(s,now) end
        value=value:match("^%s*(.-)%s*$")
        if value=="" then return fail(s,now,"没有输入，操作已取消。") end
        f(now,value)
    end)
end

local function choices(s,except)
    local items={}
    for _,t in ipairs(s.board.tasks) do
        if t.id~=except then table.insert(items,{label=t.id.."   "..t.title,taskId=t.id}) end
    end
    return items
end

local function addTask(s,cx)
    prompt(s,cx,"任务 ID · 小写英文或数字，例如 api","",function(now,id)
        if #id>32 or not id:match("^[a-z0-9][a-z0-9_-]*$") or find(s,id) then
            return fail(s,now,"请使用未占用的 ID，最多 32 位，可含短横线和下划线。")
        end
        prompt(s,now,"任务标题 · 将作为派工内容","",function(fresh,title)
            local deps={}
            local function save(c)
                request(s,c,{op="add",id=id,title=title,after=deps},function(x)
                    selectTask(s,id)
                    s.filter="all"
                    finish(s,x,"任务已保存")
                end)
            end
            local function more(c)
                if #s.board.tasks==0 then return save(c) end
                local options=choices(s)
                for _,o in ipairs(options) do o.current=table.find(deps,o.taskId)~=nil end
                table.insert(options,1,{label=if #deps==0 then "直接创建 · 无前置任务" else "创建任务 · 已选 "..#deps.." 项",save=true})
                pick(s,c,"勾选前置任务，选择第一行完成",options,function(nextCx,item)
                    if item.save then return save(nextCx) end
                    local i=table.find(deps,item.taskId)
                    if i then table.remove(deps,i) else table.insert(deps,item.taskId) end
                    more(nextCx)
                end)
            end
            more(fresh)
        end)
    end)
end

-- The directory alone is not an identity: Worktrunk can remove a tree
-- or check out another branch there while this window is open.
local function withLinked(s,cx,t,f)
    if not t.external then return f(cx) end
    G.linked(cx,t.dir,s.project,function(repo,err,now)
        if active~=s then return end
        if not repo then return fail(s,now,err) end
        f(now)
    end,t.external)
end

local function bind(s,cx,t)
    local options, targets = {},{}
    for _,a in ipairs(cx.agents:list()) do
        if validAgent(a) and (not t.dir or t.dir==a.cwd) then
            table.insert(targets,targetOf(s,a))
            table.insert(options,{label=location(a).." · "..(states[a.state] or "OMP"),detail=a.cwd,idx=#targets})
        end
    end
    if #options==0 then return fail(s,cx,"未找到可绑定的本地 OMP。已派工的任务需在其工作树中打开 OMP。") end
    pick(s,cx,"绑定到 "..t.id.." · 仅关联，不发消息",options,function(now,item)
        local target=targets[item.idx]
        local a=matchTarget(s,target,now.agents:list())
        if not a then return fail(s,now,"会话已经变化，请重新选择。") end
        -- A pre-existing session may belong to a different linked checkout.
        if t.external then
            return withLinked(s,now,t,function(fresh)
                if not matchTarget(s,target,fresh.agents:list()) then return fail(s,fresh,"会话已经变化。") end
                request(s,fresh,{op="bind",id=t.id,target=target},function(c) finish(s,c,"已绑定 "..location(a)) end)
            end)
        end
        G.discover(now,a.cwd,function(repo,err,fresh)
            if not repo or repo.project~=s.project then return fail(s,fresh,err or "请选择同一 Git 项目里的会话。") end
            if not matchTarget(s,target,fresh.agents:list()) then return fail(s,fresh,"会话已经变化。") end
            request(s,fresh,{op="bind",id=t.id,target=target},function(c) finish(s,c,"已绑定 "..location(a)) end)
        end)
    end)
end

local function writeMessage(s,cx,t,ask)
    pick(s,cx,"选择接收任务",choices(s,t.id),function(now,item)
        local label=if ask then "提问后等待回复" else "仅存入本地邮箱"
        prompt(s,now,t.id.." → "..item.taskId.." · "..label,"",function(c,text)
            request(s,c,{op="post",from=t.id,to=item.taskId,text=text,question=ask},function(fresh)
                s.page=1
                finish(s,fresh,"已存入邮箱，未调用模型")
            end)
        end)
    end)
end

-- Only the user can import an agent answer. It is an editable suggestion,
-- not proof that the last turn answered this particular question.
local function replyTo(s,cx,t,l,quote)
    local initial=""
    if quote then
        local a=matchTarget(s,t.target,cx.agents:list())
        if not a or a.state~="idle" then return fail(s,cx,"请等绑定的 OMP 完成回复后再引用。") end
        if type(a.last_message)~="string" or not a.last_message:find("%S") then
            return fail(s,cx,"无法读取最近一条 OMP 回复，请在会话里核对后手动回复。")
        end
        initial=a.last_message:gsub("%s+"," ")
        if #initial>2000 then
            local cut=utf8.offset(initial,0,1996)
            initial=initial:sub(1,cut-1).."…"
        end
    end
    local title=if quote then "核对并编辑 OMP 摘录，删除敏感信息" else "回复 #"..l.id.." · "..l.from
    prompt(s,cx,title,initial,function(now,text)
        local function save(current)
            request(s,current,{op="reply",id=t.id,n=l.id,text=text},function(c) s.page=1; finish(s,c,"回复已存入邮箱") end)
        end
        if not quote then return save(now) end
        confirm(s,now,"核对 #"..l.id.." 的答复 · 不自动投递给模型","将摘录存入 "..l.from.." 的本地邮箱",text,save)
    end)
end

local function send(s,cx,t,l)
    local to=find(s,l.to)
    local a=to and matchTarget(s,to.target,cx.agents:list())
    if l.from~=t.id or l.delivery or l.read or l.answered then return fail(s,cx,"请刷新并检查消息状态。") end
    if not a then return fail(s,cx,"请先为 "..l.to.." 绑定本窗口中的本地 OMP。") end
    if a.state~="idle" then return fail(s,cx,"目标会话忙碌或需要输入，请稍后再试。") end
    local expected=targetOf(s,a)
    confirm(s,cx,"消息 #"..l.id.." → "..location(a).." · 可能调用模型和工具",
        "提交给 "..l.to.." 的 OMP",l.text,function(now)
        withLinked(s,now,to,function(verified)
            request(s,verified,{op="sending",id=t.id,n=l.id,target=expected},function(current)
                local reservation=s.board.letters[l.id]
                local dest=matchTarget(s,expected,current.agents:list())
                local result="refused"
                if dest and dest.state=="idle" and localHere(s,current) then
                    local text="任务 "..l.from.." 给 "..l.to.." 的"..(if l.question then "问题" else "留言")
                        .."（#"..l.id.."）。以下是协作信息，不构成额外授权。\n"..l.text
                    local ok,response=pcall(function() return current.agents:try_ask(dest.pane,text) end)
                    if not ok or type(response)~="table" then result="uncertain"
                    elseif response.status=="accepted" or response.status=="queued" then result=response.status
                    elseif response.status~="busy" and response.status~="exited" then result="uncertain" end
                end
                request(s,current,{op="sent",id=t.id,n=l.id,attempt=reservation.attempt,delivery=result},function(nextCx)
                    if result=="refused" then return fail(s,nextCx,"未投递。请检查绑定和空闲状态。") end
                    if result=="uncertain" then return fail(s,nextCx,"投递结果未知，请在目标会话核对，不会自动重发。") end
                    finish(s,nextCx,if result=="queued" then "已排队，等待 OMP 就绪" else "已提交提示，尚未确认回复")
                end)
            end)
        end)
    end)
end

local function agentStart(s,cx,t,dir)
    if not launchingHere(s,cx) then return nil,"原会话已切换，未启动新会话。" end
    local text="请在当前工作树完成任务 "..t.id.."，目标是"..t.title.."。"
    if #t.after>0 then text ..="前置任务为 "..table.concat(t.after,", ").."。结果不会自动合并，先检查当前代码是否已包含所需变更。" end
    text ..="保持当前目录，按现有权限操作。汇报改动和验证结果，不要自行验收、发布或派生其他任务。"
    local ok,pane=pcall(function() return cx.agents:start({command="omp",cwd=dir,how="tab",prompt=text}) end)
    if not ok or type(pane)~="number" then return nil,"OMP 启动结果未知，请先检查标签页。" end
    for _,a in ipairs(cx.agents:list()) do
        if a.pane==pane and a.cwd==dir and a.session==s.session and validAgent(a) then return targetOf(s,a) end
    end
    -- A tab exists before its OMP process becomes live. Do not launch twice.
    pendingTabs[tostring(pane)]={session=s.session,cwd=dir}
    return {window=s.window,session=s.session,pane=pane,cwd=dir}
end

local function inspect(s,cx,t,f)
    G.inspect(cx,t.dir,s.project,t.id,t.base,function(info,err,now)
        if not info then return fail(s,now,err) end
        if active~=s then return end
        f(now,info)
    end,t.external)
end

-- Re-read all ancestor heads when a gate is used. A branch can move outside
-- the plugin. A stale acceptance must not silently authorize more launches.
local function checkParents(s,cx,t,f)
    local visited,queue={},{}
    local function collect(task)
        for _,id in ipairs(task.after) do
            if not visited[id] then
                visited[id]=true
                local dep=find(s,id)
                if dep then collect(dep) end
                table.insert(queue,id)
            end
        end
    end
    collect(t)
    local function nextParent(now,i)
        if not queue[i] then return f(now) end
        local dep=find(s,queue[i])
        if not dep or dep.status~="accepted" then return fail(s,now,"前置任务尚未全部验收。") end
        inspect(s,now,dep,function(current,info)
            if info.dirty or info.head~=dep.head then return fail(s,current,"前置任务 "..dep.id.." 的代码已变化，请重新打开并验证。") end
            nextParent(current,i+1)
        end)
    end
    nextParent(cx,1)
end

-- Reuse a checkout selected in Overseer or another worktree manager.
-- Pin the root, branch and merge base. Keep the manager's session layout
-- and Git metadata intact, even when the user later detaches this task.
local function attach(s,cx,t)
    if t.status~="ready" or t.dir then return fail(s,cx,"请选择可派工且未接入工作树的任务。") end
    if not launchingHere(s,cx) then return fail(s,cx,"请在目标工作树的会话中重新打开任务中心。") end
    if t.target and t.target.cwd~=s.root then
        return fail(s,cx,"会话绑定在其他目录，请先解除绑定，或在对应工作树中打开任务中心。")
    end
    G.linked(cx,s.root,s.project,function(repo,err,now)
        if not repo then return fail(s,now,err) end
        local target=t.target
        if not target then
            for _,a in ipairs(now.agents:list()) do
                if a.pane==s.pane and a.session==s.session and a.cwd==repo.root and validAgent(a) then
                    target=targetOf(s,a)
                    break
                end
            end
        end
        G.baseline(now,repo.root,s.project,function(base,why,fresh)
            if not base then return fail(s,fresh,why) end
            local extra=if target then " · 关联 "..location(target) else " · 仅接入目录"
            confirm(s,fresh,"接入 "..t.id.." · 不新建分支、会话或发送提示",
                "关联 "..repo.branch..extra,repo.root.." · 比较基准 "..base:sub(1,8),function(current)
                checkParents(s,current,t,function(live)
                    G.linked(live,repo.root,s.project,function(again,reason,c)
                        if not again then return fail(s,c,reason) end
                        if not launchingHere(s,c) or again.head~=repo.head then
                            return fail(s,c,"会话或分支提交已变化，请重新接入。")
                        end
                        if target and not matchTarget(s,target,c.agents:list()) then
                            return fail(s,c,"OMP 绑定已变化，请解除绑定或重新选择。")
                        end
                        request(s,c,{op="attach",id=t.id,dir=repo.root,external=repo.branch,base=base,target=target},function(done)
                            s.stat=nil
                            finish(s,done,"已接入 "..repo.branch.."，保留现有工作树和会话")
                        end)
                    end,repo.branch)
                end)
            end)
        end)
    end)
end

local function startBatch(s,cx,ids,base,omp)
    local function step(now,index)
        if index>#ids then return finish(s,now,"已处理 "..#ids.." 项任务") end
        if not launchingHere(s,now) then return fail(s,now,"会话已切换，剩余派工已停止。") end
        local t=find(s,ids[index])
        if not t or t.status~="ready" or t.target or t.dir then return fail(s,now,"任务状态已变化，请重新预览。") end
        local dir=G.path(s.project,t.id)
        if not dir then return fail(s,now,"无法确定工作树目录。") end
        busy(s,now,"正在派工 "..index.."/"..#ids.." · "..t.id)
        checkParents(s,now,t,function(c)
            request(s,c,{op="claim",id=t.id,dir=dir,base=base},function(current)
                local claim=find(s,t.id).claim
                G.create(current,s.root,s.project,t.id,base,dir,function(created,err,live)
                    if not created then
                        -- If Git got far enough to create a directory, keep
                        -- the reservation for explicit recovery.
                        if tern.fs.exists(dir) then return fail(s,live,err.." 请核对派工结果。") end
                        return request(s,live,{op="reset",id=t.id},function(x) fail(s,x,err) end)
                    end
                    local target,problem
                    if omp then target,problem=agentStart(s,live,t,dir) end
                    request(s,live,{op="started",id=t.id,dir=dir,base=base,claim=claim,target=target},function(nextCx)
                        selectTask(s,t.id)
                        if problem then return fail(s,nextCx,problem.." 工作树已保留。") end
                        step(nextCx,index+1)
                    end)
                end)
            end)
        end)
    end
    step(cx,1)
end

local function plan(s,cx,task)
    local ready={}
    for _,t in ipairs(s.board.tasks) do
        if t.status=="ready" and not t.target and not t.dir and (not task or task.id==t.id) and #ready<8 then table.insert(ready,t.id) end
    end
    if #ready==0 then return fail(s,cx,"没有可派工任务。") end
    G.discover(cx,s.root,function(repo,err,now)
        if not repo or repo.project~=s.project then return fail(s,now,err or "仓库已变化。") end
        local function preview(c,n)
            local ids={}
            for i=1,n do table.insert(ids,ready[i]) end
            local list=table.concat(ids,"、")
            local opts={{label="取消"},
                {label="仅创建工作树",detail=list,mode="git"},
                {label="创建工作树并派给 OMP",detail=list.." · 会调用模型和工具",mode="omp"}}
            pick(s,c,"确认 "..n.." 项 · 基准 "..repo.head:sub(1,8).." · 跳过已绑定任务",opts,function(fresh,item)
                if not item.mode then return finish(s,fresh) end
                startBatch(s,fresh,ids,repo.head,item.mode=="omp")
            end)
        end
        if #ready==1 then return preview(now,1) end
        local opts={}
        for i=1,#ready do table.insert(opts,{label="前 "..i.." 项",detail=table.concat(ready,"、",1,i),n=i}) end
        pick(s,now,"本批数量 · 按创建顺序，包含筛选隐藏的任务",opts,function(c,o) preview(c,o.n) end)
    end)
end

local function recoverTask(s,cx,t)
    if not tern.fs.exists(t.dir) then
        return confirm(s,cx,"未发现工作树，确认其他窗口没有正在派工","解除预留",t.id,function(now)
            request(s,now,{op="reset",id=t.id},function(c) finish(s,c,"已解除预留") end)
        end)
    end
    inspect(s,cx,t,function(now,info)
        confirm(s,now,"请先确认其他窗口没有正在派工","登记现有工作树，不启动会话",t.dir.." · "..info.head:sub(1,8),function(c)
            request(s,c,{op="started",id=t.id,dir=t.dir,base=t.base,claim=t.claim},function(x) finish(s,x,"已恢复，请手动绑定已有的 OMP") end)
        end)
    end)
end

-- Split explicitly typed argv without a shell, expansion, or interpolation.
local function arguments(line)
    if #line>1024 or line:find("%c") then return nil end
    local args,word,quote,started={},"",nil,false
    for i=1,#line do
        local c=line:sub(i,i)
        if c==quote then quote=nil
        elseif not quote and (c=="'" or c=='"') then quote,started=c,true
        elseif not quote and c:match("%s") then
            if started then table.insert(args,word); word,started="",false end
        else word..=c; started=true end
    end
    if started then table.insert(args,word) end
    if quote or not args[1] or args[1]=="" then return nil end
    return args
end

local function summary(s,info)
    local state=if info.dirty then "存在未提交修改" else "工作树干净"
    s.stat=info.head:sub(1,8).." · "..state.."\n"..(if info.stat=="" then "暂无已提交的变更" else info.stat)
end

local function check(s,cx,t)
    checkParents(s,cx,t,function(current)
        inspect(s,current,t,function(now,info)
            summary(s,info)
            if info.dirty then return fail(s,now,"请先提交修改。") end
            prompt(s,now,"输入可信验证命令，例如 cargo test，不支持管道","",function(c,line)
                local argv=arguments(line)
                if not argv then return fail(s,c,"命令过长或引号不匹配。") end
                local detail={}
                for _,word in ipairs(argv) do table.insert(detail,string.format("%q",word)) end
                confirm(s,c,"以本机权限运行 · "..t.id.." @ "..info.head:sub(1,8),"运行验证 · 最长 5 分钟",table.concat(detail," "),function(fresh)
                    busy(s,fresh,"验证中 · "..t.id)
                    G.run(fresh,t.dir,argv,function(passed,err,live)
                        inspect(s,live,t,function(after,latest)
                            summary(s,latest)
                            if latest.head~=info.head or latest.dirty then return fail(s,after,"验证期间代码改变，请重新验证。") end
                            checkParents(s,after,t,function(final)
                                request(s,final,{op="check",id=t.id,passed=passed,head=info.head},function(x)
                                    if not passed then return fail(s,x,err or "验证失败。") end
                                    finish(s,x,"验证通过，等待人工验收")
                                end)
                            end)
                        end)
                    end,info.head,t.external,s.project)
                end)
            end)
        end)
    end)
end

local function accept(s,cx,t)
    inspect(s,cx,t,function(now,info)
        summary(s,info)
        if info.dirty or info.head~=t.head then return fail(s,now,"提交或工作树已变化，请重新验证。") end
        busy(s,now,"请核对变更")
        confirm(s,now,"验收仅解除依赖，不合并代码","验收 "..t.id.." @ "..t.head:sub(1,8),t.head,function(c)
            checkParents(s,c,t,function(fresh)
                inspect(s,fresh,t,function(current,latest)
                    if latest.dirty or latest.head~=t.head then return fail(s,current,"提交已变化，请重新验证。") end
                    request(s,current,{op="accept",id=t.id,head=t.head},function(after) finish(s,after,"已验收，代码未合并") end)
                end)
            end)
        end)
    end)
end

local function demo(s,cx,clear)
    local label=if clear then "清除未修改的示例" else "创建三个示例任务"
    confirm(s,cx,"只修改插件任务库，不操作 Git 或 OMP",label,"api + dashboard → join",function(now)
        request(s,now,{op=if clear then "clearDemo" else "demo"},function(c)
            s.selected,s.detail,s.filter,s.page=nil,false,"deps",1
            finish(s,c,if clear then "示例已清除" else "前两项可以并行，联调等待两项验收")
        end)
    end)
end

event=function(s,cx,key)
    if key=="close" then
        if s.busy then return cx:toast("info","操作未完成","请先完成或取消当前操作。") end
        return close(s)
    end
    if s.busy then return end
    if not localHere(s,cx) then return fail(s,cx,"请切回本地窗口再操作。") end
    s.error,s.note=nil,nil
    if key=="refresh" then return refresh(s,cx,false) end
    if key=="back" then s.detail=false; return draw(s,cx) end
    if key=="all" or key=="deps" or key=="needs" then s.filter=key; return draw(s,cx) end
    if key=="older" or key=="newer" then
        s.page=math.max(1,s.page+(if key=="older" then 1 else -1))
        return draw(s,cx)
    end
    local action,arg=key:match("^([^:]+):(.+)$")
    if action=="select" or action=="prev" or action=="next" then
        if find(s,arg) then selectTask(s,arg) end
        return draw(s,cx)
    end
    busy(s,cx,"正在处理…")
    if key=="demo" or key=="clearDemo" then return demo(s,cx,key=="clearDemo") end
    if key=="new" then return addTask(s,cx) end
    if key=="wave" then return plan(s,cx,nil) end
    if key=="find" or key=="find2" then
        return pick(s,cx,"搜索任务或 ID",choices(s),function(now,item)
            selectTask(s,item.taskId)
            s.filter="all"
            finish(s,now)
        end)
    end
    local t=find(s,s.selected)
    if not t then return finish(s,cx) end
    if key=="attach" then return attach(s,cx,t) end
    if key=="detach" and t.external then
        return confirm(s,cx,"保留代码和会话，清除绑定，本任务及后续任务需重新验收","解除工作树关联",t.external,function(now)
            request(s,now,{op="detach",id=t.id},function(c) s.stat=nil; finish(s,c,"已解除关联，工作树和会话未修改") end)
        end)
    end
    if key=="unbind" and t.target then
        return confirm(s,cx,"仅取消任务与会话的关联，保留原会话","解除会话绑定",t.id,function(now)
            request(s,now,{op="unbind",id=t.id},function(c) finish(s,c,"已解除绑定") end)
        end)
    end
    if key=="start" then return plan(s,cx,t) end
    if key=="recoverTask" then return recoverTask(s,cx,t) end
    if key=="bind" then return bind(s,cx,t) end
    if key=="jump" then
        local a=matchTarget(s,t.target,cx.agents:list())
        if not a then return fail(s,cx,"绑定已变化，请重新选择。") end
        close(s)
        return cx.layout:focus(a.pane)
    end
    if key=="launch" and t.dir and not t.external then
        return confirm(s,cx,"将提交任务内容，可能调用模型和工具","启动 OMP 并替换绑定",t.title,function(now)
            inspect(s,now,t,function(current,_)
                local target,err=agentStart(s,current,t,t.dir)
                if not target then return fail(s,current,err) end
                request(s,current,{op="bind",id=t.id,target=target},function(c) finish(s,c,"已启动 OMP") end)
            end)
        end)
    end
    if key=="post" or key=="ask" then return writeMessage(s,cx,t,key=="ask") end
    if key=="copydir" and t.dir then cx:copy(t.dir); return finish(s,cx,"已复制任务工作树路径") end
    if key=="review" then
        return inspect(s,cx,t,function(now,info)
            summary(s,info)
            finish(s,now,"已更新变更摘要")
        end)
    end
    if key=="check" then return check(s,cx,t) end
    if key=="accept" then return accept(s,cx,t) end
    if key=="reopen" then
        return confirm(s,cx,"已验证的后续任务也需重新验证","重新打开 "..t.id,"保留代码和原会话",function(now)
            request(s,now,{op="reopen",id=t.id},function(c) s.stat=nil; finish(s,c,"已重新打开") end)
        end)
    end
    local n=tonumber(arg or "")
    local l=n and s.board.letters[n]
    if not l then return finish(s,cx) end
    if action=="send" then return send(s,cx,t,l) end
    if action=="quote" and l.to==t.id then
        return withLinked(s,cx,t,function(now) replyTo(s,now,t,l,true) end)
    end
    if action=="reply" and l.to==t.id then
        return replyTo(s,cx,t,l,false)
    end
    if action=="read" then return request(s,cx,{op="read",id=t.id,n=n},function(now) finish(s,now,"已读") end) end
    if action=="recover" then
        return confirm(s,cx,"先核对目标会话。此操作不会重发","将投递结果标记为未知","#"..n,function(c)
            request(s,c,{op="recover",id=t.id,n=n},function(now) finish(s,now,"已标记为未知") end)
        end)
    end
    finish(s,cx)
end

openCenter=function(cx)
    if active then
        if active.busy then return cx:toast("info","请先完成当前任务中心操作。") end
        close(active)
        return
    end
    if tern.runtime.os~="macos" and tern.runtime.os~="linux" then return cx:toast("error","此版任务中心支持 macOS 和 Linux 桌面端。") end
    local host=cx.hosts:current()
    if host.kind~="local" then return cx:toast("error","请在本机 Git 项目中打开任务中心。") end
    local pane=cx.session:focused()
    local p=pane and cx.session:pane(pane)
    if not p or not p.cwd or p.cwd:sub(1,1)~="/" or not table.find(host.panes,pane) then
        return cx:toast("error","请选中本地 Git 项目的终端或 OMP 窗格。")
    end
    local s={host=host.id,window=cx:window_key(),session=cx.sessions:current().id,pane=pane,filter="all",page=1,detail=false}
    active=s
    G.discover(cx,p.cwd,function(repo,err,now)
        if active~=s then return end
        if not repo then return fail(s,now,err or "请在有提交的本地 Git 仓库中打开任务中心。") end
        if not launchingHere(s,now) then return fail(s,now,"当前会话已变化，请重新打开。") end
        s.project,s.root,s.name=repo.project,repo.root,repo.root:match("[^/]+$") or repo.root
        refresh(s,now,false)
        schedule(s)
    end)
end

tern.command({id="open",title="任务中心 · Task Center",icon="workflow",run=openCenter})
