# Option 语音旧内容复查（2026-09-10）

本次沿输入法、主应用、XPC、录音后端、精修和宿主渲染检查当前工作区，保留前几轮未提交的修改。下面列的是本轮确认并修复的缺口，不把历史修复重复计数。

## 发现与修复

| 级别 | 触发条件与原行为 | 本次修复与验证 |
| --- | --- | --- |
| P2 | 宿主自行清空或提交组合，尚未再次按 Option。迟到转写、精修、普通按键、失焦或 host commit 都可能重新写入旧文字；之前只在 voiceDown 检查宿主。 | 已发布组合才检查宿主归属，在异步写回、settle、host commit、失焦、按键及最终渲染前作废已脱离宿主的状态。只在明确零长度 marked range 时丢弃；查询不可用时保留。回放覆盖清空后预览/最终回复/精修、宿主自行提交、失焦、继续打字和拼音迟到重绘。 |
| P2 | 实时预览直接把含静音的音频送入 ASR；最终 VAD/幻觉过滤返回空串，IME 却自动回退到该预览。 | 预览和最终转写共用 VAD、长度与幻觉过滤。ASRResult 增加可选 discardPreview，明确拒绝识别时不回退预览；普通空结果/错误仍保留合法预览。测试验证静音不调用转写器、只转写修剪后音频、拒绝信号通过 JSON 保留、拒绝语音不丢正在输入的拼音。VAD 模型不可用仍保留原有退化策略。 |
| P2 | contextBeforeCursor 读到自己的 marked text，typingContext 又追加 confirmedText，精修还在渲染原文后采上下文；已知空编辑框仍可能回退到上一条提交缓冲。 | 上下文截到 marked range 起点，精修在渲染原文前采上下文；明确空前文不再回退旧消息，查询不可用才保留兜底。回放中修复前得到“前文确认段识别原文确认段”，修复后只得到“前文确认段”。 |
| P2 | 两轮精修原文相同，旧 SSE partial 晚到时仅靠字符串相等通过校验，覆盖新浮层预览。 | 每轮精修独立 UUID；取消、reset、settle 时失效，partial 与 final 共用身份检查。受控交错验证旧 partial 和 final 都不影响同原文的新请求。 |

另外，纯本地或明确禁止精修的回退路径不再读取 Keychain。此前测试会触发 SecurityAgent，日志与测试超时相符；这不是旧内容问题的根因。

## 运行证据与结论边界

- 9 月 9 日现有日志中，记录到的 voice-start 全部为 confirmedChars=0、rawChars=0、hostHadPreedit=false。因此不能断言用户每次看到旧内容都是内部确认栈未清理，也不能用这次回放代替实机复现。
- 现有日志没有记录具体 marked range。新增 voice-host 日志记录范围与是否发布过组合；新增 discard-detached 的原因日志。只记录状态和字符数，不为此次排查新增转写正文日志。
- 检查到安装在 ~/Library/Input Methods 的输入法及 /Applications/aime.app 仍为 9 月 7 日构建。本次只构建新包，没有替换或重启用户正在使用的输入法。
- XPC 会话 ID 和 VoiceSessionController 的过期回调检查已有回归覆盖；本次未发现同一路径的回调 ID 串用。当前锁定的 Qwen3ASR 依赖每次 generateText 都新建 KV cache，未发现把上一轮 KV cache 直接复用给新录音的路径。
- 浮层模型在开始录音时会清空 liveTranscript；发现的精修串轮是迟到回调重新写入，并非少清一次普通字符串。
- 宿主若不支持 markedRange，无法仅凭这一接口证明其已清空；当前保守保留合法输入。真实宿主和麦克风/VAD 精度、预览延迟尚需安装新版后验证。本次测试不录音、不调用云端模型。

## 验证证据

- 修复前新增 7 项回放均失败，9 个断言失败：`/tmp/aime-review-september-before.log`。
- 首次完整测试 201 项通过：`/tmp/aime-review-september-tests.log`。
- 加入最终渲染守卫后，输入法 78 项通过：`/tmp/aime-review-september-ime-final.log`。
- 最终完整测试 **202 项、0 失败**：`/tmp/aime-review-september-final.log`。相较本轮开始时新增 19 项。
- `make bundle` 成功：`/tmp/aime-review-september-bundle.log`。`codesign --verify --deep --strict build/aime.app` 通过，包括内嵌输入法和 daemon。新包位于 `build/aime.app`，尚未安装。
