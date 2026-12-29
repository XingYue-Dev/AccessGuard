fx_version 'adamant'
game 'gta5'

author 'XingYue'
description 'AccessGuard · FiveM 联盟封禁管理系统（联盟封禁核查、人工裁决、封禁与解封申请、可选本服黑名单，过白审核系统）'
version '3.0.0'
lua54 'yes'

client_scripts {
    'client.lua'
}

server_scripts {
    'config.lua',
    'alliance_api.lua',
    'alliance_service.lua',
    'server.lua'
}

ui_page 'html/index.html'

files {
    'html/index.html',
    'html/style.css',
    'html/alliance.css',
    'html/alliance.js',
    'html/script.js'
}

escrow_ignore {
    'config.lua'
}

dependency '/assetpacks'
