--[[
    AccessGuard 客户端：管理面板的打开、关闭与输入焦点。
    转发面板请求和服务端响应，显示命令提示与管理员通知。
]]

local isOpen = false
local reqId = 0
local callbacks = {}

-- 大列表请求由服务端通过 TriggerLatentClientEvent 回传，放宽等待时间。
local slowActions = {
    alliance_local = true,
    alliance_list_bans = true,
    alliance_my_bans = true,
    alliance_my_unban_requests = true,
}
local DEFAULT_TIMEOUT = 15000
local SLOW_TIMEOUT = 45000

RegisterNUICallback('fetch', function(data, cb)
    reqId = reqId + 1
    local id = reqId
    local action = type(data) == 'table' and data.action or ''
    local payload = type(data) == 'table' and data.payload or {}
    local slow = slowActions[action] == true
    callbacks[id] = cb
    SetTimeout(slow and SLOW_TIMEOUT or DEFAULT_TIMEOUT, function()
        if callbacks[id] then
            callbacks[id] = nil
            cb({ ok = false, result = slow and '请求超时：数据量较大仍在传输，请稍后刷新重试' or '请求超时，请核对最新状态' })
        end
    end)
    TriggerServerEvent('AccessGuard:nui', id, action, payload)
end)

RegisterNetEvent('AccessGuard:nuiResponse', function(id, ok, result)
    local cb = callbacks[id]
    if cb then
        callbacks[id] = nil
        cb({ ok = ok, result = result })
    end
end)

RegisterNetEvent('AccessGuard:openPanel', function()
    if isOpen then return end
    isOpen = true
    SetNuiFocus(true, true)
    SendNUIMessage({ action = 'open' })
end)

RegisterNUICallback('close', function(_, cb)
    isOpen = false
    SetNuiFocus(false, false)
    SendNUIMessage({ action = 'close' })
    cb('ok')
end)

local suggestion
RegisterNetEvent('AccessGuard:commandName', function(command)
    if type(command) ~= 'string' or not command:match('^[%w_-]+$') then return end
    suggestion = '/' .. command
    TriggerEvent('chat:addSuggestion', suggestion, '打开联盟封禁管理面板（仅管理员）')
end)

RegisterNetEvent('AccessGuard:notify', function(msg)
    print('[AccessGuard] ' .. tostring(msg))
    TriggerEvent('chat:addMessage', {
        color = { 72, 233, 181 },
        multiline = true,
        args = { '【AccessGuard】', tostring(msg) },
    })
end)

AddEventHandler('onResourceStop', function(name)
    if name ~= GetCurrentResourceName() then return end
    if suggestion then TriggerEvent('chat:removeSuggestion', suggestion) end
    if isOpen then
        SetNuiFocus(false, false)
        isOpen = false
    end
end)

CreateThread(function()
    TriggerServerEvent('AccessGuard:requestCommand')
end)
