# 快捷键数据模型

`FritCore.KeyCombo` 以 Meno 的 Foundation 模型为底。业务动作、插件 ID、菜单栏项目和冲突集合仍由各 App 保存。`KeyCodeNames` 提供 ANSI 默认名称和布局无关的功能/特殊键；实际键盘布局由 FritSystem 处理。

`KeyModifiers` 内部依次用 1、2、4、8 表示 control、option、shift、command。`carbonFlags` 与 `init(carbonFlags:)` 双向转换 Carbon 的 4096、2048、512、256；Caps Lock、Fn 等非这四种修饰键不参与转换。

JSON 解码接受 Meno 的 `{"rawValue":3}` 对象，以及旧 Stox、Proxi、Pop 的标量。数值 ≥ 256 按 Carbon 位解释，较小数值按紧凑位解释。额外的 `display` 字段会忽略，显示文字由模型和当前键盘布局重新产生。编码继续写 Meno 既有的对象格式，避免旧版 Meno 读不懂新设置；切换旧 Carbon 模型的 App 时，应连同读写一起替换，而不是让旧版 Carbon App 继续读取新格式。

`problem(osMajorVersion:minimum:)` 默认 `.commandOptionOrControl`，普通键要求 ⌘、⌥ 或 ⌃，F1–F20 可以单独用。`.any` 允许 Shift 组合；`.commandOrControl` 即使功能键也要求 ⌘ 或 ⌃。所有策略都遵守 macOS 15 开始只带 Option（含 Option+Shift）不能注册的系统限制。函数只返回问题，不请求权限或注册快捷键。

来源：Meno `Sources/MenoCore/Settings/KeyCombo.swift` 的模型、键名和 `Tests/MenoCoreTests/SettingsTests.swift` 的测试（51c1186）；对照 Stox `Sources/Stox/Hotkey.swift`（d97ddd9）、Proxi `Sources/Proxi/Models/AppConfig.swift` 和 `System/Hotkeys.swift`（f765bf4）、Pop `Pop/System/KeyCombo.swift` 与 `PopTests/ShortcutAndWindowTests.swift`（db38be6）。兼容样本的出处及限制见 [测试说明](../Tests/FritCoreTests/Fixtures/README.md)。

## macOS 录入与注册

每个 `HotkeyCenter(signature:)` 使用独立的四字节签名。用相同的 ID 重新注册组合，注册失败时原组合继续生效。使用 `unregister(id:)` 单独释放，或用 `unregisterAll()` 全部释放。

`ShortcutRecorder` 使用宿主 App 的本地化资源。同一 App 的录入器共享一个遵循 `ShortcutRecording` 的可观察对象，给 `activeRecorderID` 加 `@Published`。在 `suspendHotkeys` 中注销快捷键并暂停本地编辑快捷键，在 `didRecord` 中保存修改，在 `restoreHotkeys` 中按最新设置重新注册。Proxi 使用 `.commandOrControl`，Meno 和 Pop 使用 `.commandOptionOrControl`，Stox 使用 `.any`。

在 macOS 上手动验证以下场景。

1. 用两个签名各注册一个 ID 为 1 的不同组合，按键只触发对应动作。尝试改成已被占用的组合，检查返回值和旧组合。注销后原组合不再触发。
2. 两个录入器间快速切换，再切到同一 App 的另一个窗口输入文字，确认文字正常输入，原快捷键不变。另测切到别的 App 或关闭录入窗口。只在最后一个录入器退出后恢复全局快捷键，旧监听器不再截获输入。
3. 无修饰键的 Esc 取消，Delete 和向前删除清空。带 ⌘ 的同一按键按正常组合录入。切换键盘布局后重新显示，字母随布局变化，方向键和功能键保持不变。
