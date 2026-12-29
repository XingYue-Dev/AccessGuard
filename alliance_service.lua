-- 每次操作都检查当前生效的 FiveM ACE 权限。
function AccessGuardAceRole(src)
    local cfg = Config.Admin or {}
    if cfg.useServerOwner and IsPlayerAceAllowed(src, 'AccessGuard.serverowner') then return 'owner' end
    if cfg.useServerAdmin and IsPlayerAceAllowed(src, 'AccessGuard.serveradmin') then return 'admin' end
end

-- 联盟查询结果与本服名单分开保存，命中后按准入规则处理。
function CreateAccessGuardAlliance(h)
    local C, api = Config.Alliance or {}, AllianceApi
    local db, pending, trim = h.db, h.pending, h.trim
    local service, last, onlineReviews, writes = {}, {}, {}, {}
    local function needsWhitelist(lic,ids)
        return Config.Whitelist.enabled == true and not h.whitelisted(lic,ids)
    end
    -- 已确认的联盟封禁只按 banMode 处理，与本服白名单资格无关。
    local reviewOnHit = C.banMode == 'review'
    if not reviewOnHit and C.banMode ~= 'block' then
        print('[AccessGuard] banMode 未配置或无效，按 block 模式拦截联盟封禁。')
    end
    local function authUnavailable()
        return api.unavailable()
    end
    local function countLimit(value,fallback)
        value=tonumber(value)
        if not value or value~=value then value=fallback end
        return math.max(1,math.floor(value))
    end
    -- 拦截记录条数上限，独立于秒数钳制，不再被限制在 86400。
    local maxIntercepts=countLimit((Config.Storage or {}).maxInterceptRecords,2000)
    local authMessage='服务器联盟授权尚未就绪，请联系管理组或稍后重连。'
    local function countCheck(lic,result)
        if result.status=='error' then h.metric('error',lic) end
    end
    local function listed(kind,lic,ids)
        local resolve=kind=='whitelist' and h.whitelisted or h.blacklisted
        return resolve and resolve(lic,ids) or db[kind][lic]
    end
    -- 仅本次放行的决定保存在内存中，断开连接后失效。
    local sessions, allowed, checking = {}, {}, {}
    -- 用封禁记录的关键字段识别同一次裁决。
    -- 每个字段带长度，避免原因或链接中的分隔符干扰比较。
    local function fingerprint(result)
        local parts={}
        for _,field in ipairs({'ban_id','banId','id','identifier','reason','evidence','updatedAt','updated_at'}) do
            local value=result and result[field]
            value=(type(value)=='string' or type(value)=='number') and tostring(value) or ''
            parts[#parts+1]=#value..':'..value
        end
        return table.concat(parts,'|')
    end
    local function seconds(value,fallback,minimum)
        value=tonumber(value)
        if not value or value~=value then value=fallback end
        return math.max(minimum or 1,math.min(86400,value))
    end
    local function startSession(sid,lic)
        sessions[sid]={license=lic}
        return sessions[sid]
    end
    local function session(sid,lic)
        local s=sessions[sid]
        if s and s.license==lic then return s end
        return startSession(sid,lic)
    end
    function service.joined(sid,lic,oldId)
        local s=startSession(tonumber(sid),lic)
        if allowed[lic] and allowed[lic].src==tonumber(oldId) then s.allowed=allowed[lic].fingerprint end
        allowed[lic]=nil
    end
    local batch = { running=false, total=0, done=0, banned=0, errors=0 }
    local function permission(src, kind, group, license)
        local rule = (Config.Admin.permissions or {})[kind] or {}
        local role = AccessGuardAceRole(src)
        if role == 'owner' or (role == 'admin' and (kind == 'submit' or kind == 'unban')) then return true end
        if type(rule.ace)=='string' and IsPlayerAceAllowed(src, rule.ace) then return true end
        group = group or h.group(src)
        for _,v in ipairs(rule.groups or {}) do if group == v then return true end end
        local lic = license or h.ids(src).license
        for _,v in ipairs(rule.licenses or {}) do if lic == v then return true end end
        return false
    end
    local function online(src, lic)
        if not src or not GetPlayerName(src) then return false end
        local sid = tonumber(src) or src
        local s = sessions[sid]
        if s then return s.license == lic end
        local current = h.ids(src).license
        if current then sessions[sid] = { license = current } end
        return current == lic
    end
    local function safeId(s)
        return type(s)=='string' and #s <= 100 and (s:match('^license:%x+$') or s:match('^license2:%x+$') or s:match('^steam:%x+$'))
    end
    function service.busy(lic)
        return checking[lic]~=nil or (pending[lic] and pending[lic].checking) or false
    end
    local function reviewOf(lic)
        local e = pending[lic]
        if e and e.review then return e end
        local r = onlineReviews[lic]
        if r and online(r.src, lic) then return r end
    end
    local function decide(lic, text, by, actor, fault)
        local row = not fault and db.intercepts[lic] or nil
        if row then
            row.decision, row.decidedBy, row.decidedAt = text, by or '系统', os.time()
            h.dirty('intercepts')
        end
        h.audit('alliance_decision', by, actor, row and row.name or h.name(lic), lic, text)
    end
    local function notifyAdmins(name,fault)
        local message = fault and '联盟暂时无法确认，需人工复核' or '命中联盟封禁，需人工裁决'
        for _,sid in ipairs(GetPlayers()) do
            local id = tonumber(sid)
            if id and h.admin(id) then
                TriggerClientEvent('AccessGuard:notify',id,('%s %s，请打开 /%s → 待裁决。'):format(name,message,Config.Admin.command))
            end
        end
    end
    local function record(e, result, review)
        local lic, now = e.license, os.time()
        h.metric('intercept',lic)
        local previous = db.intercepts[lic]
        if not previous then
            local oldest, count = nil, 0
            for key,v in pairs(db.intercepts) do
                count = count + 1
                if not oldest or v.lastAt < db.intercepts[oldest].lastAt then oldest = key end
            end
            if count >= maxIntercepts and oldest then db.intercepts[oldest] = nil end
        end
        local decision = review and '待管理员裁决' or '本次连接已拦截'
        db.intercepts[lic] = {
            license=lic, name=e.name, identifier=result.identifier or lic, reason=result.reason,
            evidence=result.evidence, firstAt=previous and previous.firstAt or now, lastAt=now,
            count=(previous and previous.count or 0)+1, decision=decision,
        }
        h.dirty('intercepts')
        h.audit('alliance_hit','系统','',e.name,lic,decision .. '：' .. (result.reason or '未提供原因'))
        if review then notifyAdmins(e.name) end
    end
    function service.abandon(e, reason)
        if e.review then decide(e.license, reason .. '，未自动封禁',nil,nil,e.fault) end
    end
    function service.cleanup(now)
        for lic,v in pairs(allowed) do if now>=v.expires then allowed[lic]=nil end end
        for lic,e in pairs(onlineReviews) do
            if not online(e.src,lic) then
                onlineReviews[lic] = nil
                service.abandon(e,'玩家离线')
            end
        end
        for lic,item in pairs(last) do
            if not pending[lic] and not onlineReviews[lic] and now-(item.checkedAt or 0)>3600 then last[lic]=nil end
        end
    end
    AddEventHandler('playerDropped',function()
        local sid=tonumber(source)
        local s=sessions[sid]
        if not s then return end
        sessions[sid]=nil
        local r=onlineReviews[s.license]
        if r and r.src==sid then
            onlineReviews[s.license]=nil
            service.abandon(r,'玩家离线')
        end
    end)
    function service.current(lic, id)
        local e = pending[lic] or reviewOf(lic)
        return e and not service.busy(lic) and not e.blocked and e.applicationId == id
    end
    function service.localBan(lic, name, actor)
        local e=reviewOf(lic)
        if e then decide(lic,'加入本服黑名单',name,actor,e.fault) end
        onlineReviews[lic] = nil
    end
    function service.state(lic, inGame)
        if db.exemptions[lic] then return {status='exempt'} end
        if service.busy(lic) then return {status='checking'} end
        local e = pending[lic] or onlineReviews[lic]
        if inGame and not e and not last[lic] then
            if not lic or lic=='' then return {status='error',reason='无可用许可证码'} end
            if authUnavailable() then return {status='error',reason=authMessage} end
            if not listed('blacklist',lic) then
                return {status='queued'}
            end
        end
        return (e and e.alliance) or last[lic] or {status='unchecked'}
    end
    function service.summary(src)
        local s = {}
        for k,v in pairs(api.status()) do s[k]=v end
        local group,license=h.group(src),h.ids(src).license
        s.owner = permission(src,'owner',group,license)
        s.canSubmit = s.owner or permission(src,'submit',group,license)
        s.canUnban = s.owner or permission(src,'unban',group,license)
        local reviews={}
        for _,list in ipairs({pending,onlineReviews}) do
            for _,e in pairs(list) do
                if e.review then reviews[#reviews+1]=e.applicationId..':'..(e.alliance.checkedAt or 0) end
            end
        end
        table.sort(reviews)
        s.reviewCount, s.reviewKey = #reviews, table.concat(reviews,',')
        s.batch = batch
        return s
    end
    local function rows(map,field)
        local list = {}
        for _,v in pairs(map) do list[#list+1]=v end
        table.sort(list,function(a,b) return a[field]>b[field] end)
        return list
    end
    local function localSnapshot(src,view)
        local review={}
        for _,list in ipairs({pending,onlineReviews}) do
            for lic,e in pairs(list) do
                if e.review and (not e.online or online(e.src,lic)) then
                    review[#review+1]={license=lic,name=e.name,applicationId=e.applicationId,
                        online=e.online or false,fault=e.fault or false,alliance=e.alliance,ts=e.ts}
                end
            end
        end
        table.sort(review,function(a,b) return a.ts<b.ts end)
        local summary=service.summary(src)
        return {review=review,intercepts=(not view or view=='intercepts') and rows(db.intercepts,'lastAt') or {},
            exemptions=summary.owner and (not view or view=='exemptions') and rows(db.exemptions,'at') or {},alliance=summary}
    end

    local function banCard(result, review, fault)
        local reason = tostring(result.reason or '联盟未提供原因'):gsub('[%c%[%]<>*_`]',' ')
        local title=review and '联盟记录待复核' or '联盟封禁通知'
        local message=review and '检测到联盟封禁记录。请保持连接，等待管理组复核。' or '本次连接已被拦截。如有异议，请联系管理组或前往联盟平台申诉。'
        if fault then
            title='等待人工核查'
            message='暂时无法获取联盟记录，这不代表你已被封禁。请保持连接，等待管理组核查。'
            reason='联盟服务暂时不可用'
        end
        local card = {type='AdaptiveCard',version='1.2',body={
            {type='TextBlock',weight='Bolder',size='Large',color=fault and 'Warning' or 'Attention',wrap=true,text=title},
            {type='TextBlock',color='Light',wrap=true,text=message},
            {type='TextBlock',color='Light',wrap=true,text='原因：' .. reason},
        },actions={{type='Action.OpenUrl',title='联盟平台',url='https://lianban.fivemzh.cn/'}}}
        local kook=(Config.Server or {}).kookUrl
        if kook and kook:match('^https://') then
            table.insert(card.actions,{type='Action.OpenUrl',title='KOOK',url=kook})
        end
        return card
    end
    local function hold(e,result,review,fault)
        local lic = e.license
        e.fault = fault or false
        e.review, e.blocked, e.checking, e.alliance = review, not review, false, result
        e.applicationId = h.allocateId()
        e.ts = os.time()
        local token = e.applicationId
        local function stillCurrent() return pending[lic]==e and e.applicationId==token end
        SetTimeout(seconds(review and C.reviewTimeout or C.banCardDuration,review and 300 or 30)*1000, function()
            if not stillCurrent() then return end
            if review then service.abandon(e,'裁决超时') end
            h.finish(lic,review and '本次复核超时，请联系管理组后重连。' or '存在联盟封禁记录，无法连接。请联系管理组或前往联盟平台申诉。')
        end)
        if fault then notifyAdmins(e.name,true) else record(e,result,review) end
        SetTimeout(300,function()
            if not stillCurrent() then return end
            local ok = pcall(function() e.deferrals.presentCard(banCard(result,review,fault),function() end) end)
            if not ok and stillCurrent() then
                service.abandon(e,'通知发送失败')
                h.finish(lic,'联盟核查提示无法加载，请联系管理组。')
            end
        end)
    end
    -- 联盟复核放行后仍需检查本服白名单，不自动授予过白资格。
    local function resumeLocal(e)
        if pending[e.license]~=e then return end
        if authUnavailable() then h.finish(e.license,authMessage);return end
        if needsWhitelist(e.license,e.ids) then h.resume(e) else h.finish(e.license) end
    end
    local function faultPolicy(e,result)
        local lic=e.license
        local hardFailure=result.authFailed or authUnavailable()
        local mode=hardFailure and 'auth' or C.failureMode or 'smart'
        local outcomes={auth='授权未就绪，拒绝连接',strict='严格模式拒绝连接',permissive='宽松模式，继续本服规则'}
        h.audit('alliance_error','系统','',e.name,lic,(outcomes[mode] or '转人工复核')..'：'..(result.reason or '未知错误'))
        if hardFailure then h.finish(lic,authMessage)
        elseif mode=='strict' then h.finish(lic,'暂时无法验证联盟记录，请稍后重新连接。')
        elseif mode=='permissive' then return true
        elseif not e.review then hold(e,result,true,true)
        else e.alliance=result end
        return false
    end
    -- 等待联盟响应时核对连接，防止迟到的结果影响重连后的玩家。
    function service.admit(e)
        local lic = e.license
        allowed[lic]=nil
        if onlineReviews[lic] then
            service.abandon(onlineReviews[lic],'玩家重新连接')
            onlineReviews[lic] = nil
        end
        if authUnavailable() then
            h.metric('error',lic)
            h.finish(lic,authMessage)
            return false
        end
        if db.exemptions[lic] then return true end
        e.deferrals.update('正在核查联盟记录...')
        local result
        api.check(e.ids,false,function(value) result=value end)
        Wait(0)
        local deadline=os.time()+math.ceil(seconds(C.timeout,5000,1000)/1000)+2
        while not result and pending[lic]==e and os.time()<deadline do Wait(50) end
        if pending[lic]~=e then return false end
        result=result or {status='error',reason='联盟核查超时',checkedAt=os.time()}
        if not GetPlayerName(e.src) and not h.ids(e.src).license then
            pending[lic]=nil
            return false
        end
        countCheck(lic,result)
        if authUnavailable() or result.authFailed then h.finish(lic,authMessage);return false end
        if db.exemptions[lic] then return true end
        e.alliance,last[lic] = result,result
        if result.status=='banned' then
            hold(e,result,reviewOnHit)
            return false
        end
        if result.status=='error' then
            return faultPolicy(e,result)
        end
        return true
    end

    -- 复查只处理发起时的连接；查询离线档案不会自动封禁玩家。
    local function recheck(lic,ids,sid,cb)
        local e = pending[lic]
        local token = e and e.applicationId
        local s = sid and session(sid,lic)
        local originalReview=onlineReviews[lic]
        if service.busy(lic) or (e and e.blocked) then return cb(service.state(lic)) end
        local request={}
        checking[lic]=request
        if e then e.checking=true end
        api.check(ids,true,function(result)
            -- 只有持有当前复查锁的请求才能释放它，避免影响新的连接。
            if checking[lic]~=request then
                return cb({status='error',reason='检测已被更新的请求替换',checkedAt=os.time()})
            end
            checking[lic]=nil
            if e and pending[lic]==e and e.applicationId==token then e.checking=false end
            if pending[lic]~=e or (e and e.applicationId~=token) or (sid and (sessions[sid]~=s or not online(sid,lic)))
                or (originalReview and onlineReviews[lic]~=originalReview) then
                return cb({status='error',reason='玩家连接已变化，结果已忽略',checkedAt=os.time()})
            end
            countCheck(lic,result)
            last[lic]=result
            if db.exemptions[lic] or listed('blacklist',lic,ids) then return cb(result) end
            local r = reviewOf(lic)
            if result.status=='banned' then
                if r then
                    if not r.fault and fingerprint(r.alliance)==fingerprint(result) then
                        r.alliance=result
                    elseif e then
                        hold(e,result,reviewOnHit)
                    else
                        r.alliance=result
                        r.applicationId=h.allocateId()
                        r.ts=os.time()
                        record(r,result,true)
                    end
                elseif e then
                    hold(e,result,reviewOnHit)
                elseif sid and s.allowed~=fingerprint(result) then
                    local item={src=sid,name=GetPlayerName(sid),license=lic,online=true,review=true,
                        applicationId=h.allocateId(),alliance=result,ts=os.time()}
                    onlineReviews[lic]=item
                    record(item,result,true)
                end
            elseif r and result.status=='clear' then
                decide(lic,'复查未命中，解除待裁决',nil,nil,r.fault)
                onlineReviews[lic]=nil
                if e then e.alliance=result; resumeLocal(e) end
            elseif e and result.status=='error' then
                -- 已命中封禁的玩家复查失败时，保留待裁决状态。
                if result.authFailed or authUnavailable() then h.finish(lic,authMessage)
                elseif not r or r.fault then
                    if faultPolicy(e,result) then e.alliance=result end
                end
            elseif e and not r then e.alliance=result end
            if s and result.status=='clear' then s.allowed=nil end
            cb(result)
        end)
    end
    -- 自动复查缺失或过期的结果，每次启动间隔至少 250 毫秒，最多同时检查两人。
    -- 进服、批量和手动查询共用请求队列；面板定时刷新只读本地状态。
    local function enabledOnline()
        return not authUnavailable()
    end
    local function due(lic,now)
        if not lic or pending[lic] or db.exemptions[lic] or listed('blacklist',lic) or checking[lic] then return false end
        local v=last[lic]
        if not v or not v.checkedAt then return true end
        local seconds=v.status=='error' and (tonumber(C.onlineRetry) or 60) or (tonumber(C.onlineInterval) or 300)
        return now-v.checkedAt>=math.max(10,seconds)
    end
    CreateThread(function()
        local active=0
        while true do
            Wait(3000)
            if enabledOnline() and not batch.running then
                local seen={}
                for _,raw in ipairs(GetPlayers()) do
                    local sid=tonumber(raw)
                    seen[sid]=true
                    if not batch.running and enabledOnline() then
                        local s=sessions[sid]
                        local ids
                        local lic=s and s.license
                        if not lic then
                            ids=h.ids(sid)
                            lic=ids.license
                            if lic then session(sid,lic) end
                        end
                        if due(lic,os.time()) and online(sid,lic) then
                            active=active+1
                            recheck(lic,ids or h.ids(sid),sid,function() active=active-1 end)
                            repeat Wait(250) until active<2
                        end
                    end
                end
                for sid in pairs(sessions) do
                    if not seen[sid] and not GetPlayerName(sid) then sessions[sid]=nil end
                end
            end
        end
    end)
    local function startBatch(by,actor,respond,fail)
        if batch.running then return fail('已有复查任务在运行') end
        local players={}
        for _,raw in ipairs(GetPlayers()) do
            local sid=tonumber(raw)
            players[#players+1]={sid=sid,license=h.ids(sid).license}
        end
        batch={running=true,total=#players,done=0,banned=0,errors=0}
        local task=batch
        local function advance()
            local target=players[task.done+1]
            local sid=target and target.sid
            if not sid then
                task.running=false
                h.audit('alliance_batch',by,actor,'','','在线复查完成：'..task.done..' 人，命中 '..task.banned..'，异常 '..task.errors)
                return
            end
            local ids=h.ids(sid)
            local function finished(result)
                task.done=task.done+1
                if result.status=='banned' then task.banned=task.banned+1 end
                if result.status=='error' then task.errors=task.errors+1 end
                SetTimeout(250,advance)
            end
            if not ids.license or ids.license~=target.license then finished({status='error'}) else recheck(ids.license,ids,sid,finished) end
        end
        respond({message='已启动在线玩家复查'})
        advance()
    end
    function service.validateSubmit(src,id,p)
        if not (permission(src,'owner') or permission(src,'submit')) then return '没有提交联盟封禁的权限' end
        if not safeId(id) then return '请提供有效的 license:、license2: 或 steam: 标识符' end
        if trim(p.reason)=='' or #p.reason>2048 then return '请填写有效封禁原因' end
        if not trim(p.evidence):match('^https://[%w.-]+[^%s%c]*$') or #p.evidence>2048 then return '请填写 HTTPS 证据链接' end
        if writes[id] then return '该申请正在提交，请勿重复操作' end
    end
    local function writeRequest(key,action,p,by,actor,respond,fail,localDone)
        if writes[key] then return fail('该申请正在提交') end
        writes[key]=true
        local prefix=localDone and '已在本服封禁；' or ''
        api.request(action,p,function(ok,result)
            writes[key]=nil
            local msg=prefix..(ok and '联盟申请已提交，等待审核' or ('联盟申请未确认：'..tostring(result)))
            h.audit('alliance_'..action,by,actor,'',key,msg..'；原因：'..p.reason)
            if localDone then
                respond({message=msg,localBanned=true,allianceSubmitted=ok})
            elseif ok then respond({message=msg}) else fail(msg) end
        end)
    end
    function service.submit(id,p,by,actor,respond,fail,localDone)
        writeRequest(id,'submit_ban',{identifier=id,reason=trim(p.reason),evidence=trim(p.evidence)},by,actor,respond,fail,localDone)
    end
    function service.handle(src,action,p,by,actor,respond,fail)
        local lic=h.normalize(p.license)
        if action=='alliance_local' then return respond(localSnapshot(src,p.view)) end
        if action=='alliance_allow' then
            local e=reviewOf(lic)
            if service.busy(lic) then return fail('联盟复查尚未完成，请稍后处理') end
            if not e or e.applicationId~=p.applicationId or listed('blacklist',lic,e.ids) then return fail('裁决已失效或存在本服封禁') end
            if authUnavailable() then return fail(authMessage) end
            local needsLocal=not e.online and needsWhitelist(lic,e.ids)
            decide(lic,'仅本次联盟核查放行',by,actor,e.fault)
            if e.online then
                session(e.src,lic).allowed=fingerprint(e.alliance)
                onlineReviews[lic]=nil
            else
                if not e.fault then
                    allowed[lic]={src=tonumber(e.src),fingerprint=fingerprint(e.alliance),expires=os.time()+600}
                end
                resumeLocal(e)
            end
            return respond({message=needsLocal and '本次联查已放行，仍需白名单审核' or '本次放行，下次进服仍核查'})
        end
        if action=='alliance_deny' then
            local e=reviewOf(lic)
            if not e or e.online or e.applicationId~=p.applicationId or service.busy(lic) then return fail('裁决已失效、复查中或玩家已在线') end
            decide(lic,'拒绝本次连接，未加入本服黑名单',by,actor,e.fault)
            h.finish(lic,'本次联盟复核未通过，请联系服务器管理组。')
            return respond({message='已拒绝本次连接，未加入本服黑名单'})
        end
        if action=='alliance_exempt' or action=='alliance_unexempt' then
            if not permission(src,'owner') then return fail('仅服主可管理联盟豁免') end
            if #lic>100 or not lic:match('^license:%x+$') then return fail('需要有效的主许可证码') end
            if action=='alliance_unexempt' then
                if not db.exemptions[lic] then return fail('不在豁免名单中') end
                db.exemptions[lic]=nil
                last[lic]=nil
                decide(lic,'撤销联盟豁免',by,actor)
            else
                if listed('blacklist',lic) then return fail('本服黑名单优先，请先解除本服封禁') end
                local note=trim(p.note)
                if #note>1024 then return fail('备注过长') end
                db.exemptions[lic]={license=lic,name=h.name(lic),note=note,by=by,at=os.time()}
                decide(lic,'服主豁免联盟封禁：'..note,by,actor)
                onlineReviews[lic]=nil
                local e=pending[lic]
                if e and (e.blocked or e.review) then
                    resumeLocal(e)
                end
            end
            h.dirty('exemptions')
            return respond({message='联盟豁免已更新；本服名单仍独立生效'})
        end
        if not api.configured() then return fail('尚未配置联盟密钥') end
        if action=='alliance_batch' then return startBatch(by,actor,respond,fail) end
        if action=='alliance_check' then
            local id=trim(p.identifier)
            if id~='' then
                if not safeId(id) then return fail('仅支持 license:、license2: 或 steam: 标识符') end
                return api.check({[id:match('^([^:]+)')]=id},true,function(result)
                    countCheck(id,result)
                    respond(result)
                end)
            end
            if not safeId(lic) or not lic:match('^license:') then return fail('需要有效的主许可证码') end
            local e=pending[lic]
            if e then return recheck(lic,e.ids,nil,respond) end
            for _,sid in ipairs(GetPlayers()) do
                local ids=h.ids(tonumber(sid))
                if ids.license==lic then return recheck(lic,ids,tonumber(sid),respond) end
            end
            return recheck(lic,db.players[lic] or {license=lic},nil,respond)
        elseif action=='alliance_submit_ban' then
            local id=trim(p.identifier)
            local err=service.validateSubmit(src,id,p)
            if err then return fail(err) end
            return service.submit(id,p,by,actor,respond,fail,false)
        elseif action=='alliance_request_unban' then
            if not (permission(src,'owner') or permission(src,'unban')) then return fail('没有申请联盟解封的权限') end
            local id=tonumber(p.ban_id)
            if not id or id<=0 or id%1~=0 or trim(p.reason)=='' then return fail('需要有效的封禁编号和理由') end
            return writeRequest('ban:'..id,'request_unban',{ban_id=id,reason=trim(p.reason)},by,actor,respond,fail,false)
        end
        local op=action:sub(10)
        if op=='stats' or op=='list_bans' or op=='my_bans' or op=='my_unban_requests' then
            return api.request(op,{},function(ok,value)
                if not ok then return fail(value) end
                if op=='stats' then respond({message='联盟统计已更新',total_bans=value.total_bans}) else respond(value) end
            end)
        end
        fail('未知联盟操作')
    end
    return service
end
