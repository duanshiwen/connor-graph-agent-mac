# 财务对话首轮基线

对照 Android 9737cd01 和 Mac 45aae5d3。验收用个人账本 CNY，Asia/Shanghai，资产账户微信零钱（期初未知），支出分类餐饮、咖啡、交通。金额以下均以分计。

|动作|Android|Mac|边界|
|---|---|---|---|
|查询及入账|LedgerService.summary / record|AccountLedgerService.summary / record|按业务日与账本时区。请求决定流水 ID，保留原请求重试。账户和分类都是真实分录账户|
|预算|budgetPreview / createBudget|budgetPreview / createBudget|按预算分别读取有效额度、已纳入净费用和剩余。不能合计重叠范围|
|更正|LedgerTools.kt|AccountLedgerTools.swift|区分改草案与修订正式流水。分摊没有专用语义时保留核对，不能伪装退款|
|写权限|LEDGER_RUN_SCOPE + inContext|account-ledger-v2 + inContext|工具的账号校验和通用审批不能证明用户确认了特定草案。私密本地输入不传模型，不进入聊天同步或通用记忆|
|提醒|LedgerBudgetAlertDelivery|AccountLedgerNotificationCoordinator|已有设备通知领取与同步校验。不能把设备授权视为会话约定，也不能把设备级领取视为全局去重|

## 回归向量

1. 2026-06-03 咖啡 1600、地铁 400 → 咖啡改为 1800。旧预览不可提交，新预览合计 2200。确认两次仍仅两条。
2. 六月餐饮额度 150000，已记 118000 → 晚餐 6000 → 实际收回 3000。支持关联收回后应为 121000，剩 29000。八成事件仅一次。
3. 单笔从 7900 基点到 10100 基点，只显示最高档，回落再上穿不重复。
4. 换号、过期、撤回、未确认、计划消费、试算均零写入。无同步依据时不跨端主动投递。
