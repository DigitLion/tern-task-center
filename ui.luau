-- Pure Tern UI. All I/O and agent calls stay in the window and host entries.
local status = {
    ready="可派工", starting="派工中", working="进行中", waiting="等待回复",
    blocked="前置未验收", verified="待验收", accepted="已验收", failed="验证失败",
}
local tone = {ready="ok", verified="wait", waiting="wait", failed="error", accepted="ok"}
local receipts = {sending="投递待核对", uncertain="结果未知", queued="已排队", accepted="已提交"}
local mounted = false

local function phaseLabel(t)
    if t.status=="ready" and t.bound then return "已绑定" end
    return status[t.status]
end

local function draw(ui, m)
    if mounted then ui.remove("center") end
    mounted = true
    local count = 0
    local function node(parent, class, text, tag, id)
        count += 1
        local k = id or ("el" .. count)
        ui.el(k, parent, tag or "div")
        if class then ui.classes(k, class) end
        if text then ui.text(k, text) end
        return k
    end
    local function button(parent, id, text, style)
        local k = node(parent, style, text, "button", id)
        if not m.busy or id == "close" then ui.bind(k, "click") end
        return k
    end
    local function gap(parent) node(parent, "spacer") end
    local function action(parent, id, text, on)
        return button(parent, id, text, if on then "chosen" else "plain")
    end
    local tasks, current = m.tasks, nil
    local levels, needs, incoming = {}, {}, {}
    local ready, done, attention = 0, 0, 0
    for _, t in ipairs(tasks) do
        if t.id == m.selected then current = t end
        if t.status == "ready" and not t.bound and not t.dir then ready += 1 end
        if t.status == "accepted" then done += 1 end
        local level = 1
        for _, dep in ipairs(t.after) do level = math.max(level,(levels[dep] or 0)+1) end
        levels[t.id] = level
        needs[t.id] = t.status == "verified" or t.status == "failed" or t.status == "starting" or t.input
        incoming[t.id] = t.pending or 0
        if incoming[t.id] > 0 then needs[t.id] = true end
        if needs[t.id] then attention += 1 end
    end
    local root = node("", "tc", nil, "div", "center")
    local head = node(root, "head")
    if m.detail then button(head, "back", "返回", "back plain") end
    node(head, "name", "任务中心")
    node(head, "project cut", m.name)
    gap(head)
    button(head, "new", "新任务", "plain")
    if ready > 0 then button(head, "wave", "批量派工", "primary") end
    button(head, "refresh", "刷新", "plain")
    button(head, "close", "关闭", "plain")
    local body = node(root, if not current then "body empty-state" elseif m.detail then "body detail" else "body list")
    local left = node(body, "left")
    local controls = node(left, "actions")
    action(controls, "all", "全部 "..#tasks, m.filter=="all")
    action(controls, "needs", "待处理 "..attention, m.filter=="needs")
    action(controls, "deps", "依赖", m.filter=="deps")
    button(controls, "find", "查找", "plain")
    local entries = node(left, "entries")
    local sorted = {}
    for i, t in ipairs(tasks) do
        if m.filter ~= "needs" or needs[t.id] then table.insert(sorted, i) end
    end
    if m.filter=="deps" then
        table.sort(sorted, function(a,b)
            local x,y = levels[tasks[a].id], levels[tasks[b].id]
            if x~=y then return x<y end
            return a<b
        end)
    end
    local level = 0
    for _, i in ipairs(sorted) do
        local t = tasks[i]
        if m.filter=="deps" and levels[t.id]~=level then
            level = levels[t.id]
            node(entries, "meta", "第 "..level.." 层")
        end
        local row = button(entries, "select:"..t.id, nil, if t==current then "card chosen" else "card plain")
        node(row, "cut", t.title)
        local line = node(row, "line")
        node(line, "small cut", t.id)
        gap(line)
        if incoming[t.id]>0 then node(line, "counter", "待办 "..incoming[t.id]) end
        node(line, if t.input then "wait" else tone[t.status] or "small", if t.input then "需要输入" else phaseLabel(t))
        if m.filter=="deps" and #t.after>0 then node(row, "small cut", "依赖  "..table.concat(t.after, " + ")) end
    end
    if #sorted==0 then node(entries, "meta", if #tasks==0 then "暂无任务" else "没有待处理任务") end

    local right = node(body, "right")
    if not current then
        local empty = node(right, "empty")
        node(empty, "heading", "先拆出两项能并行的工作")
        node(empty, "text", "例如，建立接口和看板任务，再创建一项依赖两者的联调任务。前两项都验收后，联调才能派工。")
        button(empty, "demo", "创建三个示例任务", "primary")
        node(empty, "note", "只写入本地任务库。不会启动 OMP，也不会修改 Git。")
    else
        local t = current
        local line = node(right, "line")
        node(line, tone[t.status] or "small", phaseLabel(t))
        node(line, "small", t.id)
        if t.head then node(line,"small",string.sub(t.head,1,8)) end
        gap(line)
        button(line,"find2","切换任务","plain")
        node(right,"heading",t.title)
        if t.external then
            node(right,"note","已接入工作树  ·  "..t.external.."\n请在 Overseer 或原工作树管理工具中维护目录和会话。")
        end
        if #t.after>0 then
            local deps = node(right,"line")
            node(deps,"small","前置")
            for _, dep in ipairs(t.after) do button(deps,"prev:"..dep,dep) end
        end
        local successors = nil
        for _, other in ipairs(tasks) do
            if table.find(other.after,t.id) then
                if not successors then
                    successors = node(right,"line")
                    node(successors,"small","后续")
                end
                button(successors,"next:"..other.id,other.id)
            end
        end
        local actions = node(right, "buttons")
        if t.status=="ready" then
            if not t.bound then button(actions,"start","启动任务","primary") end
            button(actions,"attach","接入当前工作树")
        end
        if t.status=="starting" then button(actions,"recoverTask","核对派工结果") end
        if t.connected then button(actions,"jump","进入会话") end
        if t.dir and not t.external and not t.connected and t.status~="starting" and t.status~="blocked" then
            button(actions,"launch","打开 OMP")
        end
        if t.status~="starting" then button(actions,"bind","绑定现有 OMP","plain") end
        if t.bound and t.status~="starting" then button(actions,"unbind","解除会话绑定","plain") end
        if t.status=="ready" then
            node(right,"note",if t.bound then "已绑定会话，批量派工会跳过本任务。要验证已有分支，请在对应工作树中接入。"
                else "已有 Overseer 分支？在对应终端或 OMP 中打开任务中心，选择「接入当前工作树」。")
        end
        if t.agent then node(right,"note",t.agent) end
        if t.dir then
            local check = node(right,"buttons")
            button(check,"review","变更摘要")
            if t.status=="working" or t.status=="failed" or t.status=="verified" then button(check,"check","运行验证") end
            if t.status=="verified" then button(check,"accept","验收提交","primary") end
            if t.status=="verified" or t.status=="accepted" then button(check,"reopen","重新打开","plain") end
            button(check,"copydir","复制目录","plain")
            if t.external then button(check,"detach","解除工作树关联","plain") end
            if m.stat then node(right,"stat",m.stat) end
        end
        local label = node(right,"line")
        node(label,"strong","任务邮箱")
        gap(label)
        if #tasks>1 then
            button(label,"post","留言")
            button(label,"ask","提问并等待")
        end
        if #m.letters==0 then
            node(right,"note","提问会让发起任务等待回复。消息默认只存本机，投递给 OMP 需单独确认。")
        end
        for _, l in ipairs(m.letters) do
            local letter = node(right, "letter")
            local meta = node(letter, "line")
            node(meta, "strong", l.from.." → "..l.to)
            if l.question and not l.answered then node(meta,"wait","待答") end
            if l.replyTo then node(meta,"small","回复 #"..l.replyTo) end
            gap(meta)
            local receipt = if l.answered then "已回复" elseif l.read then "已读" else receipts[l.delivery] or (if l.to==t.id then "未读" else "在邮箱")
            node(meta,"small","#"..l.id.."  "..receipt)
            node(letter,"text",l.text)
            if l.to==t.id and not l.answered then
                local ops = node(letter,"buttons")
                button(ops,"reply:"..l.id,"回复")
                if t.connected then button(ops,"quote:"..l.id,"引用 OMP 回复…") end
                if not l.read then button(ops,"read:"..l.id,"标为已读","plain") end
            elseif l.from==t.id and not l.read and not l.answered then
                if not l.delivery then button(node(letter,"buttons"),"send:"..l.id,"投递到会话…")
                elseif l.delivery=="sending" then button(node(letter,"buttons"),"recover:"..l.id,"核对投递状态") end
            end
        end
        if m.page>1 or m.more then
            local pages = node(right,"line")
            if m.page>1 then button(pages,"newer","较新消息") end
            if m.more then button(pages,"older","更早消息") end
        end
    end
    local footer = node(root,"foot")
    if m.demo then button(footer, "clearDemo", "清除示例", "plain") end
    node(footer,"small","已验收 "..done.."/"..#tasks.."    可派工 "..ready)
    gap(footer)
    node(footer, if m.error then "error" else "small", m.error or m.busy or m.note or "仅限本机")
end

return {
    mount = function(ui, m) mounted = false; draw(ui, m) end,
    update = draw,
}
