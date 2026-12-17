# 显示控制与恢复

## 模块和私有 API

AppKit 负责菜单栏、快捷键和应用生命周期，SwiftUI 负责配置窗口。DisplayCore 负责配置、串行显示事务和恢复，DisplayBridge 动态查找私有类与函数。

- `CGVirtualDisplayDescriptor`、`CGVirtualDisplayMode`、`CGVirtualDisplaySettings`、`CGVirtualDisplay` 用于创建和持有虚拟屏。
- `CGSConfigureDisplayEnabled` 用于在 CoreGraphics 配置事务中启用或停用原显示器。
- 公共 CoreGraphics API 用于枚举在线/活动屏幕、读取模式、设置主屏和排列；ColorSync UUID 用于验证恢复目标。

动态查找可以在接口缺失时报告不可用，但不能保证其他 macOS 版本的兼容性。符号存在后仍需验证创建结果、实际模式和活动状态。

## 手动切换

每条配置代表名称、界面宽高和 HiDPI 开关，列表中未启用的配置不占用显示资源。同时只保留一个活动虚拟屏。

1. 验证配置、私有 API 和恢复进程状态。
2. 保存原显示器身份、排列和开机会话，原子写入恢复记录。
3. 创建目标虚拟屏，核对实际模式，设为主屏。
4. 停用原显示器，并等待在线/活动列表收敛。
5. 新屏就绪后才退役旧虚拟屏；相同且有效的配置不重复创建。

显示事务在独立串行队列执行，创建与释放之间保留稳定等待，虚拟屏至少存活 3 秒后才释放。配置更改只保存，不自动应用。远程客户端连接状态不参与事务。

在线和活动状态取自 `CGGetOnlineDisplayList` 与 `CGGetActiveDisplayList`，避免将无效显示器 ID 的布尔查询错误值误判为仍然活动。

## 恢复快捷键

`RestoreShortcut` 默认通过 Carbon 注册全局热键。主键区 9 与小键盘 9 分别注册，按下时核对事件签名和注册 ID。收到事件立即记日志，然后通过 `CFRunLoopPerformBlock` 和 `CFRunLoopWakeUp` 在主运行循环 common modes 调度恢复，区分 Carbon 未交付与恢复调用未执行。

用户可从菜单栏启用可选的输入监控。App 在系统授权后注册只读会话事件监听，过滤至恢复组合键，跳过自动重复和安全输入。两条通路收到同一次按键时合并为一次恢复。菜单可停用监听。

App 订阅 NSWorkspace 的系统/屏幕唤醒、用户会话恢复通知，以及 AppKit 的显示参数变化通知，等待 1 秒合并通知后重建处理器和注册。该操作不会触发显示恢复或虚拟屏切换。重注册前清理旧句柄；已收到的恢复请求不因重注册失败而丢失，退出时取消未执行请求并解除注册。注册错误独立提示，成功重注册只清除此前由快捷键产生的错误。

## 分辨率与配置迁移

当前格式 `resolutionVersion: 2` 保存界面分辨率。高清模式的实际像素为宽高各乘以 2，关闭后为 1 倍。校验保证实际宽高不超过 8192。

没有版本号的旧配置保存的是实际像素：读取高清配置时将宽高减半，保留显示效果；奇数旧像素值和未知格式拒绝读取，不做舍入。读取不改写原文件，下一次保存写入格式 2，防止重复迁移。损坏文件不会被静默替换。

## 恢复记录与独立进程

本地目录 `~/Library/Application Support/MinimalDisplay/` 存放配置、恢复记录、互斥锁和心跳。日志限制大小，不联网。

恢复记录包含原显示器 UUID、ID、原点、待恢复屏幕及开机会话标识。1.0.11 起还保存界面尺寸、帧缓冲像素尺寸、刷新率、显示模式 ID 和 I/O 标志，分别保留分辨率与缩放语义。禁用后 UUID 可能无法读取，仅在同次开机、已记账、当前离线且没有其他 UUID 占用时允许按保存的 ID 恢复。身份冲突或不同开机时拒绝回退。旧记录通过文件创建/修改时间确认是否属于本次开机。

独立 `MinimalDisplayRecovery` 子进程监控父进程和主线程心跳，不安装 LaunchAgent 或登录项。父进程结束后尝试恢复原屏幕；失败时保留记录并重试。主线程清醒时间超过 12 秒没有心跳时，恢复进程先结束自己的父进程，再恢复显示器，避免并发配置。系统睡眠时间不计入心跳超时。

主程序和恢复进程分别持锁。立即重启会等待正常恢复进程释放锁；自动清理孤儿进程前核对所属用户、App 标识、路径、PID、启动时间和会话，避免结束仍有合法主程序的助手。重复打开会激活已有实例。

恢复原显示器时，在同一 CoreGraphics 事务中显式设置原显示模式与排列；模式 ID 变化时按尺寸、像素、刷新率及隔行/拉伸属性匹配，找不到兼容模式则保留恢复记录并报告失败，不退回较低分辨率。主程序移除虚拟屏后再次核对并按需恢复模式，避免拓扑变化使物理屏重新选择模式。旧恢复记录缺少模式时仍可恢复启用状态及排列，但不会猜测原分辨率。

正常退出尝试恢复，最多等待 8 秒，成功、失败或超时均结束主程序；再次请求退出直接结束。尚未完成的恢复交给已有恢复进程。

## 故障与边界

CG 配置超时后停止进一步创建或移除虚拟屏，保留恢复记录并尝试恢复。WindowServer 本身卡死时无法保证修复，可能需要注销或重启。

App 恢复显示器排列，不操控其他应用窗口，窗口原位置依赖 macOS。切换后新插入的显示器不自动接管；需要先恢复再手动切换。

## 命令行、本机控制通道与 MCP

`MinimalDisplay.app` 获取 `app.lock` 后，在 `~/Library/Application Support/MinimalDisplay/ctl.sock` 启动本机 Unix 域套接字控制服务（权限 `0600`，通过 `getpeereid` 校验同用户 UID，换行分隔 JSON 协议）。

- **在线模式**：App 运行时，`minimal-display` 通过 `ctl.sock` 委派配置增删改排序、虚拟屏切换、物理屏恢复与应用退出。所有显示事务仍在 App 的串行队列中执行，并由运行中的 `MinimalDisplay.app` 持有 `CGVirtualDisplay` 对象与 `MinimalDisplayRecovery` 恢复守护进程。
- **离线模式**：App 未运行时，`status`、`displays`、`diagnose`、配置读写（短时持有 `app.lock` 防并发）与应急 `restore`（持有 `app.lock` 与 `guard.lock`）可在本地直接执行；`switch` 默认要求 App 运行，或通过 `--launch` 自动启动并等待恢复进程就绪。
- **MCP Server**：`minimal-display-mcp`（及 `minimal-display mcp` / `MinimalDisplay mcp`）提供基于 stdio 的 JSON-RPC 2.0 MCP 服务，将每个 MCP Tool 映射为对应的 `minimal-display ... --json` 子进程调用，使 CLI 成为唯一的逻辑与输出事实源。

只读诊断，不启动 GUI、不修改显示设置（兼容旧版 `--diagnose` 参数）：

```sh
build/1.0.16/MinimalDisplay.app/Contents/MacOS/minimal-display diagnose --json
build/1.0.16/MinimalDisplay.app/Contents/MacOS/MinimalDisplay --diagnose
```

应急恢复会实际更改显示设置，仅在需要时执行（App 运行时走控制通道；未运行时走应急恢复，兼容旧版 `--restore`）：

```sh
build/1.0.16/MinimalDisplay.app/Contents/MacOS/minimal-display restore
build/1.0.16/MinimalDisplay.app/Contents/MacOS/MinimalDisplay --restore
```

隔离的恢复进程验证方法见 [CONTRIBUTING.md](../CONTRIBUTING.md)。它不等同于真实关屏或异常恢复验收。
