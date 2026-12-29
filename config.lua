-- AccessGuard | 服务端配置，请勿公开密钥和个人授权信息。
-- 常用设置：填写联盟密钥 → 选择封禁处理方式 → 决定是否要求玩家过白。

Config = {}

-- 01 · 联盟封禁
Config.Alliance = {
    -- 联盟 API 密钥（必填）。未填写或认证失败时拒绝新连接，不使用下方故障策略。
    apiKey = '你的联盟 API key',

    -- ① 连接时，联盟明确返回「已封禁」怎么办？
    -- 'block'  ：直接拦截，不进入待裁决。
    -- 'review' ：进入「待裁决」，由管理员决定是否放行本次连接。
    -- 此设置与是否过白无关。已有本服长期豁免的玩家不受联盟封禁拦截。
    banMode = 'review',

    -- ② 联盟超时或临时故障，无法确认封禁状态怎么办？
    -- 'smart'      ：转入「待裁决」人工核查，不判定玩家已被封禁。
    -- 'strict'     ：拒绝本次连接，请玩家稍后重试。
    -- 'permissive' ：记录异常，继续执行本服准入规则。
    failureMode = 'smart',

    -- 等待时间（秒）。等待裁决超时只断开本次连接，不自动拉黑。
    reviewTimeout = 300,  -- 等待管理员处理的最长时间。
    banCardDuration = 30,  -- 直接拦截时，封禁通知显示多久。

    -- 联盟查询与后台复查。在线发现新封禁只通知管理员裁决，不自动踢人。
    identifiers = { 'license', 'license2', 'steam' },  -- 只查询玩家实际拥有的标识符。
    timeout = 5000,  -- 请求超时时间（毫秒，含排队时间），实际生效范围 1000–10000。
    onlineInterval = 300,  -- 在线玩家复查间隔（秒）。
    onlineRetry = 60,  -- 查询失败后的重试间隔（秒）。
    statsInterval = 300,  -- 全网封禁总数刷新间隔（秒）。

    -- 缓存可减少重复请求。管理员手动复查时始终重新查询。
    cacheEnabled = true,  -- true 使用缓存，false 不使用缓存。
    normalCache = 300,  -- 未发现封禁的结果保留多久（秒）。
    bannedCache = 600,  -- 已确认封禁的结果保留多久（秒）。
}

-- 02 · 本服白名单
-- ③ 通过联盟核查后，玩家还需要申请过白吗？
-- true  ：需要。已过白直接进入，未过白显示申请卡片。
-- false ：不需要。隐藏白名单相关菜单，保留名单数据。
-- 「仅本次放行」只通过联盟核查，不会给玩家添加白名单资格。
Config.Whitelist = {
    enabled = true,
    timeout = 300,  -- 等待白名单审核的最长时间（秒）。
    pollInterval = 2000,  -- 本地审核队列检查间隔（毫秒），不会触发联盟请求。
}

-- 03 · 管理面板与权限
Config.Admin = {
    command = 'AccessGuard',  -- 打开面板的聊天命令，填写时不带 /。

    -- 谁能打开面板？以下任意一项匹配即可。{} 表示不通过这一项授权。
    esxGroups = { 'admin', 'superadmin', 'owner' },  -- 允许打开面板的 ESX 权限组。
    acePermissions = {},  -- 允许打开面板的 ACE 权限名，例如 { 'AccessGuard.admin' }。
    licenses = {},  -- 单独授权的管理员标识符，例如 { 'license:完整许可证码' }。

    -- ============================================================
    -- 高级权限设置
    -- 注意：如不熟悉 FiveM ACE 权限机制及相关配置，请保持默认设置，切勿随意修改。
    -- 错误的配置可能导致管理员权限失效，或向非授权人员授予管理权限。
    -- ============================================================
    
    -- 是否识别 FiveM 专用权限？以下是服务器端 ACE 配置示例，支持权限组继承。
    -- add_ace group.admin AccessGuard.serveradmin allow
    useServerAdmin = true,  -- 开启后，持有 serveradmin 权限的人可管理本服名单、提交联盟封禁和申请解封。
    -- add_ace group.owner AccessGuard.serverowner allow
    useServerOwner = true,  -- 开启后，持有 serverowner 权限的人可管理本服名单及全部联盟功能，包括长期豁免。

    -- 谁能提交联盟封禁、申请解封或管理豁免？下方为已有面板权限的人员单独授权。
    -- 每行只需满足 ace、groups、licenses 中的一项。
    -- groups 填 ESX 组名，例如 { 'admin', 'superadmin' }；licenses 填完整的主 License，不填 License2。
    -- 各授权方式独立生效，关闭一个开关不会取消其他方式授予的权限。
    permissions = {
        owner  = { ace = 'AccessGuard.alliance.owner',  groups = { 'owner' }, licenses = {} },  -- 服主：管理本服豁免，并拥有下方两项权限。
        submit = { ace = 'AccessGuard.alliance.submit', groups = {}, licenses = {} },  -- 提交联盟封禁申请。
        unban  = { ace = 'AccessGuard.alliance.unban',  groups = {}, licenses = {} },  -- 提交联盟解封申请。
    },
}

-- 04 · 服务器信息与申请卡片
Config.Server = {
    name = '服务器名称',  -- 管理面板和白名单申请卡片显示的服务器名称。
    textColor = 'light',  -- 申请卡片的文字颜色。light 为浅色，dark 为深色。

    -- 填写社区邀请链接。留空时不显示对应按钮。
    kookUrl = 'https://kook.vip/nfHOqy',  -- KOOK 邀请链接。
    qqGroupUrl = 'https://qun.qq.com/your-group-link',  -- QQ群邀请链接。
    yyUrl = 'https://www.yy.com/your-yy-channel',  -- YY 频道链接。
}

-- 05 · 面板主题
Config.UI = {
    defaultTheme = 'light',  -- 默认主题：light 为日间模式，dark 为夜间模式。
    rememberTheme = true,  -- true：记住每位管理员的主题选择；false：每次打开都使用默认主题。
}

-- 06 · 本地数据保留期限与数量
Config.Storage = {
    maxAuditRecords = 2000,  -- 最多保留多少条操作日志，超出后删除最早的记录。
    auditJoin = false,  -- 是否在操作日志中记录「进服成功」。false 只更新玩家档案，不写审计；true 每次进服记一条。
    maxInterceptRecords = 2000,  -- 最多保留多少名玩家的联盟拦截记录，同一玩家多次拦截合并计数。
    statisticsDays = 30,  -- 每日统计保留天数，按服务器本地日期计算。
}
