-- 仅在服务端访问联盟接口。日志不得包含密钥、完整请求地址、请求体或原始响应。
AllianceApi = {}
local A, C = AllianceApi, Config.Alliance or {}
local base = 'https://lianban.fivemzh.cn/api/'
-- 实际生效的超时范围限制在 1000–10000 毫秒之间。
local timeout = math.max(1000, math.min(10000, tonumber(C.timeout) or 5000))
local maxActive, maxQueue = 6, 48
local queue, active, pumping, wakeScheduled = {}, 0, false, false
local health = { available=false, auth='pending', lastCheck=0, lastSuccess=0, lastStats=0 }
local statusCache
local statsInterval = math.max(30,math.min(86400,tonumber(C.statsInterval) or 300))
local authEpoch = 0
local missingKey = '未配置联盟 API Key，请检查服务端 config.lua'
local invalidKey = '联盟认证失败，请检查服务端 API Key 或平台权限'
local failures, retryAt = 0, 0
local cache, pending, generation, cacheSize = {}, {}, 0, 0
local lists = { list_bans = 'bans', my_bans = 'bans', my_unban_requests = 'requests' }
local writes = { submit_ban = true, request_unban = true }
local kinds = C.identifiers or { 'license', 'license2', 'steam' }
local allowed = {}
for _, kind in ipairs(kinds) do allowed[kind] = true end

local function key()
    if type(C.apiKey) ~= 'string' then return '' end
    return C.apiKey:match('^%s*(.-)%s*$')
end
function A.configured() return key() ~= '' end
-- 返回缓存的整理状态；请求队列、健康状态或缓存变化时清空缓存。
function A.status()
    if statusCache then return statusCache end
    local configured = A.configured()
    statusCache = { configured=configured, available=configured and health.available,
        auth=configured and health.auth or 'missing', lastSuccess=health.lastSuccess,
        lastStats=health.lastStats, cacheSize=cacheSize, total_bans=health.total_bans,
        lastError=not configured and missingKey or health.lastError, lastCheck=health.lastCheck,
        inFlight=active, queued=#queue, retryAt=retryAt > os.time() and retryAt or nil }
    return statusCache
end
-- 联盟是否尚未完成认证（未配置密钥、密钥缺失或认证失败）。
function A.unavailable()
    return not A.configured() or health.auth=='missing' or health.auth=='invalid'
end
function A.invalidate()
    cache, pending, generation, cacheSize = {}, {}, generation+1, 0
    statusCache = nil
end
local function copy(t)
    local out={}
    for k,v in pairs(t) do out[k]=v end
    return out
end
local function encode(s)
    return (s:gsub('[^%w%-_%.~]',function(c) return ('%%%02X'):format(c:byte()) end))
end
local function validId(id)
    if type(id) ~= 'string' or #id > 100 then return false end
    local kind, value=id:match('^([%w_]+):(%x+)$')
    if not kind or not allowed[kind] then return false end
    if kind=='license' or kind=='license2' or kind=='steam' then return true end
    return (kind=='fivem' or kind=='discord' or kind=='xbl' or kind=='live') and value:match('^%d+$') ~= nil
end
local function validText(s,limit)
    return type(s)=='string' and #s<=limit and s:find('%S') and not s:find('%z')
end
local function scalar(secret,v,limit)
    if type(v)=='number' then
        if v~=v or v==math.huge or v==-math.huge then return nil end
        return v
    end
    if validText(v,limit or 4096) and not v:find(secret,1,true) then return v end
end
local function field(secret,limit,...)
    for i=1,select('#',...) do
        local v=scalar(secret,select(i,...),limit)
        if v~=nil then return v end
    end
end
local function object(v) return type(v)=='table' and v or {} end
local function evidence(secret,row)
    local nested=object(row.evidence)
    local url=field(secret,2048,type(row.evidence)=='string' and row.evidence or nil,
        row.evidence_url,row.evidenceUrl,nested.url)
    return type(url)=='string' and url:match('^https?://[^%s%c]+$') or nil
end
local function writeBody(action,p,secret)
    if not validText(p.reason,2048) then return nil,'请填写理由（最多 2048 字节）' end
    local body={api_key=secret,reason=p.reason}
    if action=='submit_ban' then
        if not validId(p.identifier) then return nil,'不支持的联盟标识符' end
        local url=p.evidence or ''
        if type(url)~='string' or #url>2048 or (url~='' and not url:match('^https?://[^%s%c]+$')) then
            return nil,'证据必须为有效的 HTTP 或 HTTPS 链接'
        end
        body.identifier,body.evidence=p.identifier,url
    else
        local id=tonumber(p.ban_id)
        if not id or id~=id or id==math.huge or id<=0 or id%1~=0 then return nil,'封禁编号无效' end
        body.ban_id=id
    end
    local ok,encoded=pcall(json.encode,body)
    if ok and type(encoded)=='string' then return encoded end
    return nil,'联盟请求编码失败'
end
-- 列表接口最多向面板返回最近 MAX_LIST_ROWS 条，避免大列表超出 NUI 传输能力。
local MAX_LIST_ROWS = 500
local function timeScore(value)
    if type(value)=='number' then
        if value==value and value~=math.huge and value~=-math.huge then return value end
    elseif type(value)=='string' then
        local n=tonumber(value)
        if n then return n end
        local y,mo,d,h,mi,s=value:match('^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ]?(%d%d?):?(%d%d?):?(%d%d?)')
        if y then
            local ok,t=pcall(os.time,{year=tonumber(y),month=tonumber(mo),day=tonumber(d),hour=tonumber(h) or 0,min=tonumber(mi) or 0,sec=tonumber(s) or 0})
            if ok and t then return t end
        end
    end
end
local function capRows(list,total)
    if total<=MAX_LIST_ROWS then return list end
    local scores,ordered={},true
    for i=1,total do
        local item=list[i]
        local score=timeScore(item.created_at) or timeScore(item.updated_at) or timeScore(item.id) or timeScore(item.ban_id)
        if score then scores[i]=score else ordered=false end
    end
    local out={}
    if ordered then
        local order={}
        for i=1,total do order[i]=i end
        table.sort(order,function(a,b) return scores[a]>scores[b] end)
        for i=1,MAX_LIST_ROWS do out[i]=list[order[i]] end
    else
        for i=1,MAX_LIST_ROWS do out[i]=list[i] end
    end
    return out
end
local function parse(action,code,raw,id,secret)
    if code~=200 then
        if code==401 or code==403 then return false,invalidKey end
        if code==429 then return false,'联盟请求频繁，请稍后重试' end
        return false,'联盟服务请求失败（'..tostring(tonumber(code) or 0)..'）'
    end
    if type(raw)~='string' or #raw>8388608 then return false,'联盟响应为空或过大' end
    local ok,data=pcall(json.decode,raw)
    if not ok or type(data)~='table' then return false,'联盟响应格式异常' end
    if data.success==false or data.error then
        local errCode=tonumber(data.code or data.status)
        local msg=type(data.error)=='string' and data.error or data.message
        if errCode==401 or errCode==403 or (type(msg)=='string' and (
            msg:lower():find('invalid api key',1,true) or msg:lower():find('invalid_api_key',1,true)
            or msg:find('无效的API密钥',1,true) or msg:find('密钥无效',1,true))) then
            return false,invalidKey
        end
        return false,'联盟未接受请求，请核对权限和参数'
    end
    if writes[action] then
        if data.success~=true then return false,'未确认提交成功，请先核对提交记录' end
        return true,{success=true,id=scalar(secret,data.id or data.ban_id,100)}
    end
    if type(data.data)=='table' then data=data.data end
    if data.success==false or data.error then return false,'联盟未接受请求，请核对权限和参数' end
    if action=='stats' then
        local n=tonumber(data.total_bans)
        if not n or n~=n or n==math.huge or n<0 or n%1~=0 then return false,'联盟统计格式异常' end
        return true,{total_bans=n}
    end
    if action=='check_ban' then
        if data.identifier and data.identifier~=id then return false,'联盟查询结果与标识符不符' end
        local hit=data.banned
        if hit==false or hit==0 or hit=='0' then return true,{status='clear',identifier=id} end
        if hit~=true and hit~=1 and hit~='1' then return false,'联盟未返回有效封禁状态' end
        return true,{status='banned',identifier=id,
            reason=field(secret,4096,data.reason) or '联盟未提供原因',evidence=evidence(secret,data),
            ban_id=field(secret,100,data.ban_id,data.id),updated_at=field(secret,100,data.updated_at,data.reviewed_at)}
    end
    local rows=data[lists[action]] or data.list or data
    if type(rows)~='table' or #rows>20000 then return false,'联盟列表格式异常或过大' end
    local out={}
    for k,row in pairs(rows) do
        if type(k)~='number' or k%1~=0 or k<1 or k>#rows or type(row)~='table' then return false,'联盟列表格式异常' end
        -- 只向面板发送展示所需的字段。
        local item={}
        for _,name in ipairs({'id','ban_id','identifier','reason','status','created_at','reviewed_at','updated_at'}) do
            item[name]=scalar(secret,row[name],name=='reason' and 4096 or 256)
        end
        if action~='my_unban_requests' then
            local server,user,submitter=object(row.server),object(row.user),object(row.submitter)
            item.sourceServer=field(secret,256,row.sourceServer,row.source_server,row.source_server_name,
                row.server_name,row.serverName,row.servername,type(row.server)=='string' and row.server or nil,
                server.name,server.server_name,object(row.source_server).name,user.server_name,submitter.server_name,row['来源服务器'])
            item.evidence=evidence(secret,row)
        end
        out[k]=item
    end
    local total=#rows
    out=capRows(out,total)
    return true,{items=out,total=total,truncated=total>#out}
end

local function notify(fn,...)
    if not pcall(fn,...) then print('[AccessGuard] 联盟响应处理失败，请检查回调逻辑') end
end
local function recordHealth(action,ok,result)
    local now=os.time()
    statusCache=nil
    health.lastCheck,health.available=now,ok
    if ok then
        health.lastSuccess,health.auth,health.lastError=now,'valid',nil
        if action=='stats' then health.total_bans,health.lastStats=result.total_bans,now end
        failures,retryAt=0,0
    elseif result==invalidKey then
        -- 认证失效后取消排队请求，并忽略失效前发出的响应。
        if health.auth~='invalid' then print('[AccessGuard] '..invalidKey) end
        authEpoch=authEpoch+1
        health.auth,health.lastError='invalid',invalidKey
        failures,retryAt=0,0
        A.invalidate()
    else
        health.lastError=health.auth=='invalid' and invalidKey or result
        failures=math.min(failures+1,8)
        if failures>=3 then retryAt=os.time()+math.min(60,2^(failures-2)) end
    end
end
local pump
pump=function()
    if pumping then return end
    if retryAt>os.time() then
        if not wakeScheduled then
            wakeScheduled=true
            SetTimeout((retryAt-os.time())*1000,function() wakeScheduled=false; pump() end)
        end
        return
    end
    pumping=true
    while active<maxActive and #queue>0 do
        local job=table.remove(queue,1)
        if not job.done and job.epoch~=authEpoch then
            job.finish(false,invalidKey)
        elseif not job.done then
            active,job.active=active+1,true
            -- 禁止请求自动跟随重定向。
            -- 业务超时不会中止底层请求，收到实际回调后才释放并发名额。
            local ok=pcall(PerformHttpRequest,job.url,job.response,job.method,job.body,
                {['Content-Type']='application/json'},{followLocation=false})
            if not ok then job.release(); job.finish(false,'联盟请求发送失败') end
        end
        if retryAt>os.time() then break end
    end
    pumping=false
    statusCache=nil
    if #queue>0 and retryAt>os.time() then pump() end
end
local function send(action,p,cb)
    local secret=key()
    if secret=='' then return cb(false,missingKey) end
    if health.auth=='invalid' and action~='stats' then return cb(false,invalidKey) end
    if retryAt>os.time() then return cb(false,'联盟服务暂时异常，正在冷却重试') end
    if #queue>=maxQueue then return cb(false,'联盟查询队列已满') end
    local job={url=base..action,method='GET',body='',epoch=authEpoch}
    if writes[action] then
        local body,err=writeBody(action,p,secret)
        if not body then return cb(false,err) end
        job.method,job.body='POST',body
    else
        job.url=job.url..'?api_key='..encode(secret)
        if action=='check_ban' then job.url=job.url..'&identifier='..encode(p.identifier) end
    end
    function job.release()
        if job.active then job.active=false; active=active-1; statusCache=nil end
    end
    function job.finish(ok,result)
        if job.done then return end
        job.done=true
        for i,queued in ipairs(queue) do if queued==job then table.remove(queue,i); break end end
        statusCache=nil
        if job.epoch~=authEpoch then
            ok,result=false,invalidKey
        else
            recordHealth(action,ok,result)
        end
        if ok and writes[action] then A.invalidate() end
        notify(cb,ok,result)
        pump()
    end
    function job.response(code,raw)
        job.release()
        -- 迟到的响应只释放并发名额，不更新缓存或重复通知调用方。
        if not job.done then job.finish(parse(action,code,raw,p.identifier,secret)) else pump() end
    end
    SetTimeout(timeout,function()
        if not job.done then job.finish(false,writes[action] and '提交超时，请先核对记录再重试' or '联盟查询超时') end
    end)
    queue[#queue+1]=job
    statusCache=nil
    pump()
end
function A.request(action,payload,cb)
    if not (action=='stats' or lists[action] or writes[action]) then return cb(false,'未知联盟接口') end
    send(action,type(payload)=='table' and payload or {},cb)
end
local function failure(id,reason)
    return {status='error',identifier=id,reason=reason,checkedAt=os.time(),
        authFailed=(reason==missingKey or reason==invalidKey) or nil}
end
local function single(id,force,cb)
    local hit=cache[id]
    if not force and hit and hit.expires>os.time() then return cb(copy(hit.value)) end
    if pending[id] then
        local waiters=pending[id]
        if #waiters>=128 then return cb(failure(id,'该标识符的查询过多，请稍后重试')) end
        waiters[#waiters+1]=cb
        return
    end
    local waiters,gen={cb},generation
    pending[id]=waiters
    send('check_ban',{identifier=id},function(ok,value)
        local now=os.time()
        if not ok then value=failure(id,value) else value.checkedAt=now end
        if generation==gen then
            pending[id]=nil
            if cache[id] then cache[id],cacheSize=nil,cacheSize-1 end
            local ttl=value.status=='banned' and (tonumber(C.bannedCache) or 600) or (tonumber(C.normalCache) or 300)
            if ok and ttl>0 and C.cacheEnabled~=false then
                if cacheSize>=4096 then cache,cacheSize={},0 end
                cache[id],cacheSize={value=value,expires=now+ttl},cacheSize+1
            end
            statusCache=nil
        end
        for _,fn in ipairs(waiters) do notify(fn,copy(value)) end
    end)
end
-- 任一标识符命中即判定封禁；无命中但有异常时返回异常，全部通过才返回正常。
function A.check(ids,force,cb)
    if not A.configured() then return cb(failure(nil,missingKey)) end
    if health.auth=='invalid' then return cb(failure(nil,invalidKey)) end
    local checks,seen={},{}
    for _,kind in ipairs(kinds) do
        local id=type(ids)=='table' and ids[kind]
        if id and id~='' then
            if not validId(id) or id:match('^([^:]+):')~=kind then return cb(failure(nil,'联盟标识符格式无效')) end
            if not seen[id] then seen[id]=true; checks[#checks+1]=id end
        end
    end
    local left,done,failed,oldest=#checks,false,nil,nil
    if left==0 then return cb(failure(nil,'缺少可用的联盟标识符')) end
    for _,id in ipairs(checks) do
        if done then break end
        single(id,force,function(result)
            if done then return end
            if result.authFailed then done=true; return cb(result) end
            left=left-1
            if result.status=='error' then failed=result end
            if not oldest or result.checkedAt<oldest.checkedAt then oldest=result end
            if result.status=='banned' or left==0 then
                done=true
                cb(result.status=='banned' and result or failed or oldest)
            end
        end)
    end
end

-- 启动时及定期通过 /stats 同步联盟统计，不发送玩家信息。
CreateThread(function()
    local first=true
    while true do
        local now=os.time()
        for id,entry in pairs(cache) do
            if entry.expires<=now then cache[id],cacheSize=nil,cacheSize-1; statusCache=nil end
        end
        if not A.configured() then
            if first then print('[AccessGuard] '..missingKey) end
        else
            local announce=first or not health.available or health.lastStats==0
            A.request('stats',{},function(ok,result)
                if ok and announce then
                    print(('[AccessGuard] 联盟验证成功，全网封禁：%d 条'):format(result.total_bans))
                elseif not ok and result~=invalidKey then
                    print('[AccessGuard] 联盟统计同步失败：'..result)
                end
            end)
        end
        first=false
        Wait(statsInterval*1000)
    end
end)
