# M14 桌面操作优化（借鉴 freefall）；依赖升级

用户在 2026-12-16 决定：参照 walidboulanouar/freefall，给桌面电脑的 computer use 加四项（无障碍树元素编号、画面稳定后再截图且无变化不发图、批量动作、补齐动作），只编码，不提交。设计见 designs/04 §3.2。

## M14-0 依赖升级
- [x] beamai 7cd2455（2.2.1）→ 203c85d（v3.3.0）；beamai_extra bbf1a2b（2.9.0）→ 56f7d73（v3.1.0）；bitcask 208618d（6.7.3）→ 62198a3（16.1.2）。aihtml 已是最新。
- [x] bitcask 仓库已改成 umbrella 结构，`rebar.config` / `rebar.lock` 改为 `{git_subdir, …, "apps/bitcask"}`（旧写法会报 not a recognizable project）。
- [x] muse 没有直接用到 beamai 3.x 改动的 API（`strict_args` 缺省开启、`seed_memory` 改名、`invalid_tool_args` 格式），零代码改动；`scripts/check.sh` 全绿（eunit 1011/0，ct 179 通过 + 41 个跳过）。
- [ ] 部署前备份 `~/apps/muse` 的数据目录：bitcask 12.0 起元数据会懒升到 v7，升级后旧版本打不开数据目录。

## M14-1 无障碍树
- [x] 镜像：`at-spi2-core dbus-daemon python3-pyatspi python3-pil libreoffice-gtk3`；`desktop-init` 启动 at-spi-bus-launcher（地址写在 X 根窗口上），并设置 `SAL_USE_VCLPLUGIN=gtk3 GNOME_ACCESSIBILITY=1`；`gui` 设置同样的变量。
- [x] `computer/a11y.py`：`list` / `verify PATH`；只看显示中的窗口，限额 150 元素 / 4000 节点 / 8 秒，不读密码框，名字缺省用 description，LibreOffice root pane 的坐标校正，重复菜单去重。
- [x] `inspect` 动作：结果只有文字（`format_elements/1`）；元素存在 `computer-desktop-elements`，`forget/1` 时一并删除。
- [x] `element` 参数：发送输入前 verify，role 和 name 必须一致，点击当前中心；对不上返回 409 且不发输入；批量中途对不上则停止后续步骤。
- [x] 实测（Writer）：首次读取约 0.5 秒，90 个元素约 6.7 KB；对话框、菜单、工具栏、字体框的坐标与截图一致；按元素点击 Bold 后状态变为 checked。

## M14-2 等画面稳定 + 无变化不发图
- [x] 用 `settle_lines/1` 代替固定 1 秒：两张相同的探测图即视为稳定，最多 12 张；批量步骤之间最多 5 张。
- [x] 截图记录存 `sha256`；`skip_unchanged`（只有智能体工具开启）时，与最新截图相同就不发图、不存，返回 `unchanged`，`screenshotUrl` 指向原来那张。

## M14-3 批量动作
- [x] `actions`：1–10 步，只能是输入动作；与 `action` 二选一，也不能和顶层的动作字段混用；共用一个 receipt 和幂等键；某步结果不确定或元素失效时停止后续步骤。

## M14-4 补齐动作
- [x] `triple_click`、`middle_click`、`left_click_drag`、`left_mouse_down`、`left_mouse_up`、`zoom`（`zoom.py` 按整数倍放大，最多 4 倍，不作为最新截图保存）。
- [x] 聊天卡片：新动作的中文标签；批量显示为“N 步：…”。

## M14-5 修复 `mousemove --sync` 卡 15 秒
- [x] 指针已经在目标位置时，`xdotool mousemove --sync` 要等 15 秒（真实容器里复现；原样来自 OpenMuse）。改成 `mousemove X Y sleep 0.05`。同一处的第二次点击从 15 秒以上降到 0.8 秒；三步的批量从 17.4 秒降到 2.3 秒。

## 测试
- [x] eunit：`muse_computer_desktop_tests`（34 个，新增 argv、校验、describe、format、批量、批量失败、inspect、元素点击、元素失效、zoom、无变化）；`muse_computer_tools_tests`（55 个，新增 `desktop_m14_results`）。
- [x] 真实 Docker：`muse_computer_desktop_SUITE` 新增 `batch_and_unchanged` 与 `accessibility`（Writer：inspect、按元素点 Bold、zoom），两个都通过。
- [ ] 部署（等用户确认）：要重建桌面镜像（`make computer-desktop-image`）；运行中的电脑在下次停止再启动时按新镜像重建。
