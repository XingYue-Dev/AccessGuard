--[[
    AccessGuard 服务端：联盟核查、本服名单和管理面板请求,白名单审核按配置开启。
    名单、档案、统计和操作日志以 JSON 格式保存在 data/ 目录。
]]

local RES = GetCurrentResourceName()

local function whitelistEnabled() return Config.Whitelist.enabled == true end
local maxAudit = math.max(1, math.floor(tonumber(Config.Storage.maxAuditRecords) or 2000))
local statDays = math.max(1, math.min(366, math.floor(tonumber(Config.Storage.statisticsDays) or 30)))
local function authBlocked() return AllianceApi.unavailable() end
local db = {
    statistics = {},
    intercepts = {}, exemptions = {},
    players = {},     -- 玩家档案，以主 License 为索引。
    whitelist = {},   -- 本服白名单及审核信息。
    blacklist = {},   -- 本服黑名单及封禁原因。
    rejections = {},  -- 白名单申请被拒绝的记录。
    audit = {},       -- 按时间倒序保存，条数上限由 Config.Storage.maxAuditRecords 指定。
}

local dirty = {}
local recovered = {}
local pending = {} -- 按主 License 保存正在核查或等待审核的连接。
local alliance -- 联盟服务负责核查、裁决及复查期间的操作锁定。

local ID_TYPES = { 'license', 'license2', 'fivem', 'steam', 'discord', 'xbl', 'live' }
local FILE_MAP = {
    statistics = 'data/statistics.json',
    intercepts = 'data/alliance_intercepts.json',
    exemptions = 'data/alliance_exemptions.json',
    players = 'data/players.json',
    whitelist = 'data/whitelist.json',
    blacklist = 'data/blacklist.json',
    rejections = 'data/rejections.json',
    audit = 'data/audit.json',
}

-- ============================================================
-- 基础工具
-- ============================================================
local function fmtTime(ts)
    if not ts then return '' end
    return os.date('%Y-%m-%d %H:%M:%S', ts)
end

local function trim(s)
    if type(s) ~= 'string' then return '' end
    return (s:gsub('^%s+', ''):gsub('%s+$', ''))
end

local function normalizeLicense(raw)
    raw = trim(raw):lower()
    if #raw > 100 then return '' end
    if raw:match('^%x+$') then return 'license:' .. raw end
    if raw:match('^license:%x+$') or raw:match('^license2:%x+$') then return raw end
    return ''
end

local function namedEntry(list, ids)
    return list[ids.license] or (ids.license2 and list[ids.license2])
end

-- License2 → 主 License 索引。载入时构建，玩家进服/新增名单条目时更新，避免重复遍历。
local licenseIndex = {}
local function indexPair(primary, secondary)
    if type(primary) == 'string' and primary:match('^license:')
        and type(secondary) == 'string' and secondary:match('^license2:') then
        licenseIndex[secondary] = primary
    end
end

local function buildLicenseIndex()
    licenseIndex = {}
    for primary, e in pairs(db.players) do indexPair(primary, e.license2) end
    for _, list in ipairs({ db.whitelist, db.blacklist, db.rejections }) do
        for primary, e in pairs(list) do indexPair(primary, e.license2) end
    end
    for primary, e in pairs(pending) do indexPair(primary, e.ids and e.ids.license2) end
    for _, sid in ipairs(GetPlayers()) do
        local ok, ids = pcall(GetPlayerIdentifiers, tonumber(sid))
        if ok and type(ids) == 'table' then
            local main, other
            for _, id in ipairs(ids) do
                if id:match('^license:') then main = id elseif id:match('^license2:') then other = id end
            end
            indexPair(main, other)
        end
    end
end

-- 仅根据已知的玩家标识符对应关系查找主 License，不直接替换 License2 前缀。
local function resolveLicense(raw)
    local lic = normalizeLicense(raw)
    if not lic:match('^license2:') then return lic end
    if licenseIndex[lic] then return licenseIndex[lic] end
    for _,sid in ipairs(GetPlayers()) do
        local ok, ids = pcall(GetPlayerIdentifiers, tonumber(sid))
        if ok and type(ids) == 'table' then
            local primary, match
            for _,id in ipairs(ids) do
                if id:match('^license:') then primary=id end
                if id==lic then match=true end
            end
            if match and primary then
                indexPair(primary, lic)
                return primary
            end
        end
    end
    return ''
end

local function storedLicense(list, raw)
    local key=normalizeLicense(raw)
    if list[key] then return key end
    local primary=resolveLicense(key)
    if list[primary] then return primary end
    local known=pending[primary] and pending[primary].ids or db.players[primary]
    if known and known.license2 and list[known.license2] then return known.license2 end
    for _,sid in ipairs(GetPlayers()) do
        local ids=GetPlayerIdentifiers(tonumber(sid))
        local main,other
        for _,id in ipairs(ids) do
            if id:match('^license:') then main=id elseif id:match('^license2:') then other=id end
        end
        if main==primary and other and list[other] then return other end
    end
    return key
end

local function removeLinked(list,key)
    local primary=resolveLicense(key)
    local other=(list[key] or {}).license2
    if primary~='' then
        local known=(pending[primary] and pending[primary].ids) or db.players[primary]
        other=other or (known and known.license2)
        for _,sid in ipairs(GetPlayers()) do
            local main,secondary
            for _,id in ipairs(GetPlayerIdentifiers(tonumber(sid))) do
                if id:match('^license:') then main=id elseif id:match('^license2:') then secondary=id end
            end
            if main==primary then other=other or secondary end
        end
    end
    list[key]=nil
    if primary~='' then list[primary]=nil end
    if other then list[other]=nil end
end

local function copyTable(t)
    local c = {}
    for k, v in pairs(t) do c[k] = v end
    return c
end

-- ============================================================
-- JSON 数据校验、延迟保存与备份恢复
-- ============================================================
local function validPayload(key,data)
    if type(data)~='table' then return false end
    local list=key=='players' and data.players or data.entries
    if type(list)~='table' then return false end
    local n=0
    for k,v in pairs(list) do
        n=n+1
        if type(v)~='table' then return false end
        if key=='statistics' then
            if type(k)~='string' or not k:match('^%d%d%d%d%-%d%d%-%d%d$') or type(v.seen)~='table'
                or type(v.intercepts)~='number' or type(v.errors)~='number' or type(v.unique)~='number' then return false end
        elseif key=='audit' then
            if type(k)~='number' or k%1~=0 or k<1 or k>#list or type(v.time)~='number' or type(v.action)~='string' then return false end
        else
            if type(k)~='string' or normalizeLicense(k)~=k or (v.license and v.license~=k) then return false end
            local stamp=key=='intercepts' and 'lastAt' or key=='exemptions' and 'at'
            if stamp and type(v[stamp])~='number' then return false end
            for _,field in ipairs({'addedAt','at','firstJoin','lastJoin','joinCount','firstAt','lastAt','count'}) do
                if v[field]~=nil and type(v[field])~='number' then return false end
            end
            for _,field in ipairs({'name','reason','note','by','addedBy','license2','fivem','steam','discord','xbl','live','identifier','evidence','decision'}) do
                if v[field]~=nil and type(v[field])~='string' then return false end
            end
        end
    end
    return key~='audit' or n==#list
end

local function readJson(key, fallback)
    local path=FILE_MAP[key]
    local content = LoadResourceFile(RES, path)
    if content and content ~= '' then
        local ok, data = pcall(json.decode, content)
        if ok and validPayload(key,data) then return data end
        print(('[AccessGuard] 警告：%s 格式或结构异常，尝试读取备份文件'):format(path))
    end
    recovered[path] = true
    local bak = LoadResourceFile(RES, path .. '.bak')
    if bak and bak ~= '' then
        local ok, data = pcall(json.decode, bak)
        if ok and validPayload(key,data) then return data end
    end
    if content~=nil or bak~=nil then error('[AccessGuard] 名单及备份均不可恢复：'..path..'。为防止空名单覆盖，请人工检查原件。') end
    return fallback
end

-- 保存失败时的退避与日志限频：同一文件 15 秒后重试，同一错误 30 秒最多打印一次。
local saveFails = {}
local SAVE_RETRY_SECONDS = 15
local SAVE_LOG_INTERVAL = 30
local function failedSave(key, message)
    local now = os.time()
    local f = saveFails[key]
    if not f then f = { lastLog = 0, retryAt = 0 }; saveFails[key] = f end
    f.retryAt = now + SAVE_RETRY_SECONDS
    if now - f.lastLog >= SAVE_LOG_INTERVAL then
        f.lastLog = now
        print(message)
    end
    return false
end

-- 同一文件的 .bak 备份 5 分钟内最多生成一次，减少重复磁盘写入。
local backupAt = {}
local BACKUP_INTERVAL = 300
local function backupDue(path)
    local last = backupAt[path]
    return not last or os.time() - last >= BACKUP_INTERVAL
end

local function saveKey(key, force)
    local path = FILE_MAP[key]
    if not force then
        local f = saveFails[key]
        if f and os.time() < f.retryAt then return false end
    end
    local payload
    if key == 'players' then
        payload = { players = db.players }
    else
        payload = { entries = db[key] }
    end
    local ok, encoded = pcall(json.encode, payload)
    if not ok or not encoded then
        return failedSave(key, ('[AccessGuard] 保存 %s 失败：数据编码错误'):format(path))
    end
    local old
    if recovered[path] or backupDue(path) then
        old = LoadResourceFile(RES, path)
    end
    if recovered[path] and old then
        local okArchive,archive=pcall(SaveResourceFile,RES,path..'.corrupt-'..os.time(),old,-1)
        if not okArchive or archive==false then
            return failedSave(key, '[AccessGuard] 无法保留异常原件，取消保存：'..path)
        end
    end
    if not recovered[path] and old and old ~= '' then
        local okBackup,backup=pcall(SaveResourceFile, RES, path .. '.bak', old, -1)
        if not okBackup or backup==false then
            return failedSave(key, '[AccessGuard] 备份失败，取消覆盖：'..path)
        end
        backupAt[path] = os.time()
    end
    local ok2, res = pcall(SaveResourceFile, RES, path, encoded, -1)
    if not ok2 or res == false then
        return failedSave(key, ('[AccessGuard] 保存 %s 失败，请检查插件 data 目录是否可写'):format(path))
    end
    recovered[path] = nil
    saveFails[key] = nil
    return true
end

local totals, recentHits = {}, nil
local function markDirty(key)
    totals[key]=nil
    if key=='intercepts' then recentHits=nil end
    dirty[key] = true
end

local function loadAll()
    local p = readJson('players', { players = {} })
    if type(p) == 'table' and type(p.players) == 'table' then
        db.players = p.players
    end
    for _, key in ipairs({ 'whitelist', 'blacklist', 'rejections', 'audit', 'intercepts', 'exemptions', 'statistics' }) do
        local d = readJson(key, { entries = {} })
        if type(d) == 'table' and type(d.entries) == 'table' then
            db[key] = d.entries
        end
    end
    buildLicenseIndex()
end

local loaded, loadError=pcall(loadAll)
if not loaded then
    print('[AccessGuard] 本地数据不可用，暂时拒绝连接，请检查主文件和备份：'..tostring(loadError))
    AddEventHandler('playerConnecting',function(_,_,deferrals)
        deferrals.defer()
        Wait(0)
        deferrals.done('准入服务维护中，请联系管理员。')
    end)
    return
end

-- 当天按玩家去重，面板只接收统计数值。
local currentDay
local function today()
    local day=os.date('%Y-%m-%d',os.time())
    if currentDay~=day then
        currentDay=day
        local cutoff=os.date('%Y-%m-%d',os.time()-(statDays-1)*86400)
        for k,v in pairs(db.statistics) do
            if k<cutoff then db.statistics[k]=nil; markDirty('statistics')
            elseif k~=day and next(v.seen) then v.seen={}; markDirty('statistics') end
        end
        db.statistics[day]=db.statistics[day] or {intercepts=0,unique=0,errors=0,seen={}}
    end
    return db.statistics[day]
end
local function metric(kind,lic)
    local row=today()
    if kind=='intercept' then
        row.intercepts=row.intercepts+1
        if lic and not row.seen[lic] then
            row.seen[lic]=true
            row.unique=row.unique+1
        end
    elseif kind=='error' then row.errors=row.errors+1 else return end
    markDirty('statistics')
end
today()

CreateThread(function()
    while true do
        Wait(1500)
        for key in pairs(dirty) do
            if saveKey(key) then dirty[key] = nil end
        end
    end
end)

AddEventHandler('onResourceStop', function(name)
    if name ~= RES then return end
    for lic, entry in pairs(pending) do
        pending[lic] = nil
        pcall(function() entry.deferrals.done('审核服务正在重启，请重新连接。') end)
    end
    for key in pairs(dirty) do
        saveKey(key, true)
    end
    dirty = {}
end)

-- ============================================================
-- 操作日志
-- ============================================================
local function addAudit(action, actorName, actorLicense, targetName, targetLicense, detail)
    table.insert(db.audit, 1, {
        time = os.time(),
        action = action,
        actorName = actorName or '系统',
        actorLicense = actorLicense or '',
        targetName = targetName or '',
        targetLicense = targetLicense or '',
        detail = detail or '',
    })
    while #db.audit > maxAudit do
        table.remove(db.audit)
    end
    markDirty('audit')
end

-- ============================================================
-- 按标识符前缀分类
-- ============================================================
local function parseIdentifiers(src)
    local result = {}
    local ok, list = pcall(GetPlayerIdentifiers, src)
    if not ok or type(list) ~= 'table' then list = {} end
    for _, raw in ipairs(list) do
        if type(raw) == 'string' then
            local prefix = raw:match('^([%w_]+):')
            if prefix then
                for _, t in ipairs(ID_TYPES) do
                    if prefix == t and not result[t] then
                        result[t] = raw
                        break
                    end
                end
            end
        end
    end
    if not result.license then
        local ok2, lic = pcall(GetPlayerIdentifierByType, src, 'license')
        if ok2 and type(lic) == 'string' and lic ~= '' then
            result.license = lic
        end
    end
    return result
end

-- ============================================================
-- ESX / 管理员权限
-- ============================================================
local ESX = nil
AddEventHandler('onResourceStop', function(name)
    if name == 'es_extended' then ESX = nil end
end)
local function getESX()
    if ESX then return ESX end
    if GetResourceState('es_extended') ~= 'started' then return nil end
    local ok, obj = pcall(function() return exports['es_extended']:getSharedObject() end)
    if ok then ESX = obj end
    return ESX
end

local function getGroup(src)
    local esx = getESX()
    if not esx then return '' end
    local ok, xp = pcall(esx.GetPlayerFromId, src)
    if not ok or not xp then return '' end
    local ok2, group = pcall(function()
        if type(xp.getGroup) == 'function' then return xp.getGroup() end
        return xp.group
    end)
    if ok2 and group then return tostring(group) end
    return ''
end

local function isAdmin(src, ids)
    if AccessGuardAceRole(src) then return true end
    ids = ids or parseIdentifiers(src)
    local lic = ids.license
    for _, l in ipairs((Config.Admin and Config.Admin.licenses) or {}) do
        if l == lic or l == ids.license2 or l == ids.fivem or l == ids.steam or l == ids.discord then
            return true
        end
    end
    local group = getGroup(src)
    for _, g in ipairs((Config.Admin and Config.Admin.esxGroups) or {}) do
        if group == g then return true end
    end
    for _, perm in ipairs((Config.Admin and Config.Admin.acePermissions) or {}) do
        if IsPlayerAceAllowed(src, perm) then return true end
    end
    return false
end

-- ============================================================
-- 等待审核队列
-- ============================================================
local function finishPending(license, message)
    local entry = pending[license]
    if not entry then return false end
    if not message and authBlocked() then message='联盟服务未完成认证，请联系服务器管理员。' end
    if not message and namedEntry(db.blacklist,entry.ids) then message='你已被加入本服黑名单。' end
    pending[license] = nil
    local def = entry.deferrals
    if def then
        pcall(function()
            if message then
                def.done(message)
            else
                def.done()
            end
        end)
    end
    return true
end

local function getNameByLicense(license)
    if pending[license] and pending[license].name then
        return pending[license].name
    end
    if db.players[license] and db.players[license].name then
        return db.players[license].name
    end
    return ''
end

-- ============================================================
-- 白名单审核与本服封禁
-- ============================================================
-- noAudit 为 true 时不逐条写审计（批量导入结束后统一写一条汇总）。
local function doApprove(license, actorName, actorLicense, note, noAudit)
    local entry = pending[license]
    local name = getNameByLicense(license)
    local license2 = (entry and entry.ids.license2) or (db.players[license] and db.players[license].license2)
    indexPair(license, license2)
    db.whitelist[license] = {
        license = license,
        license2 = license2,
        name = name,
        note = trim(note),
        addedBy = actorName or '系统',
        addedByLicense = actorLicense or '',
        addedAt = os.time(),
    }
    markDirty('whitelist')

    local removedRejection = false
    if db.rejections[license] then
        db.rejections[license] = nil
        markDirty('rejections')
        removedRejection = true
    end

    if not noAudit then
        local detail = '通过白名单'
        if trim(note) ~= '' then detail = detail .. '：' .. trim(note) end
        if removedRejection then detail = detail .. '（已同步移出拒绝名单）' end
        addAudit('approve', actorName, actorLicense, name, license, detail)
    end

    if entry and not (alliance.busy(license) or entry.review or entry.blocked) then
        finishPending(license, nil) -- 结束等待并放行。
    end
end

local function doReject(license, actorName, actorLicense, reason)
    reason = trim(reason)
    local name = getNameByLicense(license)
    db.rejections[license] = {
        license = license,
        name = name,
        reason = reason,
        by = actorName or '系统',
        byLicense = actorLicense or '',
        at = os.time(),
    }
    markDirty('rejections')
    addAudit('reject', actorName, actorLicense, name, license, '拒绝白名单：' .. (reason ~= '' and reason or '未填写原因'))
    finishPending(license, ('❌ 白名单审核未通过。\n原因：%s'):format(reason ~= '' and reason or '未说明原因'))
end

local function blacklistReasonText(reason)
    if type(reason) == 'string' and reason ~= '' then return reason end
    return '违反服务器规定'
end

local function blacklistDenyMessage(reason)
    return ('❌ 你已被加入服务器黑名单。\n原因：%s'):format(blacklistReasonText(reason))
end

local function doBlacklistAdd(license, actorName, actorLicense, reason, nameHint)
    reason = trim(reason)
    local name = trim(nameHint)
    if name == '' then name = getNameByLicense(license) end
    local license2 = (pending[license] and pending[license].ids.license2) or (db.players[license] and db.players[license].license2)
        or (db.whitelist[license] and db.whitelist[license].license2)
    indexPair(license, license2)
    db.blacklist[license] = {
        license = license,
        license2 = license2,
        name = name,
        reason = reason,
        by = actorName or '系统',
        byLicense = actorLicense or '',
        at = os.time(),
    }
    markDirty('blacklist')
    if whitelistEnabled() and db.rejections[license] then
        db.rejections[license] = nil
        markDirty('rejections')
    end
    addAudit('blacklist_add', actorName, actorLicense, name, license, '加入黑名单：' .. (reason ~= '' and reason or '未填写原因'))

    local kickMsg = blacklistDenyMessage(reason)

    -- 断开正在等待审核的连接。
    if pending[license] then
        finishPending(license, kickMsg)
    end
    -- 移出已在服的玩家。
    for _, sid in ipairs(GetPlayers()) do
        local src = tonumber(sid)
        if src then
            local ids = parseIdentifiers(src)
            if ids.license == license then
                DropPlayer(src, kickMsg)
            end
        end
    end
end

-- ============================================================
-- 白名单申请卡片与内嵌图标
-- ============================================================
local neon = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAABAAAAAwCAYAAAAYX/pXAAAAAXNSR0IArs4c6QAAAARnQU1BAACxjwv8YQUAAAAJcEhZcwAADsMAAA7DAcdvqGQAAADLSURBVEhL7ZYhDgJRDEQ3C4EFljUEgSAhIRmDweOQaASSq6ybI3AKrsBtuMaQSSpA/8VVNOlv3zzxVStCNaERoTGhCaEpoRmhOaFFlHvPvDNj1pm6iocXhjpCK0IbQltCuyj3nnlnxqwz40EEDaEloXXAR0JnQldC9yj3nnlnxqwzzSCCNgZ7QqcIPJ436bs8i50Zs860gwj8Kf6gA6ELod6B9+u3QtIHY9aZLgUpSEEKUpCCFKTgL4LiE6dYUHzmFQuKT91iQdG5/wFUvuqzP3yXRAAAAABJRU5ErkJggg=='
local headphones = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAAAXNSR0IArs4c6QAAAARnQU1BAACxjwv8YQUAAAAJcEhZcwAADsMAAA7DAcdvqGQAAAOJSURBVGhD7ZjPaxNREMf7F3jwIENs6A8qCvZSEUFQQVQQQQqKVcQiBRUFwYM3D4K3Hrx5EDx4m/yoLa1ardpatZaCB6GHQg8ehMJs0zQpFHrwtvJNs+VlstvdTfKCSD4w0DTzvvNm9r15b9PW1qJFi4ZDwntIeB8JPyLhp2XD573a95+BhB/sl5Tblxt3T+fflexSYca9UvhcMu9/R3MTbqeTcUn4hdZoOqho0kmvHMu9dvvXp917G/OR7Wph1j2x9tbtdrJIpl9rWyfppJdQ0Vsb36smF9curH90O5zMJgkndZyGQ8L3Ubmh4lzVRO5szJeeBL7vXR0rWdJJ7/x9fO1NabJBY8/k37sJSWV1zIbRLukpv6VyvfCltLYTkkIVH2MT67EeJDxEwstICHvDT6vbya7ocXXT44ys3Ch+rQiGSmLiJDyp/aNAws+RiNbFsuxdHdvU/jXTLumFm8VvVZXqcrLL2rcWEpKa1U8WSaBo2jc26OVoh6Y4giUkVVPVg8DSwx4w46BoKJ72jQU2pM/kn2i/RkDCJ3USF9c/YYkOat9IdDiZJbNjoHdb7RLbSTzEpM0kDq6+crVfKCR85Fx+akcEiXQ52V/azwYJSY2iWGbhYp/cOFjQmz0RXBG0j01QdfMpxI6PQ8cbjI5DwrPaxyYkfNdcATgASXhA+/lCws/MQwbZk3CP9rNNh5PZ8lYB2ioJO9rHFxz/3uQxMCGpovZpBiQ8YbZwHHraxxfcLtWje6l9mgGWkbmU0WLRXLRfBSR8GLdMbxCSqbkP1wkJHzrgjOzMBWcQDjztVwGyRtW9QdjAfbnxRWzisk2T8CieCt609PhaIOFhtEkSzpLwlBer28nODRh78dp2O53Q4ysg4YVBdblCEt6blbZTa5MQPat1ooKTXmt6Zk4ehg1NwltaowISLt6O8ZJSFq3p5oiniOJozd2MhHffyHETiCQaAJ62vuWGWWgsEl7Sohhkmt/3WicKJPzDT6uuWCS8aA7yG0DCv8N8oqAT8NOJHavJCfwM04kd639IoPGiAViJZUU0ACuxrIgGYCWWFdEArMSyIhqAlVhWRAOwEsvK4RKAlVhaFLdC4ypdssuFmT/mC3+oaABWYvldsPQ11xSMJBqAlVh4YdA/toZZqGgAVmKRcOf5/IeqgUFW/tFpWOtEwVqs8iteKdsIVtdPjc2M1aJFixaN5y8ERg8mXu5R9QAAAABJRU5ErkJggg=='
local chat = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAAAXNSR0IArs4c6QAAAARnQU1BAACxjwv8YQUAAAAJcEhZcwAADsMAAA7DAcdvqGQAAAK1SURBVGhD7VgxaxRBFM4vsLCws7MI2Ns8jhBEkGAnImIhgoqFRkKQFBKxCaRIEUghpLAQUgRSXBFIZ5FCsBAsXnKaS7hEqxQWgsV1n7y5Wd19M7mdXefuNsd+8DU3b2betzfzvpmZmKhRo8b4AUyvwbQEphUwrYJpbcSUPJYlL52rA7TvAZ3Z6rJ9H2Ca1nkbgOkdjueBH28qzEUR8EvnbgCmXZwseDpVjEzQuRuA6aMjgGn09OSkczcA06dM8FmBQwaYOkF5VVhAOygvMH0OChwyxkFAKyivUAFgugimt6bsMr0H0yaYtsDUtNw+g0m7xEqfDdtfxpHxLuu5BEUE5O4BMF0amNn1TOqxZ07Oy8sgUMA6juf+xUSl36RiC5jG0SPP5BEoH4ZpzTPnl7y8DEIECMy/oM0mDrf0XILoAoaNcRAQVB1rAYPCQASkbmqyodNmlqb8Jm0Ss6rHCEV0AaWNrN9tqg+iCjCWX9rIjFH91GPmIbaARmkj6xnVkh4zD0UEBAXag5dpL8imHisERXwgSMCwUeQsVFUBwcfpcy8gdxOPAkWulFkBUruZPljuWHPKreNgumLNS4wsYXL7Sm5g0i7FIE35TdokVuaSW9wOOs+7pgQHCHDfhfxmtKL7JgA3mji4C3SeuX3LMp18joBtnLzMBjs0ZtT19J3E/o3T8iZXgH0EXA0yKTWAeT0+uAN8f+XGxmbPDJfT82dgD2gmyb/Uy8oKANM17E21cPTEnUiW0N5Udpw43NQ558J52uvtgwW0ZrrukluEOez9x+kzOhwBiQi9uURM6+ZveXrRY4wUTh32UZYRN3Z130rAOYukKRv3221ZMk91v8rAOWIklIqwf/1Ux1cOXn84fCBffUPHVhJguoDDh/arzwNfb0nykzqu0gDTC1uH13VbjRrnGH8AIiwBcGacnycAAAAASUVORK5CYII='
local wave = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAAAXNSR0IArs4c6QAAAARnQU1BAACxjwv8YQUAAAAJcEhZcwAADsMAAA7DAcdvqGQAAAHUSURBVGhD7Ze9SgNBFIXT+Sp2doJPYXnBXrCVFIFcEESCaONPwMIiQUUwT2ARsLAQLAQLwcJnsPAJjoyJxd5dvWdlhp3gfpBm58zeObNzz246nZaWlqRAdMNeWxiwfQTsjYDuCSC6bMezBqJD7F8ApxPg+CYYeLearIHoHQ6vZgbCTxRWkzUQvV90A4/ZG4Dopr32DUSfsjZgEma9NC76nK2BioT5qNC8sAYgumWvJYVJGIi+epqAeZIrdjwJTMIwBiA6aeRdwSQMaaCZRmcKQ/SN0KRrdCci3cKkgTqN/uN6ShAR6RYmDbjHLFDrozBWRMYyULvRITolbsoUZgwwGjcwCsTKeHJxjMbttwJkxjOFY2nc41oAog/eBLJwLE1roDSBLBxL8/8MME2cdQrlFqPud1cBiF7j4PLXCRENMPe59dZTAKJL6J/NxINxmDCs0LjnMqKBVbOevtWUgGgv3Cw8DTsWYM4lacDdiABEd+frGdmxP8GcS9KAuxFJYD6wSAPuRiSBfFcw53taq0FjETFq10yD7lhNEr7+ZDg7V6NBB1EblIGM2mYalIWI2mYaNBZMUmUNk1RZwyRV1jBJlTUVSdWzmuyBaHeeVOd2rKUlEz4Bn1DYkgoWRtkAAAAASUVORK5CYII='

local function buildApplication(name, license)
    local C = Config.Server
    local safeName = tostring(name or '未知玩家'):gsub('[\r\n]', ' ')

    local items = {}
    local function addText(text, opts)
        if not text or text == '' then return end
        local block = {
            type = 'TextBlock',
            text = text,
            wrap = true,
            color = C.textColor or 'light',
            horizontalAlignment = 'Left',
        }
        if opts then
            for k, v in pairs(opts) do block[k] = v end
        end
        table.insert(items, block)
    end

    local function step(text, separator)
        table.insert(items, {
            type = 'ColumnSet', spacing = 'Large', separator = separator,
            columns = {
                { type = 'Column', width = '10px', verticalContentAlignment = 'Center', items = {
                    { type = 'Image', url = neon, width = '10px', height = '30px', altText = '' },
                } },
                { type = 'Column', width = 'stretch', spacing = 'Small', verticalContentAlignment = 'Center', items = {
                    { type = 'TextBlock', text = text, color = 'Light', size = 'Medium', weight = 'Bolder', wrap = true },
                } },
            },
        })
    end
    addText('白名单申请', { size = 'Large', weight = 'Bolder', spacing = 'None' })
    addText(safeName .. '，欢迎来到' .. (C.name or '本服务器') .. '！首次进服前，请先联系管理组开通白名单。', { spacing = 'Small' })

    step('1. 复制许可证码', true)
    addText('点击下方输入框，按 Ctrl+A 全选，再按 Ctrl+C 复制。', { spacing = 'Small' })
    -- 输入框仅供复制，审核使用服务端获取的主 License。
    table.insert(items, {
        type = 'Input.Text',
        id = 'licenseForCopy',
        value = license,
        spacing = 'Small',
    })
    step('2. 私信管理员', false)
    addText('点击下方「KOOK」或「QQ群」，把游戏昵称和完整许可证码私发给管理员。请勿发到群聊。', { spacing = 'Small' })

    local actions = {}
    for _, link in ipairs({
        { title = 'KOOK', url = C.kookUrl, icon = headphones },
        { title = 'QQ群', url = C.qqGroupUrl, icon = chat },
        { title = 'YY语音', url = C.yyUrl, icon = wave },
    }) do
        if link.url and link.url ~= '' then
            table.insert(actions, {
                type = 'Action.OpenUrl',
                title = link.title,
                url = link.url,
                iconUrl = link.icon,
                style = 'default',
            })
        end
    end

    local body = { { type = 'Container', items = items } }
    if #actions > 0 then
        table.insert(body, { type = 'ActionSet', horizontalAlignment = 'Left', spacing = 'Medium', actions = actions })
    end
    table.insert(body, {
        type = 'TextBlock', text = '已提交申请？', weight = 'Bolder',
        color = 'Light', wrap = true, separator = true, spacing = 'Large',
    })
    table.insert(body, {
        type = 'TextBlock', text = '保持此页面打开即可。审核通过后会自动进服，无需重复提交。',
        color = C.textColor or 'light', wrap = true, spacing = 'Small',
    })
    return { type = 'AdaptiveCard', version = '1.2', body = body }
end

-- ============================================================
-- 玩家连接流程
-- 本服黑名单 → 联盟核查与裁决 → 可选白名单审核
-- ============================================================
local nextApplication = 0
local function allocateId()
    nextApplication = nextApplication + 1
    return nextApplication
end
local function resumeApplication(entry)
    local license,deferrals=entry.license,entry.deferrals
    if pending[license]~=entry then return end
    if not whitelistEnabled() or namedEntry(db.whitelist,entry.ids) or authBlocked() or namedEntry(db.blacklist,entry.ids) then
        return finishPending(license)
    end
    entry.review,entry.fault,entry.blocked,entry.checking=false,false,false,false
    entry.applicationId,entry.ts=allocateId(),os.time()
    local id=entry.applicationId
    deferrals.update('正在加载白名单申请...')
    SetTimeout(300,function()
        if pending[license]~=entry or entry.applicationId~=id or entry.blocked or entry.review then return end
        local ok=pcall(function() deferrals.presentCard(buildApplication(entry.name,license),function() end) end)
        if not ok and pending[license]==entry then
            finishPending(license,'白名单申请页面加载失败，请重新连接，或将下方许可证码私发给管理组。\n\n'..license)
        end
    end)
end

alliance = CreateAccessGuardAlliance({
    resume=resumeApplication,metric=metric,
    db = db, pending = pending, audit = addAudit, dirty = markDirty, finish = finishPending,
    ids = parseIdentifiers, name = getNameByLicense, group = getGroup, admin = isAdmin,
    allocateId = allocateId, trim = trim, normalize = normalizeLicense,
    whitelisted = function(lic,ids)
        return namedEntry(db.whitelist,ids or (pending[lic] and pending[lic].ids) or db.players[lic] or {license=lic})
    end,
    blacklisted = function(lic,ids)
        return namedEntry(db.blacklist,ids or (pending[lic] and pending[lic].ids) or db.players[lic] or {license=lic})
    end,
})

AddEventHandler('playerConnecting', function(name, setKickReason, deferrals)
    local src = source
    deferrals.defer()
    Wait(0)

    -- 连接初期玩家标识符可能尚未就绪，延后读取；仍缺失时再等一帧重试。
    local ids = parseIdentifiers(src)
    if not ids.license then
        Wait(0)
        ids = parseIdentifiers(src)
    end

    local license = ids.license
    if not license then
        deferrals.done('❌ 无法获取你的许可证标识（license），请重启 FiveM 后重试。')
        return
    end
    indexPair(license, ids.license2)

    local bl = namedEntry(db.blacklist,ids)
    if bl then
        addAudit('blacklist_block', '系统', '', name, license, '黑名单拦截：' .. blacklistReasonText(bl.reason))
        deferrals.done(blacklistDenyMessage(bl.reason))
        return
    end

    if pending[license] then
        alliance.abandon(pending[license], '被新连接替换')
        finishPending(license, '连接已被新的请求替换，请重新连接。')
    end
    local entry = {
        applicationId = allocateId(), checking = true,
        deferrals = deferrals,
        name = name,
        license = license,
        ids = ids,
        ts = os.time(),
        src = src, -- 临时连接编号，用于判断玩家是否已取消连接。
    }
    pending[license] = entry
    local okCheck, proceed = pcall(alliance.admit, entry)
    if pending[license] ~= entry then return end
    if not okCheck then
        print('[AccessGuard] 联盟准入处理异常，已结束本次连接')
        finishPending(license, '准入服务暂时异常，请稍后重新连接。')
        return
    end
    if proceed then resumeApplication(entry) end
end)

-- 检查等待中的连接、名单状态和审核超时。
CreateThread(function()
    while true do
        local interval = (Config.Whitelist and tonumber(Config.Whitelist.pollInterval)) or 2000
        Wait(math.max(interval, 500))
        local now = os.time()
        local timeout = (Config.Whitelist and tonumber(Config.Whitelist.timeout)) or 300
        alliance.cleanup(now)
        for lic, entry in pairs(pending) do
            -- 临时连接的名称和标识符均不可用时，视为已断开。
            local gone = false
            if entry.src then
                local nm = GetPlayerName(entry.src)
                if nm == nil or nm == '' then
                    local okIds, idList = pcall(GetPlayerIdentifiers, entry.src)
                    local idCount = (okIds and type(idList) == 'table') and #idList or 0
                    if idCount == 0 then gone = true end
                end
            end
            if gone then
                alliance.abandon(entry, '取消连接')
                pending[lic] = nil -- 移除已断开的连接。
            else
                local bl = namedEntry(db.blacklist,entry.ids)
                if bl then
                    addAudit('blacklist_block', '系统', '', entry.name, lic, '黑名单拦截：' .. blacklistReasonText(bl.reason))
                    finishPending(lic, blacklistDenyMessage(bl.reason))
                elseif authBlocked() then
                    alliance.abandon(entry,'联盟认证不可用')
                    finishPending(lic,'联盟服务认证异常，请联系服务器管理员。')
                elseif entry.review or entry.blocked or alliance.busy(lic) then
                    -- 核查和裁决期间由联盟服务处理，轮询不能放行。
                elseif not whitelistEnabled() or namedEntry(db.whitelist,entry.ids) then
                    finishPending(lic, nil)
                elseif now - entry.ts >= timeout then
                    finishPending(lic, '⏰ 等待白名单审核超时。请选中并复制下方完整许可证码，私发给管理组，审核通过后重新连接。\n\n' .. lic)
                end
            end
        end
    end
end)

-- ============================================================
-- 记录成功进服的玩家档案
-- ============================================================
AddEventHandler('playerJoining', function(oldId)
    local src = source
    local name = GetPlayerName(src) or '未知玩家'
    local ids = parseIdentifiers(src)
    if not ids.license then return end
    alliance.joined(src,ids.license,oldId)

    local now = os.time()
    local p = db.players[ids.license]
    if not p then
        p = { license = ids.license, firstJoin = now, joinCount = 0 }
        db.players[ids.license] = p
    end
    for _, t in ipairs(ID_TYPES) do
        if ids[t] then p[t] = ids[t] end
    end
    indexPair(ids.license, ids.license2)
    p.name = name
    p.lastJoin = now
    p.joinCount = (p.joinCount or 0) + 1
    markDirty('players')

    if Config.Storage.auditJoin == true then
        addAudit('join', '系统', '', name, ids.license, '进服成功（累计第 ' .. p.joinCount .. ' 次）')
    end
end)

-- ============================================================
-- 管理面板数据
-- ============================================================
local function countMap(key)
    if totals[key] then return totals[key] end
    local n=0
    for _ in pairs(db[key]) do n=n+1 end
    totals[key]=n
    return n
end

local function overviewData()
    if not recentHits then
        recentHits={}
        for _,v in pairs(db.intercepts) do
            if #recentHits<5 or v.lastAt>recentHits[5].lastAt then
                recentHits[#recentHits+1]=v
                table.sort(recentHits,function(a,b) return a.lastAt>b.lastAt end)
                recentHits[6]=nil
            end
        end
    end
    local recentAudit={}
    for i=1,math.min(6,#db.audit) do
        local row=copyTable(db.audit[i])
        row.timeStr=fmtTime(row.time)
        recentAudit[i]=row
    end
    local t=today()
    return {today={intercepts=t.intercepts,unique=t.unique,errors=t.errors},recentIntercepts=recentHits,recentAudit=recentAudit}
end

local function buildDashboard(src, tab, myIds)
    local now = os.time()

    local enabled=whitelistEnabled()
    local summary=alliance.summary(src)
    summary.onlineInterval=Config.Alliance.onlineInterval
    -- 等待审核
    local pendingList = {}
    for lic, e in pairs(pending) do
        if enabled and not e.checking and not e.blocked and not e.review then
            pendingList[#pendingList + 1] = {
                license = lic, name = e.name, ids = e.ids, ts = e.ts, waited = now - e.ts,
                applicationId = e.applicationId, review = e.review or false, alliance = alliance.state(lic),
            }
        end
    end
    table.sort(pendingList, function(a, b) return a.ts < b.ts end)

    local sessions = GetPlayers()
    -- 在线玩家
    local online = {}
    if not tab or tab == 'online' then
        for _, sid in ipairs(sessions) do
            local id = tonumber(sid)
            if id then
                local ids = parseIdentifiers(id)
                local lic = ids.license or ''
                local p = db.players[lic]
                online[#online + 1] = {
                    alliance = alliance.state(lic,true),
                    serverId = id,
                    name = GetPlayerName(id) or '未知',
                    group = getGroup(id),
                    ping = GetPlayerPing(id),
                    ids = ids,
                    license = lic,
                    whitelisted = enabled and namedEntry(db.whitelist,ids) ~= nil,
                    blacklisted = namedEntry(db.blacklist,ids) ~= nil,
                    rejected = enabled and db.rejections[lic] ~= nil,
                    joinCount = p and p.joinCount or 0,
                    firstJoinStr = p and fmtTime(p.firstJoin) or '',
                    lastJoinStr = p and fmtTime(p.lastJoin) or '',
                }
            end
        end
        table.sort(online, function(a, b) return a.serverId < b.serverId end)
    else
        online = nil
    end

    -- 白名单
    local whitelist = {}
    if enabled and (not tab or tab == 'whitelist') then
        for _, v in pairs(db.whitelist) do
            local c = copyTable(v)
            c.addedAtStr = fmtTime(v.addedAt)
            whitelist[#whitelist + 1] = c
        end
        table.sort(whitelist, function(a, b) return (a.addedAt or 0) > (b.addedAt or 0) end)
    else
        whitelist = nil
    end

    -- 黑名单
    local blacklist = {}
    if not tab or tab == 'blacklist' then
        for _, v in pairs(db.blacklist) do
            local c = copyTable(v)
            c.atStr = fmtTime(v.at)
            blacklist[#blacklist + 1] = c
        end
        table.sort(blacklist, function(a, b) return (a.at or 0) > (b.at or 0) end)
    else
        blacklist = nil
    end

    -- 拒绝名单
    local rejections = {}
    if enabled and (not tab or tab == 'rejections') then
        for _, v in pairs(db.rejections) do
            local c = copyTable(v)
            c.atStr = fmtTime(v.at)
            rejections[#rejections + 1] = c
        end
        table.sort(rejections, function(a, b) return (a.at or 0) > (b.at or 0) end)
    else
        rejections = nil
    end

    -- 玩家档案
    local players = {}
    if not tab or tab == 'players' then
        for _, v in pairs(db.players) do
            local c = copyTable(v)
            c.firstJoinStr = fmtTime(v.firstJoin)
            c.alliance = alliance.state(v.license)
            c.lastJoinStr = fmtTime(v.lastJoin)
            c.whitelisted = enabled and namedEntry(db.whitelist,v) ~= nil
            c.blacklisted = namedEntry(db.blacklist,v) ~= nil
            c.rejected = enabled and db.rejections[v.license] ~= nil
            players[#players + 1] = c
        end
        table.sort(players, function(a, b) return (a.lastJoin or 0) > (b.lastJoin or 0) end)
    else
        players = nil
    end

    -- 操作日志（最近 200 条）
    local audit = {}
    if not tab or tab == 'audit' then
        for i = 1, math.min(#db.audit, 200) do
            local v = db.audit[i]
            audit[#audit + 1] = {
                timeStr = fmtTime(v.time),
                action = v.action,
                actorName = v.actorName,
                actorLicense = v.actorLicense,
                targetName = v.targetName,
                targetLicense = v.targetLicense,
                detail = v.detail,
            }
        end
    else
        audit = nil
    end

    return {
        now = now,
        alliance = summary,
        serverName = Config.Server.name,
        whitelistEnabled = enabled,
        ui = {defaultTheme=Config.UI.defaultTheme, rememberTheme=Config.UI.rememberTheme},
        overview = tab=='overview' and overviewData() or nil,
        nowStr = fmtTime(now),
        me = {
            name = GetPlayerName(src) or '',
            license = (myIds or parseIdentifiers(src)).license or '',
            group = getGroup(src),
        },
        stats = {
            waiting = #pendingList,
            online = #sessions,
            whitelist = enabled and countMap('whitelist') or 0,
            blacklist = countMap('blacklist'),
            rejections = enabled and countMap('rejections') or 0,
            players = countMap('players'),
        },
        pending = pendingList,
        online = online,
        whitelist = whitelist,
        blacklist = blacklist,
        rejections = rejections,
        players = players,
        audit = audit,
    }
end

-- ============================================================
-- 本服应急解封命令
-- 用法：AccessGuard_unban <license:xxx>。解除本服黑名单，白名单开启时同时清除拒绝记录。
-- ============================================================
RegisterCommand('AccessGuard_unban', function(source, args)
    if source ~= 0 and not isAdmin(source) then return end
    local lic = normalizeLicense(args[1] or '')
    if lic == '' then
        print('[AccessGuard] 用法：AccessGuard_unban <license:xxx>')
        return
    end
    local hit = false
    local removed = {}
    local blockedKey=storedLicense(db.blacklist,lic)
    if db.blacklist[blockedKey] then
        local name = db.blacklist[blockedKey].name or ''
        removeLinked(db.blacklist,blockedKey)
        markDirty('blacklist')
        hit = true
        removed[#removed+1] = name ~= '' and ('黑名单（' .. name .. '）') or '黑名单'
    end
    local rejectionKey=storedLicense(db.rejections,lic)
    if whitelistEnabled() and db.rejections[rejectionKey] then
        removeLinked(db.rejections,rejectionKey)
        markDirty('rejections')
        hit = true
        removed[#removed+1] = '拒绝记录'
    end
    local actor = source == 0 and '控制台' or (GetPlayerName(source) or '管理员')
    local actorLicense = source == 0 and '' or (parseIdentifiers(source).license or '')
    if hit then
        addAudit('blacklist_remove', actor, actorLicense, '', lic, '后台解除：' .. table.concat(removed, '、'))
    end
    print(('[AccessGuard] 已解除 %s 的黑名单/拒绝记录：%s'):format(lic, hit and '成功' or '该 license 不在名单中'))
end, true)

local function openPanel(src)
    if src==0 then return end
    if not isAdmin(src) then
        return TriggerClientEvent('AccessGuard:notify', src, '你没有权限打开联盟封禁管理面板。')
    end
    TriggerClientEvent('AccessGuard:openPanel', src)
end
RegisterCommand(Config.Admin.command, function(src) openPanel(src) end, false)
RegisterNetEvent('AccessGuard:requestPanel',function() openPanel(source) end)
RegisterNetEvent('AccessGuard:requestCommand',function()
    local src = source
    if not isAdmin(src) then return end -- 只给管理员下发命令提示
    TriggerClientEvent('AccessGuard:commandName',src,Config.Admin.command)
end)
print(('[AccessGuard] v3.0.0 | 联盟准入必检 | 本服黑名单常开 | 白名单：%s | /%s'):format(whitelistEnabled() and '开启' or '关闭',Config.Admin.command))
local whitelistActions={approve=true,reject=true,whitelist_add=true,whitelist_remove=true,whitelist_import=true,rejection_remove=true}
local latentActions={alliance_local=true,alliance_list_bans=true,alliance_my_bans=true,alliance_my_unban_requests=true}

RegisterNetEvent('AccessGuard:nui', function(reqId, action, payload)
    local src = source
    local actorIds = parseIdentifiers(src)
    if not isAdmin(src, actorIds) then
        TriggerClientEvent('AccessGuard:nuiResponse', src, reqId, false, '❌ 你没有权限执行此操作')
        return
    end
    if type(payload) ~= 'table' then payload = {} end

    local actorName = GetPlayerName(src) or '管理员'
    local actorLicense = actorIds.license or ''

    local function send(ok, value)
        if ok then
            -- 大列表分帧传输，避免阻塞普通游戏事件。
            if TriggerLatentClientEvent and latentActions[action] then
                return TriggerLatentClientEvent('AccessGuard:nuiResponse', src, 1000000, reqId, true, value or {})
            end
            TriggerClientEvent('AccessGuard:nuiResponse', src, reqId, true, value or {})
        else
            TriggerClientEvent('AccessGuard:nuiResponse', src, reqId, false, value)
        end
    end
    -- 同步响应：入口已校验权限与身份，不再重复查询。
    local function respond(result) send(true, result) end
    local function fail(msg) send(false, msg) end
    -- 异步回调：返回前复核身份与权限，避免玩家断开或被降权后继续回包。
    local function stillSameAdmin()
        local ids = parseIdentifiers(src)
        return ids.license == actorLicense and isAdmin(src, ids)
    end
    local function respondLater(result)
        if stillSameAdmin() then send(true, result) end
    end
    local function failLater(msg)
        if stillSameAdmin() then send(false, msg) end
    end

    if type(action) == 'string' and action:sub(1,9) == 'alliance_' then
        return alliance.handle(src, action, payload, actorName, actorLicense, respondLater, failLater)
    end
    if not whitelistEnabled() and whitelistActions[action] then return fail('本服白名单功能未开启') end
    if action == 'approve' or action == 'reject' then
        local entry = pending[normalizeLicense(payload.license)]
        if not entry or alliance.busy(entry.license) or entry.blocked or entry.review or entry.applicationId ~= payload.applicationId then
            return fail('申请已处理或玩家已重新连接，请查看最新列表')
        end
    end
    if action == 'dashboard' then
        respond(buildDashboard(src, payload.tab, actorIds))

    elseif action == 'approve' then
        local lic = resolveLicense(payload.license)
        if lic == '' then return fail('请输入有效主 License；License2 需要已有玩家对应记录') end
        local note = trim(payload.note)
        if note == '' then note = '面板点击通过' end
        doApprove(lic, actorName, actorLicense, note)
        respond({ message = '✅ 已通过，玩家将自动进入服务器' })

    elseif action == 'reject' then
        local lic = resolveLicense(payload.license)
        if lic == '' then return fail('请输入有效主 License；License2 需要已有玩家对应记录') end
        doReject(lic, actorName, actorLicense, payload.reason)
        respond({ message = '已拒绝，并记入拒绝名单' })

    elseif action == 'whitelist_add' then
        local lic = resolveLicense(payload.license)
        if lic == '' then return fail('请输入有效主 License；License2 需要已有玩家对应记录') end
        if pending[lic] and (pending[lic].blocked or alliance.busy(lic) or pending[lic].review) then
            return fail('该玩家正在联封核查或拦截中，请先处理联盟记录')
        end
        if db.whitelist[lic] then return fail('该玩家已在白名单中') end
        doApprove(lic, actorName, actorLicense, payload.note)
        respond({ message = '✅ 已加入白名单' })

    elseif action == 'whitelist_remove' then
        local lic = storedLicense(db.whitelist,payload.license)
        if not db.whitelist[lic] then return fail('该玩家不在白名单中') end
        local name = db.whitelist[lic].name or ''
        removeLinked(db.whitelist,lic)
        markDirty('whitelist')
        addAudit('whitelist_remove', actorName, actorLicense, name, lic, '移出白名单')
        respond({ message = '已移出白名单' })

    elseif action == 'whitelist_import' then
        local lines = {}
        for line in tostring(payload.text or ''):gmatch('[^\r\n]+') do
            if #lines >= 2000 then return fail('单次最多导入 2000 行，请分批导入') end
            lines[#lines + 1] = line
        end
        local added, skipped, invalid = 0, 0, 0
        for _, line in ipairs(lines) do
            local rawLic, rawNote = line:gsub('，', ',', 1):match('^%s*([^,%s]+)%s*,?%s*(.*)$')
            local lic = resolveLicense(rawLic or '')
            if not lic:match('^license:%x+$') then
                invalid = invalid + 1
            elseif db.whitelist[lic] or (pending[lic] and (pending[lic].blocked or alliance.busy(lic) or pending[lic].review)) then
                skipped = skipped + 1
            else
                doApprove(lic, actorName, actorLicense, trim(rawNote or ''), true)
                added = added + 1
            end
        end
        local summary = ('新增 %d 条，已存在跳过 %d 条，无效 %d 条'):format(added, skipped, invalid)
        addAudit('whitelist_import', actorName, actorLicense, '', '', '批量导入白名单：' .. summary)
        respond({ message = '批量导入完成：' .. summary })

    elseif action == 'blacklist_add' then
        local lic = resolveLicense(payload.license)
        if lic == '' then return fail('请输入有效主 License；License2 需要已有玩家对应记录') end
        if payload.applicationId and not alliance.current(lic, payload.applicationId) then
            return fail('申请已处理或连接已变更')
        end
        if payload.submitAlliance then
            local err = alliance.validateSubmit(src, lic, payload)
            if err then return fail(err) end
        end
        alliance.localBan(lic, actorName, actorLicense)
        doBlacklistAdd(lic, actorName, actorLicense, payload.reason, payload.name)
        if payload.submitAlliance then
            return alliance.submit(lic, payload, actorName, actorLicense, respondLater, failLater, true)
        end
        respond({ message = '⛔ 已加入黑名单' })

    elseif action == 'blacklist_remove' then
        local lic = storedLicense(db.blacklist,payload.license)
        if not db.blacklist[lic] then return fail('该玩家不在黑名单中') end
        local name = db.blacklist[lic].name or ''
        removeLinked(db.blacklist,lic)
        markDirty('blacklist')
        addAudit('blacklist_remove', actorName, actorLicense, name, lic, '解除黑名单')
        respond({ message = '已解除黑名单' })

    elseif action == 'rejection_remove' then
        local lic = storedLicense(db.rejections,payload.license)
        if not db.rejections[lic] then return fail('该记录不存在') end
        local r = db.rejections[lic]
        db.rejections[lic] = nil
        markDirty('rejections')
        addAudit('rejection_remove', actorName, actorLicense, r.name or '', lic, '移出拒绝名单：' .. (r.reason or ''))
        respond({ message = '已移出拒绝名单' })

    elseif action == 'kick' then
        local target = tonumber(payload.serverId)
        if not target or GetPlayerName(target) == nil then return fail('该玩家已不在线') end
        local tname = GetPlayerName(target) or ''
        local tlic = parseIdentifiers(target).license or ''
        if tlic == '' or tlic ~= payload.license then return fail('玩家已更换，请刷新后重试') end
        local reason = trim(payload.reason)
        DropPlayer(target, reason ~= '' and reason or '你已被管理员移出服务器')
        addAudit('kick', actorName, actorLicense, tname, tlic, '移出服务器：' .. (reason ~= '' and reason or '未填写原因'))
        respond({ message = '已移出该玩家' })

    else
        return fail('未知操作：' .. tostring(action))
    end
end)
